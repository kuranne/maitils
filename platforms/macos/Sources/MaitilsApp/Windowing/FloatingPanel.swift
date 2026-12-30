import AppKit

/// Shared non-activating floating `NSPanel` configured for Maitils popups, overlays, rings, and HUD toasts.
@MainActor
final class MaitilsFloatingPanel: NSPanel {
    /// Whether this panel is allowed to become the key window for keyboard input.
    var acceptsKeyWindow: Bool = false

    /// Invoked whenever a keyable panel resigns key status.
    var onResignKey: (() -> Void)?

    /// Invoked when the user triggers cancel (`Esc`) via AppKit's responder chain.
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { acceptsKeyWindow }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    override func cancelOperation(_ sender: Any?) {
        if let onCancel {
            onCancel()
        } else {
            super.cancelOperation(sender)
        }
    }

    /// Constructs a non-activating floating panel enforcing transparent background and inactive persistence.
    static func make(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        level: NSWindow.Level,
        acceptsKey: Bool,
        hasShadow: Bool = true,
        movableByBackground: Bool = false,
        ignoresMouseEvents: Bool = false,
        hideTitleBarChrome: Bool = false,
        collectionBehavior: NSWindow.CollectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle,
        ]
    ) -> MaitilsFloatingPanel {
        var resolvedMask = styleMask
        resolvedMask.insert(.nonactivatingPanel)

        let panel = MaitilsFloatingPanel(
            contentRect: contentRect,
            styleMask: resolvedMask,
            backing: .buffered,
            defer: false
        )
        panel.acceptsKeyWindow = acceptsKey
        panel.isFloatingPanel = true
        panel.level = level
        // Must stay false on a non-activating panel so it does not vanish while NSApp is inactive.
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = hasShadow
        panel.isMovableByWindowBackground = movableByBackground
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.collectionBehavior = collectionBehavior

        if hideTitleBarChrome {
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
        }
        return panel
    }

    /// Hides the panel and detaches SwiftUI content and callbacks to release memory immediately.
    func tearDown() {
        onResignKey = nil
        onCancel = nil
        orderOut(nil)
        contentViewController = nil
        contentView = nil
    }
}
