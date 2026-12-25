import AppKit
import MaitilsBridge
import SwiftUI

/// Draggable, non-activating circular Liquid Glass HUD panel rendering any `PluginUiFloatingRingDTO`.
///
/// Automatically appears when updated, remembers its dragged screen position, and fades out
/// while releasing its `NSPanel` and `NSHostingView` after `autoHideSecs` of inactivity.
@MainActor
final class FloatingRingController: ObservableObject {
    @Published var ring: PluginUiFloatingRingDTO?
    @Published var isAppearing: Bool = false

    private static let panelSize: CGFloat = 76
    private static let topRightMargin: CGFloat = 20

    private var panel: FloatingRingPanel?
    private var moveObserver: NSObjectProtocol?
    private var hideTimer: DispatchSourceTimer?
    private var isProgrammaticMove = false
    private var onPositionChanged: ((Double, Double) -> Void)?

    func show(
        ring: PluginUiFloatingRingDTO,
        onPositionChanged: @escaping (Double, Double) -> Void
    ) {
        self.onPositionChanged = onPositionChanged
        let wasVisible = panel?.isVisible == true
        self.ring = ring

        let activePanel = ensurePanel()
        if !wasVisible {
            position(activePanel, savedX: ring.posX, savedY: ring.posY)
            activePanel.alphaValue = 0
            activePanel.orderFrontRegardless()
            isAppearing = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                activePanel.animator().alphaValue = 1
            }
            withAnimation(.spring(duration: 0.32, bounce: 0.15)) {
                isAppearing = true
            }
        } else if ring.posX == nil || ring.posY == nil {
            // Respect explicit reset_position while visible.
            position(activePanel, savedX: nil, savedY: nil)
        }

        scheduleAutoHide(after: max(2.0, ring.autoHideSecs))
    }

    func hide() {
        hideTimer?.cancel()
        hideTimer = nil
        onPositionChanged = nil
        guard let current = panel else {
            ring = nil
            return
        }
        removeMoveObserver()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            current.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                current.orderOut(nil)
                current.contentView = nil
                if self.panel === current {
                    self.panel = nil
                }
                self.ring = nil
                self.isAppearing = false
            }
        })
    }

    private func ensurePanel() -> FloatingRingPanel {
        if let existing = panel {
            return existing
        }
        let created = FloatingRingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelSize, height: Self.panelSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .floating
        created.hidesOnDeactivate = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        created.contentView = NSHostingView(rootView: FloatingRingView(controller: self))

        removeMoveObserver()
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: created,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isProgrammaticMove, let window = self.panel else { return }
                let origin = window.frame.origin
                self.onPositionChanged?(Double(origin.x), Double(origin.y))
            }
        }

        panel = created
        return created
    }

    private func position(_ panel: NSPanel, savedX: Double?, savedY: Double?) {
        let screens = NSScreen.screens
        let targetOrigin: NSPoint

        if let savedX, let savedY {
            let candidate = NSPoint(x: savedX, y: savedY)
            if let screen = screens.first(where: { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(candidate) }) {
                let vf = screen.visibleFrame
                let clampedX = min(max(candidate.x, vf.minX), vf.maxX - Self.panelSize)
                let clampedY = min(max(candidate.y, vf.minY), vf.maxY - Self.panelSize)
                targetOrigin = NSPoint(x: clampedX, y: clampedY)
            } else {
                targetOrigin = defaultTopRightOrigin()
            }
        } else {
            targetOrigin = defaultTopRightOrigin()
        }

        isProgrammaticMove = true
        panel.setFrameOrigin(targetOrigin)
        isProgrammaticMove = false
    }

    private func defaultTopRightOrigin() -> NSPoint {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let vf = screen?.visibleFrame else {
            return NSPoint(x: 100, y: 100)
        }
        return NSPoint(
            x: vf.maxX - Self.panelSize - Self.topRightMargin,
            y: vf.maxY - Self.panelSize - Self.topRightMargin
        )
    }

    private func scheduleAutoHide(after seconds: Double) {
        hideTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.hide()
            }
        }
        timer.resume()
        hideTimer = timer
    }

    private func removeMoveObserver() {
        if let moveObserver {
            NotificationCenter.default.removeObserver(moveObserver)
            self.moveObserver = nil
        }
    }
}

private final class FloatingRingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct FloatingRingView: View {
    @ObservedObject var controller: FloatingRingController
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let ring = controller.ring {
            let tint = settingsTintColor(for: ring.tint)
            let clamped = min(1.0, max(0.0, ring.progress))
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                Circle()
                    .stroke(
                        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                        lineWidth: 0.75
                    )

                Circle()
                    .stroke(tint.opacity(0.22), lineWidth: 5.5)
                    .padding(8)

                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        tint,
                        style: StrokeStyle(lineWidth: 5.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .padding(8)
                    .animation(.spring(duration: 0.35, bounce: 0.1), value: clamped)

                Text(ring.centerText)
                    .font(.system(size: 14, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .animation(.snappy(duration: 0.2), value: ring.centerText)
            }
            .frame(width: 72, height: 72)
            .scaleEffect(controller.isAppearing ? 1.0 : 0.84)
            .help(ring.detailText ?? "")
        } else {
            Color.clear
        }
    }
}
