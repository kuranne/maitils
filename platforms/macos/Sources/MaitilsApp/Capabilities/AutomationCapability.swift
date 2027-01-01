import AppKit
import Combine
import Foundation
import IOKit.ps
import MaitilsBridge
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Weak global handle allowing `AppIntents` to reach the live `AutomationCapability`.
@MainActor
final class AutomationRegistry {
    static let shared = AutomationRegistry()
    weak var active: AutomationCapability?

    private init() {}
}

/// Built-in OS trigger and condition identifiers matching `maitils_core::automation`.
enum AutomationSystemIDs {
    static let mediaPlay = "system.media.play"
    static let mediaPause = "system.media.pause"
    static let appLaunch = "system.app.launch"
    static let appQuit = "system.app.quit"
    static let appFocus = "system.app.focus"
    static let powerAC = "system.power.ac"
    static let powerBattery = "system.power.battery"
    static let powerWake = "system.power.wake"
    static let manual = "system.manual"

    static let appRunning = "system.app.running"
    static let appFrontmost = "system.app.frontmost"
    static let mediaPlaying = "system.media.playing"
    static let browserDomain = "system.browser.domain"
    static let onACPower = "system.power.on_ac"
    static let appProperty = "system.app.property"
}

/// Native macOS host capability powering the sequential `Automation` plugin (`kuranne/automation`).
///
/// Zero idle overhead: `MediaRemoteAdapter`, `IOKit.ps`, OS observers, and plugin trigger
/// subscriptions are started strictly when at least one enabled rule references that event family.
@Observable
@MainActor
final class AutomationCapability: HostPluginCapability {
    let id = "kuranne/automation"

    private final class PowerCallbackBox: @unchecked Sendable {
        var handler: (@Sendable () -> Void)?
    }

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let browserProvider = AppleScriptBrowserTabProvider()
    @ObservationIgnored private let toastController = DockToastController()
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4C4D) // 'MTLM'
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()
    private(set) var stateRevision: UInt64 = 0
    private var configPath: String = ""

    private(set) var config: AutomationConfigDTO = AutomationConfigDTO()
    private(set) var isMediaStreamRunning: Bool = false
    private(set) var isPlayingNow: Bool = false
    private(set) var lastActionNote: String = "Idle"
    private(set) var statusIsWarning: Bool = false
    private(set) var hotkeyErrorMessage: String?
    private(set) var runningRuleIDs: Set<String> = []

    @ObservationIgnored private var lastPowerOnAC: Bool = true
    @ObservationIgnored private var lastMediaPlayingState: Bool?
    @ObservationIgnored private var mediaStreamProcess: Process?
    @ObservationIgnored private var mediaLineBuffer: String = ""
    @ObservationIgnored private var mediaRestartTask: Task<Void, Never>?
    @ObservationIgnored private var isShuttingDown = false

    @ObservationIgnored private var appObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private let powerCallbackBox = PowerCallbackBox()
    @ObservationIgnored private nonisolated(unsafe) var powerRunLoopSource: CFRunLoopSource?

    private var runningRuleTasks: [String: Task<Void, Never>] = [:]
    private var runningRuleTokens: [String: UUID] = [:]
    private var lastRuleFireMs: [String: UInt64] = [:]
    private var activeDispatchDepth: Int = 0
    private var triggerCancellable: AnyCancellable?
    private var persistTask: Task<Void, Never>?

    var isEnabled: Bool {
        get { config.enabled }
        set {
            guard config.enabled != newValue else { return }
            config.enabled = newValue
            if !newValue {
                cancelAllRunningTasks()
                toastController.hideImmediately()
            }
            persistConfig()
            reconfigureListeners()
            syncHotkeys()
            notifyChanged()
        }
    }

    var needsAttention: Bool {
        config.enabled && needsMediaListener && !mediaAdapterAvailable
    }

    var mediaAdapterAvailable: Bool {
        FileManager.default.fileExists(atPath: config.adapterScript)
            && FileManager.default.fileExists(atPath: config.adapterFramework)
    }

    var needsMediaListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && (
                rule.trigger == AutomationSystemIDs.mediaPlay
                    || rule.trigger == AutomationSystemIDs.mediaPause
                    || rule.conditions.contains { $0.kind == AutomationSystemIDs.mediaPlaying }
            )
        }
    }

    var needsAppListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && (
                rule.trigger == AutomationSystemIDs.appLaunch
                    || rule.trigger == AutomationSystemIDs.appQuit
                    || rule.trigger == AutomationSystemIDs.appFocus
            )
        }
    }

    var needsPowerListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && (
                rule.trigger == AutomationSystemIDs.powerAC
                    || rule.trigger == AutomationSystemIDs.powerBattery
                    || rule.conditions.contains { $0.kind == AutomationSystemIDs.onACPower }
            )
        }
    }

    var needsWakeListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && rule.trigger == AutomationSystemIDs.powerWake
        }
    }

    private var referencedPluginContributions: Set<String> {
        guard config.enabled else { return [] }
        var set: Set<String> = []
        for rule in config.rules where rule.enabled {
            if !rule.trigger.hasPrefix("system.") && !rule.trigger.isEmpty {
                set.insert(rule.trigger)
            }
            for cond in rule.conditions where !cond.kind.hasPrefix("system.") && !cond.kind.isEmpty {
                set.insert(cond.kind)
            }
        }
        return set
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var currentConfigPath: String { configPath }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        self.lastPowerOnAC = Self.readOnACPower()
        AutomationRegistry.shared.active = self
        loadInitialConfig()
        triggerCancellable = PluginBus.shared.triggerPublisher
            .sink { [weak self] event in
                self?.dispatchEvent(
                    AutomationEventDTO(
                        trigger: event.id,
                        target: event.target,
                        targetNames: event.targetNames
                    ),
                    isExternalURL: event.isExternalURL
                )
            }
        reconfigureListeners()
        syncHotkeys()
    }

    deinit {
        powerCallbackBox.handler = nil
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            powerRunLoopSource = nil
        }
    }

    func contextJSON() -> String {
        let dict: [String: Any] = [
            "enabled": config.enabled,
            "rule_count": config.rules.count,
            "is_media_stream_running": isMediaStreamRunning,
            "last_action_note": lastActionNote,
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
                if key == "enabled", case .bool(let v) = value {
                    isEnabled = v
                }
            case .resetDefaults:
                resetDefaults()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(AutomationShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func makeCustomSettingsView(
        openShortcuts: @escaping @MainActor () -> Void,
        toggleSummary: @escaping @MainActor () -> String?,
        onUninstall: @escaping @MainActor () -> Void
    ) -> AnyView? {
        AnyView(
            AutomationSettingsView(
                capability: self,
                openShortcuts: openShortcuts,
                toggleSummary: toggleSummary,
                onUninstall: onUninstall
            )
        )
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            if let decoded = decodeConfig(from: loaded.config) {
                if config.semanticallyEquals(decoded) {
                    return
                }
                config = decoded.reconcilingIDs(from: config)
                reconfigureListeners()
                syncHotkeys()
                statusIsWarning = false
                lastActionNote = "Reloaded automation.toml"
                notifyChanged()
            }
        }
    }

    func refreshPermissionStatus() {
        notifyChanged()
    }

    func shutdown() {
        if AutomationRegistry.shared.active === self {
            AutomationRegistry.shared.active = nil
        }
        flushPendingPersist()
        isShuttingDown = true
        hotkeyManager.unregisterAll()
        triggerCancellable?.cancel()
        triggerCancellable = nil
        cancelAllRunningTasks()
        toastController.hideImmediately()
        stopMediaStream()
        removeAppObservers()
        removeWakeObserver()
        PluginBus.shared.setTriggerInterest(subscriberID: id, triggerIDs: [])
        stopPowerMonitoring()
    }

    // MARK: - PluginBus Hooks (ABI v4)

    /// Returns saved automation rules for Apple Shortcuts / Spotlight entity pickers,
    /// prioritizing `system.manual` rules first, then enabled rules, then name order.
    func shortcutAutomationEntities() -> [AutomationRuleEntity] {
        config.rules
            .sorted { lhs, rhs in
                let lhsManual = lhs.trigger == AutomationSystemIDs.manual
                let rhsManual = rhs.trigger == AutomationSystemIDs.manual
                if lhsManual != rhsManual { return lhsManual }
                if lhs.enabled != rhs.enabled { return lhs.enabled }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .map { rule in
                AutomationRuleEntity(
                    id: rule.id,
                    name: rule.name,
                    isManualTrigger: rule.trigger == AutomationSystemIDs.manual,
                    isEnabled: rule.enabled
                )
            }
    }

    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] {
        guard sourceKey == "kuranne/automation.rules" else { return [] }
        return config.rules.map { LocalizedOptionDTO(value: $0.id, label: $0.name) }
    }

    var allowsExternalUrlTriggers: Bool { config.allowUrlTriggers }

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
        guard config.enabled else {
            return .failure(PluginBridgeError("Automation is disabled"))
        }
        guard action == "run_rule" else {
            return .failure(PluginBridgeError("Unsupported Automation action '\(action)'"))
        }
        guard case .string(let ruleID) = params["rule_id"], !ruleID.isEmpty else {
            return .failure(PluginBridgeError("Missing 'rule_id' parameter"))
        }
        guard config.rules.contains(where: { $0.id == ruleID }) else {
            return .failure(PluginBridgeError("Rule '\(ruleID)' not found"))
        }
        guard activeDispatchDepth < config.maxLoopDepth else {
            return .failure(PluginBridgeError("Loop guard stopped rule '\(ruleID)' (depth ≥ \(config.maxLoopDepth))"))
        }
        runRule(id: ruleID, ignoreCooldown: true, isExternalURL: isExternalURL)
        return .success("Started rule '\(ruleID)'")
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard config.enabled else { return false }
        guard bypassExternalGate || config.allowUrlTriggers else {
            statusIsWarning = true
            lastActionNote = "URL trigger ignored (enable Allow URL Triggers in Automation settings)"
            notifyChanged()
            return false
        }
        guard action.lowercased() == "run",
              let ruleID = args.first,
              !ruleID.isEmpty,
              config.rules.contains(where: { $0.id == ruleID }) else {
            return false
        }
        // Always treat URL-triggered rules as external so shell steps stay unconditionally blocked.
        runRule(id: ruleID, ignoreCooldown: false, isExternalURL: true)
        return true
    }

    // MARK: - Rule & Settings Mutation API

    @discardableResult
    func addRule(named rawName: String, trigger: String = AutomationSystemIDs.mediaPlay) -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = name.isEmpty ? "New Rule" : name
        let slugBase = RustRuntime.sanitizeWorkspaceID(finalName) ?? "rule"
        var candidate = slugBase
        var counter = 2
        while config.rules.contains(where: { $0.id == candidate }) {
            candidate = "\(slugBase)-\(counter)"
            counter += 1
        }
        let rule = AutomationRuleDTO(
            id: candidate,
            name: finalName,
            enabled: true,
            trigger: trigger,
            triggerTarget: trigger == AutomationSystemIDs.manual ? candidate : ""
        )
        config.rules.append(rule)
        persistConfig()
        reconfigureListeners()
        syncHotkeys()
        statusIsWarning = false
        lastActionNote = "Added rule '\(finalName)'"
        notifyChanged()
        return candidate
    }

    @discardableResult
    func duplicateRule(id ruleID: String) -> String? {
        guard let original = config.rules.first(where: { $0.id == ruleID }) else { return nil }
        var copy = original
        copy.name = "\(original.name) Copy"
        var candidate = "\(original.id)-copy"
        var counter = 2
        while config.rules.contains(where: { $0.id == candidate }) {
            candidate = "\(original.id)-copy-\(counter)"
            counter += 1
        }
        copy.id = candidate
        if copy.trigger == AutomationSystemIDs.manual {
            copy.triggerTarget = candidate
        }
        config.rules.append(copy)
        persistConfig()
        reconfigureListeners()
        syncHotkeys()
        statusIsWarning = false
        lastActionNote = "Duplicated '\(original.name)'"
        notifyChanged()
        return candidate
    }

    func deleteRule(id ruleID: String) {
        cancelTask(for: ruleID)
        config.rules.removeAll { $0.id == ruleID }
        config.ruleHotkeys.removeValue(forKey: ruleID)
        persistConfig()
        reconfigureListeners()
        syncHotkeys()
        statusIsWarning = false
        lastActionNote = "Deleted rule"
        notifyChanged()
    }

    func updateRule(id ruleID: String, debouncePersist: Bool = false, mutate: (inout AutomationRuleDTO) -> Void) {
        guard let idx = config.rules.firstIndex(where: { $0.id == ruleID }) else { return }
        mutate(&config.rules[idx])
        if debouncePersist {
            persistConfigDebounced()
        } else {
            persistConfig()
        }
        reconfigureListeners()
        syncHotkeys()
        notifyChanged()
    }

    func ruleHotkey(for ruleID: String) -> HotkeyBindingDTO {
        config.ruleHotkeys[ruleID] ?? .unassigned
    }

    func setRuleHotkey(_ binding: HotkeyBindingDTO, for ruleID: String) {
        if binding.enabled && binding.modifiers != 0 {
            config.ruleHotkeys[ruleID] = binding
        } else {
            config.ruleHotkeys.removeValue(forKey: ruleID)
        }
        persistConfig()
        syncHotkeys()
        notifyChanged()
    }

    func updateSettings(
        cooldownMs: Int? = nil,
        maxLoopDepth: Int? = nil,
        allowShellCommands: Bool? = nil,
        allowUrlTriggers: Bool? = nil,
        adapterScript: String? = nil,
        adapterFramework: String? = nil
    ) {
        if let cooldownMs { config.cooldownMs = min(10_000, max(0, cooldownMs)) }
        if let maxLoopDepth { config.maxLoopDepth = min(5, max(1, maxLoopDepth)) }
        if let allowShellCommands { config.allowShellCommands = allowShellCommands }
        if let allowUrlTriggers { config.allowUrlTriggers = allowUrlTriggers }
        if let adapterScript { config.adapterScript = adapterScript.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let adapterFramework { config.adapterFramework = adapterFramework.trimmingCharacters(in: .whitespacesAndNewlines) }
        persistConfig()
        reconfigureListeners()
        notifyChanged()
    }

    func resetDefaults() {
        cancelAllRunningTasks()
        config = AutomationConfigDTO(enabled: config.enabled)
        persistConfig()
        reconfigureListeners()
        syncHotkeys()
        statusIsWarning = false
        lastActionNote = "Reset settings to defaults"
        notifyChanged()
    }

    func stopRule(id ruleID: String) {
        cancelTask(for: ruleID)
        statusIsWarning = false
        lastActionNote = "Stopped rule '\(ruleID)'"
        notifyChanged()
    }

    func testRule(id ruleID: String) {
        runRule(id: ruleID, ignoreCooldown: true, isExternalURL: false)
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "palette.widget" else { return nil }
        switch action {
        case "get_widgets":
            guard isEnabled else { return nil }
            let quickRules = Array(config.rules.filter(\.enabled).prefix(4))
            if quickRules.isEmpty {
                return [[String: Any]]()
            }
            let buttons: [[String: Any]] = quickRules.map { rule in
                [
                    "id": "run_rule:\(rule.id)",
                    "label": rule.name,
                    "system_image": "play.fill",
                ]
            }
            let widget: [String: Any] = [
                "kind": "maitils.widget.action_strip/1",
                "id": "kuranne/automation.widget",
                "plugin_id": id,
                "title": "Automation",
                "subtitle": "\(quickRules.count) rules",
                "system_image": "bolt.horizontal.fill",
                "tint": "orange",
                "payload": ["buttons": buttons],
            ]
            return [widget]
        case "invoke_widget_action":
            guard isEnabled, let actionID = payload["action_id"] as? String else { return false }
            guard actionID.hasPrefix("run_rule:") else { return false }
            let ruleID = String(actionID.dropFirst("run_rule:".count))
            runRule(id: ruleID, ignoreCooldown: true, isExternalURL: false)
            return true
        default:
            return nil
        }
    }

    func runRule(id ruleID: String, ignoreCooldown: Bool, isExternalURL: Bool) {
        guard let rule = config.rules.first(where: { $0.id == ruleID }) else { return }
        if rule.matchMode == "expr",
           let err = RustRuntime.validateAutomationConditionExpr(rule.conditionExpr, conditionCount: rule.conditions.count) {
            statusIsWarning = true
            lastActionNote = "'\(rule.name)': \(err)"
            notifyChanged()
            return
        }
        guard activeDispatchDepth < config.maxLoopDepth else {
            statusIsWarning = true
            lastActionNote = "Loop guard stopped '\(rule.name)' (depth ≥ \(config.maxLoopDepth))"
            notifyChanged()
            return
        }

        let singleConfig = AutomationConfigDTO(
            enabled: true,
            cooldownMs: ignoreCooldown ? 0 : config.cooldownMs,
            maxLoopDepth: config.maxLoopDepth,
            allowShellCommands: config.allowShellCommands,
            allowUrlTriggers: config.allowUrlTriggers,
            adapterScript: config.adapterScript,
            adapterFramework: config.adapterFramework,
            ruleHotkeys: [:],
            rules: [AutomationRuleDTO(
                id: rule.id,
                name: rule.name,
                enabled: true,
                trigger: rule.trigger,
                triggerTarget: "",
                matchMode: rule.matchMode,
                conditionExpr: rule.conditionExpr,
                conditions: rule.conditions,
                stopOnError: rule.stopOnError,
                thenActions: rule.thenActions,
                elseActions: rule.elseActions
            )]
        )
        let event = AutomationEventDTO(trigger: rule.trigger, target: rule.id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ctx = await self.buildContext(
                for: singleConfig.rules,
                preferredBrowserBundleID: BrowserSupport.isSupportedBrowser(rule.triggerTarget) ? rule.triggerTarget : ""
            )
            let plans = RustRuntime.evaluateAutomation(config: singleConfig, event: event, context: ctx)
            guard !plans.isEmpty else {
                self.statusIsWarning = true
                self.lastActionNote = "'\(rule.name)': matched branch has no actions"
                self.notifyChanged()
                return
            }
            for plan in plans {
                self.executePlan(plan, ignoreCooldown: ignoreCooldown, isExternalURL: isExternalURL)
            }
        }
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

    func pickFileOrFolderPath() -> String? {
        NSApp.keyWindow?.makeFirstResponder(nil)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    func openConfigFile() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
    }

    func revealConfigInFinder() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
    }

    // MARK: - Persistence & Non-Destructive Legacy Migration

    private func loadInitialConfig() {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            if !loaded.config.isEmpty, let decoded = decodeConfig(from: loaded.config) {
                config = decoded
                return
            }
        }

        if let configDir = runtime.getState()?.configDir,
           !configDir.isEmpty,
           let migrated = RustRuntime.migrateLegacyAutomationConfig(configDir: configDir) {
            config = migrated
            statusIsWarning = false
            lastActionNote = "Migrated legacy rules into automation.toml"
            persistConfig()
            return
        }

        persistConfig()
    }

    private func decodeConfig(from dict: [String: Any]) -> AutomationConfigDTO? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else {
            return nil
        }
        return try? JSONDecoder().decode(AutomationConfigDTO.self, from: data)
    }

    private func persistConfigDebounced() {
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            self.persistTask = nil
            self.persistConfig()
        }
    }

    private func flushPendingPersist() {
        if persistTask != nil {
            persistTask?.cancel()
            persistTask = nil
            persistConfig()
        }
    }

    private func persistConfig() {
        persistTask?.cancel()
        persistTask = nil
        guard let data = try? JSONEncoder().encode(config),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        runtime.writePluginConfig(id: id, config: obj)
        if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
        }
    }

    private func notifyChanged() {
        stateRevision &+= 1
        subject.send()
    }

    // MARK: - Global Hotkeys for Manual Rules

    private func syncHotkeys() {
        guard config.enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }

        var registrations: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        var idToRuleName: [UInt32: String] = [:]
        var nextID: UInt32 = 1

        for rule in config.rules where rule.enabled {
            guard let binding = config.ruleHotkeys[rule.id],
                  binding.enabled,
                  binding.modifiers != 0 else {
                continue
            }
            let currentID = nextID
            nextID &+= 1
            let ruleID = rule.id
            idToRuleName[currentID] = rule.name
            registrations.append((
                id: currentID,
                binding: binding,
                handler: { [weak self] in
                    self?.runRule(id: ruleID, ignoreCooldown: false, isExternalURL: false)
                }
            ))
        }

        let failed = hotkeyManager.replaceBindings(registrations)
        if failed.isEmpty {
            hotkeyErrorMessage = nil
        } else {
            let names = failed.keys.sorted().compactMap { idToRuleName[$0] }
            hotkeyErrorMessage = "Could not register shortcut for: \(names.joined(separator: ", ")) (already in use)."
        }
    }

    // MARK: - Dynamic Event-Driven Listeners (Zero Idle Overhead)

    private func reconfigureListeners() {
        guard !isShuttingDown else { return }

        if needsMediaListener {
            if mediaStreamProcess == nil {
                startMediaStream()
            }
        } else {
            stopMediaStream()
        }

        if needsAppListener {
            installAppObserversIfNeeded()
        } else {
            removeAppObservers()
        }

        if needsPowerListener {
            startPowerMonitoringIfNeeded()
        } else {
            stopPowerMonitoring()
        }

        if needsWakeListener {
            installWakeObserverIfNeeded()
        } else {
            removeWakeObserver()
        }

        PluginBus.shared.setTriggerInterest(
            subscriberID: id,
            triggerIDs: referencedPluginContributions
        )
    }

    private func startMediaStream() {
        stopMediaStream()
        guard mediaAdapterAvailable else {
            statusIsWarning = true
            lastActionNote = "MediaRemoteAdapter not found at configured path"
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [
            config.adapterScript,
            config.adapterFramework,
            "stream",
            "--no-diff",
            "--debounce=100",
        ]

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.consumeMediaChunk(chunk)
            }
        }

        process.terminationHandler = { [weak self] terminated in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor [weak self] in
                guard let self, self.mediaStreamProcess === terminated else { return }
                self.mediaStreamProcess = nil
                self.isMediaStreamRunning = false
                guard !self.isShuttingDown, self.needsMediaListener else { return }
                self.mediaRestartTask?.cancel()
                self.mediaRestartTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let self, self.needsMediaListener else { return }
                    self.startMediaStream()
                }
            }
        }

        do {
            try process.run()
            mediaStreamProcess = process
            isMediaStreamRunning = true
        } catch {
            isMediaStreamRunning = false
            statusIsWarning = true
            lastActionNote = "Media stream error: \(error.localizedDescription)"
        }
    }

    private func stopMediaStream() {
        mediaRestartTask?.cancel()
        mediaRestartTask = nil
        mediaLineBuffer.removeAll(keepingCapacity: false)
        lastMediaPlayingState = nil
        if let proc = mediaStreamProcess {
            mediaStreamProcess = nil
            if proc.isRunning {
                proc.terminate()
            }
        }
        isMediaStreamRunning = false
    }

    private func consumeMediaChunk(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        mediaLineBuffer.append(text)
        while let newlineIndex = mediaLineBuffer.firstIndex(of: "\n") {
            let line = String(mediaLineBuffer[..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            mediaLineBuffer.removeSubrange(...newlineIndex)
            guard !line.isEmpty else { continue }
            handleMediaJSONLine(line)
        }
    }

    private func handleMediaJSONLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        let payload = (root["payload"] as? [String: Any]) ?? root
        guard !payload.isEmpty else {
            isPlayingNow = false
            if lastMediaPlayingState == true {
                lastMediaPlayingState = false
                dispatchEvent(AutomationEventDTO(trigger: AutomationSystemIDs.mediaPause), isExternalURL: false)
            }
            return
        }

        let playing: Bool
        if let b = payload["playing"] as? Bool {
            playing = b
        } else if let rate = payload["playbackRate"] as? Double {
            playing = rate > 0.0
        } else {
            playing = false
        }

        let bundleID = (payload["bundleIdentifier"] as? String)
            ?? (payload["parentApplicationBundleIdentifier"] as? String)
            ?? ""
        isPlayingNow = playing

        if lastMediaPlayingState == playing {
            return
        }
        let prev = lastMediaPlayingState
        lastMediaPlayingState = playing
        guard prev != nil || playing else { return }

        let trigger = playing ? AutomationSystemIDs.mediaPlay : AutomationSystemIDs.mediaPause
        var names: [String] = []
        if !bundleID.isEmpty,
           let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           let locName = app.localizedName {
            names.append(locName)
        }
        dispatchEvent(AutomationEventDTO(trigger: trigger, target: bundleID, targetNames: names), isExternalURL: false)
    }

    private func installAppObserversIfNeeded() {
        guard appObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let launch = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier ?? ""
            let name = app?.localizedName
            Task { @MainActor [weak self] in
                self?.dispatchEvent(AutomationEventDTO(trigger: AutomationSystemIDs.appLaunch, target: bundle, targetNames: name.map { [$0] } ?? []), isExternalURL: false)
            }
        }
        let quit = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier ?? ""
            let name = app?.localizedName
            Task { @MainActor [weak self] in
                self?.dispatchEvent(AutomationEventDTO(trigger: AutomationSystemIDs.appQuit, target: bundle, targetNames: name.map { [$0] } ?? []), isExternalURL: false)
            }
        }
        let focus = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier ?? ""
            let name = app?.localizedName
            Task { @MainActor [weak self] in
                self?.dispatchEvent(AutomationEventDTO(trigger: AutomationSystemIDs.appFocus, target: bundle, targetNames: name.map { [$0] } ?? []), isExternalURL: false)
            }
        }
        appObservers = [launch, quit, focus]
    }

    private func removeAppObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for obs in appObservers {
            center.removeObserver(obs)
        }
        appObservers.removeAll()
    }

    private func installWakeObserverIfNeeded() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dispatchEvent(AutomationEventDTO(trigger: AutomationSystemIDs.powerWake), isExternalURL: false)
            }
        }
    }

    private func removeWakeObserver() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func startPowerMonitoringIfNeeded() {
        guard powerRunLoopSource == nil else { return }
        lastPowerOnAC = Self.readOnACPower()
        powerCallbackBox.handler = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nowAC = Self.readOnACPower()
                guard nowAC != self.lastPowerOnAC else { return }
                self.lastPowerOnAC = nowAC
                self.dispatchEvent(AutomationEventDTO(trigger: nowAC ? AutomationSystemIDs.powerAC : AutomationSystemIDs.powerBattery), isExternalURL: false)
            }
        }
        let refcon = Unmanaged.passUnretained(powerCallbackBox).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let box = Unmanaged<PowerCallbackBox>.fromOpaque(context).takeUnretainedValue()
            box.handler?()
        }, refcon)?.takeRetainedValue() else {
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerRunLoopSource = source
    }

    private func stopPowerMonitoring() {
        powerCallbackBox.handler = nil
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            powerRunLoopSource = nil
        }
    }

    // MARK: - Event Dispatch, Lazy Context & Sequential Runner

    private func dispatchEvent(_ event: AutomationEventDTO, isExternalURL: Bool) {
        guard config.enabled, !isShuttingDown else { return }
        guard activeDispatchDepth < config.maxLoopDepth else {
            statusIsWarning = true
            lastActionNote = "Loop guard stopped '\(event.trigger)' (depth ≥ \(config.maxLoopDepth))"
            notifyChanged()
            return
        }

        let candidateRules = config.rules.filter { $0.enabled && $0.trigger == event.trigger }
        guard !candidateRules.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ctx = await self.buildContext(
                for: candidateRules,
                preferredBrowserBundleID: event.target
            )
            let plans = RustRuntime.evaluateAutomation(config: self.config, event: event, context: ctx)
            for plan in plans {
                self.executePlan(plan, ignoreCooldown: false, isExternalURL: isExternalURL)
            }
        }
    }

    private func buildContext(
        for candidateRules: [AutomationRuleDTO],
        preferredBrowserBundleID: String = ""
    ) async -> AutomationContextDTO {
        var runningApps: [String] = []
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier, !bid.isEmpty {
                runningApps.append(bid)
            }
            if let name = app.localizedName, !name.isEmpty {
                runningApps.append(name)
            }
        }
        let front = NSWorkspace.shared.frontmostApplication
        let frontBundle = front?.bundleIdentifier ?? ""
        let frontNames = front?.localizedName.map { [$0] } ?? []

        var browserDomain = ""
        let needsBrowser = candidateRules.contains { rule in
            rule.conditions.contains { $0.kind == AutomationSystemIDs.browserDomain }
        }
        if needsBrowser {
            var candidates: [String] = []
            func appendIfSupported(_ bid: String) {
                guard !bid.isEmpty,
                      BrowserSupport.isSupportedBrowser(bid),
                      !candidates.contains(bid) else {
                    return
                }
                candidates.append(bid)
            }
            appendIfSupported(preferredBrowserBundleID)
            appendIfSupported(frontBundle)
            for app in NSWorkspace.shared.runningApplications {
                if let bid = app.bundleIdentifier {
                    appendIfSupported(bid)
                }
            }
            for bid in candidates {
                if let urlStr = await browserProvider.activeTabURL(for: bid),
                   let host = BrowserSupport.extractHost(from: urlStr),
                   !host.isEmpty {
                    browserDomain = host
                    break
                }
            }
        }

        var appProperties: [String: String] = [:]
        var pluginConditions: [String: PluginJSONValueDTO] = [:]
        for rule in candidateRules {
            for cond in rule.conditions {
                if cond.kind == AutomationSystemIDs.appProperty {
                    let parts = cond.value.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count >= 2 else { continue }
                    let bundleID = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let propName = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !bundleID.isEmpty, !propName.isEmpty else { continue }
                    let key = "\(bundleID.lowercased())|\(propName.lowercased())"
                    if appProperties[key] == nil,
                       let value = await SdefInspector.shared.readProperty(bundleID: bundleID, propertyName: propName) {
                        appProperties[key] = value
                    }
                } else if !cond.kind.hasPrefix("system.") && !cond.kind.isEmpty {
                    let trimmedVal = cond.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = trimmedVal.isEmpty ? cond.kind : "\(cond.kind)::\(trimmedVal)"
                    if pluginConditions[key] == nil,
                       let value = PluginBus.shared.evaluateCondition(id: cond.kind, value: trimmedVal) {
                        pluginConditions[key] = value
                    }
                }
            }
        }

        return AutomationContextDTO(
            runningApps: runningApps,
            frontmostApp: frontBundle,
            frontmostNames: frontNames,
            mediaPlaying: isPlayingNow,
            browserDomain: browserDomain,
            onAcPower: Self.readOnACPower(),
            pluginConditions: pluginConditions,
            appProperties: appProperties
        )
    }

    private func executePlan(_ plan: AutomationPlanDTO, ignoreCooldown: Bool, isExternalURL: Bool) {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        if !ignoreCooldown && config.cooldownMs > 0,
           let lastMs = lastRuleFireMs[plan.ruleID],
           nowMs &- lastMs < UInt64(config.cooldownMs) {
            return
        }
        lastRuleFireMs[plan.ruleID] = nowMs

        // Re-triggering cancels the previous in-flight run of this rule.
        cancelTask(for: plan.ruleID)

        let runToken = UUID()
        runningRuleTokens[plan.ruleID] = runToken
        runningRuleIDs.insert(plan.ruleID)
        statusIsWarning = false
        lastActionNote = "Running '\(plan.ruleName)' (\(plan.branch.uppercased()), \(plan.steps.count) step\(plan.steps.count == 1 ? "" : "s"))"
        notifyChanged()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.runningRuleTokens[plan.ruleID] == runToken {
                    self.runningRuleTokens.removeValue(forKey: plan.ruleID)
                    self.runningRuleTasks.removeValue(forKey: plan.ruleID)
                    self.runningRuleIDs.remove(plan.ruleID)
                    self.notifyChanged()
                }
            }

            var warnings = 0
            for (idx, step) in plan.steps.enumerated() {
                if Task.isCancelled || self.isShuttingDown { return }
                let outcome = await self.executeStep(step, isExternalURL: isExternalURL)
                if Task.isCancelled || self.isShuttingDown { return }
                switch outcome {
                case .success(let note):
                    if let note, !note.isEmpty {
                        self.lastActionNote = "\(plan.ruleName) [\(idx + 1)/\(plan.steps.count)] → \(note)"
                    }
                case .failure(let error):
                    warnings += 1
                    self.statusIsWarning = true
                    self.lastActionNote = "\(plan.ruleName) [\(idx + 1)/\(plan.steps.count)] failed: \(error.message)"
                    self.notifyChanged()
                    if plan.stopOnError {
                        return
                    }
                }
            }

            if warnings == 0 {
                self.statusIsWarning = false
                self.lastActionNote = "Completed '\(plan.ruleName)' (\(plan.branch.uppercased()))"
            }
        }

        runningRuleTasks[plan.ruleID] = task
    }

    private func executeStep(_ step: AutomationStepDTO, isExternalURL: Bool) async -> Result<String?, PluginBridgeError> {
        switch step.kind {
        case "wait":
            let clamped = max(0.0, min(3600.0, step.seconds.isFinite ? step.seconds : 0.0))
            if clamped > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                } catch {
                    return .success(nil)
                }
            }
            return .success("Waited \(String(format: "%g", clamped))s")

        case "open_url":
            let trimmed = step.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
                return .failure(PluginBridgeError("Invalid URL '\(step.url)'"))
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "maitils" || scheme == "maitils-dev" {
                guard activeDispatchDepth < config.maxLoopDepth else {
                    return .failure(PluginBridgeError("Loop guard blocked \(trimmed)"))
                }
                activeDispatchDepth += 1
                defer { activeDispatchDepth -= 1 }
                if PluginBus.shared.dispatchURL(url, bypassExternalGate: !isExternalURL) {
                    return .success(trimmed)
                }
                return .failure(PluginBridgeError("Unhandled Maitils URL: \(trimmed)"))
            }
            if isExternalURL && !MaitilsSecurityValidators.isAllowedExternalWebURL(url) {
                return .failure(PluginBridgeError("Non-HTTP(S) URL '\(trimmed)' is blocked for external URL triggers"))
            }
            if NSWorkspace.shared.open(url) {
                return .success(trimmed)
            }
            return .failure(PluginBridgeError("Failed to open URL '\(trimmed)'"))

        case "plugin_action":
            guard !step.pluginID.isEmpty, !step.action.isEmpty else {
                return .failure(PluginBridgeError("Plugin action is incomplete"))
            }
            guard activeDispatchDepth < config.maxLoopDepth else {
                return .failure(PluginBridgeError("Loop guard blocked \(step.pluginID).\(step.action)"))
            }
            if isExternalURL && step.pluginID == id && step.action == "run_rule" {
                if case .string(let targetRule) = step.params["rule_id"],
                   config.rules.contains(where: { $0.id == targetRule }) {
                    activeDispatchDepth += 1
                    defer { activeDispatchDepth -= 1 }
                    runRule(id: targetRule, ignoreCooldown: true, isExternalURL: true)
                    return .success("Triggered '\(targetRule)' (external)")
                }
            }
            activeDispatchDepth += 1
            defer { activeDispatchDepth -= 1 }
            return PluginBus.shared.invokeAutomationAction(
                pluginID: step.pluginID,
                action: step.action,
                params: step.params,
                isExternalURL: isExternalURL
            )

        case "open_app":
            let raw = step.target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return .failure(PluginBridgeError("Empty app target")) }
            let appURL: URL?
            if raw.hasPrefix("/") || raw.hasPrefix("~") {
                appURL = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            } else if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) {
                appURL = byBundle
            } else {
                appURL = ["/Applications/\(raw).app", "/System/Applications/\(raw).app"]
                    .first { FileManager.default.fileExists(atPath: $0) }
                    .map { URL(fileURLWithPath: $0) }
            }
            guard let resolvedURL = appURL else {
                return .failure(PluginBridgeError("App not found: '\(raw)'"))
            }
            do {
                _ = try await NSWorkspace.shared.openApplication(at: resolvedURL, configuration: NSWorkspace.OpenConfiguration())
                return .success("Opened \(resolvedURL.deletingPathExtension().lastPathComponent)")
            } catch {
                return .failure(PluginBridgeError(error.localizedDescription))
            }

        case "quit_app":
            let raw = step.target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return .failure(PluginBridgeError("Empty app target")) }
            let matches = NSWorkspace.shared.runningApplications.filter { app in
                if let bid = app.bundleIdentifier, bid.caseInsensitiveCompare(raw) == .orderedSame {
                    return true
                }
                if let name = app.localizedName, name.caseInsensitiveCompare(raw) == .orderedSame {
                    return true
                }
                return false
            }
            guard !matches.isEmpty else {
                return .success("\(raw) not running")
            }
            for app in matches {
                app.terminate()
            }
            return .success("Quit \(raw)")

        case "open_path":
            if isExternalURL {
                return .failure(PluginBridgeError("Opening local paths is blocked for external URL triggers"))
            }
            let raw = step.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return .failure(PluginBridgeError("Empty path")) }
            let expanded = (raw as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                return .failure(PluginBridgeError("Path not found: '\(raw)'"))
            }
            if NSWorkspace.shared.open(URL(fileURLWithPath: expanded)) {
                return .success(expanded)
            }
            return .failure(PluginBridgeError("Failed to open '\(raw)'"))

        case "run_shortcut":
            if isExternalURL {
                return .failure(PluginBridgeError("Shortcuts are blocked for external URL triggers"))
            }
            let shortcutName = step.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !shortcutName.isEmpty else { return .failure(PluginBridgeError("Empty Shortcut name")) }
            let res = await ProcessRunner.runAsync(
                "/usr/bin/shortcuts",
                arguments: ["run", shortcutName],
                stdin: step.input.isEmpty ? nil : step.input
            )
            if res.succeeded {
                return .success("Shortcut '\(shortcutName)'")
            }
            return .failure(PluginBridgeError(res.stderr.isEmpty ? "Shortcut exited with code \(res.exitCode)" : res.stderr))

        case "notify":
            let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalTitle = title.isEmpty ? "Automation" : title
            let subtitle = step.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let sound = step.sound.trimmingCharacters(in: .whitespacesAndNewlines)
            let pos: DockToastPosition = (step.position == "notch") ? .notch : .dock
            toastController.show(
                DockToastMessage(
                    title: finalTitle,
                    subtitle: subtitle.isEmpty ? nil : subtitle,
                    systemImage: "gearshape.2",
                    tint: "orange",
                    position: pos,
                    sound: sound.isEmpty ? nil : sound,
                    focusApp: nil
                ),
                duration: 2.5
            )
            return .success("Notified '\(finalTitle)'")

        case "app_command":
            if isExternalURL {
                return .failure(PluginBridgeError("App scripting commands are blocked for external URL triggers"))
            }
            if step.operation == "set_property" {
                return await SdefInspector.shared.setProperty(
                    bundleID: step.bundleID,
                    propertyName: step.name,
                    value: step.directValue
                )
            }
            return await SdefInspector.shared.executeCommand(
                bundleID: step.bundleID,
                commandName: step.name,
                directValue: step.directValue,
                params: step.params
            )

        case "shell":
            if isExternalURL {
                return .failure(PluginBridgeError("Shell commands are blocked for external URL triggers"))
            }
            guard config.allowShellCommands else {
                return .failure(PluginBridgeError("Shell commands are disabled in Automation settings"))
            }
            let cmd = step.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return .failure(PluginBridgeError("Empty shell command")) }
            let res = await ProcessRunner.runAsync("/bin/zsh", arguments: ["-lc", cmd])
            if res.succeeded {
                return .success("Shell exited 0")
            }
            return .failure(PluginBridgeError(res.stderr.isEmpty ? "Shell exited with code \(res.exitCode)" : res.stderr))

        default:
            return .failure(PluginBridgeError("Unknown step kind '\(step.kind)'"))
        }
    }

    private func cancelTask(for ruleID: String) {
        runningRuleTokens.removeValue(forKey: ruleID)
        if let existing = runningRuleTasks.removeValue(forKey: ruleID) {
            existing.cancel()
        }
        runningRuleIDs.remove(ruleID)
    }

    private func cancelAllRunningTasks() {
        runningRuleTokens.removeAll()
        for task in runningRuleTasks.values {
            task.cancel()
        }
        runningRuleTasks.removeAll()
        runningRuleIDs.removeAll()
    }

    private nonisolated static func readOnACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return true
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let state = desc[kIOPSPowerSourceStateKey] as? String else {
                continue
            }
            return state == kIOPSACPowerValue
        }
        return true
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/automation`.
private struct AutomationShortcutsSection: View {
    let capability: AutomationCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"
        let rules = capability.config.rules

        Section {
            ShortcutDisclosureGroup(
                title: isTH ? "คีย์ลัดสั่งรันกฎ Automation" : "Automation Rule Shortcuts"
            ) {
                if rules.isEmpty {
                    Text(isTH ? "ยังไม่มีกฎ Automation" : "No automation rules saved yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }

                ForEach(rules) { rule in
                    ShortcutRecorderRow(
                        title: rule.name,
                        infoText: isTH
                            ? "สั่งรันกฎ '\(rule.name)' ทันที"
                            : "Runs automation rule '\(rule.name)' immediately.",
                        binding: Binding(
                            get: { capability.ruleHotkey(for: rule.id) },
                            set: { capability.setRuleHotkey($0, for: rule.id) }
                        ),
                        onClear: {
                            capability.setRuleHotkey(.unassigned, for: rule.id)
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
