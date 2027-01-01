import AppKit
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Shared registry exposing the active `WorkspaceFlowCapability` solely for the Dock context menu.
@MainActor
final class WorkspaceFlowRegistry {
    static let shared = WorkspaceFlowRegistry()
    weak var active: WorkspaceFlowCapability?

    private init() {}

    func buildDockMenu() -> NSMenu? {
        active?.buildDockMenu()
    }
}

/// Strongly retained NSObject target bridging AppKit `NSMenuItem` actions into `WorkspaceFlowCapability`.
@MainActor
private final class WorkspaceFlowDockMenuTarget: NSObject {
    weak var capability: WorkspaceFlowCapability?

    init(capability: WorkspaceFlowCapability) {
        self.capability = capability
    }

    @objc func selectWorkspace(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        capability?.activateWorkspace(id: id, toggleIfActive: true)
    }

    @objc func selectDockProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        capability?.applyDockProfile(id: id)
    }

    @objc func restoreOriginalDock(_ sender: NSMenuItem) {
        capability?.restoreOriginalDock()
    }

    @objc func openSwitcher(_ sender: NSMenuItem) {
        capability?.showSwitcher()
    }
}

/// Host capability backing the pure-Rust `kuranne/workspace-flow` plugin.
@Observable
@MainActor
final class WorkspaceFlowCapability: HostPluginCapability {
    let id = "kuranne/workspace-flow"

    @ObservationIgnored private let runtime: RustRuntime
    let dockManager: DockManager
    let workspaceStore: WorkspaceStore
    @ObservationIgnored private let overlayController = OverlayListController()
    @ObservationIgnored private let dockToastController = DockToastController()
    @ObservationIgnored private lazy var dockMenuTarget = WorkspaceFlowDockMenuTarget(capability: self)
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4C57) // 'MTLW'
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()
    private(set) var stateRevision: UInt64 = 0
    private var config: [String: Any] = [:]
    @ObservationIgnored private var suppressConfigDidSet = false

    var switcherHotkey: HotkeyBindingDTO = .unassigned {
        didSet {
            guard oldValue != switcherHotkey else { return }
            persistHotkeys()
            syncHotkeys()
            notifyChanged()
        }
    }

    private var itemHotkeys: [String: HotkeyBindingDTO] = [:]
    private(set) var hotkeyErrorMessage: String?

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                dockToastController.hideImmediately()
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

    private(set) var activeDockProfile: String = ""
    private(set) var previousDockProfile: String = ""
    private var previousMenuBarAutohide: String = ""
    /// Bounded restore stacks (max 3 per override ID, drop oldest) for `snapshot_stack` plugin overrides.
    private var overrideStacks: [String: [String]] = [:]
    private var activeWorkspaceOverrides: [String: String] = [:]
    private(set) var activeWorkspaceID: String = ""
    private var activeWorkspaceLaunchedApps: [String] = []
    private var selectedDockProfile: String = ""
    private var newDockProfileName: String = ""
    private var selectedWorkspaceID: String = ""
    private var newWorkspaceName: String = ""
    private(set) var lastActionNote: String = "Idle"
    private(set) var statusIsWarning: Bool = false
    var showSwitchHud: Bool = true {
        didSet {
            guard !suppressConfigDidSet, oldValue != showSwitchHud else { return }
            persistConfig()
            notifyChanged()
        }
    }
    var allowShellHooks: Bool = false {
        didSet {
            guard !suppressConfigDidSet, oldValue != allowShellHooks else { return }
            persistConfig()
            notifyChanged()
        }
    }
    var allowUrlTriggers: Bool = false {
        didSet {
            guard !suppressConfigDidSet, oldValue != allowUrlTriggers else { return }
            persistConfig()
            notifyChanged()
        }
    }

    private func notifyChanged() {
        stateRevision &+= 1
        subject.send()
    }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        let configDir = runtime.getState()?.configDir ?? ""
        self.dockManager = DockManager(configDir: configDir)
        self.workspaceStore = WorkspaceStore(configDir: configDir)
        loadConfig()
        loadHotkeys()
        syncSelections()
        syncHotkeys()
        WorkspaceFlowRegistry.shared.active = self
    }

    func buildDockMenu() -> NSMenu? {
        guard isEnabled else { return nil }
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        let root = NSMenu(title: "Workspace Flow")
        root.autoenablesItems = false

        let wsMenu = NSMenu(title: "Workspace")
        wsMenu.autoenablesItems = false
        let wsIDs = workspaceStore.listIDs()
        if wsIDs.isEmpty {
            let empty = NSMenuItem(
                title: isTH ? "ยังไม่มี Workspace" : "No Workspaces",
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            wsMenu.addItem(empty)
        } else {
            for id in wsIDs {
                let ws = workspaceStore.load(id: id)
                let item = NSMenuItem(
                    title: ws?.name ?? id,
                    action: #selector(WorkspaceFlowDockMenuTarget.selectWorkspace(_:)),
                    keyEquivalent: ""
                )
                item.target = dockMenuTarget
                item.representedObject = id
                item.state = (activeWorkspaceID == id) ? .on : .off
                item.isEnabled = true
                wsMenu.addItem(item)
            }
        }
        let wsRootItem = NSMenuItem(title: "Workspace", action: nil, keyEquivalent: "")
        wsRootItem.submenu = wsMenu
        root.addItem(wsRootItem)

        let dockMenu = NSMenu(title: "Dock Profile")
        dockMenu.autoenablesItems = false
        let dockIDs = dockManager.listProfiles()
        if dockIDs.isEmpty {
            let empty = NSMenuItem(
                title: isTH ? "ยังไม่มี Dock Profile" : "No Dock Profiles",
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            dockMenu.addItem(empty)
        } else {
            for id in dockIDs {
                let item = NSMenuItem(
                    title: id,
                    action: #selector(WorkspaceFlowDockMenuTarget.selectDockProfile(_:)),
                    keyEquivalent: ""
                )
                item.target = dockMenuTarget
                item.representedObject = id
                item.state = (activeDockProfile == id) ? .on : .off
                item.isEnabled = true
                dockMenu.addItem(item)
            }
        }
        if dockManager.hasOriginalBackup {
            dockMenu.addItem(.separator())
            let restoreItem = NSMenuItem(
                title: isTH ? "คืนค่า Dock เดิม" : "Restore Original Dock",
                action: #selector(WorkspaceFlowDockMenuTarget.restoreOriginalDock(_:)),
                keyEquivalent: ""
            )
            restoreItem.target = dockMenuTarget
            restoreItem.isEnabled = true
            dockMenu.addItem(restoreItem)
        }
        let dockRootItem = NSMenuItem(title: "Dock Profile", action: nil, keyEquivalent: "")
        dockRootItem.submenu = dockMenu
        root.addItem(dockRootItem)

        root.addItem(.separator())
        let switcherItem = NSMenuItem(
            title: isTH ? "เปิด Switcher…" : "Open Switcher…",
            action: #selector(WorkspaceFlowDockMenuTarget.openSwitcher(_:)),
            keyEquivalent: ""
        )
        switcherItem.target = dockMenuTarget
        switcherItem.isEnabled = true
        root.addItem(switcherItem)

        return root
    }

    func listWorkspaceIDs() -> [String] { workspaceStore.listIDs() }
    func listDockProfileIDs() -> [String] { dockManager.listProfiles() }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "palette.widget" else { return nil }
        switch action {
        case "get_widgets":
            guard isEnabled else { return nil }
            let activeName = workspaceStore.load(id: activeWorkspaceID)?.name
                ?? (activeWorkspaceID.isEmpty ? "No Workspace" : activeWorkspaceID)
            let subtitle = activeDockProfile.isEmpty ? "Workspace Flow" : "Dock: \(activeDockProfile)"
            let widget: [String: Any] = [
                "kind": "maitils.widget.tile/1",
                "id": "kuranne/workspace-flow.widget",
                "plugin_id": id,
                "title": activeName,
                "subtitle": subtitle,
                "system_image": "rectangle.3.group",
                "tint": "blue",
                "payload": [
                    "buttons": [
                        [
                            "id": "open_switcher",
                            "label": "Switch…",
                            "system_image": "arrow.left.arrow.right",
                        ],
                        [
                            "id": "restore_dock",
                            "label": "Restore Dock",
                            "system_image": "arrow.uturn.backward",
                        ],
                    ],
                ],
            ]
            return [widget]
        case "invoke_widget_action":
            guard isEnabled, let actionID = payload["action_id"] as? String else { return false }
            switch actionID {
            case "open_switcher":
                showSwitcher()
                return true
            case "restore_dock":
                restoreOriginalDock()
                return true
            default:
                return false
            }
        default:
            return nil
        }
    }

    func shortcutWorkspaceEntities() -> [WorkspaceFlowEntity] {
        workspaceStore.listIDs().compactMap { id in
            guard let ws = workspaceStore.load(id: id) else { return nil }
            return WorkspaceFlowEntity(id: ws.id, name: ws.name, dockProfile: ws.dockProfile)
        }
    }

    func shortcutDockEntities() -> [DockProfileEntity] {
        dockManager.listProfiles().map { DockProfileEntity(id: $0) }
    }

    func itemHotkey(for key: String) -> HotkeyBindingDTO {
        itemHotkeys[key] ?? .unassigned
    }

    func setItemHotkey(_ binding: HotkeyBindingDTO, for key: String) {
        if binding.enabled && binding.modifiers != 0 {
            itemHotkeys[key] = binding
        } else {
            itemHotkeys.removeValue(forKey: key)
        }
        persistHotkeys()
        syncHotkeys()
        notifyChanged()
    }

    func showSwitcher() {
        guard isEnabled else { return }
        var items: [PluginUiOverlayItemDTO] = []

        for id in workspaceStore.listIDs() {
            let ws = workspaceStore.load(id: id)
            let isActive = (activeWorkspaceID == id)
            let subtitle: String?
            if let dock = ws?.dockProfile, !dock.isEmpty {
                subtitle = "Dock: \(dock)"
            } else {
                subtitle = "Workspace"
            }
            items.append(
                PluginUiOverlayItemDTO(
                    id: "workspace:\(id)",
                    title: ws?.name ?? id,
                    subtitle: subtitle,
                    badge: isActive ? "Active" : "Workspace",
                    systemImage: "rectangle.3.group"
                )
            )
        }

        for id in dockManager.listProfiles() {
            let isActive = (activeDockProfile == id)
            items.append(
                PluginUiOverlayItemDTO(
                    id: "dock:\(id)",
                    title: id,
                    subtitle: "Dock Profile",
                    badge: isActive ? "Active" : "Dock",
                    systemImage: "dock.rectangle"
                )
            )
        }

        if dockManager.hasOriginalBackup {
            items.append(
                PluginUiOverlayItemDTO(
                    id: "dock:restore",
                    title: "Restore Original Dock",
                    subtitle: "Revert to automatic backup",
                    badge: "Restore",
                    systemImage: "arrow.uturn.backward"
                )
            )
        }

        if items.isEmpty {
            items.append(
                PluginUiOverlayItemDTO(
                    id: "noop",
                    title: "No workspaces or Dock profiles yet",
                    subtitle: "Open Maitils → Workspace Flow to create one",
                    badge: nil,
                    systemImage: "plus.circle"
                )
            )
        }

        let list = PluginUiOverlayListDTO(
            title: "Workspace Flow",
            placeholder: "Switch workspace or Dock profile…",
            items: items
        )
        overlayController.show(list: list) { [weak self] selectedID in
            guard let self else { return }
            if selectedID.hasPrefix("workspace:") {
                let wsID = String(selectedID.dropFirst("workspace:".count))
                self.activateWorkspace(id: wsID, toggleIfActive: true)
            } else if selectedID == "dock:restore" {
                self.restoreOriginalDock()
            } else if selectedID.hasPrefix("dock:") {
                let dockID = String(selectedID.dropFirst("dock:".count))
                self.applyDockProfile(id: dockID)
            }
        }
    }

    func contextJSON() -> String {
        let dockProfiles = dockManager.listProfiles()
        let workspaces = workspaceStore.listIDs()
        let selectedWS = workspaceStore.load(id: selectedWorkspaceID)

        let dict: [String: Any] = [
            "enabled": isEnabled,
            "active_dock_profile": activeDockProfile.isEmpty ? "Original / Unmanaged" : activeDockProfile,
            "active_workspace": activeWorkspaceID.isEmpty ? "None" : activeWorkspaceID,
            "active_workspace_id": activeWorkspaceID,
            "last_action_note": lastActionNote,
            "status_is_warning": statusIsWarning,
            "has_original_backup": dockManager.hasOriginalBackup,
            "show_switch_hud": showSwitchHud,
            "allow_shell_hooks": allowShellHooks,
            "allow_url_triggers": allowUrlTriggers,
            "dock_profiles": dockProfiles,
            "selected_dock_profile": selectedDockProfile,
            "new_dock_profile_name": newDockProfileName,
            "workspaces": workspaces,
            "selected_workspace": selectedWorkspaceID,
            "new_workspace_name": newWorkspaceName,
            "workspace_dock_profile": selectedWS?.dockProfile ?? "",
            "workspace_toggle_mode": selectedWS?.toggleMode ?? true,
            "workspace_dark_mode": selectedWS?.environment.darkMode ?? "keep",
            "workspace_hide_desktop": selectedWS?.environment.hideDesktopIcons ?? "keep",
            "workspace_dock_autohide": selectedWS?.environment.dockAutohide ?? "keep",
            "workspace_menubar_autohide": selectedWS?.environment.menubarAutohide ?? "keep",
            "locale": AppLocale.effectiveLanguageCode(),
        ]
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)):
                    isEnabled = v
                case ("show_switch_hud", .bool(let v)):
                    showSwitchHud = v
                    persistConfig()
                case ("allow_shell_hooks", .bool(let v)):
                    allowShellHooks = v
                    persistConfig()
                case ("allow_url_triggers", .bool(let v)):
                    allowUrlTriggers = v
                    persistConfig()
                case ("new_dock_profile_name", .string(let v)):
                    newDockProfileName = v
                case ("selected_dock_profile", .string(let v)):
                    selectedDockProfile = v
                case ("new_workspace_name", .string(let v)):
                    newWorkspaceName = v
                case ("selected_workspace", .string(let v)):
                    selectedWorkspaceID = v
                case ("workspace_dock_profile", .string(let v)):
                    updateSelectedWorkspace { $0.dockProfile = v }
                case ("workspace_toggle_mode", .bool(let v)):
                    updateSelectedWorkspace { $0.toggleMode = v }
                case ("workspace_dark_mode", .string(let v)):
                    updateSelectedWorkspace { $0.environment.darkMode = v }
                    liveApplyActiveWorkspaceEnvironment(darkMode: v)
                case ("workspace_hide_desktop", .string(let v)):
                    updateSelectedWorkspace { $0.environment.hideDesktopIcons = v }
                    liveApplyActiveWorkspaceEnvironment(hideDesktopIcons: v)
                case ("workspace_dock_autohide", .string(let v)):
                    updateSelectedWorkspace { $0.environment.dockAutohide = v }
                    liveApplyActiveWorkspaceEnvironment(dockAutohide: v)
                case ("workspace_menubar_autohide", .string(let v)):
                    updateSelectedWorkspace { $0.environment.menubarAutohide = v }
                    liveApplyActiveWorkspaceEnvironment(menubarAutohide: v)
                default:
                    break
                }
            case .capabilityAction(let action):
                handleCapabilityAction(action)
            case .resetDefaults:
                newDockProfileName = ""
                newWorkspaceName = ""
                showSwitchHud = true
                allowShellHooks = false
                allowUrlTriggers = false
                persistConfig()
                statusIsWarning = false
                lastActionNote = "Reset UI fields"
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(WorkspaceFlowShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id)?.config,
           NSDictionary(dictionary: loaded).isEqual(to: config) {
            return
        }
        loadConfig()
        loadHotkeys()
        syncSelections()
        syncHotkeys()
        notifyChanged()
    }

    func refreshPermissionStatus() {
        syncSelections()
        syncHotkeys()
        notifyChanged()
    }

    func shutdown() {
        for spec in PluginBus.shared.allWorkspaceOverrides where spec.restoreMode == "temporary" {
            _ = PluginBus.shared.applyOverride(id: spec.id, value: spec.defaultValue)
        }
        hotkeyManager.unregisterAll()
        overlayController.hide()
        dockToastController.hideImmediately()
        if WorkspaceFlowRegistry.shared.active === self {
            WorkspaceFlowRegistry.shared.active = nil
        }
    }

    // MARK: - PluginBus Protocol Hooks

    func evaluateCondition(id conditionID: String) -> PluginJSONValueDTO? {
        if conditionID == "kuranne/workspace-flow.active" {
            return .string(activeWorkspaceID)
        }
        return nil
    }

    /// Handles canonical `maitils://kuranne/workspace-flow/<action>[/<arg>]` URL actions.
    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] {
        switch sourceKey {
        case "kuranne/workspace-flow.workspaces":
            return workspaceStore.listIDs().map { id in
                let name = workspaceStore.load(id: id)?.name ?? id
                return LocalizedOptionDTO(value: id, label: name)
            }
        case "kuranne/workspace-flow.dock_profiles":
            return dockManager.listProfiles().map { id in
                LocalizedOptionDTO(value: id, label: id)
            }
        default:
            return []
        }
    }

    var allowsExternalUrlTriggers: Bool { allowUrlTriggers }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        invokeAutomationAction(action: action, params: params, isExternalURL: false)
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO],
        isExternalURL: Bool
    ) -> Result<String?, PluginBridgeError> {
        guard isEnabled else {
            return .failure(PluginBridgeError("Workspace Flow is disabled"))
        }
        switch action {
        case "enter_workspace":
            guard case .string(let wsID) = params["workspace_id"], !wsID.isEmpty else {
                return .failure(PluginBridgeError("Missing 'workspace_id' parameter"))
            }
            activateWorkspace(
                id: wsID,
                toggleIfActive: false,
                allowShellHooksOverride: false,
                isExternalURL: isExternalURL
            )
            return .success("Entered workspace '\(wsID)'")
        case "toggle_workspace":
            guard case .string(let wsID) = params["workspace_id"], !wsID.isEmpty else {
                return .failure(PluginBridgeError("Missing 'workspace_id' parameter"))
            }
            activateWorkspace(
                id: wsID,
                toggleIfActive: true,
                allowShellHooksOverride: false,
                isExternalURL: isExternalURL
            )
            return .success("Toggled workspace '\(wsID)'")
        case "apply_dock":
            guard case .string(let dockID) = params["dock_profile"], !dockID.isEmpty else {
                return .failure(PluginBridgeError("Missing 'dock_profile' parameter"))
            }
            applyDockProfile(id: dockID)
            return .success("Applied Dock profile '\(dockID)'")
        case "restore_dock":
            restoreOriginalDock()
            return .success("Restored original Dock")
        default:
            return .failure(PluginBridgeError("Unsupported Workspace Flow action '\(action)'"))
        }
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard isEnabled else { return false }
        guard bypassExternalGate || allowUrlTriggers else {
            statusIsWarning = true
            lastActionNote = "URL trigger ignored (enable Allow URL Scheme Triggers in Workspace Flow settings)"
            notifyChanged()
            return false
        }

        switch action.lowercased() {
        case "enter":
            guard let wsID = args.first, !wsID.isEmpty else { return false }
            let isToggle = args.dropFirst().first?.lowercased() == "toggle"
            // Never execute shell hooks or escalate URL gates from external URL triggers.
            activateWorkspace(
                id: wsID,
                toggleIfActive: isToggle,
                allowShellHooksOverride: false,
                isExternalURL: !bypassExternalGate
            )
            return true
        case "toggle":
            guard let wsID = args.first, !wsID.isEmpty else { return false }
            activateWorkspace(
                id: wsID,
                toggleIfActive: true,
                allowShellHooksOverride: false,
                isExternalURL: !bypassExternalGate
            )
            return true
        case "dock":
            guard let dockID = args.first, !dockID.isEmpty else { return false }
            if dockID.lowercased() == "restore" {
                restoreOriginalDock()
            } else {
                applyDockProfile(id: dockID)
            }
            return true
        case "switcher":
            showSwitcher()
            return true
        default:
            return false
        }
    }

    private func applyPluginOverridesForSwitch(
        target: WorkspaceProfileDTO,
        previousOverrides: [String: String],
        isSameWorkspace: Bool
    ) -> [String] {
        var warnings: [String] = []
        var nextActive: [String: String] = [:]

        for spec in PluginBus.shared.allWorkspaceOverrides {
            let desired = target.pluginOverrides[spec.id] ?? spec.defaultValue
            if spec.restoreMode == "snapshot_stack" {
                if desired != spec.defaultValue {
                    if !isSameWorkspace, let current = PluginBus.shared.currentOverrideValue(id: spec.id) {
                        pushOverrideSnapshot(current, for: spec.id)
                    }
                    if let warn = PluginBus.shared.applyOverride(id: spec.id, value: desired) {
                        warnings.append(warn)
                    }
                    nextActive[spec.id] = desired
                } else if let prev = previousOverrides[spec.id], prev != spec.defaultValue {
                    if let restored = popOverrideSnapshot(for: spec.id),
                       let warn = PluginBus.shared.applyOverride(id: spec.id, value: restored) {
                        warnings.append(warn)
                    }
                }
            } else {
                if let warn = PluginBus.shared.applyOverride(id: spec.id, value: desired) {
                    warnings.append(warn)
                }
                if desired != spec.defaultValue {
                    nextActive[spec.id] = desired
                }
            }
        }

        activeWorkspaceOverrides = nextActive
        return warnings
    }

    private func restorePluginOverridesForClose(ws: WorkspaceProfileDTO) -> [String] {
        var warnings: [String] = []
        for spec in PluginBus.shared.allWorkspaceOverrides {
            if spec.restoreMode == "snapshot_stack" {
                let wasSet = (activeWorkspaceOverrides[spec.id] != nil)
                    || ((ws.pluginOverrides[spec.id] ?? spec.defaultValue) != spec.defaultValue)
                if wasSet,
                   let restored = popOverrideSnapshot(for: spec.id),
                   let warn = PluginBus.shared.applyOverride(id: spec.id, value: restored) {
                    warnings.append(warn)
                }
            } else {
                if let warn = PluginBus.shared.applyOverride(id: spec.id, value: spec.defaultValue) {
                    warnings.append(warn)
                }
            }
        }
        activeWorkspaceOverrides.removeAll()
        return warnings
    }

    private func syncHotkeys() {
        guard isEnabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }

        var registrations: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        if switcherHotkey.enabled && switcherHotkey.modifiers != 0 {
            registrations.append((
                id: 1,
                binding: switcherHotkey,
                handler: { [weak self] in
                    self?.showSwitcher()
                }
            ))
        }

        var nextID: UInt32 = 100
        for key in itemHotkeys.keys.sorted() {
            guard let binding = itemHotkeys[key], binding.enabled, binding.modifiers != 0 else { continue }
            if key.hasPrefix("workspace:") {
                let wsID = String(key.dropFirst("workspace:".count))
                registrations.append((
                    id: nextID,
                    binding: binding,
                    handler: { [weak self] in
                        self?.activateWorkspace(id: wsID, toggleIfActive: true)
                    }
                ))
            } else if key.hasPrefix("dock:") {
                let dockID = String(key.dropFirst("dock:".count))
                registrations.append((
                    id: nextID,
                    binding: binding,
                    handler: { [weak self] in
                        self?.applyDockProfile(id: dockID)
                    }
                ))
            }
            nextID += 1
        }

        let failed = hotkeyManager.replaceBindings(registrations)
        hotkeyErrorMessage = failed.isEmpty ? nil : "One or more shortcuts could not be registered (already in use)."
    }

    private func loadHotkeys() {
        if let raw = config["hotkeys_json"] as? String,
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: HotkeyBindingDTO].self, from: data) {
            switcherHotkey = decoded["switcher"] ?? .unassigned
            var items = decoded
            items.removeValue(forKey: "switcher")
            itemHotkeys = items
        } else {
            switcherHotkey = .unassigned
            itemHotkeys = [:]
        }
    }

    private func persistHotkeys() {
        var all = itemHotkeys
        if switcherHotkey.enabled && switcherHotkey.modifiers != 0 {
            all["switcher"] = switcherHotkey
        } else {
            all.removeValue(forKey: "switcher")
        }
        if let data = try? JSONEncoder().encode(all),
           let text = String(data: data, encoding: .utf8) {
            config["hotkeys_json"] = text
        }
        persistConfig()
    }

    private func presentSwitchToast(title: String, subtitle: String?, systemImage: String, tint: String) {
        guard showSwitchHud else { return }
        dockToastController.show(
            DockToastMessage(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage,
                tint: tint
            )
        )
    }

    nonisolated private func reportHookWarning(_ message: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.statusIsWarning = true
            self.lastActionNote = message
            self.notifyChanged()
        }
    }

    func applyDockProfile(id rawID: String) {
        guard isEnabled else { return }
        guard let slug = DockManager.sanitizeID(rawID) else { return }
        do {
            let outcome = try dockManager.applyProfile(id: slug)
            activeDockProfile = slug
            config["active_dock_profile"] = slug
            persistConfig()
            statusIsWarning = (outcome.warning != nil)
            lastActionNote = outcome.warning ?? "Applied Dock profile '\(slug)'"
            presentSwitchToast(title: slug, subtitle: "Dock Profile", systemImage: "dock.rectangle", tint: "indigo")
            PluginBus.shared.emitTrigger(id: "kuranne/workspace-flow.dock.switch", target: slug)
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    func restoreOriginalDock() {
        guard isEnabled else { return }
        do {
            let outcome = try dockManager.restoreOriginal()
            activeDockProfile = ""
            config["active_dock_profile"] = ""
            persistConfig()
            statusIsWarning = (outcome.warning != nil)
            lastActionNote = outcome.warning ?? "Restored original Dock"
            let isTH = AppLocale.effectiveLanguageCode() == "th"
            presentSwitchToast(
                title: isTH ? "Dock เดิมของระบบ" : "Original Dock",
                subtitle: isTH ? "คืนค่าแล้ว" : "Restored",
                systemImage: "arrow.uturn.backward",
                tint: "blue"
            )
            PluginBus.shared.emitTrigger(id: "kuranne/workspace-flow.dock.switch", target: "original")
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    /// Switches to `rawID`, or closes only the apps this workspace launched when toggled off.
    func activateWorkspace(
        id rawID: String,
        toggleIfActive: Bool,
        allowShellHooksOverride: Bool? = nil,
        isExternalURL: Bool = false
    ) {
        guard isEnabled else { return }
        let runHooks = isExternalURL ? false : (allowShellHooksOverride ?? allowShellHooks)
        guard let slug = DockManager.sanitizeID(rawID),
              let target = workspaceStore.load(id: slug) else {
            statusIsWarning = true
            lastActionNote = "Workspace '\(rawID)' not found."
            notifyChanged()
            return
        }

        if toggleIfActive && activeWorkspaceID == target.id && target.toggleMode {
            closeWorkspace(
                target,
                allowShellHooksOverride: allowShellHooksOverride,
                isExternalURL: isExternalURL
            )
            return
        }

        // Run previous workspace exit hooks before switching.
        var prevOverrides: [String: String] = activeWorkspaceOverrides
        var exitedWorkspaceInfo: (id: String, name: String)?
        if !activeWorkspaceID.isEmpty && activeWorkspaceID != target.id,
           let prev = workspaceStore.load(id: activeWorkspaceID) {
            if prevOverrides.isEmpty {
                prevOverrides = prev.pluginOverrides
            }
            exitedWorkspaceInfo = (prev.id, prev.name)
            WorkspaceRunner.openURLs(prev.onExitURLs, bypassExternalGate: !isExternalURL)
            WorkspaceRunner.runShellHooks(prev.onExitShell, allowed: runHooks) { [weak self] msg in
                self?.reportHookWarning(msg)
            }
        }

        var warnings: [String] = []
        WorkspaceRunner.quitAppsGently(target.quitApps)

        var dockRestarted = false
        if !target.dockProfile.isEmpty {
            do {
                if activeWorkspaceID != target.id {
                    previousDockProfile = activeDockProfile
                }
                let outcome = try dockManager.applyProfile(id: target.dockProfile, restartDock: true)
                if let dockWarn = outcome.warning {
                    warnings.append(dockWarn)
                }
                activeDockProfile = target.dockProfile
                dockRestarted = outcome.changed
            } catch {
                warnings.append(error.localizedDescription)
            }
        }

        if target.environment.menubarAutohide != "keep" && activeWorkspaceID != target.id {
            if activeWorkspaceID.isEmpty || previousMenuBarAutohide.isEmpty {
                previousMenuBarAutohide = WorkspaceRunner.currentMenuBarAutohide()
            }
        }

        warnings.append(
            contentsOf: WorkspaceRunner.applyEnvironment(
                darkMode: target.environment.darkMode,
                hideDesktopIcons: target.environment.hideDesktopIcons,
                dockAutohide: target.environment.dockAutohide,
                menubarAutohide: target.environment.menubarAutohide,
                dockAlreadyRestarted: dockRestarted
            )
        )

        let preExisting = WorkspaceRunner.runningAppKeys()
        let launchOutcome = WorkspaceRunner.launchApps(target.openApps, preExistingApps: preExisting)
        warnings.append(contentsOf: launchOutcome.warnings)

        if activeWorkspaceID == target.id {
            activeWorkspaceLaunchedApps = Array(Set(activeWorkspaceLaunchedApps + launchOutcome.launched)).sorted()
        } else {
            activeWorkspaceLaunchedApps = launchOutcome.launched
        }

        WorkspaceRunner.openURLs(target.openURLs, bypassExternalGate: !isExternalURL)
        if isExternalURL {
            if !target.openPaths.isEmpty {
                warnings.append("Skipped open_paths for external URL trigger")
            }
        } else {
            WorkspaceRunner.openPaths(target.openPaths)
        }
        WorkspaceRunner.openURLs(target.onEnterURLs, bypassExternalGate: !isExternalURL)
        WorkspaceRunner.runShellHooks(target.onEnterShell, allowed: runHooks) { [weak self] msg in
            self?.reportHookWarning(msg)
        }

        warnings.append(
            contentsOf: applyPluginOverridesForSwitch(
                target: target,
                previousOverrides: prevOverrides,
                isSameWorkspace: activeWorkspaceID == target.id
            )
        )

        activeWorkspaceID = target.id
        config["active_workspace"] = activeWorkspaceID
        config["active_dock_profile"] = activeDockProfile
        config["previous_dock_profile"] = previousDockProfile
        config["previous_menubar_autohide"] = previousMenuBarAutohide
        config["override_stacks"] = overrideStacks
        config["active_workspace_launched_apps"] = activeWorkspaceLaunchedApps
        persistConfig()

        if warnings.isEmpty {
            statusIsWarning = false
            lastActionNote = "Switched to workspace '\(target.name)'"
        } else {
            statusIsWarning = true
            lastActionNote = warnings.joined(separator: " · ")
        }

        let subtitle = target.dockProfile.isEmpty ? "Workspace" : "Workspace · Dock: \(target.dockProfile)"
        presentSwitchToast(title: target.name, subtitle: subtitle, systemImage: "rectangle.3.group", tint: "blue")
        if let exitedWorkspaceInfo {
            PluginBus.shared.emitTrigger(
                id: "kuranne/workspace-flow.exit",
                target: exitedWorkspaceInfo.id,
                targetNames: [exitedWorkspaceInfo.name],
                isExternalURL: isExternalURL
            )
        }
        PluginBus.shared.emitTrigger(
            id: "kuranne/workspace-flow.enter",
            target: target.id,
            targetNames: [target.name],
            isExternalURL: isExternalURL
        )
        notifyChanged()
    }

    private func closeWorkspace(
        _ ws: WorkspaceProfileDTO,
        allowShellHooksOverride: Bool? = nil,
        isExternalURL: Bool = false
    ) {
        let runHooks = isExternalURL ? false : (allowShellHooksOverride ?? allowShellHooks)
        var warnings: [String] = []
        WorkspaceRunner.openURLs(ws.onExitURLs, bypassExternalGate: !isExternalURL)
        WorkspaceRunner.runShellHooks(ws.onExitShell, allowed: runHooks) { [weak self] msg in
            self?.reportHookWarning(msg)
        }
        // Only quit apps that this workspace itself launched; preserve apps that were already running.
        WorkspaceRunner.quitAppsGently(activeWorkspaceLaunchedApps)

        if !ws.dockProfile.isEmpty {
            do {
                if !previousDockProfile.isEmpty
                    && previousDockProfile != ws.dockProfile
                    && dockManager.listProfiles().contains(previousDockProfile) {
                    let outcome = try dockManager.applyProfile(id: previousDockProfile, restartDock: true)
                    if let dockWarn = outcome.warning {
                        warnings.append(dockWarn)
                    }
                    activeDockProfile = previousDockProfile
                } else if dockManager.hasOriginalBackup {
                    let outcome = try dockManager.restoreOriginal(restartDock: true)
                    if let dockWarn = outcome.warning {
                        warnings.append(dockWarn)
                    }
                    activeDockProfile = ""
                }
            } catch {
                warnings.append(error.localizedDescription)
            }
        }

        if ws.environment.menubarAutohide != "keep" && !previousMenuBarAutohide.isEmpty {
            if let warn = WorkspaceRunner.applyMenuBarAutohide(previousMenuBarAutohide) {
                warnings.append(warn)
            }
        }

        warnings.append(contentsOf: restorePluginOverridesForClose(ws: ws))

        activeWorkspaceID = ""
        previousDockProfile = ""
        previousMenuBarAutohide = ""
        activeWorkspaceLaunchedApps = []
        config["active_workspace"] = ""
        config["active_dock_profile"] = activeDockProfile
        config["previous_dock_profile"] = ""
        config["previous_menubar_autohide"] = ""
        config["override_stacks"] = overrideStacks
        config["active_workspace_launched_apps"] = []
        persistConfig()

        if warnings.isEmpty {
            statusIsWarning = false
            lastActionNote = "Closed workspace '\(ws.name)'"
        } else {
            statusIsWarning = true
            lastActionNote = warnings.joined(separator: " · ")
        }

        let isTH = AppLocale.effectiveLanguageCode() == "th"
        presentSwitchToast(
            title: ws.name,
            subtitle: isTH ? "ปิด Workspace แล้ว" : "Workspace Closed",
            systemImage: "xmark.circle",
            tint: "orange"
        )
        PluginBus.shared.emitTrigger(
            id: "kuranne/workspace-flow.exit",
            target: ws.id,
            targetNames: [ws.name],
            isExternalURL: isExternalURL
        )
        notifyChanged()
    }

    private func liveApplyActiveWorkspaceEnvironment(
        darkMode: String = "keep",
        hideDesktopIcons: String = "keep",
        dockAutohide: String = "keep",
        menubarAutohide: String = "keep"
    ) {
        guard !selectedWorkspaceID.isEmpty, selectedWorkspaceID == activeWorkspaceID else { return }
        if menubarAutohide != "keep" && previousMenuBarAutohide.isEmpty {
            previousMenuBarAutohide = WorkspaceRunner.currentMenuBarAutohide()
            config["previous_menubar_autohide"] = previousMenuBarAutohide
            persistConfig()
        }
        let warnings = WorkspaceRunner.applyEnvironment(
            darkMode: darkMode,
            hideDesktopIcons: hideDesktopIcons,
            dockAutohide: dockAutohide,
            menubarAutohide: menubarAutohide,
            dockAlreadyRestarted: false
        )
        if warnings.isEmpty {
            statusIsWarning = false
            lastActionNote = "Applied setting to active workspace '\(selectedWorkspaceID)'"
        } else {
            statusIsWarning = true
            lastActionNote = warnings.joined(separator: " · ")
        }
    }

    private func liveApplyActiveWorkspaceOverride(
        spec: WorkspaceOverrideContributionDTO,
        from previousValue: String,
        to newValue: String
    ) -> String? {
        guard !selectedWorkspaceID.isEmpty, selectedWorkspaceID == activeWorkspaceID else { return nil }
        if spec.restoreMode == "snapshot_stack" {
            if newValue != spec.defaultValue {
                if previousValue == spec.defaultValue,
                   let current = PluginBus.shared.currentOverrideValue(id: spec.id) {
                    pushOverrideSnapshot(current, for: spec.id)
                    config["override_stacks"] = overrideStacks
                    persistConfig()
                }
                activeWorkspaceOverrides[spec.id] = newValue
                return PluginBus.shared.applyOverride(id: spec.id, value: newValue)
            } else if previousValue != spec.defaultValue,
                      let restored = popOverrideSnapshot(for: spec.id) {
                config["override_stacks"] = overrideStacks
                persistConfig()
                activeWorkspaceOverrides.removeValue(forKey: spec.id)
                return PluginBus.shared.applyOverride(id: spec.id, value: restored)
            }
            return nil
        } else {
            if newValue != spec.defaultValue {
                activeWorkspaceOverrides[spec.id] = newValue
            } else {
                activeWorkspaceOverrides.removeValue(forKey: spec.id)
            }
            return PluginBus.shared.applyOverride(id: spec.id, value: newValue)
        }
    }

    private func pushOverrideSnapshot(_ value: String, for overrideID: String) {
        var stack = overrideStacks[overrideID] ?? []
        stack.append(value)
        if stack.count > 3 {
            stack.removeFirst(stack.count - 3)
        }
        overrideStacks[overrideID] = stack
    }

    private func popOverrideSnapshot(for overrideID: String) -> String? {
        guard var stack = overrideStacks[overrideID], let last = stack.popLast() else {
            return nil
        }
        if stack.isEmpty {
            overrideStacks.removeValue(forKey: overrideID)
        } else {
            overrideStacks[overrideID] = stack
        }
        return last
    }

    func makeCustomSettingsView(
        openShortcuts: @escaping @MainActor () -> Void,
        toggleSummary: @escaping @MainActor () -> String?,
        onUninstall: @escaping @MainActor () -> Void
    ) -> AnyView? {
        AnyView(
            WorkspaceFlowSettingsView(
                capability: self,
                openShortcuts: openShortcuts,
                toggleSummary: toggleSummary,
                onUninstall: onUninstall
            )
        )
    }

    func listWorkspaces() -> [WorkspaceProfileDTO] {
        workspaceStore.listIDs().compactMap { workspaceStore.load(id: $0) }
    }

    func loadWorkspace(id: String) -> WorkspaceProfileDTO? {
        workspaceStore.load(id: id)
    }

    func dockProfileSummary(id: String) -> DockProfileSummary? {
        dockManager.summarizeProfile(id: id)
    }

    @discardableResult
    func createWorkspace(named rawName: String) -> String? {
        let displayName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slug = DockManager.sanitizeID(displayName) else {
            statusIsWarning = true
            lastActionNote = "Enter a valid workspace name."
            notifyChanged()
            return nil
        }
        let ws = WorkspaceProfileDTO(
            id: slug,
            name: displayName,
            dockProfile: selectedDockProfile,
            environment: WorkspaceEnvironmentDTO(
                menubarAutohide: WorkspaceRunner.currentMenuBarAutohide()
            )
        )
        do {
            try workspaceStore.save(ws)
            selectedWorkspaceID = slug
            statusIsWarning = false
            lastActionNote = "Created workspace '\(slug)'"
            notifyChanged()
            return slug
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
            notifyChanged()
            return nil
        }
    }

    @discardableResult
    func captureDockProfile(named rawName: String) -> String? {
        guard let slug = DockManager.sanitizeID(rawName) else {
            statusIsWarning = true
            lastActionNote = "Enter a valid profile name (letters, numbers, hyphens)."
            notifyChanged()
            return nil
        }
        if slug == DockManager.originalProfileID {
            statusIsWarning = true
            lastActionNote = "'original' is reserved for the automatic backup."
            notifyChanged()
            return nil
        }
        do {
            try dockManager.captureProfile(id: slug)
            selectedDockProfile = slug
            statusIsWarning = false
            lastActionNote = "Captured Dock profile '\(slug)'"
            notifyChanged()
            return slug
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
            notifyChanged()
            return nil
        }
    }

    func updateDockProfile(id: String) {
        guard !id.isEmpty else { return }
        do {
            try dockManager.captureProfile(id: id)
            statusIsWarning = false
            lastActionNote = "Updated Dock profile '\(id)'"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    func addSpacerToDock() {
        do {
            let warn = try dockManager.addSpacer()
            statusIsWarning = (warn != nil)
            lastActionNote = warn ?? "Added spacer tile to Dock"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    func deleteDockProfile(id: String) {
        guard !id.isEmpty else { return }
        do {
            try dockManager.deleteProfile(id: id)
            if activeDockProfile == id {
                activeDockProfile = ""
                config["active_dock_profile"] = ""
                persistConfig()
            }
            if previousDockProfile == id {
                previousDockProfile = ""
                config["previous_dock_profile"] = ""
                persistConfig()
            }
            syncSelections()
            statusIsWarning = false
            lastActionNote = "Deleted Dock profile '\(id)'"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    func updateWorkspace(id: String, mutate: (inout WorkspaceProfileDTO) -> Void) {
        guard !id.isEmpty, var ws = workspaceStore.load(id: id) else { return }
        selectedWorkspaceID = id
        let prevEnv = ws.environment
        let prevOverrides = ws.pluginOverrides
        mutate(&ws)
        do {
            try workspaceStore.save(ws)
            statusIsWarning = false
            lastActionNote = "Updated workspace '\(ws.id)'"
            if id == activeWorkspaceID {
                if ws.environment.darkMode != prevEnv.darkMode {
                    liveApplyActiveWorkspaceEnvironment(darkMode: ws.environment.darkMode)
                }
                if ws.environment.hideDesktopIcons != prevEnv.hideDesktopIcons {
                    liveApplyActiveWorkspaceEnvironment(hideDesktopIcons: ws.environment.hideDesktopIcons)
                }
                if ws.environment.dockAutohide != prevEnv.dockAutohide {
                    liveApplyActiveWorkspaceEnvironment(dockAutohide: ws.environment.dockAutohide)
                }
                if ws.environment.menubarAutohide != prevEnv.menubarAutohide {
                    liveApplyActiveWorkspaceEnvironment(menubarAutohide: ws.environment.menubarAutohide)
                }
                var overrideWarnings: [String] = []
                for spec in PluginBus.shared.allWorkspaceOverrides {
                    let prevVal = prevOverrides[spec.id] ?? spec.defaultValue
                    let nextVal = ws.pluginOverrides[spec.id] ?? spec.defaultValue
                    if nextVal != prevVal,
                       let warn = liveApplyActiveWorkspaceOverride(spec: spec, from: prevVal, to: nextVal) {
                        overrideWarnings.append(warn)
                    }
                }
                if !overrideWarnings.isEmpty {
                    statusIsWarning = true
                    lastActionNote = overrideWarnings.joined(separator: " · ")
                }
            }
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    func updateWorkspaceFromCurrent(id: String) {
        guard !id.isEmpty, var ws = workspaceStore.load(id: id) else { return }
        ws.environment = WorkspaceRunner.captureCurrentEnvironment()
        for spec in PluginBus.shared.allWorkspaceOverrides where spec.restoreMode == "snapshot_stack" {
            if let current = PluginBus.shared.currentOverrideValue(id: spec.id) {
                ws.pluginOverrides[spec.id] = current
            }
        }
        do {
            try workspaceStore.save(ws)
            statusIsWarning = false
            lastActionNote = "Updated '\(ws.id)' from current system settings"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    func closeActiveWorkspace() {
        guard !activeWorkspaceID.isEmpty, let ws = workspaceStore.load(id: activeWorkspaceID) else { return }
        closeWorkspace(ws)
        notifyChanged()
    }

    func deleteWorkspace(id: String) {
        guard !id.isEmpty else { return }
        do {
            try workspaceStore.delete(id: id)
            if activeWorkspaceID == id {
                activeWorkspaceID = ""
                activeWorkspaceLaunchedApps = []
                config["active_workspace"] = ""
                config["active_workspace_launched_apps"] = []
                persistConfig()
            }
            syncSelections()
            statusIsWarning = false
            lastActionNote = "Deleted workspace '\(id)'"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        notifyChanged()
    }

    @discardableResult
    func renameWorkspace(oldID: String, to newName: String) -> String? {
        guard !oldID.isEmpty else { return nil }
        do {
            let renamed = try workspaceStore.rename(oldID: oldID, to: newName)
            let newID = renamed.id
            if newID != oldID {
                if activeWorkspaceID == oldID {
                    activeWorkspaceID = newID
                    config["active_workspace"] = newID
                    persistConfig()
                }
                if let binding = itemHotkeys.removeValue(forKey: "workspace:\(oldID)") {
                    itemHotkeys["workspace:\(newID)"] = binding
                    persistHotkeys()
                    syncHotkeys()
                }
            }
            syncSelections()
            statusIsWarning = false
            lastActionNote = "Renamed workspace '\(oldID)' to '\(newID)'"
            notifyChanged()
            return newID
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
            notifyChanged()
            return nil
        }
    }

    @discardableResult
    func renameDockProfile(oldID: String, to newName: String) -> String? {
        guard !oldID.isEmpty else { return nil }
        do {
            let newID = try dockManager.renameProfile(oldID: oldID, to: newName)
            if newID != oldID {
                if activeDockProfile == oldID {
                    activeDockProfile = newID
                    config["active_dock_profile"] = newID
                    persistConfig()
                }
                for wsID in workspaceStore.listIDs() {
                    guard var ws = workspaceStore.load(id: wsID), ws.dockProfile == oldID else { continue }
                    ws.dockProfile = newID
                    try? workspaceStore.save(ws)
                }
                if let binding = itemHotkeys.removeValue(forKey: "dock:\(oldID)") {
                    itemHotkeys["dock:\(newID)"] = binding
                    persistHotkeys()
                    syncHotkeys()
                }
            }
            syncSelections()
            statusIsWarning = false
            lastActionNote = "Renamed Dock profile '\(oldID)' to '\(newID)'"
            notifyChanged()
            return newID
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
            notifyChanged()
            return nil
        }
    }

    func openWorkspaceTOML(id: String) {
        guard !id.isEmpty, let url = workspaceStore.fileURL(for: id) else { return }
        NSWorkspace.shared.open(url)
    }

    func revealWorkspacesDir() {
        try? FileManager.default.createDirectory(at: workspaceStore.workspacesDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(workspaceStore.workspacesDir)
    }

    func revealDockProfilesDir() {
        try? FileManager.default.createDirectory(at: dockManager.profilesDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dockManager.profilesDir)
    }

    func resetSettingsDefaults() {
        suppressConfigDidSet = true
        showSwitchHud = true
        allowShellHooks = false
        allowUrlTriggers = false
        suppressConfigDidSet = false
        persistConfig()
        statusIsWarning = false
        lastActionNote = "Reset settings to defaults"
        notifyChanged()
    }

    func pickAppBundleID() -> String? {
        NSApp.keyWindow?.makeFirstResponder(nil)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Bundle(url: url)?.bundleIdentifier ?? url.deletingPathExtension().lastPathComponent
    }

    private func updateSelectedWorkspace(_ mutate: (inout WorkspaceProfileDTO) -> Void) {
        guard !selectedWorkspaceID.isEmpty,
              var ws = workspaceStore.load(id: selectedWorkspaceID) else { return }
        mutate(&ws)
        do {
            try workspaceStore.save(ws)
            statusIsWarning = false
            lastActionNote = "Updated workspace '\(ws.id)'"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
    }

    private func handleCapabilityAction(_ action: String) {
        switch action {
        case "capture_dock_profile":
            guard let slug = DockManager.sanitizeID(newDockProfileName) else {
                statusIsWarning = true
                lastActionNote = "Enter a valid profile name (letters, numbers, hyphens)."
                return
            }
            if slug == DockManager.originalProfileID {
                statusIsWarning = true
                lastActionNote = "'original' is reserved for the automatic backup."
                return
            }
            do {
                try dockManager.captureProfile(id: slug)
                selectedDockProfile = slug
                newDockProfileName = ""
                statusIsWarning = false
                lastActionNote = "Captured Dock profile '\(slug)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "apply_dock_profile":
            applyDockProfile(id: selectedDockProfile)
        case "update_dock_profile":
            guard !selectedDockProfile.isEmpty else { return }
            do {
                try dockManager.captureProfile(id: selectedDockProfile)
                statusIsWarning = false
                lastActionNote = "Updated Dock profile '\(selectedDockProfile)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "delete_dock_profile":
            guard !selectedDockProfile.isEmpty else { return }
            do {
                let removed = selectedDockProfile
                try dockManager.deleteProfile(id: removed)
                if activeDockProfile == removed {
                    activeDockProfile = ""
                    config["active_dock_profile"] = ""
                    persistConfig()
                }
                if previousDockProfile == removed {
                    previousDockProfile = ""
                    config["previous_dock_profile"] = ""
                    persistConfig()
                }
                syncSelections()
                statusIsWarning = false
                lastActionNote = "Deleted Dock profile '\(removed)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "add_dock_spacer":
            do {
                let warn = try dockManager.addSpacer()
                statusIsWarning = (warn != nil)
                lastActionNote = warn ?? "Added spacer tile to Dock"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "restore_original_dock":
            restoreOriginalDock()
        case "create_workspace":
            let displayName = newWorkspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let slug = DockManager.sanitizeID(displayName) else {
                statusIsWarning = true
                lastActionNote = "Enter a valid workspace name."
                return
            }
            let ws = WorkspaceProfileDTO(
                id: slug,
                name: displayName,
                dockProfile: selectedDockProfile,
                environment: WorkspaceEnvironmentDTO(
                    menubarAutohide: WorkspaceRunner.currentMenuBarAutohide()
                )
            )
            do {
                try workspaceStore.save(ws)
                selectedWorkspaceID = slug
                newWorkspaceName = ""
                statusIsWarning = false
                lastActionNote = "Created workspace '\(slug)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "apply_workspace":
            activateWorkspace(id: selectedWorkspaceID, toggleIfActive: false)
        case "update_workspace_from_current":
            updateWorkspaceFromCurrent(id: selectedWorkspaceID)
        case "close_active_workspace":
            guard !activeWorkspaceID.isEmpty,
                  let ws = workspaceStore.load(id: activeWorkspaceID) else { return }
            closeWorkspace(ws)
        case "trigger_workspace":
            activateWorkspace(id: selectedWorkspaceID, toggleIfActive: true)
        case "open_workspace_toml":
            guard !selectedWorkspaceID.isEmpty,
                  let url = workspaceStore.fileURL(for: selectedWorkspaceID) else { return }
            NSWorkspace.shared.open(url)
        case "reveal_workspaces_dir":
            try? FileManager.default.createDirectory(at: workspaceStore.workspacesDir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(workspaceStore.workspacesDir)
        case "delete_workspace":
            guard !selectedWorkspaceID.isEmpty else { return }
            do {
                let removed = selectedWorkspaceID
                try workspaceStore.delete(id: removed)
                if activeWorkspaceID == removed {
                    activeWorkspaceID = ""
                    activeWorkspaceLaunchedApps = []
                    config["active_workspace"] = ""
                    config["active_workspace_launched_apps"] = []
                    persistConfig()
                }
                syncSelections()
                statusIsWarning = false
                lastActionNote = "Deleted workspace '\(removed)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        default:
            break
        }
    }

    private func syncSelections() {
        let profiles = dockManager.listProfiles()
        if selectedDockProfile.isEmpty || !profiles.contains(selectedDockProfile) {
            selectedDockProfile = profiles.first ?? ""
        }
        let workspaces = workspaceStore.listIDs()
        if selectedWorkspaceID.isEmpty || !workspaces.contains(selectedWorkspaceID) {
            selectedWorkspaceID = workspaces.first ?? ""
        }
    }

    private func loadConfig() {
        if let loaded = runtime.readPluginConfig(id: id)?.config {
            config = loaded
        } else {
            config = ["enabled": true]
        }
        suppressConfigDidSet = true
        isEnabled = (config["enabled"] as? Bool) ?? true
        showSwitchHud = (config["show_switch_hud"] as? Bool) ?? true
        allowShellHooks = (config["allow_shell_hooks"] as? Bool) ?? false
        allowUrlTriggers = (config["allow_url_triggers"] as? Bool) ?? false
        suppressConfigDidSet = false
        activeDockProfile = (config["active_dock_profile"] as? String) ?? ""
        previousDockProfile = (config["previous_dock_profile"] as? String) ?? ""
        previousMenuBarAutohide = (config["previous_menubar_autohide"] as? String) ?? ""
        if let rawStacks = config["override_stacks"] as? [String: [String]] {
            overrideStacks = rawStacks.mapValues { list in
                list.count > 3 ? Array(list.suffix(3)) : list
            }
        } else {
            overrideStacks = [:]
        }
        activeWorkspaceID = (config["active_workspace"] as? String) ?? ""
        activeWorkspaceLaunchedApps = (config["active_workspace_launched_apps"] as? [String]) ?? []
    }

    private func persistConfig() {
        config["enabled"] = isEnabled
        config["show_switch_hud"] = showSwitchHud
        config["allow_shell_hooks"] = allowShellHooks
        config["allow_url_triggers"] = allowUrlTriggers
        config["active_workspace_launched_apps"] = activeWorkspaceLaunchedApps
        runtime.writePluginConfig(id: id, config: config)
    }
}

/// Shortcuts tab contribution: main floating switcher hotkey plus a single collapsible dropdown
/// grouping per-Workspace and per-Dock Profile hotkeys to keep the UI compact.
private struct WorkspaceFlowShortcutsSection: View {
    let capability: WorkspaceFlowCapability

    var body: some View {
        let loc = AppLocale.effectiveLanguageCode()
        let workspaces = capability.listWorkspaceIDs()
        let dockProfiles = capability.listDockProfileIDs()

        Section {
            ShortcutRecorderRow(
                title: loc == "th" ? "ตัวสลับ Workspace & Dock" : "Workspace & Dock Switcher",
                infoText: loc == "th"
                    ? "เปิดหน้าต่างค้นหาลอยเพื่อสลับ Workspace, Dock Profile หรือคืนค่า Dock เดิม"
                    : "Opens a searchable floating switcher for Workspaces, Dock Profiles, and Restore Original Dock.",
                binding: Binding(
                    get: { capability.switcherHotkey },
                    set: { capability.switcherHotkey = $0 }
                ),
                onClear: {
                    capability.switcherHotkey = .unassigned
                }
            )

            ShortcutDisclosureGroup(
                title: loc == "th" ? "คีย์ลัดแยกตาม Workspace และ Dock" : "Workspace & Dock Shortcuts"
            ) {
                if workspaces.isEmpty && dockProfiles.isEmpty {
                    Text(loc == "th" ? "ยังไม่มี Workspace หรือ Dock Profile" : "No workspaces or Dock profiles saved yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }

                ForEach(workspaces.map { (key: "workspace:\($0)", id: $0) }, id: \.key) { entry in
                    let wsID = entry.id
                    let key = entry.key
                    ShortcutRecorderRow(
                        title: "Workspace · \(wsID)",
                        infoText: loc == "th"
                            ? "สลับหรือเปิดปิด Workspace '\(wsID)'"
                            : "Switches or toggles workspace '\(wsID)'.",
                        binding: Binding(
                            get: { capability.itemHotkey(for: key) },
                            set: { capability.setItemHotkey($0, for: key) }
                        ),
                        onClear: {
                            capability.setItemHotkey(.unassigned, for: key)
                        }
                    )
                }

                ForEach(dockProfiles.map { (key: "dock:\($0)", id: $0) }, id: \.key) { entry in
                    let dockID = entry.id
                    let key = entry.key
                    ShortcutRecorderRow(
                        title: "Dock · \(dockID)",
                        infoText: loc == "th"
                            ? "เปลี่ยน Dock เป็นโปรไฟล์ '\(dockID)'"
                            : "Applies Dock profile '\(dockID)'.",
                        binding: Binding(
                            get: { capability.itemHotkey(for: key) },
                            set: { capability.setItemHotkey($0, for: key) }
                        ),
                        onClear: {
                            capability.setItemHotkey(.unassigned, for: key)
                        }
                    )
                }
            }

            if let error = capability.hotkeyErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
