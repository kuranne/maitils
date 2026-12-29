import AppKit
import MaitilsBridge
import SwiftUI

/// Screen placement for `DockToastController`.
enum DockToastPosition: String, Equatable, Sendable {
    case dock
    case notch
}

/// Payload displayed by `DockToastController` above the Dock or below the Notch.
struct DockToastMessage: Equatable, Sendable {
    let title: String
    let subtitle: String?
    let systemImage: String
    let tint: String
    var position: DockToastPosition = .dock
    var sound: String? = nil
    var focusApp: String? = nil
}

/// Non-activating Liquid Glass capsule HUD positioned above the macOS Dock or below the Notch.
///
/// Reuses its `NSPanel` across rapid updates and releases the window and hosting view
/// automatically after fading out. When `focusApp` is set, clicking the HUD activates
/// that app (or opens it via bundle ID) and dismisses the HUD.
@MainActor
final class DockToastController: ObservableObject {
    @Published var message: DockToastMessage?
    @Published var isVisible: Bool = false

    private static let dockDomain = "com.apple.dock"

    private var panel: DockToastPanel?
    private var hostingView: NSHostingView<DockToastView>?
    private var hideTimer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var activePosition: DockToastPosition = .dock

    func show(_ message: DockToastMessage, duration: Double = 1.8) {
        generation &+= 1
        hideTimer?.cancel()
        hideTimer = nil

        if let soundName = message.sound?.trimmingCharacters(in: .whitespacesAndNewlines),
           !soundName.isEmpty {
            NSSound(named: NSSound.Name(soundName))?.play()
        }

        let positionChanged = (message.position != activePosition)
        let wasVisible = panel?.isVisible == true && !positionChanged
        activePosition = message.position
        self.message = message

        let activePanel = ensurePanel()
        let isClickable = !(message.focusApp?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        activePanel.ignoresMouseEvents = !isClickable

        let panelSize = measuredPanelSize()
        let targetOrigin = computeTargetOrigin(for: panelSize, position: message.position)
        let targetFrame = NSRect(origin: targetOrigin, size: panelSize)
        let yOffset: CGFloat = (message.position == .notch) ? 8 : -10

        if !wasVisible {
            isVisible = false
            activePanel.setFrame(
                NSRect(x: targetOrigin.x, y: targetOrigin.y + yOffset, width: panelSize.width, height: panelSize.height),
                display: true
            )
            activePanel.alphaValue = 0
            activePanel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                activePanel.animator().alphaValue = 1
                activePanel.animator().setFrame(targetFrame, display: true)
            }
            withAnimation(.spring(duration: 0.28, bounce: 0.14)) {
                isVisible = true
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                activePanel.animator().alphaValue = 1
                activePanel.animator().setFrame(targetFrame, display: true)
            }
            withAnimation(.spring(duration: 0.22, bounce: 0.12)) {
                isVisible = true
            }
        }

        scheduleHide(after: max(0.8, duration))
    }

    func handleTap() {
        guard let target = message?.focusApp?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty else {
            return
        }
        let lower = target.lowercased()
        let running = NSWorkspace.shared.runningApplications.first { app in
            if let bid = app.bundleIdentifier?.lowercased(), bid == lower {
                return true
            }
            if let name = app.localizedName?.lowercased(), name == lower {
                return true
            }
            return false
        }
        if let running {
            running.activate(options: [.activateAllWindows])
        } else if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        }
        hide()
    }

    func hide() {
        hideTimer?.cancel()
        hideTimer = nil
        guard let current = panel else {
            message = nil
            isVisible = false
            return
        }

        let expectedGen = generation
        withAnimation(.easeIn(duration: 0.18)) {
            isVisible = false
        }
        let yDelta: CGFloat = (activePosition == .notch) ? 6 : -6
        let targetOrigin = NSPoint(x: current.frame.origin.x, y: current.frame.origin.y + yDelta)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            current.animator().alphaValue = 0
            current.animator().setFrameOrigin(targetOrigin)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                current.orderOut(nil)
                current.contentView = nil
                if self.panel === current {
                    self.panel = nil
                    self.hostingView = nil
                }
                self.message = nil
                self.isVisible = false
            }
        })
    }

    func hideImmediately() {
        generation &+= 1
        hideTimer?.cancel()
        hideTimer = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        hostingView = nil
        message = nil
        isVisible = false
    }

    private func ensurePanel() -> DockToastPanel {
        if let existing = panel {
            return existing
        }
        let created = DockToastPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 64),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .statusBar
        created.hidesOnDeactivate = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = false
        created.ignoresMouseEvents = true
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let hosting = NSHostingView(rootView: DockToastView(controller: self))
        created.contentView = hosting
        panel = created
        hostingView = hosting
        return created
    }

    private func measuredPanelSize() -> NSSize {
        guard let hosting = hostingView else {
            return NSSize(width: 220, height: 64)
        }
        hosting.rootView = DockToastView(controller: self)
        hosting.layoutSubtreeIfNeeded()
        let fit = hosting.fittingSize
        let width = min(max(fit.width, 120), 420) + 24
        let height = min(max(fit.height, 34), 72) + 28
        return NSSize(width: ceil(width), height: ceil(height))
    }

    private func computeTargetOrigin(for panelSize: NSSize, position: DockToastPosition) -> NSPoint {
        if position == .notch {
            let screen = NSScreen.main ?? NSScreen.screens.first
            guard let screen else { return NSPoint(x: 100, y: 100) }
            let originX = screen.frame.midX - panelSize.width / 2
            let topY = screen.visibleFrame.maxY - panelSize.height - 8
            return NSPoint(x: round(originX), y: round(topY))
        }

        let screen = NSScreen.screens.first(where: { $0.visibleFrame.minY > $0.frame.minY })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else {
            return NSPoint(x: 100, y: 100)
        }

        let dockDomain = Self.dockDomain as CFString
        let orientation = (CFPreferencesCopyAppValue("orientation" as CFString, dockDomain) as? String) ?? "bottom"
        let autohide = (CFPreferencesCopyAppValue("autohide" as CFString, dockDomain) as? Bool) ?? false
        let tilesize = (CFPreferencesCopyAppValue("tilesize" as CFString, dockDomain) as? Double) ?? 48.0

        let originX: CGFloat
        let baseY: CGFloat
        if orientation == "bottom" {
            let visibleInset = screen.visibleFrame.minY - screen.frame.minY
            if visibleInset > 24 {
                baseY = screen.visibleFrame.minY + 12
            } else if !autohide {
                // Dock may be mid-restart after `killall Dock`; estimate its height so the HUD stays clear.
                let estimatedDockHeight = CGFloat(max(48.0, tilesize)) + 26
                baseY = screen.frame.minY + estimatedDockHeight + 12
            } else {
                baseY = screen.frame.minY + 22
            }
            originX = screen.frame.midX - panelSize.width / 2
        } else {
            originX = screen.visibleFrame.midX - panelSize.width / 2
            baseY = screen.visibleFrame.minY + 22
        }

        return NSPoint(x: round(originX), y: round(baseY))
    }

    private func scheduleHide(after seconds: Double) {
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
}

private final class DockToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct DockToastView: View {
    @ObservedObject var controller: DockToastController
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        if let msg = controller.message {
            let tint = settingsTintColor(for: msg.tint)
            let isClickable = !(msg.focusApp?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            HStack(spacing: 8) {
                Image(systemName: msg.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)

                VStack(alignment: .leading, spacing: 1) {
                    Text(msg.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let subtitle = msg.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if isClickable {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isHovered ? tint : .secondary.opacity(0.65))
                        .padding(.leading, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .frame(maxWidth: 380)
            .glassEffect(isClickable ? .regular.interactive() : .regular, in: Capsule())
            .overlay {
                if isClickable && isHovered {
                    Capsule()
                        .strokeBorder(tint.opacity(0.45), lineWidth: 1)
                }
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.14),
                radius: 10,
                x: 0,
                y: 4
            )
            .scaleEffect(controller.isVisible ? (isClickable && isHovered ? 1.03 : 1.0) : 0.92)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Capsule())
            .onHover { hovering in
                guard isClickable else { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    isHovered = hovering
                }
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onDisappear {
                if isHovered {
                    isHovered = false
                    NSCursor.pop()
                }
            }
            .onTapGesture {
                if isClickable {
                    controller.handleTap()
                }
            }
        } else {
            Color.clear
        }
    }
}
