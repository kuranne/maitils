import AppKit
import Combine
import CoreGraphics
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Process-wide weak registry allowing `AppIntents` to invoke the live `CommandPaletteCapability`.
@MainActor
final class CommandPaletteRegistry {
    static let shared = CommandPaletteRegistry()
    weak var active: CommandPaletteCapability?
    private init() {}
}

/// Native macOS host capability powering the pure-Rust `Command Palette` plugin (`kuranne/command-palette`).
///
/// Zero idle overhead when disabled: hotkey and floating panel tear down immediately.
@Observable
@MainActor
final class CommandPaletteCapability: HostPluginCapability {
    static let glassGridColumns = 8
    static let curtainGridColumns = 16
    static let maxWidgetSpan = 8

    static let defaultToggleHotkey = HotkeyBindingDTO(
        keyCode: 49, // Space
        modifiers: 2, // Option (Alt)
        display: "⌥Space",
        enabled: true
    )

    let id = "kuranne/command-palette"
    let hostCallbacks: HostCommandCallbacks

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4350) // 'MTCP'
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()
    @ObservationIgnored private let index = CommandPaletteIndex()
    @ObservationIgnored private var session: CommandPaletteSession!
    @ObservationIgnored private var panelController: CommandPalettePanelController!
    @ObservationIgnored private var curtainController: CommandPaletteCurtainController!
    @ObservationIgnored private var frecencyEntries: [PaletteFrecencyEntryDTO] = []

    private(set) var stateRevision: UInt64 = 0
    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var hotkeyErrorMessage: String?

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            if !newValue {
                hideAllPresentations(restoreFocus: false)
            } else {
                index.refreshAppsIfNeeded()
            }
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var showApps: Bool { (values["show_apps"] as? Bool) ?? true }
    var showPluginActions: Bool { (values["show_plugin_actions"] as? Bool) ?? true }
    var showHostCommands: Bool { (values["show_host_commands"] as? Bool) ?? true }
    var showCalculator: Bool { (values["show_calculator"] as? Bool) ?? true }
    var allowUrlTriggers: Bool { (values["allow_url_triggers"] as? Bool) ?? false }
    var presentationMode: PalettePresentationMode {
        PalettePresentationMode(rawValue: (values["presentation_mode"] as? String) ?? "glass_stage") ?? .glassStage
    }
    var allowCurtainOnExternalDisplays: Bool {
        (values["allow_curtain_on_external_displays"] as? Bool) ?? false
    }
    var pinWidgetsVisible: Bool {
        (values["pin_widgets_visible"] as? Bool) ?? false
    }
    var hiddenWidgets: [String] {
        (values["hidden_widgets"] as? [String]) ?? []
    }
    var hasCustomWidgetLayout: Bool {
        let glass = (values["glass_widget_layout"] as? [[String: Any]]) ?? []
        let curtain = (values["curtain_widget_layout"] as? [[String: Any]]) ?? []
        return !glass.isEmpty || !curtain.isEmpty
    }
    var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }
    var maxResults: Int {
        let raw = (values["max_results"] as? Int) ?? 12
        return min(max(raw, 5), 30)
    }

    var openHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "open_hotkey", fallback: Self.defaultToggleHotkey) }
        set {
            writeHotkey(key: "open_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var hotkeyError: String? { hotkeyErrorMessage }

    private var frecencyFileURL: URL {
        let appDir = ProcessInfo.processInfo.environment["MAITILS_APP_DIR"] ?? "maitils"
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/\(appDir)", isDirectory: true)
        return base.appendingPathComponent("palette-frecency.json")
    }

    init(runtime: RustRuntime, hostCallbacks: HostCommandCallbacks) {
        self.runtime = runtime
        self.hostCallbacks = hostCallbacks
        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            self.enabled = (loaded.config["enabled"] as? Bool) ?? false
        } else {
            self.values = Self.defaultConfigValues(enabled: false)
            persistConfig()
        }

        self.frecencyEntries = loadFrecencyFromDisk()
        self.session = CommandPaletteSession(capability: self)
        self.panelController = CommandPalettePanelController(session: self.session)
        self.curtainController = CommandPaletteCurtainController(session: self.session)
        CommandPaletteRegistry.shared.active = self

        syncHotkeys()
        if enabled {
            index.refreshAppsIfNeeded()
        }
    }

    // MARK: - Public Actions

    private func shouldUseCurtainOnActiveScreen() -> Bool {
        guard presentationMode == .desktopCurtain else { return false }
        let screen = CommandPaletteCurtainController.activeScreen()
        return ((screen?.safeAreaInsets.top ?? 0) > 0) || allowCurtainOnExternalDisplays
    }

    private func hideAllPresentations(restoreFocus: Bool) {
        if panelController.isVisible {
            panelController.hide(restoreFocus: restoreFocus)
        }
        if curtainController.isVisible {
            curtainController.hide(restoreFocus: restoreFocus)
        }
    }

    func openPalette(initialQuery: String? = nil) {
        guard enabled else { return }
        if shouldUseCurtainOnActiveScreen() {
            if panelController.isVisible { panelController.hide(restoreFocus: false) }
            curtainController.show(initialQuery: initialQuery)
        } else {
            if curtainController.isVisible { curtainController.hide(restoreFocus: false) }
            panelController.show(initialQuery: initialQuery)
        }
    }

    func togglePalette() {
        guard enabled else { return }
        if panelController.isVisible || curtainController.isVisible {
            hideAllPresentations(restoreFocus: true)
        } else {
            openPalette(initialQuery: nil)
        }
    }

    func refreshAppsIfNeeded(force: Bool = false, onUpdated: (@MainActor () -> Void)? = nil) {
        index.refreshAppsIfNeeded(force: force, onUpdated: onUpdated)
    }

    // MARK: - Variable-Span Widget Grid Persistence

    private func layoutKey(for mode: PaletteGridLayoutMode) -> String {
        switch mode {
        case .glassStage: return "glass_widget_layout"
        case .desktopCurtain: return "curtain_widget_layout"
        }
    }

    func savedWidgetLayout(for mode: PaletteGridLayoutMode) -> [PaletteWidgetPlacement] {
        let key = layoutKey(for: mode)
        guard let rawList = values[key] as? [[String: Any]] else { return [] }
        var result: [PaletteWidgetPlacement] = []
        var occupied = Set<Int>()
        var seenIDs = Set<String>()

        for entry in rawList {
            guard let wid = entry["id"] as? String, !wid.isEmpty, seenIDs.insert(wid).inserted,
                  let rawSlot = entry["slot"] as? Int,
                  let rawSpan = entry["span"] as? Int else { continue }
            let clampedSlot = min(max(rawSlot, 0), mode.columnCount - 1)
            let zone = mode.zoneBounds(for: clampedSlot)
            let maxSpanInZone = min(Self.maxWidgetSpan, zone.upperBound - clampedSlot)
            let clampedSpan = min(max(rawSpan, 1), max(1, maxSpanInZone))
            let range = clampedSlot..<(clampedSlot + clampedSpan)
            guard range.allSatisfy({ !occupied.contains($0) }) else { continue }
            for cell in range { occupied.insert(cell) }
            result.append(PaletteWidgetPlacement(id: wid, slot: clampedSlot, span: clampedSpan))
        }
        return result.sorted { $0.slot < $1.slot }
    }

    func saveWidgetLayout(_ placements: [PaletteWidgetPlacement], for mode: PaletteGridLayoutMode) {
        let key = layoutKey(for: mode)
        values[key] = placements.sorted { $0.slot < $1.slot }.map {
            ["id": $0.id, "slot": $0.slot, "span": $0.span]
        }
        persistConfig()
        notifyChanged()
    }

    private func rangeOverlaps(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        a.lowerBound < b.upperBound && b.lowerBound < a.upperBound
    }

    private func maxFreeSpan(
        at slot: Int,
        excluding widgetID: String,
        in placements: [PaletteWidgetPlacement],
        mode: PaletteGridLayoutMode
    ) -> Int {
        let zone = mode.zoneBounds(for: slot)
        var upper = min(zone.upperBound, slot + Self.maxWidgetSpan)
        for p in placements where p.id != widgetID && p.slot >= slot && p.slot < upper {
            upper = min(upper, p.slot)
        }
        return max(1, upper - slot)
    }

    func moveWidget(
        id widgetID: String,
        to rawTargetSlot: Int,
        mode: PaletteGridLayoutMode,
        currentPlacements: [PaletteWidgetPlacement]
    ) {
        var list = currentPlacements
        guard let idx = list.firstIndex(where: { $0.id == widgetID }) else { return }
        let moving = list[idx]
        let clampedTarget = min(max(rawTargetSlot, 0), mode.columnCount - 1)
        let targetZone = mode.zoneBounds(for: clampedTarget)
        let startSlot = min(max(clampedTarget, targetZone.lowerBound), max(targetZone.lowerBound, targetZone.upperBound - moving.span))
        let targetRange = startSlot..<(startSlot + moving.span)

        guard startSlot != moving.slot else { return }
        let collisions = list.indices.filter { otherIdx in
            otherIdx != idx && rangeOverlaps(targetRange, list[otherIdx].slot..<(list[otherIdx].slot + list[otherIdx].span))
        }

        if collisions.isEmpty {
            list[idx].slot = startSlot
            saveWidgetLayout(list, for: mode)
        } else if collisions.count == 1 {
            // Attempt clean swap with the single colliding widget inside the moved widget's old zone.
            let otherIdx = collisions[0]
            let other = list[otherIdx]
            let oldZone = mode.zoneBounds(for: moving.slot)
            let swapSlot = min(max(moving.slot, oldZone.lowerBound), max(oldZone.lowerBound, oldZone.upperBound - other.span))
            let swapRange = swapSlot..<(swapSlot + other.span)
            let otherBlocked = list.indices.contains { k in
                k != idx && k != otherIdx && rangeOverlaps(swapRange, list[k].slot..<(list[k].slot + list[k].span))
            }
            if !otherBlocked && !rangeOverlaps(targetRange, swapRange) {
                list[idx].slot = startSlot
                list[otherIdx].slot = swapSlot
                saveWidgetLayout(list, for: mode)
            }
        }
    }

    func resizeWidget(
        id widgetID: String,
        toSpan rawSpan: Int,
        mode: PaletteGridLayoutMode,
        currentPlacements: [PaletteWidgetPlacement]
    ) {
        var list = currentPlacements
        guard let idx = list.firstIndex(where: { $0.id == widgetID }) else { return }
        let maxSpan = maxFreeSpan(at: list[idx].slot, excluding: widgetID, in: list, mode: mode)
        let nextSpan = min(max(rawSpan, 1), maxSpan)
        guard nextSpan != list[idx].span else { return }
        list[idx].span = nextSpan
        saveWidgetLayout(list, for: mode)
    }

    func hideWidget(
        id widgetID: String,
        mode: PaletteGridLayoutMode,
        currentPlacements: [PaletteWidgetPlacement]
    ) {
        let updated = currentPlacements.filter { $0.id != widgetID }
        var hidden = hiddenWidgets
        if !hidden.contains(widgetID) {
            hidden.append(widgetID)
        }
        values["hidden_widgets"] = hidden
        values[layoutKey(for: mode)] = updated.sorted { $0.slot < $1.slot }.map {
            ["id": $0.id, "slot": $0.slot, "span": $0.span]
        }
        persistConfig()
        notifyChanged()
    }

    func placeWidget(
        id widgetID: String,
        at rawSlot: Int,
        span desiredSpan: Int,
        mode: PaletteGridLayoutMode,
        currentPlacements: [PaletteWidgetPlacement]
    ) {
        var list = currentPlacements.filter { $0.id != widgetID }
        let slot = min(max(rawSlot, 0), mode.columnCount - 1)
        let maxSpan = maxFreeSpan(at: slot, excluding: widgetID, in: list, mode: mode)
        let finalSpan = min(max(desiredSpan, 1), maxSpan)
        let range = slot..<(slot + finalSpan)
        guard !list.contains(where: { rangeOverlaps(range, $0.slot..<($0.slot + $0.span)) }) else {
            return
        }
        list.append(PaletteWidgetPlacement(id: widgetID, slot: slot, span: finalSpan))
        var hidden = hiddenWidgets
        hidden.removeAll { $0 == widgetID }
        values["hidden_widgets"] = hidden
        saveWidgetLayout(list, for: mode)
    }

    func resetWidgetLayout() {
        values["glass_widget_layout"] = [[String: Any]]()
        values["curtain_widget_layout"] = [[String: Any]]()
        values["widget_slots"] = [String]()
        values["hidden_widgets"] = [String]()
        persistConfig()
        notifyChanged()
    }

    func buildIndexedItems() -> [PaletteItem] {
        index.buildAllItems(
            includeApps: showApps,
            includePluginActions: showPluginActions,
            includeHostCommands: showHostCommands,
            hostCallbacks: hostCallbacks
        )
    }

    // MARK: - Rust RPC Bridge

    private func callRustEnvelope(kind: String, payload: [String: Any]) -> Data? {
        let env: [String: Any] = ["kind": kind, "payload": payload]
        guard JSONSerialization.isValidJSONObject(env),
              let envData = try? JSONSerialization.data(withJSONObject: env),
              let envString = String(data: envData, encoding: .utf8) else {
            return nil
        }
        switch runtime.handlePluginEventJSON(id: id, contextJSON: "{}", eventJSON: envString) {
        case .success(let effects):
            for effect in effects {
                if case .unknown(_, let p) = effect {
                    return try? JSONEncoder().encode(p)
                }
            }
            return nil
        case .failure:
            return nil
        }
    }

    func evaluateCalculator(query: String) -> PaletteCalcResultDTO? {
        guard let data = callRustEnvelope(kind: "kuranne.palette.eval_calc/1", payload: ["query": query]) else {
            return nil
        }
        struct Response: Decodable {
            let ok: Bool
            let result: PaletteCalcResultDTO?
        }
        return (try? JSONDecoder().decode(Response.self, from: data))?.result
    }

    func rankCandidates(query: String, items: [PaletteItem]) -> [String] {
        let candidates = items.map {
            PaletteRankCandidateDTO(
                id: $0.id,
                title: $0.title,
                subtitle: $0.subtitle,
                keywords: $0.keywords,
                category: $0.category.rawValue
            )
        }
        guard let candData = try? JSONEncoder().encode(candidates),
              let candObj = try? JSONSerialization.jsonObject(with: candData),
              let freqData = try? JSONEncoder().encode(frecencyEntries),
              let freqObj = try? JSONSerialization.jsonObject(with: freqData) else {
            return items.prefix(maxResults).map(\.id)
        }

        let payload: [String: Any] = [
            "query": query,
            "candidates": candObj,
            "frecency": freqObj,
            "now_epoch_secs": Int64(Date().timeIntervalSince1970),
            "max_results": maxResults,
        ]
        guard let data = callRustEnvelope(kind: "kuranne.palette.rank/1", payload: payload),
              let decoded = try? JSONDecoder().decode(PaletteRankResponseDTO.self, from: data),
              decoded.ok else {
            return items.prefix(maxResults).map(\.id)
        }
        return decoded.items.map(\.id)
    }

    func recordItemUse(id itemID: String) {
        guard let freqData = try? JSONEncoder().encode(frecencyEntries),
              let freqObj = try? JSONSerialization.jsonObject(with: freqData),
              let data = callRustEnvelope(
                  kind: "kuranne.palette.record_use/1",
                  payload: [
                      "entries": freqObj,
                      "item_id": itemID,
                      "now_epoch_secs": Int64(Date().timeIntervalSince1970),
                  ]
              ) else {
            return
        }
        struct Response: Decodable {
            let ok: Bool
            let entries: [PaletteFrecencyEntryDTO]
        }
        if let decoded = try? JSONDecoder().decode(Response.self, from: data), decoded.ok {
            frecencyEntries = decoded.entries
            saveFrecencyToDisk()
            notifyChanged()
        }
    }

    // MARK: - HostPluginCapability

    func contextJSON() -> String {
        let count = buildIndexedItems().count
        let dict: [String: Any] = [
            "enabled": enabled,
            "show_apps": showApps,
            "show_plugin_actions": showPluginActions,
            "show_host_commands": showHostCommands,
            "show_calculator": showCalculator,
            "max_results": maxResults,
            "allow_url_triggers": allowUrlTriggers,
            "presentation_mode": presentationMode.rawValue,
            "allow_curtain_on_external_displays": allowCurtainOnExternalDisplays,
            "pin_widgets_visible": pinWidgetsVisible,
            "has_screen_recording": hasScreenRecordingPermission,
            "hidden_widget_count": hiddenWidgets.count,
            "has_custom_widget_layout": hasCustomWidgetLayout,
            "indexed_count": count,
            "frecency_count": frecencyEntries.count,
            "config_path": configPath,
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
                switch (key, value) {
                case ("enabled", .bool(let v)):
                    isEnabled = v
                case ("show_apps", .bool(let v)),
                     ("show_plugin_actions", .bool(let v)),
                     ("show_host_commands", .bool(let v)),
                     ("show_calculator", .bool(let v)),
                     ("allow_url_triggers", .bool(let v)),
                     ("allow_curtain_on_external_displays", .bool(let v)),
                     ("pin_widgets_visible", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("presentation_mode", .string(let mode)):
                    values[key] = (mode == "desktop_curtain") ? "desktop_curtain" : "glass_stage"
                    hideAllPresentations(restoreFocus: false)
                    persistConfig()
                case ("max_results", .int(let v)):
                    values[key] = min(max(v, 5), 30)
                    persistConfig()
                default:
                    break
                }
            case .capabilityAction(let action):
                switch action {
                case "open_palette":
                    openPalette()
                case "rebuild_index":
                    index.refreshAppsIfNeeded(force: true) { [weak self] in
                        self?.notifyChanged()
                    }
                case "clear_frecency":
                    frecencyEntries = []
                    saveFrecencyToDisk()
                case "reveal_config":
                    if !configPath.isEmpty {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
                    }
                case "open_config":
                    if !configPath.isEmpty {
                        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
                    }
                case "request_screen_recording":
                    _ = CGRequestScreenCaptureAccess()
                case "open_screen_recording_settings":
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                case "reset_widgets":
                    resetWidgetLayout()
                default:
                    break
                }
            case .resetDefaults:
                values = Self.defaultConfigValues(enabled: enabled)
                persistConfig()
                syncHotkeys()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(CommandPaletteShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            enabled = (loaded.config["enabled"] as? Bool) ?? enabled
            syncHotkeys()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {
        notifyChanged()
    }

    func shutdown() {
        hotkeyManager.unregisterAll()
        panelController.tearDown()
        curtainController.tearDown()
        if CommandPaletteRegistry.shared.active === self {
            CommandPaletteRegistry.shared.active = nil
        }
    }

    // MARK: - PluginBus / Automation / URL

    func onBusTopologyChanged() {
        if panelController.isVisible {
            panelController.refreshResults()
        }
        if curtainController.isVisible {
            curtainController.refreshResults()
        }
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "palette.command" else { return nil }
        switch action {
        case "is_available":
            return enabled
        case "open":
            guard enabled else { return false }
            openPalette(initialQuery: payload["query"] as? String)
            return true
        case "toggle":
            guard enabled else { return false }
            togglePalette()
            return true
        default:
            return nil
        }
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        switch action {
        case "open_palette":
            openPalette()
            return .success("Opened Command Palette")
        default:
            return .failure(PluginBridgeError("Unsupported Command Palette action '\(action)'"))
        }
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard enabled, (allowUrlTriggers || bypassExternalGate) else { return false }
        switch action {
        case "open":
            openPalette()
            return true
        case "toggle":
            togglePalette()
            return true
        case "search":
            let raw = args.joined(separator: "/")
            let decoded = raw.removingPercentEncoding ?? raw
            openPalette(initialQuery: decoded)
            return true
        default:
            return false
        }
    }

    // MARK: - Private Helpers

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }
        var regs: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        if openHotkey.enabled && openHotkey.modifiers != 0 {
            regs.append((id: 1, binding: openHotkey, handler: { [weak self] in
                self?.togglePalette()
            }))
        }
        let failed = hotkeyManager.replaceBindings(regs)
        hotkeyErrorMessage = failed.isEmpty
            ? nil
            : L10n.tr("Could not register global shortcut (it may be in use by another app).")
    }

    private func loadFrecencyFromDisk() -> [PaletteFrecencyEntryDTO] {
        guard let data = try? Data(contentsOf: frecencyFileURL),
              let decoded = try? JSONDecoder().decode([PaletteFrecencyEntryDTO].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveFrecencyToDisk() {
        let dir = frecencyFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(frecencyEntries) else { return }
        try? data.write(to: frecencyFileURL, options: .atomic)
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
        [
            "enabled": enabled,
            "show_apps": true,
            "show_plugin_actions": true,
            "show_host_commands": true,
            "show_calculator": true,
            "max_results": 12,
            "allow_url_triggers": false,
            "presentation_mode": "glass_stage",
            "allow_curtain_on_external_displays": false,
            "pin_widgets_visible": false,
            "hidden_widgets": [String](),
            "glass_widget_layout": [[String: Any]](),
            "curtain_widget_layout": [[String: Any]](),
            "open_hotkey": [
                "key_code": Int(defaultToggleHotkey.keyCode),
                "modifiers": Int(defaultToggleHotkey.modifiers),
                "display": defaultToggleHotkey.display,
                "enabled": defaultToggleHotkey.enabled,
            ],
        ]
    }

    private func persistConfig() {
        values["enabled"] = enabled
        _ = runtime.writePluginConfig(id: id, config: values)
        if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
        }
    }

    private func notifyChanged() {
        stateRevision &+= 1
        subject.send()
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/command-palette`.
private struct CommandPaletteShortcutsSection: View {
    let capability: CommandPaletteCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(title: "Command Palette") {
                ShortcutRecorderRow(
                    title: isTH ? "เปิด/ปิด Command Palette" : "Toggle Command Palette",
                    infoText: isTH
                        ? "เปิดหรือซ่อน Command Palette เพื่อค้นหาคำสั่งปลั๊กอิน แอป และคิดเลขด่วน"
                        : "Opens or hides the unified Command Palette.",
                    binding: Binding(
                        get: { capability.openHotkey },
                        set: { capability.openHotkey = $0 }
                    ),
                    onClear: { capability.openHotkey = CommandPaletteCapability.defaultToggleHotkey }
                )
            }
            if let error = capability.hotkeyError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}
