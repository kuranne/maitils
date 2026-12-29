import CoreGraphics
import Foundation

/// Action inferred from a scroll gesture over the macOS menu bar.
public enum MenuBarScrollIntent: Equatable, Sendable {
    case none
    case show
    case hide
}

/// Computed spacer widths sized to fit macOS 27 `MenuBarAgent` without being discarded.
public struct MenuBarConcealPlan: Equatable, Sendable {
    /// Width applied to `dividerItem` (right of notch or full bar on non-notched displays).
    public let primaryLength: CGFloat
    /// Optional width for a hidden-only spacer placed immediately left of `dividerItem`
    /// to seal the left-of-notch overflow area on notched MacBook displays.
    public let overflowSpacerLength: CGFloat?

    public init(primaryLength: CGFloat, overflowSpacerLength: CGFloat?) {
        self.primaryLength = primaryLength
        self.overflowSpacerLength = overflowSpacerLength
    }
}

/// Pure, testable geometry and gesture helpers for the `Menu Bar` plugin (`kuranne/menu-bar`).
public enum MenuBarGestureMath {
    /// Computes concealing spacer lengths guaranteed to fit inside the available menu bar regions
    /// on macOS 27 (`MenuBarAgent` discards oversized items like `10_000pt` instead of overflowing).
    public static func concealPlan(
        boundaryRightX: CGFloat,
        screenFrame: CGRect,
        leftAuxArea: CGRect?,
        rightAuxArea: CGRect?,
        appMenusMaxX: CGFloat?
    ) -> MenuBarConcealPlan {
        let minLen: CGFloat = 24.0
        let rightEdgeMargin: CGFloat = 6.0
        let leftEdgeMargin: CGFloat = 18.0
        let menusMaxX = max(screenFrame.minX, appMenusMaxX ?? (screenFrame.minX + 340.0))

        guard let leftArea = leftAuxArea, let rightArea = rightAuxArea else {
            let len = max(minLen, boundaryRightX - menusMaxX - leftEdgeMargin)
            return MenuBarConcealPlan(primaryLength: len, overflowSpacerLength: nil)
        }

        let notchMinX = leftArea.maxX
        let notchMaxX = rightArea.minX
        if boundaryRightX <= notchMinX {
            let len = max(minLen, boundaryRightX - menusMaxX - leftEdgeMargin)
            return MenuBarConcealPlan(primaryLength: len, overflowSpacerLength: nil)
        }

        let rightGap = max(0, boundaryRightX - notchMaxX)
        let leftSegment = max(0, notchMinX - menusMaxX - leftEdgeMargin)
        let primary = max(minLen, rightGap - rightEdgeMargin)
        let overflow = leftSegment >= minLen ? leftSegment : nil
        return MenuBarConcealPlan(primaryLength: primary, overflowSpacerLength: overflow)
    }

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
