import CoreGraphics
import Foundation

/// Action inferred from a scroll gesture over the macOS menu bar.
public enum MenuBarScrollIntent: Equatable, Sendable {
    case none
    case show
    case hide
}

/// Pure, testable geometry and gesture helpers for the `Menu Bar` plugin (`kuranne/menu-bar`).
public enum MenuBarGestureMath {
    /// Converts a scroll wheel delta into a physical Show (swipe down) or Hide (swipe up) intent.
    ///
    /// Ignores inertial momentum and normalizes macOS Natural Scrolling so swiping down always
    /// reveals hidden items unless the user explicitly enables `invertUserDirection`.
    public static func scrollIntent(
        deltaY: Double,
        isDirectionInvertedFromDevice: Bool,
        hasPreciseDeltas: Bool,
        isMomentum: Bool,
        invertUserDirection: Bool
    ) -> MenuBarScrollIntent {
        guard !isMomentum, deltaY.isFinite else { return .none }

        // Positive `physicalDownDelta` means the user physically dragged/scrolled downward.
        var physicalDownDelta = isDirectionInvertedFromDevice ? deltaY : -deltaY
        if invertUserDirection {
            physicalDownDelta = -physicalDownDelta
        }

        let threshold = hasPreciseDeltas ? 6.0 : 1.0
        if physicalDownDelta >= threshold {
            return .show
        }
        if physicalDownDelta <= -threshold {
            return .hide
        }
        return .none
    }

    /// Returns `true` when `point` (AppKit global screen coords, bottom-left origin) lies inside
    /// the screen's menu bar strip, optionally extended downward by `extraBottomPadding`.
    public static func isPointInMenuBar(
        point: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        extraBottomPadding: CGFloat = 0
    ) -> Bool {
        guard point.x >= screenFrame.minX, point.x <= screenFrame.maxX else {
            return false
        }
        let rawTopInset = screenFrame.maxY - visibleFrame.maxY
        let barHeight = max(24.0, rawTopInset > 1.0 ? rawTopInset : 28.0)
        let minY = screenFrame.maxY - barHeight - max(0, extraBottomPadding)
        return point.y >= minY && point.y <= screenFrame.maxY + 1.0
    }

    /// Safety guard preventing the expanding divider from being pushed to the right of the toggle item.
    public static func isDividerOrderValid(dividerMinX: CGFloat, toggleMinX: CGFloat) -> Bool {
        dividerMinX <= toggleMinX
    }
}
