import AppKit
import Combine
import Foundation
import MaitilsBridge
import SwiftUI

/// Native macOS host capability powering the pure-Rust `Menu Bar` plugin (`kuranne/menu-bar`).
///
/// Owns `MenuBarManager` (two `NSStatusItem`s removed immediately when disabled/uninstalled),
/// a customizable global hotkey (`'MTMB'`), and full ABI v4 `PluginBus` integration.
@MainActor
final class MenuBarCapability: HostPluginCapability, ObservableObject {
    let id = "kuranne/menu-bar"

    private let runtime: RustRuntime
    private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4D42) // 'MTMB'
    private let subject = PassthroughSubject<Void, Never>()
    private var manager: MenuBarManager!
    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var hotkeyErrorMessage: String?

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            persistConfig()
            syncManagerLifecycle()
            syncHotkeys()
            notifyChanged()
        }
    }

    var needsAttention: Bool {
        enabled && manager.dividerOutOfOrder
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var showOnHover: Bool { (values["show_on_hover"] as? Bool) ?? true }
    var hoverDelaySecs: Double {
        let raw = (values["hover_delay_secs"] as? Double)
            ?? (values["hover_delay_secs"] as? Int).map(Double.init)
            ?? 0.2
        return min(2.0, max(0.0, raw))
    }
    var showOnScroll: Bool { (values["show_on_scroll"] as? Bool) ?? true }
    var invertScrollDirection: Bool { (values["invert_scroll_direction"] as? Bool) ?? false }
    var iconStyle: String {
        let raw = (values["icon_style"] as? String)?.lowercased() ?? "chevron"
        return ["chevron", "dot", "line"].contains(raw) ? raw : "chevron"
    }
    var autoRehide: Bool { (values["auto_rehide"] as? Bool) ?? true }
    var autoRehideDelaySecs: Double {
        let raw = (values["auto_rehide_delay_secs"] as? Double)
            ?? (values["auto_rehide_delay_secs"] as? Int).map(Double.init)
            ?? 3.0
        return min(30.0, max(0.5, raw))
    }
    var rehideOnClickOutside: Bool { (values["rehide_on_click_outside"] as? Bool) ?? true }
    var allowUrlTriggers: Bool { (values["allow_url_triggers"] as? Bool) ?? false }

    var toggleHotkey: HotkeyBindingDTO {
        get {
            guard let dict = values["toggle_hotkey"] as? [String: Any],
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
        set {
            if newValue.modifiers == 0 {
                values.removeValue(forKey: "toggle_hotkey")
            } else {
                values["toggle_hotkey"] = [
                    "key_code": Int(newValue.keyCode),
                    "modifiers": Int(newValue.modifiers),
                    "display": newValue.display,
                    "enabled": newValue.enabled,
                ]
            }
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var hotkeyError: String? { hotkeyErrorMessage }

    private var currentSettings: MenuBarSettings {
        MenuBarSettings(
            showOnHover: showOnHover,
            hoverDelaySecs: hoverDelaySecs,
            showOnScroll: showOnScroll,
            invertScrollDirection: invertScrollDirection,
            iconStyle: iconStyle,
            autoRehide: autoRehide,
            autoRehideDelaySecs: autoRehideDelaySecs,
            rehideOnClickOutside: rehideOnClickOutside
        )
    }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        self.manager = MenuBarManager { [weak self] in
            self?.notifyChanged()
        }

        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                self.enabled = persistedEnabled
            }
        } else {
            persistConfig()
        }

        syncManagerLifecycle()
        syncHotkeys()
    }

    func contextJSON() -> String {
        let dict: [String: Any] = [
            "enabled": enabled,
            "is_hidden": manager.isHidden,
            "is_arrange_mode": manager.isArrangeMode,
            "divider_out_of_order": manager.dividerOutOfOrder,
            "show_on_hover": showOnHover,
            "hover_delay_secs": hoverDelaySecs,
            "show_on_scroll": showOnScroll,
            "invert_scroll_direction": invertScrollDirection,
            "icon_style": iconStyle,
            "auto_rehide": autoRehide,
            "auto_rehide_delay_secs": autoRehideDelaySecs,
            "rehide_on_click_outside": rehideOnClickOutside,
            "allow_url_triggers": allowUrlTriggers,
            "last_action": manager.lastAction,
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
                case ("show_on_hover", .bool(let v)),
                     ("show_on_scroll", .bool(let v)),
                     ("invert_scroll_direction", .bool(let v)),
                     ("auto_rehide", .bool(let v)),
                     ("rehide_on_click_outside", .bool(let v)),
                     ("allow_url_triggers", .bool(let v)):
                    values[key] = v
                    persistConfig()
                    manager.applySettings(currentSettings)
                case ("hover_delay_secs", .double(let v)):
                    values[key] = min(2.0, max(0.0, v))
                    persistConfig()
                    manager.applySettings(currentSettings)
                case ("auto_rehide_delay_secs", .double(let v)):
                    values[key] = min(30.0, max(0.5, v))
                    persistConfig()
                    manager.applySettings(currentSettings)
                case ("icon_style", .string(let v)):
                    values[key] = ["chevron", "dot", "line"].contains(v) ? v : "chevron"
                    persistConfig()
                    manager.applySettings(currentSettings)
                default:
                    break
                }
            case .capabilityAction(let action):
                switch action {
                case "toggle_visibility":
                    manager.toggle()
                case "toggle_arrange_mode":
                    manager.setArrangeMode(!manager.isArrangeMode)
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
                values = [
                    "enabled": enabled,
                    "show_on_hover": true,
                    "hover_delay_secs": 0.2,
                    "show_on_scroll": true,
                    "invert_scroll_direction": false,
                    "icon_style": "chevron",
                    "auto_rehide": true,
                    "auto_rehide_delay_secs": 3.0,
                    "rehide_on_click_outside": true,
                    "allow_url_triggers": false,
                ]
                persistConfig()
                manager.setArrangeMode(false)
                manager.applySettings(currentSettings)
                syncHotkeys()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(MenuBarShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                enabled = persistedEnabled
            }
            syncManagerLifecycle()
            manager.applySettings(currentSettings)
            syncHotkeys()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {
        notifyChanged()
    }

    func shutdown() {
        hotkeyManager.unregisterAll()
        manager.stop()
    }

    // MARK: - PluginBus Hooks (ABI v4)

    func evaluateCondition(id condID: String) -> PluginJSONValueDTO? {
        guard condID == "kuranne/menu-bar.state.hidden" else { return nil }
        return .bool(enabled && manager.isHidden)
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        guard enabled else {
            return .failure(PluginBridgeError("Menu Bar plugin is disabled"))
        }
        switch action {
        case "show":
            manager.show(reason: "Automation")
            return .success("Menu bar items shown")
        case "hide":
            manager.hide(reason: "Automation")
            return .success("Menu bar items hidden")
        case "toggle":
            manager.toggle()
            return .success(manager.isHidden ? "Menu bar items hidden" : "Menu bar items shown")
        default:
            return .failure(PluginBridgeError("Unsupported Menu Bar action '\(action)'"))
        }
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard enabled else { return false }
        guard bypassExternalGate || allowUrlTriggers else {
            notifyChanged()
            return false
        }
        switch action.lowercased() {
        case "show":
            manager.show(reason: "URL")
            return true
        case "hide":
            manager.hide(reason: "URL")
            return true
        case "toggle":
            manager.toggle()
            return true
        default:
            return false
        }
    }

    func applyOverride(id overrideID: String, value: String) -> String? {
        guard overrideID == "kuranne/menu-bar.visibility" else { return nil }
        manager.setWorkspaceOverride(value)
        return nil
    }

    // MARK: - Private Helpers

    private func syncManagerLifecycle() {
        if enabled {
            manager.start(settings: currentSettings)
        } else {
            manager.stop()
        }
    }

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }
        let binding = toggleHotkey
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
                    self?.manager.toggle()
                }
            )
        ])
        hotkeyErrorMessage = failed.isEmpty
            ? nil
            : "Could not register Menu Bar shortcut \(binding.display) (already in use)."
    }

    private func persistConfig() {
        values["enabled"] = enabled
        runtime.writePluginConfig(id: id, config: values)
        if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
        }
    }

    private func notifyChanged() {
        objectWillChange.send()
        subject.send()
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/menu-bar`.
private struct MenuBarShortcutsSection: View {
    @ObservedObject var capability: MenuBarCapability

    var body: some View {
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(title: "Menu Bar") {
                ShortcutRecorderRow(
                    title: isTH ? "สลับซ่อน/แสดงไอคอน Menu Bar" : "Toggle Hidden Menu Bar Items",
                    infoText: isTH
                        ? "สั่งซ่อนหรือแสดงไอคอนที่อยู่ทางซ้ายของเส้นคั่น '|' บน Menu Bar"
                        : "Shows or hides icons placed to the left of the '|' divider in the menu bar.",
                    binding: Binding(
                        get: { capability.toggleHotkey },
                        set: { capability.toggleHotkey = $0 }
                    ),
                    onClear: {
                        capability.toggleHotkey = .unassigned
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
