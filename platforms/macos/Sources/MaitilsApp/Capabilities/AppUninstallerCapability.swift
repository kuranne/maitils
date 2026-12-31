import AppKit
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Native macOS host capability powering the pure-Rust `App Uninstaller` plugin (`kuranne/app-uninstaller`).
///
/// Zero idle overhead when disabled: hotkeys and the optional `~/.Trash` watcher run only while enabled.
@Observable
@MainActor
final class AppUninstallerCapability: HostPluginCapability {
    static let defaultToggleHotkey = HotkeyBindingDTO(
        keyCode: 32, // 'U'
        modifiers: 3, // CMD (1) | ALT (2) = Option+Command
        display: "⌥⌘U",
        enabled: true
    )

    let id = "kuranne/app-uninstaller"

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_554E) // 'MTUN'
    @ObservationIgnored private let trashWatcher = AppUninstallerTrashWatcher()
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()
    @ObservationIgnored private var windowController: AppUninstallerWindowController?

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
                windowController?.closeAndTearDown()
                windowController = nil
            }
            persistConfig()
            syncHotkeys()
            syncTrashWatcher()
            notifyChanged()
        }
    }

    var needsAttention: Bool {
        enabled && watchTrash && trashWatcher.needsFullDiskAccess
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var defaultScanDepth: UninstallerScanDepth {
        UninstallerScanDepth(rawValue: (values["default_scan_depth"] as? String) ?? "moderate") ?? .moderate
    }

    var defaultDeleteMode: UninstallerDeleteMode {
        UninstallerDeleteMode(rawValue: (values["default_delete_mode"] as? String) ?? "trash") ?? .trash
    }

    var quitRunningApp: Bool {
        (values["quit_running_app"] as? Bool) ?? true
    }

    var flushCfprefsd: Bool {
        (values["flush_cfprefsd"] as? Bool) ?? true
    }

    var watchTrash: Bool {
        (values["watch_trash"] as? Bool) ?? false
    }

    var brewPathOverride: String {
        (values["brew_path"] as? String) ?? ""
    }

    var protectedApps: [String] {
        (values["protected_apps"] as? [String]) ?? []
    }

    var allowUrlTriggers: Bool {
        (values["allow_url_triggers"] as? Bool) ?? false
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

    var resolvedBrewPath: String? {
        AppUninstallerScanner.discoverBrewExecutable(overridePath: brewPathOverride)
    }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            self.enabled = (loaded.config["enabled"] as? Bool) ?? false
        } else {
            self.values = Self.defaultConfigValues(enabled: false)
            persistConfig()
        }

        trashWatcher.onAppTrashed = { [weak self] url in
            guard let self, self.enabled, self.watchTrash else { return }
            self.openWindow(tab: .uninstall, inspectAppURL: url)
        }

        syncHotkeys()
        syncTrashWatcher()
    }

    // MARK: - Rust Pure-Logic Bridge

    /// Invokes a custom Open Capability-ID envelope on `kuranne/app-uninstaller` and returns the
    /// raw JSON payload of the first returned `HostEffectEnvelope`.
    func callRustEnvelope(kind: String, payloadJSON: String) -> Data? {
        let env: [String: Any]
        if let rawData = payloadJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: rawData) {
            env = ["kind": kind, "payload": parsed]
        } else {
            env = ["kind": kind, "payload": [:]]
        }
        guard JSONSerialization.isValidJSONObject(env),
              let envData = try? JSONSerialization.data(withJSONObject: env),
              let envString = String(data: envData, encoding: .utf8) else {
            return nil
        }

        switch runtime.handlePluginEventJSON(id: id, contextJSON: contextJSON(), eventJSON: envString) {
        case .success(let effects):
            for effect in effects {
                if case .unknown(_, let payload) = effect {
                    return try? JSONEncoder().encode(payload)
                }
            }
            return nil
        case .failure:
            return nil
        }
    }

    func makeRustCaller() -> AppUninstallerScanner.RustEnvelopeCaller {
        { [weak self] kind, payloadJSON in
            await MainActor.run {
                self?.callRustEnvelope(kind: kind, payloadJSON: payloadJSON)
            }
        }
    }

    // MARK: - Window & Trash Watcher Coordination

    func openWindow(tab: UninstallerTab = .uninstall, inspectAppURL: URL? = nil) {
        let controller = windowController ?? AppUninstallerWindowController(capability: self)
        windowController = controller
        controller.show(tab: tab, inspectAppURL: inspectAppURL)
    }

    func suppressTrashWatcher(appBundleName: String) {
        trashWatcher.suppress(appBundleName: appBundleName)
    }

    func unsuppressTrashWatcher(appBundleName: String) {
        trashWatcher.unsuppress(appBundleName: appBundleName)
    }

    func emitTrigger(id triggerID: String, target: String? = nil) {
        if let target {
            PluginBus.shared.emitTrigger(id: triggerID, target: target)
        } else {
            PluginBus.shared.emitTrigger(id: triggerID)
        }
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - HostPluginCapability

    func contextJSON() -> String {
        let brew = resolvedBrewPath
        let dict: [String: Any] = [
            "enabled": enabled,
            "default_scan_depth": defaultScanDepth.rawValue,
            "default_delete_mode": defaultDeleteMode.rawValue,
            "quit_running_app": quitRunningApp,
            "flush_cfprefsd": flushCfprefsd,
            "watch_trash": watchTrash,
            "watch_trash_needs_fda": trashWatcher.needsFullDiskAccess,
            "brew_path": brewPathOverride,
            "brew_detected": brew != nil,
            "brew_status": brew ?? L10n.tr("Not detected"),
            "protected_apps": protectedApps,
            "allow_url_triggers": allowUrlTriggers,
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
                case ("quit_running_app", .bool(let v)),
                     ("flush_cfprefsd", .bool(let v)),
                     ("allow_url_triggers", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("watch_trash", .bool(let v)):
                    values[key] = v
                    persistConfig()
                    syncTrashWatcher()
                case ("default_scan_depth", .string(let v)),
                     ("default_delete_mode", .string(let v)),
                     ("brew_path", .string(let v)):
                    values[key] = v
                    persistConfig()
                default:
                    break
                }
            case .listAdd(let key, let val) where key == "protected_apps":
                var list = protectedApps
                if !list.contains(val) {
                    list.append(val)
                    values[key] = list
                    persistConfig()
                }
            case .listRemove(let key, let val) where key == "protected_apps":
                values[key] = protectedApps.filter { $0 != val }
                persistConfig()
            case .listReplace(let key, let oldVal, let newVal) where key == "protected_apps":
                values[key] = protectedApps.map { $0 == oldVal ? newVal : $0 }
                persistConfig()
            case .capabilityAction(let action):
                switch action {
                case "open_uninstaller":
                    openWindow(tab: .uninstall)
                case "open_orphans":
                    openWindow(tab: .orphans)
                case "open_fda":
                    Self.openFullDiskAccessSettings()
                case "reveal_config":
                    if !configPath.isEmpty {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
                    }
                case "open_config":
                    if !configPath.isEmpty {
                        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
                    }
                default:
                    break
                }
            case .resetDefaults:
                values = Self.defaultConfigValues(enabled: enabled)
                persistConfig()
                syncHotkeys()
                syncTrashWatcher()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(AppUninstallerShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            enabled = (loaded.config["enabled"] as? Bool) ?? enabled
            syncHotkeys()
            syncTrashWatcher()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {
        if enabled && watchTrash {
            syncTrashWatcher()
            notifyChanged()
        }
    }

    func shutdown() {
        trashWatcher.stop()
        hotkeyManager.unregisterAll()
        windowController?.closeAndTearDown()
        windowController = nil
    }

    // MARK: - PluginBus / Automation / URL

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "uninstaller.app" else { return nil }
        switch action {
        case "is_available":
            return enabled
        case "open":
            guard enabled else { return false }
            openWindow(tab: .uninstall)
            return true
        case "open_orphans":
            guard enabled else { return false }
            openWindow(tab: .orphans)
            return true
        case "inspect_app":
            guard enabled, let path = payload["app_path"] as? String, !path.isEmpty else { return false }
            let expanded = (path as NSString).expandingTildeInPath
            openWindow(tab: .uninstall, inspectAppURL: URL(fileURLWithPath: expanded))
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
        case "open_uninstaller":
            openWindow(tab: .uninstall)
            return .success("Opened App Uninstaller")
        case "open_orphans":
            openWindow(tab: .orphans)
            return .success("Opened Orphan Leftover Scanner")
        case "inspect_app":
            guard case .string(let path) = params["app_path"], !path.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'app_path'"))
            }
            let expanded = (path as NSString).expandingTildeInPath
            openWindow(tab: .uninstall, inspectAppURL: URL(fileURLWithPath: expanded))
            return .success("Inspecting \(URL(fileURLWithPath: expanded).lastPathComponent)")
        default:
            return .failure(PluginBridgeError("Unsupported App Uninstaller action '\(action)'"))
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
            openWindow(tab: .uninstall)
            return true
        case "orphans":
            openWindow(tab: .orphans)
            return true
        case "inspect":
            let rawPath = args.joined(separator: "/")
            guard !rawPath.isEmpty else { return false }
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            let expanded = (decoded as NSString).expandingTildeInPath
            openWindow(tab: .uninstall, inspectAppURL: URL(fileURLWithPath: expanded))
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
                self?.openWindow(tab: .uninstall)
            }))
        }
        let failed = hotkeyManager.replaceBindings(regs)
        hotkeyErrorMessage = failed.isEmpty
            ? nil
            : L10n.tr("Could not register global shortcut (it may be in use by another app).")
    }

    private func syncTrashWatcher() {
        if enabled && watchTrash {
            trashWatcher.start()
        } else {
            trashWatcher.stop()
        }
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
            "default_scan_depth": "moderate",
            "default_delete_mode": "trash",
            "quit_running_app": true,
            "flush_cfprefsd": true,
            "watch_trash": false,
            "brew_path": "",
            "protected_apps": [String](),
            "allow_url_triggers": false,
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

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/app-uninstaller`.
private struct AppUninstallerShortcutsSection: View {
    let capability: AppUninstallerCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(title: "App Uninstaller") {
                ShortcutRecorderRow(
                    title: isTH ? "เปิด App Uninstaller" : "Open App Uninstaller",
                    infoText: isTH
                        ? "เปิดหน้าต่าง Wizard ถอนการติดตั้งแอปและสแกนไฟล์ตกค้าง"
                        : "Opens the App Uninstaller Wizard and Orphan Leftover Scanner window.",
                    binding: Binding(
                        get: { capability.openHotkey },
                        set: { capability.openHotkey = $0 }
                    ),
                    onClear: { capability.openHotkey = AppUninstallerCapability.defaultToggleHotkey }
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
