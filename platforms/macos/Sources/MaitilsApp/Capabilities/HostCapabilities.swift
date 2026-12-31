import AppKit
import ApplicationServices
import Carbon
import Combine
import Foundation
import IOKit.pwr_mgt
import MaitilsBridge
import SwiftUI

/// Host OS capability adapter attached to a loaded pure-Rust plugin.
///
/// Only instantiated while the corresponding plugin bundle is installed and loaded.
@MainActor
protocol HostPluginCapability: AnyObject {
    var id: String { get }
    var isEnabled: Bool { get set }
    var needsAttention: Bool { get }
    var stateChangedPublisher: AnyPublisher<Void, Never> { get }

    /// Serializes live status and config state for the pure-Rust plugin's `render_ui`.
    func contextJSON() -> String

    /// Applies declarative `HostEffect` values emitted by the pure-Rust plugin's `handle_event`.
    func applyEffects(_ effects: [PluginHostEffectDTO])

    /// Optional section contributed to the host's `Shortcuts` tab.
    func makeShortcutsSectionView() -> AnyView?

    /// Optional quick action button contributed to the host's unified toolbar.
    func makeToolbarActionView() -> AnyView?

    /// Optional custom native SwiftUI settings view overriding the generic declarative renderer.
    func makeCustomSettingsView(
        openShortcuts: @escaping @MainActor () -> Void,
        toggleSummary: @escaping @MainActor () -> String?,
        onUninstall: @escaping @MainActor () -> Void
    ) -> AnyView?

    /// Dispatches an external TOML reload from the host's shared `ConfigFileWatcher`.
    func applyExternalReload(_ result: OperationResultDTO)

    /// Refreshes cached OS permission state (for example, Accessibility).
    func refreshPermissionStatus()

    /// Stops all listeners, timers, event taps, and subprocesses before unload or quit.
    func shutdown()

    /// Notifies the capability of external plugin trigger IDs currently subscribed on `PluginBus`.
    func onTriggerInterestChanged(activeTriggers: Set<String>)

    /// Lazily evaluates a manifest-declared condition predicate for `PluginBus`.
    func evaluateCondition(id: String) -> PluginJSONValueDTO?

    /// Lazily evaluates a parameterized manifest-declared condition predicate for `PluginBus`.
    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO?

    /// Handles a canonical `maitils://<author>/<plugin>/<action>[/<arg>]` URL action.
    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool

    /// Returns the live value of a `snapshot_stack` workspace override.
    func currentOverrideValue(id: String) -> String?

    /// Applies a workspace override value; returns an optional warning string.
    func applyOverride(id: String, value: String) -> String?

    /// Handles a generic `PluginBus` service invocation for a declared capability.
    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any?

    /// Notifies the capability when plugins register or unregister on `PluginBus`.
    func onBusTopologyChanged()

    /// Supplies live options for `dynamic_select` automation action parameters.
    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO]

    /// Executes a typed manifest-declared automation action invoked by `kuranne/automation`.
    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError>
}

extension HostPluginCapability {
    func makeCustomSettingsView(
        openShortcuts: @escaping @MainActor () -> Void,
        toggleSummary: @escaping @MainActor () -> String?,
        onUninstall: @escaping @MainActor () -> Void
    ) -> AnyView? {
        nil
    }
}

private func encodeContextDict(_ dict: [String: Any]) -> String {
    guard JSONSerialization.isValidJSONObject(dict),
          let data = try? JSONSerialization.data(withJSONObject: dict),
          let string = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return string
}

/// Host capability backing the pure-Rust `kuranne/superkey` plugin.
@MainActor
final class SuperKeyCapability: HostPluginCapability {
    let id = "kuranne/superkey"
    private let controller: SuperKeyController
    private let openPluginPage: @MainActor (String) -> Void
    private let subject = PassthroughSubject<Void, Never>()
    private var cancellable: AnyCancellable?

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool {
        controller.isEnabled && !controller.hasAccessibilityPermission
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    init(runtime: RustRuntime, openPluginPage: @escaping @MainActor (String) -> Void) {
        self.controller = SuperKeyController(runtime: runtime)
        self.openPluginPage = openPluginPage
        cancellable = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subject.send() }
    }

    func contextJSON() -> String {
        var dict: [String: Any] = [
            "enabled": controller.isEnabled,
            "status_badge_text": controller.statusBadgeText,
            "has_accessibility": controller.hasAccessibilityPermission,
            "last_event_note": controller.lastEventNote,
            "trigger_key": controller.triggerKey,
            "include_shift": controller.includeShift,
            "tap_action": controller.tapAction,
            "tap_timeout_ms": controller.tapTimeoutMs,
            "config_path": controller.configPath,
        ]
        if let err = controller.lastConfigError {
            dict["last_config_error"] = err
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)): controller.isEnabled = v
                case ("include_shift", .bool(let v)): controller.includeShift = v
                case ("trigger_key", .string(let v)): controller.triggerKey = v
                case ("tap_action", .string(let v)): controller.tapAction = v
                case ("tap_timeout_ms", .int(let v)):
                    controller.tapTimeoutMs = v
                    controller.commitPendingEditsImmediately()
                default: break
                }
            case .capabilityAction(let action):
                switch action {
                case "request_accessibility": controller.requestAccessibilityPermission()
                case "open_accessibility_settings": controller.openAccessibilitySettings()
                case "reveal_config": controller.revealConfigInFinder()
                case "open_config": controller.openConfigFile()
                default: break
                }
            case .resetDefaults:
                controller.resetDefaults()
            case .listAdd, .listRemove, .listReplace, .listMove, .showOverlayList, .openUrl, .openPath, .revealPath, .keepAwake, .replaceSelectedText, .showFloatingRing, .hideFloatingRing, .showToast, .playSound, .copyText, .unknown:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(
            SuperKeyShortcutsSection(
                controller: controller,
                onEdit: { [weak self] in self?.openPluginPage("kuranne/superkey") }
            )
        )
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshPermissionStatus()
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        switch action {
        case "set_enabled":
            guard case .bool(let next) = params["enabled"] else {
                return .failure(PluginBridgeError("Missing boolean parameter 'enabled'"))
            }
            isEnabled = next
            subject.send()
            return .success(next ? "Super Key enabled" : "Super Key disabled")
        default:
            return .failure(PluginBridgeError("Unsupported Super Key action '\(action)'"))
        }
    }

    func shutdown() {
        controller.shutdown()
    }
}

/// Host capability backing the pure-Rust `kuranne/clipboard` plugin.
@MainActor
final class ClipboardCapability: HostPluginCapability {
    let id = "kuranne/clipboard"
    private let controller: ClipboardController
    private let popup: ClipboardPopupController
    private let subject = PassthroughSubject<Void, Never>()
    private var cancellable: AnyCancellable?

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool {
        controller.isEnabled && !controller.hasAccessibilityPermission
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    init(runtime: RustRuntime) {
        let clip = ClipboardController(runtime: runtime)
        self.controller = clip
        self.popup = ClipboardPopupController(clipboard: clip)
        cancellable = clip.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subject.send() }
    }

    var isPopupVisible: Bool { popup.isVisible }

    var isCapturePaused: Bool { controller.isCapturePaused }

    func setCapturePaused(_ paused: Bool) {
        if paused {
            popup.hide(restoreFocus: false)
        }
        controller.setCapturePaused(paused)
        subject.send()
    }

    func applyOverride(id overrideID: String, value: String) -> String? {
        guard overrideID == "kuranne/clipboard.capture" else { return nil }
        setCapturePaused(value == "pause")
        return nil
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        if capability == "text.transform.target" && action == "intercept" {
            guard popup.isVisible else { return false }
            popup.fixLayout()
            return true
        }
        if capability == "clipboard.history" {
            switch action {
            case "is_available":
                return controller.isEnabled
            case "list":
                controller.syncPasteboardNow()
                let query = (payload["query"] as? String) ?? ""
                let limit = max(1, min(100, (payload["limit"] as? Int) ?? 30))
                return Array(controller.search(query: query).prefix(limit))
            case "get_payload":
                guard let id = payload["id"] as? UInt64 else { return nil }
                return controller.entryPayload(id: id)
            case "copy_item":
                guard let id = payload["id"] as? UInt64 else { return false }
                return controller.copyEntryToPasteboardOnly(id: id)
            case "open_popup":
                popup.show(preferExternalApp: true)
                return true
            default:
                return nil
            }
        }
        if capability == "palette.provider" {
            guard controller.isEnabled else { return nil }
            switch action {
            case "query":
                guard (payload["prefix"] as? String) == "cb" else { return nil }
                controller.syncPasteboardNow()
                let query = (payload["query"] as? String) ?? ""
                let entries = controller.search(query: query).prefix(15)
                let results: [[String: Any]] = entries.map { entry in
                    let icon: String
                    switch entry.kindLabel {
                    case "image": icon = "photo"
                    case "files": icon = "doc.on.doc"
                    default: icon = "doc.text"
                    }
                    let subtitleParts = [entry.sourceApp, entry.kindLabel.capitalized].compactMap { $0?.isEmpty == false ? $0 : nil }
                    var row: [String: Any] = [
                        "id": "cb:\(entry.id)",
                        "title": entry.preview.isEmpty ? entry.kindLabel.capitalized : entry.preview,
                        "subtitle": subtitleParts.joined(separator: " · "),
                        "system_image": icon,
                        "payload": ["entry_id": "\(entry.id)"],
                    ]
                    if entry.pinned {
                        row["badge"] = "Pinned"
                    }
                    return row
                }
                return results
            case "execute":
                guard let rawID = payload["entry_id"] as? String,
                      let entryID = UInt64(rawID) else {
                    return false
                }
                return controller.copyEntryToPasteboardOnly(id: entryID)
            default:
                return nil
            }
        }
        return nil
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        switch action {
        case "set_paused":
            guard case .bool(let paused) = params["paused"] else {
                return .failure(PluginBridgeError("Missing boolean parameter 'paused'"))
            }
            setCapturePaused(paused)
            return .success(paused ? "Clipboard paused" : "Clipboard resumed")
        case "clear_queue":
            controller.clearFIFO()
            subject.send()
            return .success("Cleared paste queue")
        case "toggle_sequential_mode":
            let next = (controller.sequentialMode == "fifo") ? "lifo" : "fifo"
            controller.sequentialMode = next
            subject.send()
            return .success("Clipboard mode: \(next.uppercased())")
        default:
            return .failure(PluginBridgeError("Unsupported Clipboard action '\(action)'"))
        }
    }

    func contextJSON() -> String {
        var dict: [String: Any] = [
            "enabled": controller.isEnabled,
            "capture_paused": controller.isCapturePaused,
            "has_accessibility": controller.hasAccessibilityPermission,
            "sequential_mode": controller.sequentialMode,
            "fifo_count": controller.fifoCount,
            "item_count": controller.itemCount,
            "persist_history": controller.persistHistory,
            "store_images": controller.storeImages,
            "max_image_mb": controller.maxImageMB,
            "max_history": controller.maxHistory,
            "max_text_kb": controller.maxTextKB,
            "poll_interval_ms": controller.pollIntervalMs,
            "ignored_apps": controller.ignoredApps,
            "config_path": controller.configPath,
        ]
        if let err = controller.lastConfigError {
            dict["last_config_error"] = err
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)): controller.isEnabled = v
                case ("persist_history", .bool(let v)): controller.persistHistory = v
                case ("store_images", .bool(let v)): controller.storeImages = v
                case ("sequential_mode", .string(let v)): controller.sequentialMode = v
                case ("max_image_mb", .int(let v)):
                    controller.maxImageMB = v
                    controller.commitPendingEditsImmediately()
                case ("max_history", .int(let v)):
                    controller.maxHistory = v
                    controller.commitPendingEditsImmediately()
                case ("max_text_kb", .int(let v)):
                    controller.maxTextKB = v
                    controller.commitPendingEditsImmediately()
                case ("poll_interval_ms", .int(let v)):
                    controller.pollIntervalMs = v
                    controller.commitPendingEditsImmediately()
                default: break
                }
            case .listAdd(let key, let value):
                if key == "ignored_apps" {
                    controller.addIgnoredApp(value)
                }
            case .listRemove(let key, let value):
                if key == "ignored_apps" {
                    controller.removeIgnoredApp(value)
                }
            case .listReplace(let key, let oldValue, let newValue):
                if key == "ignored_apps" {
                    controller.replaceIgnoredApp(old: oldValue, new: newValue)
                }
            case .listMove(let key, let fromIndex, let toIndex):
                if key == "ignored_apps" {
                    controller.moveIgnoredApp(fromIndex: fromIndex, toIndex: toIndex)
                }
            case .capabilityAction(let action):
                switch action {
                case "request_accessibility": controller.requestAccessibilityPermission()
                case "open_accessibility_settings": controller.openAccessibilitySettings()
                case "open_popup": popup.show(preferExternalApp: true)
                case "paste_next": controller.pasteNextFIFO()
                case "clear_fifo": controller.clearFIFO()
                case "clear_history": controller.clearHistory(keepPinned: true)
                case "reveal_config": controller.revealConfigInFinder()
                case "open_config": controller.openConfigFile()
                default: break
                }
            case .resetDefaults:
                controller.resetDefaults()
            case .showOverlayList, .openUrl, .openPath, .revealPath, .keepAwake, .replaceSelectedText, .showFloatingRing, .hideFloatingRing, .showToast, .playSound, .copyText, .unknown:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(ClipboardShortcutsSection(controller: controller))
    }

    func makeToolbarActionView() -> AnyView? {
        AnyView(
            Button { [weak self] in
                self?.popup.toggle(preferExternalApp: true)
            } label: {
                Label("Clipboard History", systemImage: "doc.on.clipboard")
            }
            .help("Open Clipboard History")
        )
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshPermissionStatus()
    }

    func shutdown() {
        popup.hide()
        controller.shutdown()
    }
}

/// Reusable service that captures selected text via `⌘C`, replaces it via `⌘V` while preserving
/// clipboard contents, and optionally switches the active macOS keyboard input source.
@MainActor
final class SelectedTextTransformService {
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    private var savedItems: [[(NSPasteboard.PasteboardType, Data)]] = []
    private var restoreTask: Task<Void, Never>?

    func captureSelectedText(completion: @escaping @MainActor (String) -> Void) {
        guard AXIsProcessTrusted() else { return }
        restoreTask?.cancel()

        let pasteboard = NSPasteboard.general
        savedItems = snapshotPasteboard(pasteboard)
        let beforeCount = pasteboard.changeCount

        synthesizeCommandKey(keyCode: 8) // 'C'

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 85_000_000)
            guard let self else { return }
            guard pasteboard.changeCount != beforeCount,
                  let text = pasteboard.string(forType: .string),
                  !text.isEmpty else {
                self.restoreSavedPasteboard()
                return
            }
            completion(text)
        }
    }

    func replaceSelectedText(_ text: String, switchInputSource: String?) {
        guard AXIsProcessTrusted() else { return }
        restoreTask?.cancel()

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: Self.transientType)
        pasteboard.setData(Data(), forType: Self.autoGeneratedType)

        synthesizeCommandKey(keyCode: 9) // 'V'

        if let lang = switchInputSource, !lang.isEmpty {
            Self.switchInputSource(toLanguage: lang)
        }

        restoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            self?.restoreSavedPasteboard()
        }
    }

    private func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[(NSPasteboard.PasteboardType, Data)]] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }
    }

    private func restoreSavedPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard !savedItems.isEmpty else { return }
        let items = savedItems.map { pairs -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in pairs {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
        savedItems.removeAll()
    }

    private func synthesizeCommandKey(keyCode: CGKeyCode) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: MaitilsSyntheticEvent.tag)
        up.setIntegerValueField(.eventSourceUserData, value: MaitilsSyntheticEvent.tag)
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
    }

    private static func switchInputSource(toLanguage language: String) {
        guard let cfSource = TISCopyInputSourceForLanguage(language as CFString)?.takeRetainedValue() else {
            return
        }
        TISSelectInputSource(cfSource)
    }
}

/// Generic capability for pure-Rust plugins backed by TOML storage, `UiOverlayList`, URL/path actions,
/// `KeepAwakeService`, and `SelectedTextTransformService`.
@MainActor
final class GenericPureRustCapability: HostPluginCapability {
    private static let layoutFixerDefaultHotkey = HotkeyBindingDTO(
        keyCode: 17, // 'T'
        modifiers: 10, // ALT (2) | SHIFT (8)
        display: "⌥⇧T",
        enabled: true
    )

    let id: String
    private let bundlePath: String
    private let appExtension: AppExtensionManifestDTO?
    private let runtime: RustRuntime
    private let onDispatchEvent: @MainActor (PluginUiEventDTO) -> Void
    private var configPath: String = ""
    private var enabled: Bool = false
    private var values: [String: Any] = [:]
    private var appexStatus: AppExtensionStatus = .notRegistered
    private var extraAppexStatus: AppExtensionStatus?
    private let overlayController = OverlayListController()
    private let floatingRingController = FloatingRingController()
    private let toastController = DockToastController()
    private let textTransformService = SelectedTextTransformService()
    private let actionHotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4C41) // 'MTLA'
    private var keepAwakeService: KeepAwakeService!
    private var agentNotiWatcher: AgentNotiWatcher!
    private var powerLeases: [String: Bool] = [:]
    private var preLeaseKeepAwakeMode: String?
    private var isAgentActive = false
    private var externalTriggerInterest = false
    private var agentHoldingPowerLease = false
    private var agentHoldingClosedLid = false
    private var agentIdleTimer: DispatchSourceTimer?
    private var agentKeepAwakeStatus: String = ""
    private var agentKeepAwakeWarning: Bool = false
    private(set) var workspaceMuteMode: String = "none"
    private var actionHotkeyError: String?
    private let subject = PassthroughSubject<Void, Never>()

    private var isKeepAwakePlugin: Bool { id == "kuranne/keep-awake" }
    private var isAgentNotiPlugin: Bool { id == "kuranne/agent-noti" }
    private var isLayoutFixerPlugin: Bool { id == "kuranne/layout-fixer" }

    var isEnabled: Bool {
        get { isKeepAwakePlugin ? keepAwakeService.isActive : enabled }
        set {
            enabled = newValue
            if isKeepAwakePlugin {
                let mins = (values["duration_minutes"] as? Int) ?? 0
                let allowDisplay = (values["allow_display_sleep"] as? Bool) ?? true
                let preventLid = (values["prevent_lid_sleep"] as? Bool) ?? false
                let onlyAC = (values["only_on_ac_power"] as? Bool) ?? false
                let cutoff = (values["low_battery_cutoff"] as? Int) ?? 20
                keepAwakeService.update(
                    active: newValue,
                    minutes: mins > 0 ? mins : nil,
                    allowDisplaySleep: allowDisplay,
                    preventLidSleep: preventLid,
                    onlyOnACPower: onlyAC,
                    lowBatteryCutoff: cutoff
                )
            }
            persistConfig()
            if let appExtension {
                AppExtensionManager.setEnabled(newValue, manifest: appExtension)
                appexStatus = AppExtensionManager.queryStatus(manifest: appExtension)
                extraAppexStatus = Self.queryExtraStatus(for: appExtension)
            }
            syncActionHotkeys()
            syncAgentNotiWatcher()
            subject.send()
        }
    }

    var needsAttention: Bool {
        if isKeepAwakePlugin && keepAwakeService.needsSleepRestore {
            return true
        }
        if isLayoutFixerPlugin && enabled && !AXIsProcessTrusted() {
            return true
        }
        if appExtension != nil && enabled && appexStatus != .active {
            return true
        }
        return false
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var layoutFixerHotkey: HotkeyBindingDTO {
        get {
            guard let dict = values["fix_layout_hotkey"] as? [String: Any],
                  let keyCode = dict["key_code"] as? Int,
                  let modifiers = dict["modifiers"] as? Int,
                  let display = dict["display"] as? String else {
                return Self.layoutFixerDefaultHotkey
            }
            let isOn = (dict["enabled"] as? Bool) ?? true
            return HotkeyBindingDTO(
                keyCode: UInt16(keyCode),
                modifiers: UInt8(modifiers),
                display: display,
                enabled: isOn
            )
        }
        set {
            values["fix_layout_hotkey"] = [
                "key_code": Int(newValue.keyCode),
                "modifiers": Int(newValue.modifiers),
                "display": newValue.display,
                "enabled": newValue.enabled,
            ]
            persistConfig()
            syncActionHotkeys()
            subject.send()
        }
    }

    var actionHotkeyErrorMessage: String? { actionHotkeyError }

    init(
        id: String,
        bundlePath: String = "",
        appExtension: AppExtensionManifestDTO? = nil,
        runtime: RustRuntime,
        onDispatchEvent: @escaping @MainActor (PluginUiEventDTO) -> Void
    ) {
        self.id = id
        self.bundlePath = bundlePath
        self.appExtension = appExtension
        self.runtime = runtime
        self.onDispatchEvent = onDispatchEvent
        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                self.enabled = persistedEnabled
            }
        }
        self.keepAwakeService = KeepAwakeService { [weak self] in
            guard let self else { return }
            if self.isKeepAwakePlugin && !self.keepAwakeService.isActive && self.enabled {
                self.enabled = false
                self.persistConfig()
            }
            self.subject.send()
        }
        self.agentNotiWatcher = AgentNotiWatcher(
            onMeterUpdate: { [weak self] update in
                guard let self else { return }
                self.onDispatchEvent(
                    .meterUpdate(
                        source: update.source,
                        used: update.used,
                        limit: update.limit,
                        delta: update.delta
                    )
                )
                if update.delta > 0 {
                    self.handleAgentActivity(source: update.source)
                }
            },
            onSignal: { [weak self] signal in
                guard let self else { return }
                self.onDispatchEvent(
                    .agentSignal(
                        source: signal.source,
                        state: signal.state,
                        title: signal.title,
                        subtitle: signal.subtitle,
                        targetApp: signal.targetApp,
                        isForeground: signal.isForeground
                    )
                )
                self.handleAgentSignalAutomation(signal: signal)
            }
        )
        if let appExtension {
            self.appexStatus = AppExtensionManager.queryStatus(manifest: appExtension)
            self.extraAppexStatus = Self.queryExtraStatus(for: appExtension)
            if !self.configPath.isEmpty {
                AppExtensionManager.mirrorConfig(tomlPath: self.configPath, manifest: appExtension)
            }
        }
        syncActionHotkeys()
        syncAgentNotiWatcher()
    }

    private static func queryExtraStatus(for manifest: AppExtensionManifestDTO) -> AppExtensionStatus? {
        guard let extra = manifest.extraExtensions.first else { return nil }
        return AppExtensionManager.queryStatus(bundleID: extra.bundleID)
    }

    func contextJSON() -> String {
        var dict = values
        dict["enabled"] = enabled
        dict["config_path"] = configPath
        dict["has_accessibility"] = AXIsProcessTrusted()
        if appExtension != nil {
            dict["appex_status"] = appexStatus.statusToken
            if let extraAppexStatus {
                dict["thumbnail_appex_status"] = extraAppexStatus.statusToken
            }
        }
        if isKeepAwakePlugin {
            dict["keep_awake_active"] = keepAwakeService.isActive
            dict["keep_awake_status"] = keepAwakeService.statusSummary
            dict["closed_lid_active"] = keepAwakeService.closedLidActive
            dict["closed_lid_status"] = keepAwakeService.closedLidStatusSummary
            dict["closed_lid_is_warning"] = keepAwakeService.closedLidIsWarning
            dict["has_passwordless_pmset"] = keepAwakeService.hasPasswordlessPmset
            dict["sudoers_rule_installed"] = keepAwakeService.sudoersRuleInstalled
            dict["needs_sleep_restore"] = keepAwakeService.needsSleepRestore
        }
        if isAgentNotiPlugin {
            dict["feed_path"] = AgentNotiWatcher.defaultFeedURL.path
            dict["has_power_service"] = PluginBus.shared.hasServiceProvider("power.keep_awake")
            dict["agent_keep_awake_status"] = agentKeepAwakeStatus
            dict["agent_keep_awake_warning"] = agentKeepAwakeWarning
            dict["workspace_mute_mode"] = workspaceMuteMode
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        var dirty = false
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch value {
                case .bool(let v):
                    if key == "enabled" { enabled = v } else { values[key] = v }
                case .int(let v): values[key] = v
                case .double(let v): values[key] = v
                case .string(let v): values[key] = v
                case .null: values.removeValue(forKey: key)
                }
                dirty = true
            case .listAdd(let key, let value):
                var list = values[key] as? [String] ?? []
                if !list.contains(value) { list.append(value) }
                values[key] = list
                dirty = true
            case .listRemove(let key, let value):
                var list = values[key] as? [String] ?? []
                list.removeAll { $0 == value }
                values[key] = list
                dirty = true
            case .listReplace(let key, let oldValue, let newValue):
                var list = values[key] as? [String] ?? []
                if let idx = list.firstIndex(of: oldValue),
                   !list.enumerated().contains(where: { $0.offset != idx && $0.element == newValue }) {
                    list[idx] = newValue
                    values[key] = list
                    dirty = true
                }
            case .listMove(let key, let fromIndex, let toIndex):
                var list = values[key] as? [String] ?? []
                if list.indices.contains(fromIndex), list.indices.contains(toIndex), fromIndex != toIndex {
                    let item = list.remove(at: fromIndex)
                    list.insert(item, at: toIndex)
                    values[key] = list
                    dirty = true
                }
            case .showOverlayList(let list):
                overlayController.show(list: list) { [weak self] itemID in
                    Task { @MainActor [weak self] in
                        self?.onDispatchEvent(.selectOverlayItem(id: itemID))
                    }
                }
            case .openUrl(let rawURL):
                if let url = URL(string: rawURL) {
                    NSWorkspace.shared.open(url)
                }
            case .openPath(let path):
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            case .revealPath(let path):
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            case .keepAwake(let active, let minutes, let allowDisplaySleep, let preventLidSleep, let onlyOnACPower, let lowBatteryCutoff):
                keepAwakeService.update(
                    active: active,
                    minutes: minutes,
                    allowDisplaySleep: allowDisplaySleep,
                    preventLidSleep: preventLidSleep,
                    onlyOnACPower: onlyOnACPower,
                    lowBatteryCutoff: lowBatteryCutoff
                )
            case .replaceSelectedText(let text, let switchInputSource):
                textTransformService.replaceSelectedText(text, switchInputSource: switchInputSource)
            case .showFloatingRing(let ring):
                if isAgentNotiPlugin && workspaceMuteMode == "mute" {
                    break
                }
                floatingRingController.show(ring: ring) { [weak self] x, y in
                    self?.onDispatchEvent(.savePosition(x: x, y: y))
                }
            case .hideFloatingRing:
                floatingRingController.hide()
            case .showToast(let toast):
                if isAgentNotiPlugin && workspaceMuteMode == "mute" {
                    break
                }
                let soundOverride = (isAgentNotiPlugin && workspaceMuteMode == "mute_sound") ? nil : toast.sound
                let pos: DockToastPosition = (toast.position == "dock") ? .dock : .notch
                toastController.show(
                    DockToastMessage(
                        title: toast.title,
                        subtitle: toast.subtitle,
                        systemImage: toast.systemImage,
                        tint: toast.tint,
                        position: pos,
                        sound: soundOverride,
                        focusApp: toast.focusApp
                    ),
                    duration: toast.durationSecs
                )
            case .playSound(let name):
                if isAgentNotiPlugin
                    && (workspaceMuteMode == "mute" || workspaceMuteMode == "mute_sound") {
                    break
                }
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    NSSound(named: NSSound.Name(trimmed))?.play()
                }
            case .copyText(let text):
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            case .resetDefaults:
                values.removeAll()
                enabled = false
                dirty = true
            case .capabilityAction(let action):
                switch action {
                case "request_accessibility":
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                case "open_accessibility_settings":
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                case "reveal_config":
                    if !configPath.isEmpty {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
                    }
                case "open_config":
                    if !configPath.isEmpty {
                        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
                    }
                case "open_extensions_settings":
                    AppExtensionManager.openExtensionsSettings()
                case "reregister_appex":
                    if let appExtension {
                        AppExtensionManager.register(bundlePath: bundlePath, manifest: appExtension)
                        if enabled {
                            AppExtensionManager.setEnabled(true, manifest: appExtension)
                        }
                        AppExtensionManager.mirrorConfig(tomlPath: configPath, manifest: appExtension)
                        appexStatus = AppExtensionManager.queryStatus(manifest: appExtension)
                        extraAppexStatus = Self.queryExtraStatus(for: appExtension)
                    }
                case "refresh_appex_status":
                    if let appExtension {
                        appexStatus = AppExtensionManager.queryStatus(manifest: appExtension)
                        extraAppexStatus = Self.queryExtraStatus(for: appExtension)
                    }
                case "install_pmset_sudoers":
                    keepAwakeService.installPasswordlessRule()
                case "remove_pmset_sudoers":
                    keepAwakeService.removePasswordlessRule()
                case "restore_sleep_disabled":
                    keepAwakeService.restoreSystemSleepInteractive()
                default:
                    break
                }
            case .unknown:
                break
            }
        }
        if dirty {
            persistConfig()
            syncActionHotkeys()
            syncAgentNotiWatcher()
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? {
        guard isLayoutFixerPlugin else { return nil }
        return AnyView(LayoutFixerShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? {
        guard isKeepAwakePlugin else { return nil }
        return AnyView(
            Button { [weak self] in
                guard let self else { return }
                self.onDispatchEvent(.triggerAction(id: "open_quick_picker"))
            } label: {
                Label(
                    "Keep Awake",
                    systemImage: keepAwakeService.isActive ? "cup.and.saucer.fill" : "cup.and.saucer"
                )
            }
            .help("Keep Awake Duration")
        )
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            var current = values
            current["enabled"] = enabled
            let unchanged = (configPath == loaded.path)
                && NSDictionary(dictionary: loaded.config).isEqual(to: current)
            if unchanged {
                return
            }
            configPath = loaded.path
            values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                enabled = persistedEnabled
            }
            if let appExtension, !configPath.isEmpty {
                AppExtensionManager.mirrorConfig(tomlPath: configPath, manifest: appExtension)
            }
            syncActionHotkeys()
            syncAgentNotiWatcher()
            subject.send()
        }
    }

    func refreshPermissionStatus() {
        if let appExtension {
            appexStatus = AppExtensionManager.queryStatus(manifest: appExtension)
            extraAppexStatus = Self.queryExtraStatus(for: appExtension)
        }
        subject.send()
    }

    // MARK: - PluginBus Protocol Hooks

    func onBusTopologyChanged() {
        if isAgentNotiPlugin {
            syncAgentNotiWatcher()
        }
    }

    func onTriggerInterestChanged(activeTriggers: Set<String>) {
        guard isAgentNotiPlugin else { return }
        let interested = !activeTriggers.isEmpty
        guard externalTriggerInterest != interested else { return }
        externalTriggerInterest = interested
        syncAgentNotiWatcher()
    }

    func evaluateCondition(id conditionID: String) -> PluginJSONValueDTO? {
        if isAgentNotiPlugin && conditionID == "kuranne/agent-noti.state.active" {
            return .bool(isAgentActive)
        }
        return nil
    }

    func currentOverrideValue(id overrideID: String) -> String? {
        if isKeepAwakePlugin && overrideID == "kuranne/keep-awake.mode" {
            return currentKeepAwakeMode
        }
        if isAgentNotiPlugin && overrideID == "kuranne/agent-noti.focus" {
            return workspaceMuteMode
        }
        return nil
    }

    func applyOverride(id overrideID: String, value: String) -> String? {
        if isKeepAwakePlugin && overrideID == "kuranne/keep-awake.mode" {
            _ = applyExternalKeepAwakeMode(value)
            return nil
        }
        if isAgentNotiPlugin && overrideID == "kuranne/agent-noti.focus" {
            setWorkspaceMuteMode(value)
            return nil
        }
        return nil
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        if isKeepAwakePlugin {
            switch action {
            case "set_mode":
                let mode: String
                if case .string(let s) = params["mode"] {
                    mode = s
                } else {
                    mode = "indefinite"
                }
                let allowDisplay = (values["allow_display_sleep"] as? Bool) ?? true
                let savedPreventLid = (values["prevent_lid_sleep"] as? Bool) ?? false
                let onlyAC = (values["only_on_ac_power"] as? Bool) ?? false
                let cutoff = (values["low_battery_cutoff"] as? Int) ?? 20
                switch mode {
                case "15m", "30m", "1h", "2h":
                    let mins: Int = switch mode {
                    case "15m": 15
                    case "30m": 30
                    case "1h": 60
                    default: 120
                    }
                    enabled = true
                    keepAwakeService.update(
                        active: true,
                        minutes: mins,
                        allowDisplaySleep: allowDisplay,
                        preventLidSleep: savedPreventLid,
                        onlyOnACPower: onlyAC,
                        lowBatteryCutoff: cutoff
                    )
                    persistConfig()
                    subject.send()
                    return .success("Keep Awake (\(mode))")
                case "closed_lid", "on_closed_lid":
                    _ = applyExternalKeepAwakeMode("on_closed_lid", explicitPreventLid: true)
                    return .success("Keep Awake (Closed-Lid)")
                default:
                    _ = applyExternalKeepAwakeMode("on")
                    return .success("Keep Awake enabled")
                }
            case "off":
                _ = applyExternalKeepAwakeMode("off")
                return .success("Keep Awake off")
            default:
                return .failure(PluginBridgeError("Unsupported Keep Awake action '\(action)'"))
            }
        }

        if isAgentNotiPlugin {
            switch action {
            case "set_muted":
                guard case .bool(let muted) = params["muted"] else {
                    return .failure(PluginBridgeError("Missing boolean parameter 'muted'"))
                }
                setWorkspaceMuteMode(muted ? "mute" : "none")
                return .success(muted ? "Agent Noti muted" : "Agent Noti unmuted")
            case "set_hud_visible":
                guard case .bool(let visible) = params["visible"] else {
                    return .failure(PluginBridgeError("Missing boolean parameter 'visible'"))
                }
                values["meter_hud_enabled"] = visible
                values["ping_hud_enabled"] = visible
                persistConfig()
                if !visible {
                    floatingRingController.hide()
                    toastController.hideImmediately()
                }
                syncAgentNotiWatcher()
                subject.send()
                return .success(visible ? "Agent Noti HUD shown" : "Agent Noti HUD hidden")
            case "send_ping":
                let title: String
                if case .string(let s) = params["title"], !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    title = s
                } else {
                    title = "Automation"
                }
                let subtitle: String?
                if case .string(let s) = params["subtitle"], !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    subtitle = s
                } else {
                    subtitle = nil
                }
                let state: String
                if case .string(let s) = params["state"] {
                    state = s.lowercased()
                } else {
                    state = "done"
                }
                let (symbol, tint, defaultSound): (String, String, String?) = switch state {
                case "approval": ("exclamationmark.bubble.fill", "orange", "Ping")
                case "error": ("xmark.octagon.fill", "red", "Basso")
                default: ("checkmark.circle.fill", "green", "Glass")
                }
                let soundEnabled = (values["ping_sound_enabled"] as? Bool) ?? true
                let sound = (soundEnabled && workspaceMuteMode == "none") ? defaultSound : nil
                if workspaceMuteMode != "mute" {
                    toastController.show(
                        DockToastMessage(
                            title: title,
                            subtitle: subtitle,
                            systemImage: symbol,
                            tint: tint,
                            position: .notch,
                            sound: sound,
                            focusApp: nil
                        ),
                        duration: 3.0
                    )
                }
                return .success("Sent ping '\(title)'")
            default:
                return .failure(PluginBridgeError("Unsupported Agent Noti action '\(action)'"))
            }
        }

        if isLayoutFixerPlugin && action == "fix_selected_text" {
            guard AXIsProcessTrusted() else {
                return .failure(PluginBridgeError("Accessibility permission is required"))
            }
            if !enabled {
                return .failure(PluginBridgeError("Layout Fixer is disabled"))
            }
            textTransformService.captureSelectedText { [weak self] text in
                self?.onDispatchEvent(.transformText(id: "fix_layout", text: text))
            }
            return .success("Fixing selected text")
        }

        if id == "kuranne/quicklook" && action == "set_enabled" {
            guard case .bool(let next) = params["enabled"] else {
                return .failure(PluginBridgeError("Missing boolean parameter 'enabled'"))
            }
            isEnabled = next
            return .success(next ? "QuickLook enabled" : "QuickLook disabled")
        }

        return .failure(PluginBridgeError("Unsupported action '\(action)' on '\(id)'"))
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard isKeepAwakePlugin else { return false }
        guard bypassExternalGate || ((values["allow_url_triggers"] as? Bool) ?? false) else { return false }

        let mapped: String
        switch action.lowercased() {
        case "on":
            mapped = "on"
        case "off":
            mapped = "off"
        case "closed-lid", "closed_lid", "on_closed_lid", "lid":
            mapped = "on_closed_lid"
        case "toggle":
            mapped = "toggle"
        default:
            return false
        }

        let applied = applyExternalKeepAwakeMode(mapped)
        let isTH = AppLocale.effectiveLanguageCode() == "th"
        let subtitle: String
        switch applied {
        case "off": subtitle = isTH ? "ปิด" : "Off"
        case "on_closed_lid": subtitle = isTH ? "เปิด + โหมดปิดฝา" : "On + Closed-Lid"
        default: subtitle = isTH ? "เปิด" : "On"
        }
        toastController.show(
            DockToastMessage(
                title: "Keep Awake",
                subtitle: subtitle,
                systemImage: applied == "off" ? "moon.zzz" : "cup.and.saucer.fill",
                tint: applied == "off" ? "orange" : "green",
                position: .dock,
                sound: nil,
                focusApp: nil
            ),
            duration: 2.0
        )
        return true
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        if isKeepAwakePlugin && capability == "power.keep_awake" {
            switch action {
            case "current":
                return currentKeepAwakeMode
            case "acquire":
                let owner = (payload["owner"] as? String) ?? "unknown"
                let wantClosedLid = (payload["closed_lid"] as? Bool) ?? false
                if powerLeases.isEmpty {
                    preLeaseKeepAwakeMode = currentKeepAwakeMode
                }
                let previousPre = preLeaseKeepAwakeMode ?? "off"
                powerLeases[owner] = wantClosedLid
                let desired = recomputeEffectivePowerMode()
                applyExternalKeepAwakeMode(desired, explicitPreventLid: desired == "on_closed_lid")
                return ["mode": desired, "pre_mode": previousPre]
            case "release":
                let owner = (payload["owner"] as? String) ?? "unknown"
                powerLeases.removeValue(forKey: owner)
                if powerLeases.isEmpty {
                    let restore = preLeaseKeepAwakeMode ?? "off"
                    preLeaseKeepAwakeMode = nil
                    applyExternalKeepAwakeMode(restore, explicitPreventLid: restore == "on_closed_lid")
                } else {
                    let desired = recomputeEffectivePowerMode()
                    applyExternalKeepAwakeMode(desired, explicitPreventLid: desired == "on_closed_lid")
                }
                return currentKeepAwakeMode
            default:
                return nil
            }
        }

        if isKeepAwakePlugin && capability == "palette.widget" {
            switch action {
            case "get_widgets":
                let active = keepAwakeService.isActive
                let widget: [String: Any] = [
                    "kind": "maitils.widget.tile/1",
                    "id": "kuranne/keep-awake.widget",
                    "plugin_id": id,
                    "title": "Keep Awake",
                    "subtitle": keepAwakeService.statusSummary,
                    "system_image": active ? "cup.and.saucer.fill" : "moon.zzz",
                    "tint": active ? "green" : "secondary",
                    "payload": [
                        "buttons": [
                            [
                                "id": "toggle",
                                "label": active ? "Off" : "On",
                                "system_image": "power",
                            ],
                            [
                                "id": "plus_30m",
                                "label": "+30m",
                                "system_image": "timer",
                            ],
                        ],
                    ],
                ]
                return [widget]
            case "query_widget":
                let raw = ((payload["query"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let arg: String
                if raw.hasPrefix("keep awake ") {
                    arg = String(raw.dropFirst("keep awake ".count)).trimmingCharacters(in: .whitespaces)
                } else if raw.hasPrefix("awake ") {
                    arg = String(raw.dropFirst("awake ".count)).trimmingCharacters(in: .whitespaces)
                } else {
                    return nil
                }
                guard !arg.isEmpty else { return nil }

                if arg == "off" || arg == "stop" {
                    return [
                        "kind": "maitils.widget.result_card/1",
                        "id": "kuranne/keep-awake.live",
                        "plugin_id": id,
                        "title": "Keep Awake",
                        "system_image": "moon.zzz",
                        "tint": "orange",
                        "default_span": 8,
                        "payload": [
                            "input_text": raw,
                            "output_text": "Keep Awake · Off",
                            "priority": 88,
                            "default_span": 8,
                            "buttons": [
                                ["id": "apply_off", "label": "Turn Off", "system_image": "moon.zzz"],
                            ],
                        ],
                    ]
                }
                if arg == "on" || arg == "indefinite" {
                    return [
                        "kind": "maitils.widget.result_card/1",
                        "id": "kuranne/keep-awake.live",
                        "plugin_id": id,
                        "title": "Keep Awake",
                        "system_image": "cup.and.saucer.fill",
                        "tint": "green",
                        "default_span": 8,
                        "payload": [
                            "input_text": raw,
                            "output_text": "Keep Awake · Indefinite",
                            "priority": 88,
                            "default_span": 8,
                            "buttons": [
                                ["id": "apply_on", "label": "Activate", "system_image": "cup.and.saucer.fill"],
                            ],
                        ],
                    ]
                }
                if let minutes = Self.parseKeepAwakeMinutes(arg) {
                    let label = Self.formatKeepAwakeDuration(minutes)
                    return [
                        "kind": "maitils.widget.result_card/1",
                        "id": "kuranne/keep-awake.live",
                        "plugin_id": id,
                        "title": "Keep Awake",
                        "system_image": "timer",
                        "tint": "green",
                        "default_span": 8,
                        "payload": [
                            "input_text": raw,
                            "output_text": "Keep Awake · \(label)",
                            "priority": 88,
                            "default_span": 8,
                            "buttons": [
                                ["id": "apply_duration:\(minutes)", "label": "Activate", "system_image": "play.fill"],
                            ],
                        ],
                    ]
                }
                return nil
            case "invoke_widget_action":
                guard let actionID = payload["action_id"] as? String else { return false }
                switch actionID {
                case "toggle":
                    _ = applyExternalKeepAwakeMode("toggle")
                    return true
                case "apply_off":
                    _ = applyExternalKeepAwakeMode("off")
                    return true
                case "apply_on":
                    _ = applyExternalKeepAwakeMode("on")
                    return true
                case "plus_30m":
                    let allowDisplay = (values["allow_display_sleep"] as? Bool) ?? true
                    let preventLid = (values["prevent_lid_sleep"] as? Bool) ?? false
                    let onlyAC = (values["only_on_ac_power"] as? Bool) ?? false
                    let cutoff = (values["low_battery_cutoff"] as? Int) ?? 20
                    enabled = true
                    keepAwakeService.update(
                        active: true,
                        minutes: 30,
                        allowDisplaySleep: allowDisplay,
                        preventLidSleep: preventLid,
                        onlyOnACPower: onlyAC,
                        lowBatteryCutoff: cutoff
                    )
                    persistConfig()
                    subject.send()
                    return true
                case let custom where custom.hasPrefix("apply_duration:"):
                    let minsStr = String(custom.dropFirst("apply_duration:".count))
                    guard let mins = Int(minsStr), (1...1440).contains(mins) else { return false }
                    let allowDisplay = (values["allow_display_sleep"] as? Bool) ?? true
                    let preventLid = (values["prevent_lid_sleep"] as? Bool) ?? false
                    let onlyAC = (values["only_on_ac_power"] as? Bool) ?? false
                    let cutoff = (values["low_battery_cutoff"] as? Int) ?? 20
                    enabled = true
                    keepAwakeService.update(
                        active: true,
                        minutes: mins,
                        allowDisplaySleep: allowDisplay,
                        preventLidSleep: preventLid,
                        onlyOnACPower: onlyAC,
                        lowBatteryCutoff: cutoff
                    )
                    persistConfig()
                    subject.send()
                    return true
                default:
                    return false
                }
            default:
                return nil
            }
        }

        if isLayoutFixerPlugin && capability == "palette.widget" {
            switch action {
            case "query_widget":
                guard enabled else { return nil }
                let raw = ((payload["query"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return nil }
                let lower = raw.lowercased()
                if raw.hasPrefix("=") || raw.hasPrefix("@") || raw.hasPrefix(":") || raw.hasPrefix(">")
                    || lower == "cb" || lower.hasPrefix("cb ") {
                    return nil
                }

                let explicitPrefix = lower.hasPrefix("fix ")
                let targetText: String
                let priority: Int
                if explicitPrefix {
                    targetText = String(raw.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    guard !targetText.isEmpty else { return nil }
                    priority = 92
                } else {
                    guard raw.count >= 2, Self.looksLikeMistypedLayout(raw) else { return nil }
                    targetText = raw
                    priority = 76
                }

                guard case .success(let effects) = runtime.handlePluginEvent(
                    id: id,
                    contextJSON: contextJSON(),
                    event: .transformText(id: "fix_layout", text: targetText)
                ) else {
                    return nil
                }
                var converted: String?
                for effect in effects {
                    if case .replaceSelectedText(let c, _) = effect {
                        converted = c
                        break
                    }
                }
                guard let output = converted, !output.isEmpty, output != targetText else { return nil }

                if !explicitPrefix && Self.containsThai(targetText) && !Self.isPlainASCIIWordQuery(output) {
                    return nil
                }

                return [
                    "kind": "maitils.widget.result_card/1",
                    "id": "kuranne/layout-fixer.live",
                    "plugin_id": id,
                    "title": "Layout Typo Fixer",
                    "system_image": "character.cursor.ibeam",
                    "tint": "teal",
                    "default_span": 8,
                    "payload": [
                        "input_text": targetText,
                        "output_text": output,
                        "copy_value": output,
                        "priority": priority,
                        "default_span": 8,
                        "buttons": [
                            ["id": "copy", "label": "Copy", "system_image": "doc.on.doc"],
                        ],
                    ],
                ]
            case "invoke_widget_action":
                guard (payload["action_id"] as? String) == "copy",
                      let value = payload["copy_value"] as? String,
                      !value.isEmpty else {
                    return false
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(value, forType: .string)
                return true
            default:
                return nil
            }
        }

        if isLayoutFixerPlugin && capability == "text.transform" {
            switch action {
            case "is_available":
                return enabled
            case "hotkey":
                let b = layoutFixerHotkey
                guard b.enabled, b.modifiers != 0, !b.display.isEmpty else { return nil }
                return b.display
            case "transform":
                guard enabled, let text = payload["text"] as? String else { return nil }
                guard case .success(let effects) = runtime.handlePluginEvent(
                    id: id,
                    contextJSON: contextJSON(),
                    event: .transformText(id: "fix_layout", text: text)
                ) else {
                    return nil
                }
                for effect in effects {
                    if case .replaceSelectedText(let converted, _) = effect {
                        return converted
                    }
                }
                return nil
            default:
                return nil
            }
        }

        return nil
    }

    private static func containsThai(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0E00...0x0E7F).contains($0.value) }
    }

    private static func looksLikeMistypedLayout(_ text: String) -> Bool {
        if containsThai(text) {
            return text.trimmingCharacters(in: .whitespaces).count >= 2
        }
        let hasASCIILetter = text.unicodeScalars.contains {
            (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value)
        }
        let kedmaneePunct: Set<Character> = [";", "[", "]", "'", ",", ".", "/", "-"]
        let hasPunct = text.contains { kedmaneePunct.contains($0) }
        return hasASCIILetter && hasPunct && !text.contains("://")
    }

    private static func isPlainASCIIWordQuery(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { s in
            (0x41...0x5A).contains(s.value)
                || (0x61...0x7A).contains(s.value)
                || (0x30...0x39).contains(s.value)
                || s == " "
        }
    }

    private static func parseKeepAwakeMinutes(_ raw: String) -> Int? {
        let compact = raw.replacingOccurrences(of: " ", with: "")
        if let direct = Int(compact), (1...1440).contains(direct) {
            return direct
        }
        var total = 0
        var number = ""
        var matchedUnit = false
        for ch in compact {
            if ch.isNumber {
                number.append(ch)
            } else if (ch == "h" || ch == "m"), let value = Int(number), value > 0 {
                total += (ch == "h") ? (value * 60) : value
                number = ""
                matchedUnit = true
            } else {
                return nil
            }
        }
        if !number.isEmpty || !matchedUnit || total < 1 || total > 1440 {
            return nil
        }
        return total
    }

    private static func formatKeepAwakeDuration(_ minutes: Int) -> String {
        if minutes >= 60 {
            let h = minutes / 60
            let m = minutes % 60
            return m > 0 ? "\(h)h \(m)m" : "\(h)h"
        }
        return "\(minutes) min"
    }

    private func recomputeEffectivePowerMode() -> String {
        let base = preLeaseKeepAwakeMode ?? "off"
        if powerLeases.values.contains(true) || base == "on_closed_lid" {
            return "on_closed_lid"
        }
        if !powerLeases.isEmpty || base == "on" {
            return "on"
        }
        return "off"
    }

    /// Temporary Focus & Screen-Share mute override controlled by Workspace Flow (never persisted).
    func setWorkspaceMuteMode(_ rawMode: String) {
        let normalized: String
        switch rawMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mute": normalized = "mute"
        case "mute_sound": normalized = "mute_sound"
        default: normalized = "none"
        }
        guard workspaceMuteMode != normalized else { return }
        workspaceMuteMode = normalized
        if normalized == "mute" {
            floatingRingController.hide()
            toastController.hideImmediately()
        }
        subject.send()
    }

    /// Live Keep Awake mode (`"off"`, `"on"`, or `"on_closed_lid"`) for Workspace Flow snapshots.
    var currentKeepAwakeMode: String {
        guard keepAwakeService.isActive else { return "off" }
        return keepAwakeService.isPreventLidSleepRequested ? "on_closed_lid" : "on"
    }

    /// Applies an external Keep Awake mode (`"off"`, `"on"`, `"on_closed_lid"`, or `"toggle"`)
    /// without mutating saved `prevent_lid_sleep` preference in `keep-awake.toml`.
    @discardableResult
    func applyExternalKeepAwakeMode(_ rawMode: String, explicitPreventLid: Bool? = nil) -> String {
        let normalized: String
        switch rawMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "toggle":
            normalized = keepAwakeService.isActive ? "off" : "on"
        case "off":
            normalized = "off"
        case "on_closed_lid", "closed_lid", "closed-lid", "lid":
            normalized = "on_closed_lid"
        default:
            normalized = "on"
        }

        let allowDisplay = (values["allow_display_sleep"] as? Bool) ?? true
        let savedPreventLid = (values["prevent_lid_sleep"] as? Bool) ?? false
        let onlyAC = (values["only_on_ac_power"] as? Bool) ?? false
        let cutoff = (values["low_battery_cutoff"] as? Int) ?? 20

        let active = (normalized != "off")
        let preventLid = explicitPreventLid ?? ((normalized == "on_closed_lid") ? true : savedPreventLid)
        enabled = active
        keepAwakeService.update(
            active: active,
            minutes: nil,
            allowDisplaySleep: allowDisplay,
            preventLidSleep: preventLid,
            onlyOnACPower: onlyAC,
            lowBatteryCutoff: cutoff
        )
        persistConfig()
        subject.send()
        return normalized
    }

    func shutdown() {
        if isKeepAwakePlugin {
            powerLeases.removeAll()
            preLeaseKeepAwakeMode = nil
        }
        if isAgentNotiPlugin {
            cancelAgentIdleTimer()
            isAgentActive = false
            externalTriggerInterest = false
            releaseAgentKeepAwakeIfOwned(reason: "shutdown")
        }
        actionHotkeyManager.unregisterAll()
        agentNotiWatcher.stop()
        toastController.hideImmediately()
        floatingRingController.hide()
        overlayController.hide()
        keepAwakeService.release(allowInteractivePrompt: true, synchronousForShutdown: true)
    }

    private func handleAgentActivity(source: String) {
        if !isAgentActive {
            isAgentActive = true
            PluginBus.shared.emitTrigger(
                id: "kuranne/agent-noti.active",
                target: source,
                targetNames: AgentNotiWatcher.sourceAliases(for: source)
            )
        }
        scheduleAgentIdleTimer()
        if (values["keep_awake_while_active"] as? Bool) == true,
           PluginBus.shared.hasServiceProvider("power.keep_awake") {
            acquireAgentKeepAwakeIfNeeded()
        }
    }

    private func handleAgentSignalAutomation(signal: AgentNotiWatcher.Signal) {
        cancelAgentIdleTimer()
        isAgentActive = false
        releaseAgentKeepAwakeIfOwned(reason: signal.state)

        let trigger: String
        switch signal.state.lowercased() {
        case "done": trigger = "kuranne/agent-noti.completed"
        case "approval": trigger = "kuranne/agent-noti.needs_input"
        case "error": trigger = "kuranne/agent-noti.error"
        default: return
        }
        PluginBus.shared.emitTrigger(
            id: trigger,
            target: signal.source,
            targetNames: AgentNotiWatcher.sourceAliases(for: signal.source)
        )
    }

    private func scheduleAgentIdleTimer() {
        cancelAgentIdleTimer()
        let minutes = max(1, min(60, (values["keep_awake_idle_minutes"] as? Int) ?? 5))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(minutes * 60))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cancelAgentIdleTimer()
                self.isAgentActive = false
                self.releaseAgentKeepAwakeIfOwned(reason: "Idle")
                self.subject.send()
            }
        }
        timer.resume()
        agentIdleTimer = timer
    }

    private func cancelAgentIdleTimer() {
        agentIdleTimer?.cancel()
        agentIdleTimer = nil
    }

    private func acquireAgentKeepAwakeIfNeeded() {
        let isTH = AppLocale.effectiveLanguageCode() == "th"
        let wantClosedLid = (values["keep_awake_closed_lid"] as? Bool) ?? false
        guard PluginBus.shared.hasServiceProvider("power.keep_awake") else {
            agentKeepAwakeWarning = true
            agentKeepAwakeStatus = isTH ? "ไม่ได้ติดตั้งปลั๊กอิน Keep Awake" : "Keep Awake plugin not installed"
            subject.send()
            return
        }

        if agentHoldingPowerLease && agentHoldingClosedLid == wantClosedLid {
            return
        }

        let response = PluginBus.shared.invokeService(
            capability: "power.keep_awake",
            action: "acquire",
            payload: ["owner": id, "closed_lid": wantClosedLid]
        ) as? [String: String]
        let preMode = response?["pre_mode"] ?? "off"
        agentHoldingPowerLease = true
        agentHoldingClosedLid = wantClosedLid
        agentKeepAwakeWarning = false

        if preMode == "off" {
            agentKeepAwakeStatus = wantClosedLid
                ? (isTH ? "กำลังถือ Keep Awake (ปิดฝาได้)" : "Holding Keep Awake (Closed-Lid)")
                : (isTH ? "กำลังถือ Keep Awake" : "Holding Keep Awake")
        } else if preMode == "on" && wantClosedLid {
            agentKeepAwakeStatus = isTH
                ? "ยกระดับเป็นปิดฝาได้ (จะคืนค่าเป็นเปิด)"
                : "Upgraded to Closed-Lid (will restore On)"
        } else {
            agentKeepAwakeStatus = isTH ? "เปิดใช้งานอยู่แล้วโดยผู้ใช้" : "Already active manually"
        }
        subject.send()
    }

    private func releaseAgentKeepAwakeIfOwned(reason: String) {
        _ = reason
        guard agentHoldingPowerLease else {
            if !agentKeepAwakeStatus.isEmpty || agentKeepAwakeWarning {
                agentKeepAwakeStatus = ""
                agentKeepAwakeWarning = false
                subject.send()
            }
            return
        }
        agentHoldingPowerLease = false
        agentHoldingClosedLid = false
        agentKeepAwakeStatus = ""
        agentKeepAwakeWarning = false
        _ = PluginBus.shared.invokeService(
            capability: "power.keep_awake",
            action: "release",
            payload: ["owner": id]
        )
        subject.send()
    }

    private func syncAgentNotiWatcher() {
        guard isAgentNotiPlugin else { return }
        let meterEnabled = (values["meter_hud_enabled"] as? Bool) ?? true
        let pingHudEnabled = (values["ping_hud_enabled"] as? Bool) ?? true
        let pingSoundEnabled = (values["ping_sound_enabled"] as? Bool) ?? true
        let hasPowerService = PluginBus.shared.hasServiceProvider("power.keep_awake")
        let keepAwakeEnabled = ((values["keep_awake_while_active"] as? Bool) ?? false) && hasPowerService
        if !enabled || !keepAwakeEnabled {
            releaseAgentKeepAwakeIfOwned(reason: "disabled")
        }
        if !enabled {
            cancelAgentIdleTimer()
            isAgentActive = false
        }
        let automationNeedsWatcher = keepAwakeEnabled || externalTriggerInterest
        let watchFeed = (values["watch_generic_feed"] as? Bool) ?? true
        let watchAntigravity = (values["watch_antigravity_logs"] as? Bool) ?? true
        let watchClaude = (values["watch_claude_logs"] as? Bool) ?? true
        let watchCodex = (values["watch_codex_logs"] as? Bool) ?? true
        let limit = (values["default_token_limit"] as? Int) ?? 200_000
        let usageBasis = (values["usage_basis"] as? String) ?? "subscription"
        let quotaWindow = (values["quota_window"] as? String) ?? "5h"
        let windowHours = (quotaWindow == "7d") ? 168 : 5
        let cooldownSecs = (values["ping_cooldown_secs"] as? Int) ?? 5
        agentNotiWatcher.configure(
            enabled: enabled,
            meterEnabled: meterEnabled || automationNeedsWatcher,
            pingEnabled: pingHudEnabled || pingSoundEnabled || automationNeedsWatcher,
            watchFeed: watchFeed,
            watchAntigravity: watchAntigravity,
            watchClaude: watchClaude,
            watchCodex: watchCodex,
            defaultLimit: UInt64(max(1_000, limit)),
            usageBasis: usageBasis,
            quotaWindowHours: windowHours,
            cooldownSecs: Double(max(0, cooldownSecs))
        )
    }

    private func syncActionHotkeys() {
        guard isLayoutFixerPlugin, enabled else {
            actionHotkeyManager.unregisterAll()
            actionHotkeyError = nil
            return
        }
        let binding = layoutFixerHotkey
        guard binding.enabled, binding.modifiers != 0 else {
            actionHotkeyManager.unregisterAll()
            actionHotkeyError = nil
            return
        }
        let failed = actionHotkeyManager.replaceBindings([
            (
                id: 1,
                binding: binding,
                handler: { [weak self] in
                    guard let self else { return }
                    if PluginBus.shared.tryIntercept(
                        capability: "text.transform.target",
                        action: "intercept"
                    ) {
                        return
                    }
                    self.textTransformService.captureSelectedText { [weak self] text in
                        self?.onDispatchEvent(.transformText(id: "fix_layout", text: text))
                    }
                }
            ),
        ])
        actionHotkeyError = failed.isEmpty ? nil : "Could not register shortcut (already in use by another app)."
    }

    private func persistConfig() {
        var toSave = values
        toSave["enabled"] = enabled
        runtime.writePluginConfig(id: id, config: toSave)
        if let appExtension {
            if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
                configPath = loaded.path
            }
            AppExtensionManager.mirrorConfig(tomlPath: configPath, manifest: appExtension)
        }
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `layout-fixer`.
private struct LayoutFixerShortcutsSection: View {
    let capability: GenericPureRustCapability

    var body: some View {
        let loc = AppLocale.effectiveLanguageCode()
        Section {
            ShortcutDisclosureGroup(title: loc == "th" ? "การแปลงข้อความ" : "Text Conversion") {
                ShortcutRecorderRow(
                    title: loc == "th" ? "แก้คำผิดลืมสลับภาษา" : "Fix Selected Text Layout",
                    infoText: loc == "th"
                        ? "คัดลอกข้อความที่เลือก แปลงแป้นพิมพ์ แล้ววางแทนที่ทันที"
                        : "Captures highlighted text, converts keyboard layout, and replaces it in place.",
                    binding: Binding(
                        get: { capability.layoutFixerHotkey },
                        set: { capability.layoutFixerHotkey = $0 }
                    ),
                    onClear: {
                        capability.layoutFixerHotkey = .unassigned
                    }
                )
            }

            if let error = capability.actionHotkeyErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Summary section contributed to the host `Shortcuts` tab when `superkey` is installed.
private struct SuperKeyShortcutsSection: View {
    @ObservedObject var controller: SuperKeyController
    let onEdit: () -> Void

    private var triggerDisplayName: String {
        switch controller.triggerKey {
        case "right_option": return "Right Option"
        case "right_command": return "Right Command"
        case "right_control": return "Right Control"
        case "left_control": return "Left Control"
        case "caps_lock": return "Caps Lock"
        default: return controller.triggerKey
        }
    }

    private var tapActionName: String {
        switch controller.tapAction {
        case "escape": return "Escape"
        case "caps_lock": return "Caps Lock"
        default: return "None"
        }
    }

    var body: some View {
        Section("Key Mapping") {
            SettingsCompactDetailRows(
                title: "Trigger & Chord",
                value: "\(triggerDisplayName) → \(controller.includeShift ? "⌃ ⌥ ⇧ ⌘" : "⌃ ⌥ ⌘")",
                caption: "Quick tap: \(tapActionName) (\(controller.tapTimeoutMs) ms)",
                primaryButtonTitle: "Edit…",
                onPrimaryAction: onEdit
            )
        }
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab when `clipboard` is installed.
private struct ClipboardShortcutsSection: View {
    @ObservedObject var controller: ClipboardController

    private var sequentialGroupEnabled: Binding<Bool> {
        Binding(
            get: { controller.fifoPasteHotkey.enabled || controller.fifoClearHotkey.enabled },
            set: { newValue in
                controller.fifoPasteHotkey.enabled = newValue
                controller.fifoClearHotkey.enabled = newValue
            }
        )
    }

    var body: some View {
        Section {
            ShortcutDisclosureGroup(title: "History & Popup") {
                ShortcutRecorderRow(
                    title: "History Popup",
                    infoText: "Opens the non-activating clipboard popup. Hold ⌘ inside the popup to drag, press ⌘↑↓, or click items to reorder. Press ⌘M to toggle FIFO/LIFO.",
                    binding: $controller.popupHotkey
                )
            }

            ShortcutDisclosureGroup(
                title: "Sequential Paste",
                groupToggle: sequentialGroupEnabled
            ) {
                ShortcutRecorderRow(
                    title: "Paste Next Item",
                    infoText: "Pastes the next queued item in FIFO or LIFO order. When Super Key uses Right Option (⌥), use Left Option (⌥) or re-record with Super Key.",
                    binding: $controller.fifoPasteHotkey
                )

                ShortcutRecorderRow(
                    title: "Clear Queue",
                    infoText: "Clears pending sequential paste badges without deleting saved clipboard history.",
                    binding: $controller.fifoClearHotkey
                )
            }

            if let error = controller.hotkeyRegistrationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Reset Clipboard shortcuts to their default bindings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") {
                    controller.popupHotkey = .popupDefault
                    controller.fifoPasteHotkey = .fifoPasteDefault
                    controller.fifoClearHotkey = .fifoClearDefault
                }
                .controlSize(.small)
            }
        } header: {
            Text("Clipboard").textCase(nil)
        } footer: {
            SettingsInlineDescription(text: "Click any keycap and press a new key combination. Press Esc to cancel.")
        }
    }
}
