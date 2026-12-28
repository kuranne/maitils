import AppKit
import MaitilsBridge
import SwiftUI

/// Draggable, non-activating Liquid Glass HUD supporting both circular Ring and hover-expandable Notch Box styles.
///
/// Automatically appears when updated, remembers its dragged screen position separately per style,
/// and fades out while releasing its `NSPanel` and `NSHostingView` after `autoHideSecs` of inactivity.
@MainActor
final class FloatingRingController: ObservableObject {
    @Published var ring: PluginUiFloatingRingDTO?
    @Published var isAppearing: Bool = false
    @Published var isExpanded: Bool = false

    private static let ringSize: CGFloat = 76
    private static let topRightMargin: CGFloat = 20
    private static let notchExpandedHeight: CGFloat = 104
    private static let notchTopGap: CGFloat = 6

    private var panel: FloatingRingPanel?
    private var moveObserver: NSObjectProtocol?
    private var hideTimer: DispatchSourceTimer?
    private var isProgrammaticMove = false
    private var isHovering = false
    private var activeStyle: String = "ring"
    private var onPositionChanged: ((Double, Double) -> Void)?

    private var activeScreen: NSScreen? {
        NSScreen.main ?? NSScreen.screens.first
    }

    func notchCompactSize(for screen: NSScreen? = nil) -> NSSize {
        let target = screen ?? activeScreen
        let notchWidth: CGFloat
        let menuBarHeight: CGFloat
        if let target {
            if let left = target.auxiliaryTopLeftArea,
               let right = target.auxiliaryTopRightArea,
               target.frame.width > left.width + right.width + 60 {
                notchWidth = target.frame.width - left.width - right.width
            } else {
                notchWidth = 184
            }
            let inset = target.frame.maxY - target.visibleFrame.maxY
            menuBarHeight = inset >= 24 ? min(40, max(30, inset)) : 34
        } else {
            notchWidth = 184
            menuBarHeight = 34
        }
        let width = min(184, max(144, floor(notchWidth - 4)))
        return NSSize(width: width, height: round(menuBarHeight))
    }

    func show(
        ring: PluginUiFloatingRingDTO,
        onPositionChanged: @escaping (Double, Double) -> Void
    ) {
        self.onPositionChanged = onPositionChanged
        let nextStyle = (ring.style == "notch_box") ? "notch_box" : "ring"
        let styleChanged = (nextStyle != activeStyle)
        let wasVisible = panel?.isVisible == true && !styleChanged

        if styleChanged {
            hideImmediately()
            self.onPositionChanged = onPositionChanged
        }

        activeStyle = nextStyle
        self.ring = ring

        let activePanel = ensurePanel()
        let baseSize = currentPanelSize(expanded: isHovering && nextStyle == "notch_box")

        if !wasVisible {
            isExpanded = false
            isHovering = false
            let origin = resolvedOrigin(size: baseSize, savedX: ring.posX, savedY: ring.posY, style: nextStyle)
            isProgrammaticMove = true
            activePanel.setFrame(NSRect(origin: origin, size: baseSize), display: true)
            isProgrammaticMove = false
            activePanel.alphaValue = 0
            activePanel.orderFrontRegardless()
            isAppearing = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                activePanel.animator().alphaValue = 1
            }
            withAnimation(.spring(duration: 0.30, bounce: 0.14)) {
                isAppearing = true
            }
        } else if ring.posX == nil || ring.posY == nil {
            // Respect explicit reset_position while visible.
            let origin = defaultOrigin(size: baseSize, style: nextStyle)
            isProgrammaticMove = true
            activePanel.setFrame(NSRect(origin: origin, size: baseSize), display: true)
            isProgrammaticMove = false
        }

        if !isHovering {
            scheduleAutoHide(after: max(2.0, ring.autoHideSecs))
        }
    }

    func setHovering(_ hovering: Bool) {
        guard activeStyle == "notch_box", let activePanel = panel, let ring else { return }
        guard isHovering != hovering else { return }
        isHovering = hovering

        let compact = notchCompactSize(for: activePanel.screen)
        let topY = activePanel.frame.maxY
        let targetHeight = hovering ? Self.notchExpandedHeight : compact.height
        let targetFrame = NSRect(
            x: activePanel.frame.origin.x,
            y: round(topY - targetHeight),
            width: compact.width,
            height: targetHeight
        )

        if hovering {
            hideTimer?.cancel()
            hideTimer = nil
        } else {
            scheduleAutoHide(after: max(2.0, ring.autoHideSecs))
        }

        isProgrammaticMove = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = hovering ? 0.22 : 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: hovering ? .easeOut : .easeInEaseOut)
            activePanel.animator().setFrame(targetFrame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                self?.isProgrammaticMove = false
            }
        })
        withAnimation(.spring(duration: 0.24, bounce: 0.12)) {
            isExpanded = hovering
        }
    }

    func hide() {
        hideTimer?.cancel()
        hideTimer = nil
        isHovering = false
        onPositionChanged = nil
        guard let current = panel else {
            ring = nil
            isExpanded = false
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
                self.isExpanded = false
            }
        })
    }

    private func hideImmediately() {
        hideTimer?.cancel()
        hideTimer = nil
        isHovering = false
        isExpanded = false
        removeMoveObserver()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        ring = nil
        isAppearing = false
    }

    private func currentPanelSize(expanded: Bool) -> NSSize {
        if activeStyle == "notch_box" {
            let compact = notchCompactSize()
            return NSSize(width: compact.width, height: expanded ? Self.notchExpandedHeight : compact.height)
        }
        return NSSize(width: Self.ringSize, height: Self.ringSize)
    }

    private func ensurePanel() -> FloatingRingPanel {
        if let existing = panel {
            return existing
        }
        let initialSize = currentPanelSize(expanded: false)
        let created = FloatingRingPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .statusBar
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
                // Save top-anchor compatible origin using compact height when expanded.
                let origin = window.frame.origin
                let saveY: CGFloat
                if self.activeStyle == "notch_box" && self.isExpanded {
                    let compact = self.notchCompactSize(for: window.screen)
                    saveY = window.frame.maxY - compact.height
                } else {
                    saveY = origin.y
                }
                self.onPositionChanged?(Double(origin.x), Double(saveY))
            }
        }

        panel = created
        return created
    }

    private func resolvedOrigin(size: NSSize, savedX: Double?, savedY: Double?, style: String) -> NSPoint {
        let screens = NSScreen.screens
        if let savedX, let savedY {
            let candidate = NSPoint(x: savedX, y: savedY)
            if let screen = screens.first(where: { $0.frame.insetBy(dx: -40, dy: -40).contains(candidate) }) {
                let vf = screen.visibleFrame
                let clampedX = min(max(candidate.x, vf.minX), vf.maxX - size.width)
                let clampedY = min(max(candidate.y, vf.minY), vf.maxY - size.height)
                return NSPoint(x: round(clampedX), y: round(clampedY))
            }
        }
        return defaultOrigin(size: size, style: style)
    }

    private func defaultOrigin(size: NSSize, style: String) -> NSPoint {
        guard let screen = activeScreen else {
            return NSPoint(x: 100, y: 100)
        }
        let vf = screen.visibleFrame
        if style == "notch_box" {
            return NSPoint(
                x: round(screen.frame.midX - size.width / 2),
                y: round(vf.maxY - size.height - Self.notchTopGap)
            )
        }
        return NSPoint(
            x: round(vf.maxX - size.width - Self.topRightMargin),
            y: round(vf.maxY - size.height - Self.topRightMargin)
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
            if ring.style == "notch_box" {
                NotchBoxView(controller: controller, ring: ring, colorScheme: colorScheme)
            } else {
                CircularRingView(controller: controller, ring: ring, colorScheme: colorScheme)
            }
        } else {
            Color.clear
        }
    }
}

private struct CircularRingView: View {
    @ObservedObject var controller: FloatingRingController
    let ring: PluginUiFloatingRingDTO
    let colorScheme: ColorScheme

    var body: some View {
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
    }
}

private struct NotchBoxView: View {
    @ObservedObject var controller: FloatingRingController
    let ring: PluginUiFloatingRingDTO
    let colorScheme: ColorScheme

    var body: some View {
        let tint = settingsTintColor(for: ring.tint)
        let clamped = min(1.0, max(0.0, ring.progress))
        let radius: CGFloat = controller.isExpanded ? 16 : 11
        let titleText = (ring.title?.isEmpty == false) ? ring.title! : "Agent"

        VStack(alignment: .leading, spacing: controller.isExpanded ? 8 : 0) {
            HStack(spacing: 6) {
                ZStack {
                    Circle()
                        .stroke(tint.opacity(0.24), lineWidth: 2.2)
                    Circle()
                        .trim(from: 0, to: clamped)
                        .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.spring(duration: 0.3, bounce: 0.1), value: clamped)
                }
                .frame(width: 14, height: 14)

                Text(titleText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if !controller.isExpanded {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(tint.opacity(0.22))
                            Capsule()
                                .fill(tint)
                                .frame(width: max(2, geo.size.width * clamped))
                                .animation(.spring(duration: 0.3, bounce: 0.1), value: clamped)
                        }
                    }
                    .frame(width: 24, height: 4)
                }

                Text(ring.centerText)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if controller.isExpanded {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(tint.opacity(0.22))
                        Capsule()
                            .fill(tint)
                            .frame(width: max(3, geo.size.width * clamped))
                            .animation(.spring(duration: 0.3, bounce: 0.1), value: clamped)
                    }
                }
                .frame(height: 6)

                if let subtitle = ring.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                HStack(spacing: 6) {
                    if let usage = ring.usageText, !usage.isEmpty {
                        Text(usage)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    if let delta = ring.deltaText, !delta.isEmpty {
                        Text(delta)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(tint)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, controller.isExpanded ? 10 : 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(
                    colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.08),
                    lineWidth: 0.75
                )
        )
        .scaleEffect(controller.isAppearing ? 1.0 : 0.92)
        .onHover { hovering in
            controller.setHovering(hovering)
        }
        .help(ring.detailText ?? "")
    }
}
