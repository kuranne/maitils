import AppKit

/// Pure window sizing and activation-policy rules shared between the AppKit host and unit tests.
public enum MaitilsWindowPolicy {
    /// Clamps a proposed window frame size so it never shrinks below `minimum`.
    public static func clampedFrameSize(proposed: NSSize, minimum: NSSize) -> NSSize {
        NSSize(
            width: max(proposed.width, minimum.width),
            height: max(proposed.height, minimum.height)
        )
    }

    /// Resolves the `NSApplication` activation policy based on main window visibility and Dock preference.
    public static func activationPolicy(
        isMainWindowVisible: Bool,
        keepDockIconWhenClosed: Bool
    ) -> NSApplication.ActivationPolicy {
        (isMainWindowVisible || keepDockIconWhenClosed) ? .regular : .accessory
    }
}
