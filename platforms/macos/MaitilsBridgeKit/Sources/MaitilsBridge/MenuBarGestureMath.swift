import CoreGraphics
import Foundation
import MaitilsMenuBarShim

/// Action inferred from a scroll gesture over the macOS menu bar.
public enum MenuBarScrollIntent: Equatable, Sendable {
    case none
    case show
    case hide
}

/// Pure, testable geometry, gesture, and allowlist helpers for the `Menu Bar` plugin (`kuranne/menu-bar`).
public enum MenuBarGestureMath {
    /// Computes the sorted, deduplicated bundle ID allowlist for macOS 27 `MBAssessmentModeAssertion`.
    ///
    /// Always preserves `hostBundleID` so Maitils's own toggle arrow cannot be hidden.
    public static func allowedBundleIDs(
        runningBundleIDs: [String],
        hiddenBundleIDs: [String],
        hostBundleID: String?
    ) -> [String] {
        let hiddenSet = Set(
            hiddenBundleIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        var seen = Set<String>()
        var allowed: [String] = []
        for raw in runningBundleIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if !hiddenSet.contains(lower) && seen.insert(lower).inserted {
                allowed.append(trimmed)
            }
        }

        if let host = hostBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty,
           seen.insert(host.lowercased()).inserted {
            allowed.append(host)
        }

        return allowed.sorted()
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
}

/// Safe Swift facade around `MaitilsMenuBarShim` (`MenuBarClientCore` / `MBAssessmentModeAssertion`).
public enum MenuBarNativeBridge {
    /// Wide range preserving all system items (clock, Wi-Fi, Control Center, Screen Mirroring).
    public static let allSystemItemIDs: [NSNumber] = (0...255).map { NSNumber(value: $0) }

    /// Returns `true` when macOS provides `MenuBarClientCore` assertion APIs.
    public static var isAvailable: Bool {
        MaitilsMenuBarShim.isAvailable()
    }

    /// Activates an allowlist assertion hiding any running app not listed in `allowedBundleIDs`.
    public static func activate(
        allowedBundleIDs: [String],
        completion: @escaping @Sendable (String?) -> Void
    ) -> AnyObject? {
        MaitilsMenuBarShim.activate(
            withAllowedBundleIdentifiers: allowedBundleIDs,
            allowedSystemItems: allSystemItemIDs
        ) { error in
            completion(error?.localizedDescription)
        } as AnyObject?
    }

    /// Releases an assertion token immediately, restoring all menu bar icons.
    public static func invalidate(_ token: AnyObject?) {
        MaitilsMenuBarShim.invalidate(token)
    }
}
