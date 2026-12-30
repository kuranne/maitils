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

    /// Constrains a window frame so its size honors `minimumSize` and its bounds fit inside `visibleFrame`.
    public static func constrainedFrame(
        _ frame: NSRect,
        within visibleFrame: NSRect,
        minimumSize: NSSize
    ) -> NSRect {
        let clampedWidth: CGFloat
        let clampedHeight: CGFloat
        if visibleFrame.width > 0 {
            clampedWidth = min(max(frame.width, minimumSize.width), visibleFrame.width)
        } else {
            clampedWidth = max(frame.width, minimumSize.width)
        }
        if visibleFrame.height > 0 {
            clampedHeight = min(max(frame.height, minimumSize.height), visibleFrame.height)
        } else {
            clampedHeight = max(frame.height, minimumSize.height)
        }

        let maxX = max(visibleFrame.minX, visibleFrame.maxX - clampedWidth)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - clampedHeight)
        let clampedX = min(max(frame.origin.x, visibleFrame.minX), maxX)
        let clampedY = min(max(frame.origin.y, visibleFrame.minY), maxY)
        return NSRect(x: clampedX, y: clampedY, width: clampedWidth, height: clampedHeight)
    }

    /// Resolves the `NSApplication` activation policy based on main window visibility and Dock preference.
    public static func activationPolicy(
        isMainWindowVisible: Bool,
        keepDockIconWhenClosed: Bool
    ) -> NSApplication.ActivationPolicy {
        (isMainWindowVisible || keepDockIconWhenClosed) ? .regular : .accessory
    }
}
