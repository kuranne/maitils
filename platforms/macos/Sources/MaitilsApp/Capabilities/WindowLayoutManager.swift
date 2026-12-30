import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MaitilsBridge

/// Normalized screen-relative frame (`0.0...1.0`) stored inside saved layouts.
struct NormalizedWindowRect: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// Snapshot of a connected display in top-left Accessibility coordinates.
struct DisplayInfo: Equatable, Sendable, Identifiable {
    let id: CGDirectDisplayID
    let uuid: String
    let name: String
    let isMain: Bool
    let isBuiltIn: Bool
    let visibleAXFrame: CGRect
    let fullAXFrame: CGRect
}

/// Captured live window frame used for layout snapshots and Workspace Flow restoration.
struct LiveWindowFrame: Equatable, Sendable {
    let pid: pid_t
    let bundleID: String
    let appName: String
    let title: String
    let windowIndex: Int
    let displayUUID: String
    let displayName: String
    let displayIndex: Int
    let normalizedRect: NormalizedWindowRect
    let axFrame: CGRect
}

/// Event-driven macOS `AXUIElement` + `CGDisplayRegisterReconfigurationCallback` engine.
///
/// Registers display reconfiguration callbacks only while monitoring is active and
/// removes them immediately on `stopDisplayMonitoring()` or `deinit`.
@MainActor
final class WindowLayoutManager {
    private struct UndoEntry: Sendable {
        let pid: pid_t
        let title: String
        let windowIndex: Int
        let previousFrame: CGRect
    }

    private final class DisplayCallbackBox: @unchecked Sendable {
        var onChange: (() -> Void)?
    }

    private nonisolated static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo else { return }
        if flags.contains(.beginConfigurationFlag) {
            return
        }
        let box = Unmanaged<DisplayCallbackBox>.fromOpaque(userInfo).takeUnretainedValue()
        box.onChange?()
    }

    private let callbackBox = DisplayCallbackBox()
    private nonisolated(unsafe) var isDisplayMonitoring = false
    private nonisolated(unsafe) var registeredCallbackRef: UnsafeMutableRawPointer?
    private var debounceTask: Task<Void, Never>?
    private var undoStack: [UndoEntry] = []

    var onDisplaysChanged: (() -> Void)?

    deinit {
        if isDisplayMonitoring, let ref = registeredCallbackRef {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, ref)
            isDisplayMonitoring = false
            registeredCallbackRef = nil
        }
    }

    // MARK: - Display Monitoring (Event-Driven)

    func startDisplayMonitoring() {
        guard !isDisplayMonitoring else { return }
        callbackBox.onChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDisplayChangeNotification()
            }
        }
        let ref = Unmanaged.passUnretained(callbackBox).toOpaque()
        let err = CGDisplayRegisterReconfigurationCallback(Self.displayReconfigCallback, ref)
        if err == .success {
            registeredCallbackRef = ref
            isDisplayMonitoring = true
        }
    }

    func stopDisplayMonitoring() {
        debounceTask?.cancel()
        debounceTask = nil
        callbackBox.onChange = nil
        guard isDisplayMonitoring, let ref = registeredCallbackRef else { return }
        CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, ref)
        registeredCallbackRef = nil
        isDisplayMonitoring = false
    }

    private func scheduleDisplayChangeNotification() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.onDisplaysChanged?()
        }
    }

    // MARK: - Display Topology

    func connectedDisplays() -> [DisplayInfo] {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first?.frame.height else { return [] }

        var result: [DisplayInfo] = []
        for (index, screen) in screens.enumerated() {
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let displayID = CGDirectDisplayID(num?.uint32Value ?? 0)
            let uuid = Self.displayUUID(for: displayID)
            let isBuiltIn = displayID != 0 && CGDisplayIsBuiltin(displayID) != 0
            let fullAX = Self.cocoaToAX(screen.frame, primaryHeight: primaryHeight)
            let visibleAX = Self.cocoaToAX(screen.visibleFrame, primaryHeight: primaryHeight)
            let name = screen.localizedName.isEmpty ? "Display \(index + 1)" : screen.localizedName

            result.append(DisplayInfo(
                id: displayID,
                uuid: uuid,
                name: name,
                isMain: index == 0,
                isBuiltIn: isBuiltIn,
                visibleAXFrame: visibleAX,
                fullAXFrame: fullAX
            ))
        }
        return result
    }

    func displaySignature(for displays: [DisplayInfo]) -> String {
        displays.map(\.uuid).filter { !$0.isEmpty }.sorted().joined(separator: ",")
    }

    func displaySummary(for displays: [DisplayInfo]) -> String {
        guard !displays.isEmpty else { return "No displays" }
        return displays.map(\.name).joined(separator: " + ")
    }

    private static func cocoaToAX(_ cocoa: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: cocoa.origin.x,
            y: primaryHeight - cocoa.maxY,
            width: cocoa.width,
            height: cocoa.height
        )
    }

    private static func displayUUID(for displayID: CGDirectDisplayID) -> String {
        guard displayID != 0,
              let unmanaged = CGDisplayCreateUUIDFromDisplayID(displayID) else {
            return "display-\(displayID)"
        }
        let cfUUID = unmanaged.takeRetainedValue()
        return (CFUUIDCreateString(nil, cfUUID) as String?) ?? "display-\(displayID)"
    }

    // MARK: - Window Capture & Restore

    func captureOpenWindows(excludingBundleID: String?) -> [LiveWindowFrame] {
        guard AXIsProcessTrusted() else { return [] }
        let displays = connectedDisplays()
        guard !displays.isEmpty else { return [] }

        var captured: [LiveWindowFrame] = []
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }

        for app in apps {
            let bundleID = app.bundleIdentifier ?? ""
            if let excludingBundleID, !excludingBundleID.isEmpty, bundleID == excludingBundleID {
                continue
            }
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            let windows = Self.standardWindows(for: appElement)
            let appName = app.localizedName ?? (bundleID.isEmpty ? "App" : bundleID)

            for (idx, win) in windows.enumerated() {
                guard !Self.isMinimized(win),
                      let frame = Self.windowFrame(win),
                      frame.width >= 80,
                      frame.height >= 60 else {
                    continue
                }
                let (displayIdx, display) = Self.displayContaining(frame, in: displays)
                let norm = Self.normalize(frame, in: display.visibleAXFrame)
                let title = Self.stringAttr(win, kAXTitleAttribute as String) ?? ""

                captured.append(LiveWindowFrame(
                    pid: app.processIdentifier,
                    bundleID: bundleID,
                    appName: appName,
                    title: title,
                    windowIndex: idx,
                    displayUUID: display.uuid,
                    displayName: display.name,
                    displayIndex: displayIdx,
                    normalizedRect: norm,
                    axFrame: frame
                ))
            }
        }

        return captured
    }

    func applyLayout(
        entries: [CapturedWindowEntry],
        gapPx: Int,
        paddingPx: Int
    ) -> (moved: Int, skipped: Int) {
        guard AXIsProcessTrusted() else { return (0, entries.count) }
        let displays = connectedDisplays()
        guard !displays.isEmpty else { return (0, entries.count) }

        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let entriesByBundle = Dictionary(grouping: entries, by: \.bundleID)
        let pad = CGFloat(max(0, min(48, paddingPx)))

        var moved = 0
        var skipped = 0

        for (bundleID, appEntries) in entriesByBundle {
            guard let app = runningApps.first(where: { $0.bundleIdentifier == bundleID }) else {
                skipped += appEntries.count
                continue
            }
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            let openWindows = Self.standardWindows(for: appElement).filter { !Self.isMinimized($0) }
            guard !openWindows.isEmpty else {
                skipped += appEntries.count
                continue
            }

            var usedIndices = Set<Int>()
            for entry in appEntries {
                // Match by title hint first, then saved window index, then first unused window.
                let matchedIdx: Int? = {
                    let hint = entry.titleHint.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !hint.isEmpty,
                       let idx = openWindows.indices.first(where: { i in
                           !usedIndices.contains(i)
                               && (Self.stringAttr(openWindows[i], kAXTitleAttribute as String)?
                                   .localizedCaseInsensitiveContains(hint) == true)
                       }) {
                        return idx
                    }
                    if openWindows.indices.contains(entry.windowIndex),
                       !usedIndices.contains(entry.windowIndex) {
                        return entry.windowIndex
                    }
                    return openWindows.indices.first { !usedIndices.contains($0) }
                }()

                guard let winIdx = matchedIdx else {
                    skipped += 1
                    continue
                }
                usedIndices.insert(winIdx)

                let targetDisplay = Self.resolveDisplay(
                    uuid: entry.displayUUID,
                    index: entry.displayIndex,
                    in: displays
                )
                let visible = targetDisplay.visibleAXFrame.insetBy(dx: pad, dy: pad)
                let targetFrame = Self.denormalize(
                    NormalizedWindowRect(x: entry.x, y: entry.y, width: entry.width, height: entry.height),
                    in: visible
                )

                let win = openWindows[winIdx]
                if let prev = Self.windowFrame(win) {
                    pushUndo(pid: app.processIdentifier, title: Self.stringAttr(win, kAXTitleAttribute as String) ?? "", index: winIdx, frame: prev)
                }
                Self.setWindowFrame(appElement: appElement, windowElement: win, targetFrame: targetFrame)
                moved += 1
            }
        }

        return (moved, skipped)
    }

    func restoreLiveSnapshot(_ frames: [LiveWindowFrame]) -> Int {
        guard AXIsProcessTrusted() else { return 0 }
        let grouped = Dictionary(grouping: frames, by: \.pid)
        var restored = 0

        for (pid, appFrames) in grouped {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                continue
            }
            let appElement = AXUIElementCreateApplication(pid)
            let openWindows = Self.standardWindows(for: appElement)
            guard !openWindows.isEmpty else { continue }

            var used = Set<Int>()
            for snap in appFrames {
                let idx: Int? = {
                    if !snap.title.isEmpty,
                       let match = openWindows.indices.first(where: { i in
                           !used.contains(i)
                               && Self.stringAttr(openWindows[i], kAXTitleAttribute as String) == snap.title
                       }) {
                        return match
                    }
                    if openWindows.indices.contains(snap.windowIndex), !used.contains(snap.windowIndex) {
                        return snap.windowIndex
                    }
                    return openWindows.indices.first { !used.contains($0) }
                }()
                guard let winIdx = idx else { continue }
                used.insert(winIdx)
                Self.setWindowFrame(appElement: appElement, windowElement: openWindows[winIdx], targetFrame: snap.axFrame)
                restored += 1
            }
        }
        return restored
    }

    // MARK: - Frontmost Window Snapping & Cycling

    func snapFrontmost(
        preset: String,
        cycleHalves: Bool,
        gapPx: Int,
        paddingPx: Int
    ) -> Result<String, PluginBridgeError> {
        guard AXIsProcessTrusted() else {
            return .failure(PluginBridgeError("Accessibility permission is required to move windows."))
        }

        if preset == "undo" {
            return undoLastSnap()
        }

        guard let (appElement, winElement, currentFrame, pid) = frontmostWindow() else {
            return .failure(PluginBridgeError("No active standard window found."))
        }
        let displays = connectedDisplays()
        guard !displays.isEmpty else {
            return .failure(PluginBridgeError("No connected displays found."))
        }

        let (currentDisplayIdx, currentDisplay) = Self.displayContaining(currentFrame, in: displays)
        let title = Self.stringAttr(winElement, kAXTitleAttribute as String) ?? ""

        if preset == "next_display" || preset == "previous_display" {
            guard displays.count > 1 else {
                return .failure(PluginBridgeError("Only one display is connected."))
            }
            let step = (preset == "next_display") ? 1 : -1
            let nextIdx = (currentDisplayIdx + step + displays.count) % displays.count
            let nextDisplay = displays[nextIdx]
            let norm = Self.normalize(currentFrame, in: currentDisplay.visibleAXFrame)
            let target = Self.denormalize(norm, in: nextDisplay.visibleAXFrame)
            pushUndo(pid: pid, title: title, index: 0, frame: currentFrame)
            Self.setWindowFrame(appElement: appElement, windowElement: winElement, targetFrame: target)
            return .success("Moved to \(nextDisplay.name)")
        }

        let effectivePreset: String
        if cycleHalves && (preset == "left_half" || preset == "right_half") {
            effectivePreset = Self.nextCycledPreset(
                basePreset: preset,
                current: currentFrame,
                visible: currentDisplay.visibleAXFrame,
                gapPx: CGFloat(gapPx),
                paddingPx: CGFloat(paddingPx)
            )
        } else {
            effectivePreset = preset
        }

        guard let target = Self.computeSnapRect(
            preset: effectivePreset,
            visible: currentDisplay.visibleAXFrame,
            gapPx: CGFloat(gapPx),
            paddingPx: CGFloat(paddingPx)
        ) else {
            return .failure(PluginBridgeError("Unknown snap preset '\(preset)'."))
        }

        pushUndo(pid: pid, title: title, index: 0, frame: currentFrame)
        Self.setWindowFrame(appElement: appElement, windowElement: winElement, targetFrame: target)
        let label = WindowSnapPreset(rawValue: effectivePreset)?.titleEN ?? effectivePreset
        return .success(label)
    }

    func undoLastSnap() -> Result<String, PluginBridgeError> {
        guard let last = undoStack.popLast() else {
            return .failure(PluginBridgeError("Nothing to undo."))
        }
        guard let app = NSRunningApplication(processIdentifier: last.pid), !app.isTerminated else {
            return .failure(PluginBridgeError("Previous window's app is no longer running."))
        }
        let appElement = AXUIElementCreateApplication(last.pid)
        let windows = Self.standardWindows(for: appElement)
        let target: AXUIElement? = {
            if !last.title.isEmpty,
               let match = windows.first(where: {
                   Self.stringAttr($0, kAXTitleAttribute as String) == last.title
               }) {
                return match
            }
            if windows.indices.contains(last.windowIndex) {
                return windows[last.windowIndex]
            }
            return windows.first
        }()
        guard let win = target else {
            return .failure(PluginBridgeError("Could not find previous window."))
        }
        Self.setWindowFrame(appElement: appElement, windowElement: win, targetFrame: last.previousFrame)
        return .success("Undid window move")
    }

    private func pushUndo(pid: pid_t, title: String, index: Int, frame: CGRect) {
        undoStack.append(UndoEntry(pid: pid, title: title, windowIndex: index, previousFrame: frame))
        if undoStack.count > 20 {
            undoStack.removeFirst(undoStack.count - 20)
        }
    }

    // MARK: - Snap Geometry (mirrors pure-Rust `compute_snap_rect` & `next_cycled_preset`)

    static func computeSnapRect(
        preset: String,
        visible: CGRect,
        gapPx: CGFloat,
        paddingPx: CGFloat
    ) -> CGRect? {
        guard visible.width > 0, visible.height > 0 else { return nil }
        let gap = min(32, max(0, gapPx))
        let pad = min(48, max(0, paddingPx))

        let areaX = visible.origin.x + pad
        let areaY = visible.origin.y + pad
        let areaW = max(1, visible.width - 2 * pad)
        let areaH = max(1, visible.height - 2 * pad)

        let halfW = max(1, (areaW - gap) / 2)
        let halfH = max(1, (areaH - gap) / 2)
        let thirdW = max(1, (areaW - 2 * gap) / 3)
        let twoThirdsW = max(1, 2 * thirdW + gap)

        let raw: CGRect
        switch preset {
        case "left_half":
            raw = CGRect(x: areaX, y: areaY, width: halfW, height: areaH)
        case "right_half":
            raw = CGRect(x: areaX + halfW + gap, y: areaY, width: halfW, height: areaH)
        case "top_half":
            raw = CGRect(x: areaX, y: areaY, width: areaW, height: halfH)
        case "bottom_half":
            raw = CGRect(x: areaX, y: areaY + halfH + gap, width: areaW, height: halfH)
        case "maximize":
            raw = CGRect(x: areaX, y: areaY, width: areaW, height: areaH)
        case "center":
            let cw = max(1, (areaW * 0.7).rounded())
            let ch = max(1, (areaH * 0.75).rounded())
            raw = CGRect(
                x: (areaX + (areaW - cw) / 2).rounded(),
                y: (areaY + (areaH - ch) / 2).rounded(),
                width: cw,
                height: ch
            )
        case "first_third":
            raw = CGRect(x: areaX, y: areaY, width: thirdW, height: areaH)
        case "center_third":
            raw = CGRect(x: areaX + thirdW + gap, y: areaY, width: thirdW, height: areaH)
        case "last_third":
            raw = CGRect(x: areaX + 2 * (thirdW + gap), y: areaY, width: thirdW, height: areaH)
        case "left_two_thirds":
            raw = CGRect(x: areaX, y: areaY, width: twoThirdsW, height: areaH)
        case "right_two_thirds":
            raw = CGRect(x: areaX + thirdW + gap, y: areaY, width: twoThirdsW, height: areaH)
        case "top_left":
            raw = CGRect(x: areaX, y: areaY, width: halfW, height: halfH)
        case "top_right":
            raw = CGRect(x: areaX + halfW + gap, y: areaY, width: halfW, height: halfH)
        case "bottom_left":
            raw = CGRect(x: areaX, y: areaY + halfH + gap, width: halfW, height: halfH)
        case "bottom_right":
            raw = CGRect(x: areaX + halfW + gap, y: areaY + halfH + gap, width: halfW, height: halfH)
        default:
            return nil
        }

        return CGRect(
            x: raw.origin.x.rounded(),
            y: raw.origin.y.rounded(),
            width: raw.width.rounded(),
            height: raw.height.rounded()
        )
    }

    private static func nextCycledPreset(
        basePreset: String,
        current: CGRect,
        visible: CGRect,
        gapPx: CGFloat,
        paddingPx: CGFloat
    ) -> String {
        let cycle: [String] = (basePreset == "right_half")
            ? ["right_half", "right_two_thirds", "last_third"]
            : ["left_half", "left_two_thirds", "first_third"]

        for (idx, preset) in cycle.enumerated() {
            if let target = computeSnapRect(preset: preset, visible: visible, gapPx: gapPx, paddingPx: paddingPx),
               rectApproxEqual(current, target, tol: 14) {
                return cycle[(idx + 1) % cycle.count]
            }
        }
        return cycle[0]
    }

    private static func rectApproxEqual(_ a: CGRect, _ b: CGRect, tol: CGFloat) -> Bool {
        abs(a.origin.x - b.origin.x) <= tol
            && abs(a.origin.y - b.origin.y) <= tol
            && abs(a.width - b.width) <= tol
            && abs(a.height - b.height) <= tol
    }

    private static func normalize(_ frame: CGRect, in visible: CGRect) -> NormalizedWindowRect {
        guard visible.width > 0, visible.height > 0 else {
            return NormalizedWindowRect(x: 0, y: 0, width: 1, height: 1)
        }
        let nx = max(0, min(1, Double((frame.origin.x - visible.origin.x) / visible.width)))
        let ny = max(0, min(1, Double((frame.origin.y - visible.origin.y) / visible.height)))
        let nw = max(0.05, min(1 - nx, Double(frame.width / visible.width)))
        let nh = max(0.05, min(1 - ny, Double(frame.height / visible.height)))
        return NormalizedWindowRect(x: nx, y: ny, width: nw, height: nh)
    }

    private static func denormalize(_ norm: NormalizedWindowRect, in visible: CGRect) -> CGRect {
        let x = visible.origin.x + CGFloat(norm.x) * visible.width
        let y = visible.origin.y + CGFloat(norm.y) * visible.height
        let w = max(80, CGFloat(norm.width) * visible.width)
        let h = max(60, CGFloat(norm.height) * visible.height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    private static func displayContaining(_ frame: CGRect, in displays: [DisplayInfo]) -> (Int, DisplayInfo) {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let idx = displays.firstIndex(where: { $0.fullAXFrame.contains(center) }) {
            return (idx, displays[idx])
        }
        var bestIdx = 0
        var bestArea: CGFloat = -1
        for (idx, disp) in displays.enumerated() {
            let inter = disp.fullAXFrame.intersection(frame)
            let area = inter.isNull ? 0 : (inter.width * inter.height)
            if area > bestArea {
                bestArea = area
                bestIdx = idx
            }
        }
        return (bestIdx, displays[bestIdx])
    }

    private static func resolveDisplay(uuid: String, index: Int, in displays: [DisplayInfo]) -> DisplayInfo {
        if !uuid.isEmpty, let match = displays.first(where: { $0.uuid == uuid }) {
            return match
        }
        if displays.indices.contains(index) {
            return displays[index]
        }
        return displays[0]
    }

    // MARK: - Accessibility Helpers

    private func frontmostWindow() -> (AXUIElement, AXUIElement, CGRect, pid_t)? {
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let win = unsafeDowncast(focused, to: AXUIElement.self)
            if let frame = Self.windowFrame(win) {
                return (appElement, win, frame, app.processIdentifier)
            }
        }
        if let first = Self.standardWindows(for: appElement).first,
           let frame = Self.windowFrame(first) {
            return (appElement, first, frame, app.processIdentifier)
        }
        return nil
    }

    private static func standardWindows(for appElement: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else {
            return []
        }
        return list.filter { win in
            let subrole = stringAttr(win, kAXSubroleAttribute as String)
            return subrole == nil || subrole == (kAXStandardWindowSubrole as String)
        }
    }

    private static func isMinimized(_ win: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &value) == .success,
              let boolNum = value as? NSNumber else {
            return false
        }
        return boolNum.boolValue
    }

    private static func stringAttr(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let str = value as? String else {
            return nil
        }
        return str
    }

    private static func windowFrame(_ win: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeDowncast(sizeVal, to: AXValue.self), .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    /// Suspends `AXEnhancedUserInterface` (Electron/Chromium/Gecko quirk) while applying
    /// a 2-pass `Size -> Position -> Size` move for cross-display DPI accuracy.
    private static func setWindowFrame(
        appElement: AXUIElement,
        windowElement: AXUIElement,
        targetFrame: CGRect
    ) {
        let enhancedAttr = "AXEnhancedUserInterface" as CFString
        var wasEnhanced = false
        var enhancedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, enhancedAttr, &enhancedRef) == .success,
           let flag = enhancedRef as? NSNumber,
           flag.boolValue {
            wasEnhanced = true
            _ = AXUIElementSetAttributeValue(appElement, enhancedAttr, kCFBooleanFalse)
        }
        defer {
            if wasEnhanced {
                _ = AXUIElementSetAttributeValue(appElement, enhancedAttr, kCFBooleanTrue)
            }
        }

        var origin = targetFrame.origin
        var size = targetFrame.size
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(windowElement, kAXSizeAttribute as CFString, sizeVal)
        }
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(windowElement, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(windowElement, kAXSizeAttribute as CFString, sizeVal)
        }
    }
}
