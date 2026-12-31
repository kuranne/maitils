import AppKit
import ApplicationServices
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Native macOS host capability powering the pure-Rust `Menu Action` plugin (`kuranne/menu-action`).
///
/// Registers a customizable global hotkey (default `⌥M`, signature `'MTMA'`), drives the
/// non-activating floating menu bar search popup, and exposes menu click actions and
/// checked/enabled conditions to `kuranne/automation` over `PluginBus` (ABI v4).
@Observable
@MainActor
final class MenuActionCapability: HostPluginCapability {
    static let defaultSearchHotkey = HotkeyBindingDTO(
        keyCode: 46, // 'M'
        modifiers: 2, // ALT (Option)
        display: "⌥M",
        enabled: true
    )

    let id = "kuranne/menu-action"

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4D41) // 'MTMA'
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()
    private(set) var stateRevision: UInt64 = 0
    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var recentByBundleID: [String: [String]] = [:]
    private var lastAction: String = ""
    private var hotkeyErrorMessage: String?
    @ObservationIgnored private var popup: MenuActionPopupController!
    @ObservationIgnored private var cachedScanPID: pid_t = 0
    @ObservationIgnored private var cachedScanDate: Date = .distantPast
    @ObservationIgnored private var cachedScannedItems: [ScannedMenuItem] = []

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            if !newValue {
                popup.hide(restoreFocus: false)
                cachedScanPID = 0
                cachedScannedItems = []
            }
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var needsAttention: Bool {
        enabled && !AXIsProcessTrusted()
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var showDisabledItems: Bool {
        (values["show_disabled_items"] as? Bool) ?? false
    }

    var showRecentItems: Bool {
        (values["show_recent_items"] as? Bool) ?? true
    }

    var maxRecentItems: Int {
        min(20, max(1, (values["max_recent_items"] as? Int) ?? 5))
    }

    var allowUrlTriggers: Bool {
        (values["allow_url_triggers"] as? Bool) ?? false
    }

    var searchHotkey: HotkeyBindingDTO {
        get {
            guard let dict = values["search_hotkey"] as? [String: Any],
                  let keyCode = dict["key_code"] as? Int,
                  let modifiers = dict["modifiers"] as? Int,
                  let display = dict["display"] as? String else {
                return Self.defaultSearchHotkey
            }
            return HotkeyBindingDTO(
                keyCode: UInt16(keyCode),
                modifiers: UInt8(modifiers),
                display: display,
                enabled: (dict["enabled"] as? Bool) ?? true
            )
        }
        set {
            values["search_hotkey"] = [
                "key_code": Int(newValue.keyCode),
                "modifiers": Int(newValue.modifiers),
                "display": newValue.display,
                "enabled": newValue.enabled,
            ]
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var hotkeyError: String? { hotkeyErrorMessage }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                self.enabled = persistedEnabled
            }
            if let persistedRecent = loaded.config["recent_by_app"] as? [String: [String]] {
                self.recentByBundleID = persistedRecent
            }
        } else {
            persistConfig()
        }

        self.popup = MenuActionPopupController(
            includeDisabledProvider: { [weak self] in self?.showDisabledItems ?? false },
            showRecentProvider: { [weak self] in self?.showRecentItems ?? true },
            recentPathsProvider: { [weak self] bid in self?.recentByBundleID[bid] ?? [] },
            onRecordRecent: { [weak self] bid, path in self?.recordRecent(bundleID: bid, path: path) },
            onActionCompleted: { [weak self] note in
                self?.lastAction = note
                self?.notifyChanged()
            }
        )
        syncHotkeys()
    }

    func contextJSON() -> String {
        let dict: [String: Any] = [
            "enabled": enabled,
            "has_accessibility": AXIsProcessTrusted(),
            "show_disabled_items": showDisabledItems,
            "show_recent_items": showRecentItems,
            "max_recent_items": maxRecentItems,
            "allow_url_triggers": allowUrlTriggers,
            "last_action": lastAction,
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
                case ("show_disabled_items", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("show_recent_items", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("allow_url_triggers", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("max_recent_items", .int(let v)):
                    values[key] = min(20, max(1, v))
                    persistConfig()
                default:
                    break
                }
            case .capabilityAction(let action):
                switch action {
                case "request_accessibility":
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                    notifyChanged()
                case "open_accessibility_settings":
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                case "open_search":
                    popup.show()
                case "clear_recent":
                    recentByBundleID.removeAll()
                    values["recent_by_app"] = [String: [String]]()
                    persistConfig()
                    lastAction = "Cleared recent menu history"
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
                popup.hide(restoreFocus: false)
                recentByBundleID.removeAll()
                values = [
                    "enabled": enabled,
                    "show_disabled_items": false,
                    "show_recent_items": true,
                    "max_recent_items": 5,
                    "allow_url_triggers": false,
                    "search_hotkey": [
                        "key_code": Int(Self.defaultSearchHotkey.keyCode),
                        "modifiers": Int(Self.defaultSearchHotkey.modifiers),
                        "display": Self.defaultSearchHotkey.display,
                        "enabled": Self.defaultSearchHotkey.enabled,
                    ],
                    "recent_by_app": [String: [String]](),
                ]
                persistConfig()
                syncHotkeys()
                lastAction = "Reset settings to defaults"
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(MenuActionShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                enabled = persistedEnabled
                if !enabled {
                    popup.hide(restoreFocus: false)
                }
            }
            if let persistedRecent = loaded.config["recent_by_app"] as? [String: [String]] {
                recentByBundleID = persistedRecent
            }
            syncHotkeys()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {
        notifyChanged()
    }

    func shutdown() {
        hotkeyManager.unregisterAll()
        popup.hide(restoreFocus: false)
        cachedScanPID = 0
        cachedScannedItems = []
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "palette.provider", enabled, AXIsProcessTrusted() else { return nil }
        switch action {
        case "query":
            guard (payload["prefix"] as? String) == ">" else { return nil }
            let query = ((payload["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedPID = (payload["target_app_pid"] as? Int32) ?? 0
            let targetApp: NSRunningApplication?
            if requestedPID > 0, let found = NSRunningApplication(processIdentifier: requestedPID),
               found.bundleIdentifier != Bundle.main.bundleIdentifier {
                targetApp = found
            } else if let front = NSWorkspace.shared.frontmostApplication,
                      front.bundleIdentifier != Bundle.main.bundleIdentifier {
                targetApp = front
            } else {
                targetApp = nil
            }
            guard let app = targetApp else { return [[String: Any]]() }

            let now = Date()
            if cachedScanPID != app.processIdentifier || now.timeIntervalSince(cachedScanDate) > 2.0 {
                cachedScannedItems = AXMenuBarScanner.scan(app: app, includeDisabled: showDisabledItems)
                cachedScanPID = app.processIdentifier
                cachedScanDate = now
            }

            let matched: [ScannedMenuItem]
            if query.isEmpty {
                matched = Array(cachedScannedItems.prefix(15))
            } else {
                matched = cachedScannedItems
                    .compactMap { scanned -> (ScannedMenuItem, Int)? in
                        guard let score = AXMenuBarScanner.fuzzyScore(query: query, item: scanned.item) else {
                            return nil
                        }
                        return (scanned, score)
                    }
                    .sorted { $0.1 > $1.1 }
                    .prefix(15)
                    .map(\.0)
            }

            let appName = app.localizedName ?? "App"
            let results: [[String: Any]] = matched.map { scanned in
                var row: [String: Any] = [
                    "id": "menu:\(app.processIdentifier):\(scanned.item.id)",
                    "title": scanned.item.title,
                    "subtitle": "\(appName) · \(scanned.item.breadcrumb)",
                    "system_image": "menubar.rectangle",
                    "payload": [
                        "menu_path": scanned.item.id,
                        "pid": "\(app.processIdentifier)",
                    ],
                ]
                if !scanned.item.shortcutDisplay.isEmpty {
                    row["badge"] = scanned.item.shortcutDisplay
                }
                return row
            }
            return results

        case "execute":
            guard let menuPath = payload["menu_path"] as? String, !menuPath.isEmpty else {
                return false
            }
            let pidStr = (payload["pid"] as? String) ?? ""
            let pid = Int32(pidStr) ?? 0
            let app: NSRunningApplication?
            if pid > 0 {
                app = NSRunningApplication(processIdentifier: pid)
            } else {
                app = NSWorkspace.shared.frontmostApplication
            }
            guard let targetApp = app,
                  let found = AXMenuBarScanner.findMenuItem(in: targetApp, path: menuPath) else {
                return false
            }
            let ok = AXMenuBarScanner.performPress(found.element)
            if ok, let bundleID = targetApp.bundleIdentifier {
                recordRecent(bundleID: bundleID, path: found.item.id)
                lastAction = "Clicked \(found.item.title)"
                notifyChanged()
            }
            return ok

        default:
            return nil
        }
    }

    // MARK: - PluginBus Hooks (ABI v4)

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        guard enabled else {
            return .failure(PluginBridgeError("Menu Action is disabled"))
        }
        switch action {
        case "open_search":
            guard AXIsProcessTrusted() else {
                return .failure(PluginBridgeError("Accessibility permission required"))
            }
            popup.show()
            return .success("Opened Menu Search")

        case "click_menu_item":
            let targetAppRaw: String
            if case .string(let s) = params["target_app"] {
                targetAppRaw = s.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                targetAppRaw = ""
            }
            guard case .string(let rawPath) = params["menu_path"],
                  !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(PluginBridgeError("Missing 'menu_path' parameter"))
            }
            return performClick(targetAppRaw: targetAppRaw, menuPath: rawPath)

        default:
            return .failure(PluginBridgeError("Unsupported Menu Action '\(action)'"))
        }
    }

    func evaluateCondition(id condID: String, value: String) -> PluginJSONValueDTO? {
        guard enabled, AXIsProcessTrusted() else { return nil }
        guard condID == "kuranne/menu-action.menu.checked" || condID == "kuranne/menu-action.menu.enabled" else {
            return nil
        }

        let (targetAppRaw, menuPath) = Self.parseAppAndMenuPath(value)
        guard !menuPath.isEmpty, let app = resolveTargetApp(targetAppRaw) else {
            return .bool(false)
        }
        guard let found = AXMenuBarScanner.findMenuItem(in: app, path: menuPath) else {
            return .bool(false)
        }
        if condID == "kuranne/menu-action.menu.checked" {
            return .bool(found.item.isChecked)
        }
        return .bool(found.item.isEnabled)
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard enabled else { return false }
        guard bypassExternalGate || allowUrlTriggers else {
            lastAction = "URL trigger ignored (enable Allow URL Scheme Triggers in Menu Action)"
            notifyChanged()
            return false
        }

        switch action.lowercased() {
        case "search":
            guard AXIsProcessTrusted() else { return false }
            popup.show()
            return true
        case "click":
            let rawPath = args.joined(separator: "/").removingPercentEncoding ?? args.joined(separator: "/")
            let targetApp = query["app"] ?? ""
            guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            if case .success = performClick(targetAppRaw: targetApp, menuPath: rawPath) {
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: - Helpers

    private func performClick(targetAppRaw: String, menuPath: String) -> Result<String?, PluginBridgeError> {
        guard AXIsProcessTrusted() else {
            return .failure(PluginBridgeError("Accessibility permission required"))
        }
        guard let app = resolveTargetApp(targetAppRaw) else {
            return .failure(PluginBridgeError("Target app '\(targetAppRaw.isEmpty ? "frontmost" : targetAppRaw)' is not running"))
        }
        guard let match = AXMenuBarScanner.findMenuItem(in: app, path: menuPath) else {
            return .failure(PluginBridgeError("Menu item '\(menuPath)' not found in \(app.localizedName ?? "app")"))
        }
        guard match.item.isEnabled else {
            return .failure(PluginBridgeError("Menu item '\(match.item.id)' is disabled"))
        }
        let ok = AXMenuBarScanner.performPress(match.element)
        if ok {
            if let bid = app.bundleIdentifier {
                recordRecent(bundleID: bid, path: match.item.id)
            }
            lastAction = "Clicked \(match.item.id)"
            notifyChanged()
            return .success("Clicked '\(match.item.id)'")
        }
        return .failure(PluginBridgeError("Failed to press '\(match.item.id)'"))
    }

    private func resolveTargetApp(_ raw: String) -> NSRunningApplication? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                return front
            }
            return nil
        }
        return NSWorkspace.shared.runningApplications.first { app in
            if let bid = app.bundleIdentifier, bid.caseInsensitiveCompare(trimmed) == .orderedSame {
                return true
            }
            if let name = app.localizedName, name.caseInsensitiveCompare(trimmed) == .orderedSame {
                return true
            }
            return false
        }
    }

    private static func parseAppAndMenuPath(_ raw: String) -> (app: String, path: String) {
        let parts = raw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            return (
                String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines),
                String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return ("", raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func recordRecent(bundleID: String, path: String) {
        var list = recentByBundleID[bundleID] ?? []
        list.removeAll { $0 == path }
        list.insert(path, at: 0)
        if list.count > maxRecentItems {
            list = Array(list.prefix(maxRecentItems))
        }
        recentByBundleID[bundleID] = list
        values["recent_by_app"] = recentByBundleID
        persistConfig()
    }

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }
        let binding = searchHotkey
        guard binding.enabled, binding.modifiers != 0 else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }
        let failed = hotkeyManager.replaceBindings([
            (
                id: 1,
                binding: binding,
                handler: { [weak self] in
                    self?.popup.toggle()
                }
            )
        ])
        if failed.isEmpty {
            hotkeyErrorMessage = nil
        } else {
            hotkeyErrorMessage = "Could not register Menu Action shortcut \(binding.display) (already in use)."
        }
    }

    private func persistConfig() {
        values["enabled"] = enabled
        runtime.writePluginConfig(id: id, config: values)
        if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
        }
    }

    private func notifyChanged() {
        stateRevision &+= 1
        subject.send()
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/menu-action`.
private struct MenuActionShortcutsSection: View {
    let capability: MenuActionCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(
                title: isTH ? "Menu Action" : "Menu Action"
            ) {
                ShortcutRecorderRow(
                    title: isTH ? "เปิด Popup ค้นหาเมนู" : "Open Menu Search",
                    infoText: isTH
                        ? "เปิดหน้าต่างลอยเพื่อค้นหาและกดคำสั่งบน Menu Bar ของแอพที่ใช้งานอยู่"
                        : "Opens the floating popup to search and trigger menu bar commands in the frontmost app.",
                    binding: Binding(
                        get: { capability.searchHotkey },
                        set: { capability.searchHotkey = $0 }
                    ),
                    onClear: {
                        capability.searchHotkey = MenuActionCapability.defaultSearchHotkey
                    }
                )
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
