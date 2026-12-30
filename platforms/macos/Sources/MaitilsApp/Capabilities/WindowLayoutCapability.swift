import AppKit
import ApplicationServices
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Process-wide weak registry allowing `AppIntents` to invoke the live `WindowLayoutCapability`.
@MainActor
final class WindowLayoutRegistry {
    static let shared = WindowLayoutRegistry()
    weak var active: WindowLayoutCapability?
    private init() {}
}

/// Supported snap presets shared by hotkeys, palette, Automation, URL actions, and AppIntents.
enum WindowSnapPreset: String, CaseIterable, Identifiable, Sendable {
    case leftHalf = "left_half"
    case rightHalf = "right_half"
    case topHalf = "top_half"
    case bottomHalf = "bottom_half"
    case maximize
    case center
    case firstThird = "first_third"
    case centerThird = "center_third"
    case lastThird = "last_third"
    case leftTwoThirds = "left_two_thirds"
    case rightTwoThirds = "right_two_thirds"
    case topLeft = "top_left"
    case topRight = "top_right"
    case bottomLeft = "bottom_left"
    case bottomRight = "bottom_right"
    case nextDisplay = "next_display"
    case previousDisplay = "previous_display"
    case undo

    var id: String { rawValue }

    var titleEN: String {
        switch self {
        case .leftHalf: "Left Half"
        case .rightHalf: "Right Half"
        case .topHalf: "Top Half"
        case .bottomHalf: "Bottom Half"
        case .maximize: "Maximize"
        case .center: "Center"
        case .firstThird: "First Third"
        case .centerThird: "Center Third"
        case .lastThird: "Last Third"
        case .leftTwoThirds: "Left Two-Thirds"
        case .rightTwoThirds: "Right Two-Thirds"
        case .topLeft: "Top Left Quarter"
        case .topRight: "Top Right Quarter"
        case .bottomLeft: "Bottom Left Quarter"
        case .bottomRight: "Bottom Right Quarter"
        case .nextDisplay: "Next Display"
        case .previousDisplay: "Previous Display"
        case .undo: "Undo Last Snap"
        }
    }

    var titleTH: String {
        switch self {
        case .leftHalf: "ครึ่งซ้าย"
        case .rightHalf: "ครึ่งขวา"
        case .topHalf: "ครึ่งบน"
        case .bottomHalf: "ครึ่งล่าง"
        case .maximize: "เต็มหน้าจอ"
        case .center: "กลางหน้าจอ"
        case .firstThird: "หนึ่งในสาม (ซ้าย)"
        case .centerThird: "หนึ่งในสาม (กลาง)"
        case .lastThird: "หนึ่งในสาม (ขวา)"
        case .leftTwoThirds: "สองในสาม (ซ้าย)"
        case .rightTwoThirds: "สองในสาม (ขวา)"
        case .topLeft: "มุมซ้ายบน"
        case .topRight: "มุมขวาบน"
        case .bottomLeft: "มุมซ้ายล่าง"
        case .bottomRight: "มุมขวาล่าง"
        case .nextDisplay: "ย้ายไปจอถัดไป"
        case .previousDisplay: "ย้ายไปจอก่อนหน้า"
        case .undo: "ย้อนกลับตำแหน่งเดิม"
        }
    }

    static let corePresets: [WindowSnapPreset] = [
        .leftHalf, .rightHalf, .topHalf, .bottomHalf,
        .maximize, .center, .undo, .nextDisplay, .previousDisplay,
    ]

    static let extraPresets: [WindowSnapPreset] = [
        .firstThird, .centerThird, .lastThird,
        .leftTwoThirds, .rightTwoThirds,
        .topLeft, .topRight, .bottomLeft, .bottomRight,
    ]

    /// Maitils modifier bitmask: CTRL=1, ALT=2, CMD=4, SHIFT=8.
    var defaultHotkey: HotkeyBindingDTO {
        switch self {
        case .leftHalf: HotkeyBindingDTO(keyCode: 123, modifiers: 3, display: "⌃⌥←", enabled: true)
        case .rightHalf: HotkeyBindingDTO(keyCode: 124, modifiers: 3, display: "⌃⌥→", enabled: true)
        case .topHalf: HotkeyBindingDTO(keyCode: 126, modifiers: 3, display: "⌃⌥↑", enabled: true)
        case .bottomHalf: HotkeyBindingDTO(keyCode: 125, modifiers: 3, display: "⌃⌥↓", enabled: true)
        case .maximize: HotkeyBindingDTO(keyCode: 36, modifiers: 3, display: "⌃⌥↩", enabled: true)
        case .center: HotkeyBindingDTO(keyCode: 8, modifiers: 3, display: "⌃⌥C", enabled: true)
        case .undo: HotkeyBindingDTO(keyCode: 6, modifiers: 3, display: "⌃⌥Z", enabled: true)
        case .nextDisplay: HotkeyBindingDTO(keyCode: 124, modifiers: 7, display: "⌃⌥⌘→", enabled: true)
        case .previousDisplay: HotkeyBindingDTO(keyCode: 123, modifiers: 7, display: "⌃⌥⌘←", enabled: true)
        default: .unassigned
        }
    }
}

/// Persisted window entry inside a `SavedWindowLayout`.
struct CapturedWindowEntry: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var bundleID: String
    var appName: String
    var titleHint: String
    var windowIndex: Int
    var displayUUID: String
    var displayName: String
    var displayIndex: Int
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// Saved multi-display window layout persisted inside `modules/kuranne/window-layout.toml`.
struct SavedWindowLayout: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var displaySignature: String
    var displaySummary: String
    var autoApplyOnDisplayMatch: Bool
    var windows: [CapturedWindowEntry]
}

/// Native macOS host capability powering the pure-Rust `Window Layout` plugin (`kuranne/window-layout`).
@Observable
@MainActor
final class WindowLayoutCapability: HostPluginCapability {
    static let defaultPaletteHotkey = HotkeyBindingDTO(
        keyCode: 13, // 'W'
        modifiers: 2, // ALT (Option)
        display: "⌥W",
        enabled: true
    )

    let id = "kuranne/window-layout"

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let onDispatchEvent: @MainActor (PluginUiEventDTO) -> Void
    @ObservationIgnored private let manager = WindowLayoutManager()
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_574C) // 'MTWL'
    @ObservationIgnored private let overlayController = OverlayListController()
    @ObservationIgnored private let toastController = DockToastController()
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()

    private(set) var stateRevision: UInt64 = 0
    private(set) var layouts: [SavedWindowLayout] = []
    private(set) var activeLayoutID: String = ""
    private(set) var connectedDisplays: [DisplayInfo] = []
    private(set) var lastActionNote: String = "Idle"
    private(set) var statusIsWarning: Bool = false
    private(set) var hasAccessibility: Bool = AXIsProcessTrusted()
    private(set) var hotkeyError: String?

    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var activeTriggers: Set<String> = []
    private var liveSnapshots: [String: [LiveWindowFrame]] = [:]
    private var liveSnapshotOrder: [String] = []
    private var lastDisplaySignature: String = ""

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            if !newValue {
                overlayController.hide()
                liveSnapshots.removeAll()
                liveSnapshotOrder.removeAll()
            }
            persistConfig()
            syncHotkeys()
            syncMonitoringLifecycle()
            notifyChanged()
        }
    }

    var needsAttention: Bool {
        enabled && !AXIsProcessTrusted()
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var cycleHalves: Bool {
        get { (values["cycle_halves"] as? Bool) ?? true }
        set {
            values["cycle_halves"] = newValue
            persistConfig()
            notifyChanged()
        }
    }

    var gapPx: Int {
        get { min(32, max(0, (values["gap_px"] as? Int) ?? 0)) }
        set {
            values["gap_px"] = min(32, max(0, newValue))
            persistConfig()
            notifyChanged()
        }
    }

    var paddingPx: Int {
        get { min(48, max(0, (values["padding_px"] as? Int) ?? 0)) }
        set {
            values["padding_px"] = min(48, max(0, newValue))
            persistConfig()
            notifyChanged()
        }
    }

    var autoApplyOnDisplayChange: Bool {
        get { (values["auto_apply_on_display_change"] as? Bool) ?? true }
        set {
            values["auto_apply_on_display_change"] = newValue
            persistConfig()
            notifyChanged()
        }
    }

    var showToast: Bool {
        get { (values["show_toast"] as? Bool) ?? true }
        set {
            values["show_toast"] = newValue
            persistConfig()
            notifyChanged()
        }
    }

    var toastPosition: DockToastPosition {
        get { ((values["toast_position"] as? String) == "dock") ? .dock : .notch }
        set {
            values["toast_position"] = newValue.rawValue
            persistConfig()
            notifyChanged()
        }
    }

    var allowUrlTriggers: Bool {
        get { (values["allow_url_triggers"] as? Bool) ?? false }
        set {
            values["allow_url_triggers"] = newValue
            persistConfig()
            notifyChanged()
        }
    }

    var configFilePath: String { configPath }

    var paletteHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "palette_hotkey", fallback: Self.defaultPaletteHotkey) }
        set {
            writeHotkey(key: "palette_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    init(
        runtime: RustRuntime,
        onDispatchEvent: @escaping @MainActor (PluginUiEventDTO) -> Void
    ) {
        self.runtime = runtime
        self.onDispatchEvent = onDispatchEvent

        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            self.enabled = (loaded.config["enabled"] as? Bool) ?? false
            self.layouts = Self.decodeLayouts(from: loaded.config["layouts"])
        } else {
            self.values = Self.defaultConfigValues(enabled: false)
            persistConfig()
        }

        manager.onDisplaysChanged = { [weak self] in
            self?.handleDisplaysChanged()
        }

        WindowLayoutRegistry.shared.active = self
        connectedDisplays = manager.connectedDisplays()
        lastDisplaySignature = manager.displaySignature(for: connectedDisplays)
        refreshPermissionStatus()
        syncHotkeys()
        syncMonitoringLifecycle()
    }

    // MARK: - HostPluginCapability

    func contextJSON() -> String {
        let layoutSummaries: [[String: Any]] = layouts.map { l in
            [
                "id": l.id,
                "name": l.name,
                "window_count": l.windows.count,
                "auto_apply": l.autoApplyOnDisplayMatch,
                "is_active": l.id == activeLayoutID,
            ]
        }
        let dict: [String: Any] = [
            "enabled": enabled,
            "has_accessibility": hasAccessibility,
            "last_action": lastActionNote,
            "config_path": configPath,
            "layouts": layoutSummaries,
        ]
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                if key == "enabled", case .bool(let v) = value {
                    isEnabled = v
                }
            case .showOverlayList(let list):
                overlayController.show(list: list) { [weak self] itemID in
                    self?.onDispatchEvent(.selectOverlayItem(id: itemID))
                }
            case .capabilityAction(let action):
                handleCapabilityAction(action)
            case .resetDefaults:
                resetSettingsDefaults()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeCustomSettingsView(
        openShortcuts: @escaping @MainActor () -> Void,
        toggleSummary: @escaping @MainActor () -> String?,
        onUninstall: @escaping @MainActor () -> Void
    ) -> AnyView? {
        AnyView(
            WindowLayoutSettingsView(
                capability: self,
                openShortcuts: openShortcuts,
                toggleSummary: toggleSummary,
                onUninstall: onUninstall
            )
        )
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(WindowLayoutShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            enabled = (loaded.config["enabled"] as? Bool) ?? enabled
            layouts = Self.decodeLayouts(from: loaded.config["layouts"])
            syncHotkeys()
            syncMonitoringLifecycle()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {
        let trusted = AXIsProcessTrusted()
        if trusted != hasAccessibility {
            hasAccessibility = trusted
            notifyChanged()
        }
    }

    func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshPermissionStatus()
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func shutdown() {
        overlayController.hide()
        hotkeyManager.unregisterAll()
        manager.stopDisplayMonitoring()
        liveSnapshots.removeAll()
        liveSnapshotOrder.removeAll()
        if WindowLayoutRegistry.shared.active === self {
            WindowLayoutRegistry.shared.active = nil
        }
    }

    // MARK: - PluginBus Integrations

    func onTriggerInterestChanged(activeTriggers: Set<String>) {
        self.activeTriggers = activeTriggers
        syncMonitoringLifecycle()
    }

    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO? {
        let displays = manager.connectedDisplays()
        switch id {
        case "kuranne/window-layout.display.external_connected":
            return .bool(displays.contains { !$0.isBuiltIn })
        case "kuranne/window-layout.display.count":
            return .bool(Self.matchesDisplayCountExpr(displays.count, expr: value))
        case "kuranne/window-layout.layout.active":
            let needle = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty, let active = layouts.first(where: { $0.id == activeLayoutID }) else {
                return .bool(false)
            }
            return .bool(active.id.lowercased() == needle || active.name.lowercased() == needle)
        default:
            return nil
        }
    }

    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] {
        guard sourceKey == "kuranne/window-layout.layouts" else { return [] }
        return layouts.map { LocalizedOptionDTO(value: $0.id, label: $0.name) }
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        switch action {
        case "apply_layout":
            guard case .string(let layoutQuery) = params["layout"], !layoutQuery.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'layout'"))
            }
            return applyLayout(query: layoutQuery, showToast: true)
                ? .success("Applied layout '\(layoutQuery)'")
                : .failure(PluginBridgeError("Layout '\(layoutQuery)' not found or permission missing"))
        case "snap_frontmost":
            guard case .string(let preset) = params["preset"], !preset.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'preset'"))
            }
            switch snapFrontmost(preset: preset, showToast: true) {
            case .success(let msg): return .success(msg)
            case .failure(let err): return .failure(err)
            }
        case "capture_layout":
            guard case .string(let name) = params["name"],
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'name'"))
            }
            guard let captured = captureLayout(name: name) else {
                return .failure(PluginBridgeError("No capturable windows or Accessibility missing"))
            }
            return .success("Captured '\(captured.name)' (\(captured.windows.count) windows)")
        case "open_palette":
            openPalette()
            return .success("Opened Window Layout Palette")
        default:
            return .failure(PluginBridgeError("Unsupported Window Layout action '\(action)'"))
        }
    }

    func currentOverrideValue(id: String) -> String? {
        guard id == "kuranne/window-layout.layout" else { return nil }
        let frames = manager.captureOpenWindows(excludingBundleID: Bundle.main.bundleIdentifier)
        guard !frames.isEmpty else { return nil }
        let token = "__live_snapshot:\(UUID().uuidString.lowercased())"
        liveSnapshots[token] = frames
        liveSnapshotOrder.append(token)
        while liveSnapshotOrder.count > 6 {
            let evicted = liveSnapshotOrder.removeFirst()
            liveSnapshots.removeValue(forKey: evicted)
        }
        return token
    }

    func applyOverride(id: String, value: String) -> String? {
        guard id == "kuranne/window-layout.layout", value != "keep" else { return nil }
        if value.hasPrefix("__live_snapshot:") {
            guard let frames = liveSnapshots.removeValue(forKey: value) else {
                return nil
            }
            liveSnapshotOrder.removeAll { $0 == value }
            let count = manager.restoreLiveSnapshot(frames)
            lastActionNote = "Restored \(count) windows"
            statusIsWarning = false
            notifyChanged()
            return nil
        }
        return applyLayout(query: value, showToast: false)
            ? nil
            : "Window layout '\(value)' could not be applied"
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard enabled else { return false }
        guard allowUrlTriggers || bypassExternalGate else { return false }
        let arg = args.joined(separator: "/").removingPercentEncoding ?? args.joined(separator: "/")

        switch action {
        case "palette":
            openPalette()
            return true
        case "snap":
            guard !arg.isEmpty else { return false }
            if case .success = snapFrontmost(preset: arg, showToast: true) {
                return true
            }
            return false
        case "apply":
            guard !arg.isEmpty else { return false }
            return applyLayout(query: arg, showToast: true)
        case "capture":
            guard !arg.isEmpty else { return false }
            return captureLayout(name: arg) != nil
        case "undo":
            if case .success = snapFrontmost(preset: "undo", showToast: true) {
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: - Layout Management & Actions

    func openPalette() {
        onDispatchEvent(.triggerAction(id: "open_palette"))
    }

    func shortcutEntities() -> [WindowLayoutEntity] {
        layouts.map {
            WindowLayoutEntity(id: $0.id, name: $0.name, windowCount: $0.windows.count)
        }
    }

    @discardableResult
    func captureLayout(name: String, existingID: String? = nil) -> SavedWindowLayout? {
        refreshPermissionStatus()
        guard hasAccessibility else {
            lastActionNote = "Accessibility permission required"
            statusIsWarning = true
            presentToast(title: "Accessibility Required", subtitle: "Window Layout", systemImage: "exclamationmark.triangle.fill", tint: "orange")
            notifyChanged()
            return nil
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }

        let displays = manager.connectedDisplays()
        connectedDisplays = displays
        let signature = manager.displaySignature(for: displays)
        let summary = manager.displaySummary(for: displays)
        let liveFrames = manager.captureOpenWindows(excludingBundleID: Bundle.main.bundleIdentifier)

        let entries = liveFrames.map { frame in
            CapturedWindowEntry(
                id: UUID().uuidString.lowercased(),
                bundleID: frame.bundleID,
                appName: frame.appName,
                titleHint: frame.title,
                windowIndex: frame.windowIndex,
                displayUUID: frame.displayUUID,
                displayName: frame.displayName,
                displayIndex: frame.displayIndex,
                x: frame.normalizedRect.x,
                y: frame.normalizedRect.y,
                width: frame.normalizedRect.width,
                height: frame.normalizedRect.height
            )
        }

        let targetID = existingID ?? Self.uniqueLayoutID(for: trimmedName, existing: layouts.map(\.id))
        let existingAuto = existingID.flatMap { id in layouts.first(where: { $0.id == id })?.autoApplyOnDisplayMatch } ?? false
        let layout = SavedWindowLayout(
            id: targetID,
            name: trimmedName,
            displaySignature: signature,
            displaySummary: summary,
            autoApplyOnDisplayMatch: existingAuto,
            windows: entries
        )

        if let idx = layouts.firstIndex(where: { $0.id == targetID }) {
            layouts[idx] = layout
        } else {
            layouts.append(layout)
        }
        activeLayoutID = layout.id
        lastActionNote = "Captured '\(layout.name)' (\(entries.count) windows)"
        statusIsWarning = false
        persistConfig()
        syncHotkeys()
        presentToast(
            title: layout.name,
            subtitle: "Captured \(entries.count) windows",
            systemImage: "plus.rectangle.on.rectangle",
            tint: "blue"
        )
        notifyChanged()
        return layout
    }

    @discardableResult
    func applyLayout(query: String, showToast shouldToast: Bool) -> Bool {
        refreshPermissionStatus()
        guard hasAccessibility else {
            lastActionNote = "Accessibility permission required"
            statusIsWarning = true
            if shouldToast {
                presentToast(title: "Accessibility Required", subtitle: "Window Layout", systemImage: "exclamationmark.triangle.fill", tint: "orange")
            }
            notifyChanged()
            return false
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let layout = layouts.first(where: {
            $0.id.lowercased() == trimmed || $0.name.lowercased() == trimmed
        }) else {
            return false
        }

        let result = manager.applyLayout(entries: layout.windows, gapPx: gapPx, paddingPx: paddingPx)
        activeLayoutID = layout.id
        lastActionNote = "Applied '\(layout.name)' (\(result.moved) moved)"
        statusIsWarning = false

        PluginBus.shared.emitTrigger(
            id: "kuranne/window-layout.layout.applied",
            target: layout.id,
            targetNames: [layout.name, layout.id]
        )

        if shouldToast {
            let sub = result.skipped > 0
                ? "\(result.moved) moved · \(result.skipped) skipped"
                : "\(result.moved) windows arranged"
            presentToast(
                title: layout.name,
                subtitle: sub,
                systemImage: "macwindow.on.rectangle",
                tint: "blue"
            )
        }
        notifyChanged()
        return true
    }

    @discardableResult
    func snapFrontmost(preset: String, showToast shouldToast: Bool) -> Result<String, PluginBridgeError> {
        refreshPermissionStatus()
        let result = manager.snapFrontmost(
            preset: preset,
            cycleHalves: cycleHalves,
            gapPx: gapPx,
            paddingPx: paddingPx
        )
        switch result {
        case .success(let message):
            lastActionNote = message
            statusIsWarning = false
            if shouldToast {
                presentToast(
                    title: message,
                    subtitle: "Window Layout",
                    systemImage: preset == "undo" ? "arrow.uturn.backward" : "rectangle.lefthalf.filled",
                    tint: "blue"
                )
            }
            notifyChanged()
        case .failure(let error):
            lastActionNote = error.message
            statusIsWarning = true
            if shouldToast {
                presentToast(
                    title: error.message,
                    subtitle: "Window Layout",
                    systemImage: "exclamationmark.triangle.fill",
                    tint: "orange"
                )
            }
            notifyChanged()
        }
        return result
    }

    func updateLayout(id layoutID: String, _ mutate: (inout SavedWindowLayout) -> Void) {
        guard let idx = layouts.firstIndex(where: { $0.id == layoutID }) else { return }
        mutate(&layouts[idx])
        persistConfig()
        notifyChanged()
    }

    func bindLayoutToCurrentDisplays(id layoutID: String) {
        let displays = manager.connectedDisplays()
        connectedDisplays = displays
        let sig = manager.displaySignature(for: displays)
        let summary = manager.displaySummary(for: displays)
        updateLayout(id: layoutID) {
            $0.displaySignature = sig
            $0.displaySummary = summary
        }
        lastActionNote = "Bound layout to \(summary)"
        statusIsWarning = false
        notifyChanged()
    }

    func removeWindowEntry(layoutID: String, entryID: String) {
        updateLayout(id: layoutID) {
            $0.windows.removeAll { $0.id == entryID }
        }
    }

    func deleteLayout(id layoutID: String) {
        layouts.removeAll { $0.id == layoutID }
        if activeLayoutID == layoutID {
            activeLayoutID = ""
        }
        var perLayout = (values["layout_hotkeys"] as? [String: Any]) ?? [:]
        perLayout.removeValue(forKey: layoutID)
        values["layout_hotkeys"] = perLayout
        persistConfig()
        syncHotkeys()
        notifyChanged()
    }

    func resetSettingsDefaults() {
        values = Self.defaultConfigValues(enabled: enabled)
        persistConfig()
        syncHotkeys()
        lastActionNote = "Reset defaults"
        statusIsWarning = false
        notifyChanged()
    }

    func revealConfigFile() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
    }

    func openConfigFile() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
    }

    // MARK: - Hotkeys

    func presetHotkey(for preset: WindowSnapPreset) -> HotkeyBindingDTO {
        readHotkey(key: "hotkey_\(preset.rawValue)", fallback: preset.defaultHotkey)
    }

    func setPresetHotkey(_ binding: HotkeyBindingDTO, for preset: WindowSnapPreset) {
        writeHotkey(key: "hotkey_\(preset.rawValue)", binding: binding)
        persistConfig()
        syncHotkeys()
        notifyChanged()
    }

    func layoutHotkey(for layoutID: String) -> HotkeyBindingDTO {
        guard let map = values["layout_hotkeys"] as? [String: Any],
              let dict = map[layoutID] as? [String: Any],
              let keyCode = dict["key_code"] as? Int,
              let modifiers = dict["modifiers"] as? Int,
              let display = dict["display"] as? String else {
            return .unassigned
        }
        return HotkeyBindingDTO(
            keyCode: UInt16(keyCode),
            modifiers: UInt8(modifiers),
            display: display,
            enabled: (dict["enabled"] as? Bool) ?? true
        )
    }

    func setLayoutHotkey(_ binding: HotkeyBindingDTO, for layoutID: String) {
        var map = (values["layout_hotkeys"] as? [String: Any]) ?? [:]
        if binding.modifiers == 0 {
            map.removeValue(forKey: layoutID)
        } else {
            map[layoutID] = [
                "key_code": Int(binding.keyCode),
                "modifiers": Int(binding.modifiers),
                "display": binding.display,
                "enabled": binding.enabled,
            ]
        }
        values["layout_hotkeys"] = map
        persistConfig()
        syncHotkeys()
        notifyChanged()
    }

    // MARK: - Private Helpers

    private func handleDisplaysChanged() {
        let displays = manager.connectedDisplays()
        connectedDisplays = displays
        let signature = manager.displaySignature(for: displays)
        let hasExternal = displays.contains { !$0.isBuiltIn }

        if signature != lastDisplaySignature {
            lastDisplaySignature = signature
            PluginBus.shared.emitTrigger(
                id: "kuranne/window-layout.display.changed",
                target: "\(displays.count)",
                targetNames: ["\(displays.count)", hasExternal ? "external" : "builtin", signature]
            )
            if enabled && autoApplyOnDisplayChange,
               let autoLayout = layouts.first(where: { $0.autoApplyOnDisplayMatch && $0.displaySignature == signature }) {
                _ = applyLayout(query: autoLayout.id, showToast: true)
            }
            notifyChanged()
        }
    }

    private func handleCapabilityAction(_ action: String) {
        if action == "capture_current" {
            let name = "Layout \(layouts.count + 1)"
            _ = captureLayout(name: name)
        } else if action == "undo_snap" {
            _ = snapFrontmost(preset: "undo", showToast: true)
        } else if action == "reveal_config" {
            revealConfigFile()
        } else if action == "open_config" {
            openConfigFile()
        } else if action.hasPrefix("apply_layout:") {
            let layoutID = String(action.dropFirst("apply_layout:".count))
            _ = applyLayout(query: layoutID, showToast: true)
        } else if action.hasPrefix("snap:") {
            let preset = String(action.dropFirst("snap:".count))
            _ = snapFrontmost(preset: preset, showToast: true)
        }
    }

    private func syncMonitoringLifecycle() {
        if enabled || !activeTriggers.isEmpty {
            manager.startDisplayMonitoring()
        } else {
            manager.stopDisplayMonitoring()
        }
    }

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyError = nil
            return
        }

        var items: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        var nextID: UInt32 = 1
        var labelsByID: [UInt32: String] = [:]

        if paletteHotkey.enabled && paletteHotkey.modifiers != 0 {
            let id = nextID; nextID += 1
            labelsByID[id] = "Window Layout Palette"
            items.append((id: id, binding: paletteHotkey, handler: { [weak self] in self?.openPalette() }))
        }

        for preset in WindowSnapPreset.allCases {
            let binding = presetHotkey(for: preset)
            guard binding.enabled && binding.modifiers != 0 else { continue }
            let id = nextID; nextID += 1
            labelsByID[id] = preset.titleEN
            let raw = preset.rawValue
            items.append((id: id, binding: binding, handler: { [weak self] in
                _ = self?.snapFrontmost(preset: raw, showToast: true)
            }))
        }

        for layout in layouts {
            let binding = layoutHotkey(for: layout.id)
            guard binding.enabled && binding.modifiers != 0 else { continue }
            let id = nextID; nextID += 1
            labelsByID[id] = layout.name
            let layoutID = layout.id
            items.append((id: id, binding: binding, handler: { [weak self] in
                _ = self?.applyLayout(query: layoutID, showToast: true)
            }))
        }

        let failed = hotkeyManager.replaceBindings(items)
        if failed.isEmpty {
            hotkeyError = nil
        } else {
            let names = failed.keys.sorted().compactMap { labelsByID[$0] }
            hotkeyError = "Could not register hotkey: \(names.joined(separator: ", "))."
        }
    }

    private func presentToast(title: String, subtitle: String?, systemImage: String, tint: String) {
        guard showToast else { return }
        toastController.show(
            DockToastMessage(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage,
                tint: tint,
                position: toastPosition
            ),
            duration: 1.8
        )
    }

    private func readHotkey(key: String, fallback: HotkeyBindingDTO) -> HotkeyBindingDTO {
        guard let dict = values[key] as? [String: Any],
              let keyCode = dict["key_code"] as? Int,
              let modifiers = dict["modifiers"] as? Int,
              let display = dict["display"] as? String else {
            return fallback
        }
        return HotkeyBindingDTO(
            keyCode: UInt16(keyCode),
            modifiers: UInt8(modifiers),
            display: display,
            enabled: (dict["enabled"] as? Bool) ?? true
        )
    }

    private func writeHotkey(key: String, binding: HotkeyBindingDTO) {
        values[key] = [
            "key_code": Int(binding.keyCode),
            "modifiers": Int(binding.modifiers),
            "display": binding.display,
            "enabled": binding.enabled,
        ]
    }

    private static func defaultConfigValues(enabled: Bool) -> [String: Any] {
        var dict: [String: Any] = [
            "enabled": enabled,
            "cycle_halves": true,
            "gap_px": 0,
            "padding_px": 0,
            "auto_apply_on_display_change": true,
            "show_toast": true,
            "toast_position": "notch",
            "allow_url_triggers": false,
            "palette_hotkey": [
                "key_code": Int(defaultPaletteHotkey.keyCode),
                "modifiers": Int(defaultPaletteHotkey.modifiers),
                "display": defaultPaletteHotkey.display,
                "enabled": defaultPaletteHotkey.enabled,
            ],
            "layouts": [[String: Any]](),
            "layout_hotkeys": [String: Any](),
        ]
        for preset in WindowSnapPreset.allCases where preset.defaultHotkey.modifiers != 0 {
            let b = preset.defaultHotkey
            dict["hotkey_\(preset.rawValue)"] = [
                "key_code": Int(b.keyCode),
                "modifiers": Int(b.modifiers),
                "display": b.display,
                "enabled": b.enabled,
            ]
        }
        return dict
    }

    private func persistConfig() {
        values["enabled"] = enabled
        values["layouts"] = Self.encodeLayouts(layouts)
        _ = runtime.writePluginConfig(id: id, config: values)
        if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
        }
    }

    private static func encodeLayouts(_ layouts: [SavedWindowLayout]) -> [[String: Any]] {
        guard let data = try? JSONEncoder().encode(layouts),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return arr
    }

    private static func decodeLayouts(from raw: Any?) -> [SavedWindowLayout] {
        guard let raw,
              JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let decoded = try? JSONDecoder().decode([SavedWindowLayout].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func uniqueLayoutID(for name: String, existing: [String]) -> String {
        let slug = name.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = slug.isEmpty ? "layout" : slug
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    private static func matchesDisplayCountExpr(_ count: Int, expr: String) -> Bool {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let (op, numStr): (String, String)
        if trimmed.hasPrefix(">=") {
            (op, numStr) = (">=", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix("<=") {
            (op, numStr) = ("<=", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix("==") {
            (op, numStr) = ("==", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix(">") {
            (op, numStr) = (">", String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix("<") {
            (op, numStr) = ("<", String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces))
        } else {
            (op, numStr) = ("==", trimmed)
        }
        guard let target = Int(numStr) else { return false }
        switch op {
        case ">=": return count >= target
        case "<=": return count <= target
        case ">": return count > target
        case "<": return count < target
        default: return count == target
        }
    }

    private func notifyChanged() {
        stateRevision &+= 1
        subject.send()
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/window-layout`.
private struct WindowLayoutShortcutsSection: View {
    let capability: WindowLayoutCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutRecorderRow(
                title: isTH ? "เปิด Window Layout Palette" : "Open Window Layout Palette",
                infoText: isTH
                    ? "เปิดหน้าต่างลอยเพื่อค้นหาเลย์เอาต์และคำสั่งจัดหน้าต่าง"
                    : "Opens the floating palette for saved layouts and snap presets.",
                binding: Binding(
                    get: { capability.paletteHotkey },
                    set: { capability.paletteHotkey = $0 }
                ),
                onClear: { capability.paletteHotkey = WindowLayoutCapability.defaultPaletteHotkey }
            )

            ShortcutDisclosureGroup(title: isTH ? "จัดหน้าต่างหลัก (Core Snapping)" : "Core Window Snapping") {
                ForEach(WindowSnapPreset.corePresets) { preset in
                    ShortcutRecorderRow(
                        title: isTH ? preset.titleTH : preset.titleEN,
                        infoText: nil,
                        binding: Binding(
                            get: { capability.presetHotkey(for: preset) },
                            set: { capability.setPresetHotkey($0, for: preset) }
                        ),
                        onClear: { capability.setPresetHotkey(preset.defaultHotkey, for: preset) }
                    )
                }
            }

            ShortcutDisclosureGroup(
                title: isTH ? "หนึ่งในสาม / สองในสาม / สี่มุม" : "Thirds & Quarters",
                isExpanded: false
            ) {
                ForEach(WindowSnapPreset.extraPresets) { preset in
                    ShortcutRecorderRow(
                        title: isTH ? preset.titleTH : preset.titleEN,
                        infoText: nil,
                        binding: Binding(
                            get: { capability.presetHotkey(for: preset) },
                            set: { capability.setPresetHotkey($0, for: preset) }
                        ),
                        onClear: { capability.setPresetHotkey(.unassigned, for: preset) }
                    )
                }
            }

            ShortcutDisclosureGroup(
                title: isTH ? "คีย์ลัดประจำเลย์เอาต์ที่บันทึก" : "Saved Layouts",
                isExpanded: !capability.layouts.isEmpty
            ) {
                if capability.layouts.isEmpty {
                    Text(isTH ? "ยังไม่มีเลย์เอาต์ที่บันทึก" : "No saved window layouts yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(capability.layouts) { layout in
                        ShortcutRecorderRow(
                            title: layout.name,
                            infoText: "\(layout.windows.count) windows",
                            binding: Binding(
                                get: { capability.layoutHotkey(for: layout.id) },
                                set: { capability.setLayoutHotkey($0, for: layout.id) }
                            ),
                            onClear: { capability.setLayoutHotkey(.unassigned, for: layout.id) }
                        )
                    }
                }
            }

            if let error = capability.hotkeyError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
