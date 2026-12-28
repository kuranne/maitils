import AppKit
import Combine
import Foundation
import IOKit.ps
import MaitilsBridge
import SwiftUI

/// Native macOS host capability powering the rule-based `URL Hook` plugin (`url-hook`, `v0.2.0`).
///
/// Zero idle overhead: `MediaRemoteAdapter`, `IOKit.ps`, and notification listeners are started
/// strictly when at least one enabled rule references that event family or condition kind.
@MainActor
final class UrlHookCapability: HostPluginCapability, ObservableObject {
    let id = "url-hook"

    private final class PowerCallbackBox: @unchecked Sendable {
        var handler: (@Sendable () -> Void)?
    }

    private let runtime: RustRuntime
    private let browserProvider = AppleScriptBrowserTabProvider()
    private let subject = PassthroughSubject<Void, Never>()
    private var configPath: String = ""

    private(set) var config: UrlHookConfigDTO = UrlHookConfigDTO()
    private(set) var isMediaStreamRunning: Bool = false
    private(set) var isPlayingNow: Bool = false
    private(set) var lastActionNote: String = "Idle"
    private(set) var statusIsWarning: Bool = false

    private var lastPowerOnAC: Bool = true
    private var lastMediaPlayingState: Bool?
    private var mediaStreamProcess: Process?
    private var mediaLineBuffer: String = ""
    private var mediaRestartTask: Task<Void, Never>?
    private var isShuttingDown = false

    private var appObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var wakeObserver: NSObjectProtocol?
    private var agentObserver: NSObjectProtocol?
    private let powerCallbackBox = PowerCallbackBox()
    private nonisolated(unsafe) var powerRunLoopSource: CFRunLoopSource?

    private var pendingRuleTasks: [String: [Task<Void, Never>]] = [:]
    private var lastRuleFireMs: [String: UInt64] = [:]
    private var activeDispatchDepth: Int = 0
    private var installedPluginsCancellable: AnyCancellable?

    var isEnabled: Bool {
        get { config.enabled }
        set {
            guard config.enabled != newValue else { return }
            config.enabled = newValue
            persistConfig()
            reconfigureListeners()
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
                rule.trigger == "media_play"
                    || rule.trigger == "media_pause"
                    || rule.conditions.contains { $0.kind == "media_playing" }
            )
        }
    }

    var needsAppListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && (
                rule.trigger == "app_launch"
                    || rule.trigger == "app_quit"
                    || rule.trigger == "app_focus"
            )
        }
    }

    var needsWorkspaceListener: Bool {
        config.enabled
            && InstalledPluginRegistry.shared.isInstalled("workspace-flow")
            && config.rules.contains { rule in
                rule.enabled && (
                    rule.trigger == "workspace_enter"
                        || rule.trigger == "workspace_exit"
                        || rule.trigger == "dock_switch"
                )
            }
    }

    var needsPowerListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && (
                rule.trigger == "power_ac"
                    || rule.trigger == "power_battery"
                    || rule.conditions.contains { $0.kind == "on_ac_power" }
            )
        }
    }

    var needsWakeListener: Bool {
        config.enabled && config.rules.contains { rule in
            rule.enabled && rule.trigger == "system_wake"
        }
    }

    var needsAgentListener: Bool {
        config.enabled
            && InstalledPluginRegistry.shared.isAnyInstalled(["agent-noti", "agent-meter"])
            && config.rules.contains { rule in
                rule.enabled && (
                    rule.trigger == "agent_active"
                        || rule.trigger == "agent_completed"
                        || rule.trigger == "agent_needs_input"
                        || rule.trigger == "agent_error"
                        || rule.conditions.contains { $0.kind == "agent_active" }
                )
            }
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var currentConfigPath: String { configPath }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        self.lastPowerOnAC = Self.readOnACPower()
        loadInitialConfig()
        reconfigureListeners()
        installedPluginsCancellable = InstalledPluginRegistry.shared.$installedIDs
            .dropFirst()
            .sink { [weak self] _ in
                self?.reconfigureListeners()
                self?.notifyChanged()
            }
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

    func makeShortcutsSectionView() -> AnyView? { nil }
    func makeToolbarActionView() -> AnyView? { nil }

    func makeCustomSettingsView(
        openShortcuts: @escaping @MainActor () -> Void,
        toggleSummary: @escaping @MainActor () -> String?,
        onUninstall: @escaping @MainActor () -> Void
    ) -> AnyView? {
        AnyView(
            UrlHookSettingsView(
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
                config = decoded
                reconfigureListeners()
                statusIsWarning = false
                lastActionNote = "Reloaded url-hook.toml"
                notifyChanged()
            }
        }
    }

    func refreshPermissionStatus() {
        notifyChanged()
    }

    func shutdown() {
        isShuttingDown = true
        installedPluginsCancellable?.cancel()
        installedPluginsCancellable = nil
        cancelAllPendingTasks()
        stopMediaStream()
        removeAppObservers()
        removeWorkspaceObservers()
        removeWakeObserver()
        removeAgentObserver()
        AgentNotiStateRegistry.shared.setUrlHookNeedsAgentEvents(false)
        stopPowerMonitoring()
    }

    // MARK: - Rule & Settings Mutation API

    @discardableResult
    func addRule(named rawName: String, trigger: String = "media_play") -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = name.isEmpty ? "New Rule" : name
        let slugBase = RustRuntime.sanitizeWorkspaceID(finalName) ?? "rule"
        var candidate = slugBase
        var counter = 2
        while config.rules.contains(where: { $0.id == candidate }) {
            candidate = "\(slugBase)-\(counter)"
            counter += 1
        }
        let rule = UrlHookRuleDTO(id: candidate, name: finalName, enabled: true, trigger: trigger)
        config.rules.append(rule)
        persistConfig()
        reconfigureListeners()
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
        config.rules.append(copy)
        persistConfig()
        reconfigureListeners()
        statusIsWarning = false
        lastActionNote = "Duplicated '\(original.name)'"
        notifyChanged()
        return candidate
    }

    func deleteRule(id ruleID: String) {
        cancelTasks(for: ruleID)
        config.rules.removeAll { $0.id == ruleID }
        persistConfig()
        reconfigureListeners()
        statusIsWarning = false
        lastActionNote = "Deleted rule"
        notifyChanged()
    }

    func updateRule(id ruleID: String, mutate: (inout UrlHookRuleDTO) -> Void) {
        guard let idx = config.rules.firstIndex(where: { $0.id == ruleID }) else { return }
        mutate(&config.rules[idx])
        persistConfig()
        reconfigureListeners()
        notifyChanged()
    }

    func updateSettings(
        cooldownMs: Int? = nil,
        maxLoopDepth: Int? = nil,
        adapterScript: String? = nil,
        adapterFramework: String? = nil
    ) {
        if let cooldownMs { config.cooldownMs = min(10_000, max(0, cooldownMs)) }
        if let maxLoopDepth { config.maxLoopDepth = min(5, max(1, maxLoopDepth)) }
        if let adapterScript { config.adapterScript = adapterScript.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let adapterFramework { config.adapterFramework = adapterFramework.trimmingCharacters(in: .whitespacesAndNewlines) }
        persistConfig()
        reconfigureListeners()
        notifyChanged()
    }

    func resetDefaults() {
        cancelAllPendingTasks()
        config = UrlHookConfigDTO(enabled: config.enabled)
        persistConfig()
        reconfigureListeners()
        statusIsWarning = false
        lastActionNote = "Reset settings to defaults"
        notifyChanged()
    }

    func testRule(id ruleID: String) {
        guard let rule = config.rules.first(where: { $0.id == ruleID }) else { return }
        let singleConfig = UrlHookConfigDTO(
            enabled: true,
            cooldownMs: 0,
            maxLoopDepth: config.maxLoopDepth,
            adapterScript: config.adapterScript,
            adapterFramework: config.adapterFramework,
            rules: [UrlHookRuleDTO(
                id: rule.id,
                name: rule.name,
                enabled: true,
                trigger: rule.trigger,
                triggerTarget: "",
                matchMode: rule.matchMode,
                conditions: rule.conditions,
                delay: rule.delay,
                thenLinks: rule.thenLinks,
                elseLinks: rule.elseLinks
            )]
        )
        let event = UrlHookEventDTO(trigger: rule.trigger)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ctx = await self.buildContext(for: singleConfig.rules)
            let actions = RustRuntime.evaluateUrlHook(config: singleConfig, event: event, context: ctx)
            guard !actions.isEmpty else {
                self.statusIsWarning = true
                self.lastActionNote = "Test '\(rule.name)': matched branch has no valid links"
                self.notifyChanged()
                return
            }
            for action in actions {
                self.executeAction(action, ignoreCooldown: true)
            }
        }
    }

    func pickAppBundleID() -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Bundle(url: url)?.bundleIdentifier ?? url.deletingPathExtension().lastPathComponent
    }

    func openConfigFile() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
    }

    func revealConfigInFinder() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
    }

    // MARK: - Persistence & Legacy Migration

    private func loadInitialConfig() {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            if let decoded = decodeConfig(from: loaded.config), !decoded.rules.isEmpty || !loaded.config.isEmpty {
                config = decoded
                if !config.rules.isEmpty {
                    return
                }
            }
        }

        // One-time non-destructive migration from legacy music-hook.toml / music-action.toml / muactln.toml.
        let configDir = runtime.getState()?.configDir ?? ""
        if !configDir.isEmpty,
           let migrated = RustRuntime.migrateLegacyMusicHookRules(configDir: configDir) {
            config = migrated
            persistConfig()
            lastActionNote = "Migrated \(migrated.rules.count) rule(s) from Music Hook"
            return
        }

        if config.rules.isEmpty {
            persistConfig()
        }
    }

    private func decodeConfig(from dict: [String: Any]) -> UrlHookConfigDTO? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else {
            return nil
        }
        return try? JSONDecoder().decode(UrlHookConfigDTO.self, from: data)
    }

    private func persistConfig() {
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
        objectWillChange.send()
        subject.send()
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

        if needsWorkspaceListener {
            installWorkspaceObserversIfNeeded()
        } else {
            removeWorkspaceObservers()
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

        let agentNeeded = needsAgentListener
        AgentNotiStateRegistry.shared.setUrlHookNeedsAgentEvents(agentNeeded)
        if agentNeeded {
            installAgentObserverIfNeeded()
        } else {
            removeAgentObserver()
        }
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
                dispatchEvent(UrlHookEventDTO(trigger: "media_pause"))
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

        // Edge-detect play/pause transitions so elapsed-time updates do not re-fire rules.
        if lastMediaPlayingState == playing {
            return
        }
        let prev = lastMediaPlayingState
        lastMediaPlayingState = playing
        guard prev != nil || playing else { return }

        let trigger = playing ? "media_play" : "media_pause"
        var names: [String] = []
        if !bundleID.isEmpty,
           let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           let locName = app.localizedName {
            names.append(locName)
        }
        dispatchEvent(UrlHookEventDTO(trigger: trigger, target: bundleID, targetNames: names))
    }

    private func installAppObserversIfNeeded() {
        guard appObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let launch = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier ?? ""
            let name = app?.localizedName
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "app_launch", target: bundle, targetNames: name.map { [$0] } ?? []))
            }
        }
        let quit = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier ?? ""
            let name = app?.localizedName
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "app_quit", target: bundle, targetNames: name.map { [$0] } ?? []))
            }
        }
        let focus = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier ?? ""
            let name = app?.localizedName
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "app_focus", target: bundle, targetNames: name.map { [$0] } ?? []))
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

    private func installWorkspaceObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let enter = center.addObserver(forName: .maitilsWorkspaceDidEnter, object: nil, queue: .main) { [weak self] note in
            let id = (note.userInfo?["id"] as? String) ?? ""
            let name = note.userInfo?["name"] as? String
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "workspace_enter", target: id, targetNames: name.map { [$0] } ?? []))
            }
        }
        let exit = center.addObserver(forName: .maitilsWorkspaceDidExit, object: nil, queue: .main) { [weak self] note in
            let id = (note.userInfo?["id"] as? String) ?? ""
            let name = note.userInfo?["name"] as? String
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "workspace_exit", target: id, targetNames: name.map { [$0] } ?? []))
            }
        }
        let dock = center.addObserver(forName: .maitilsDockDidSwitch, object: nil, queue: .main) { [weak self] note in
            let id = (note.userInfo?["id"] as? String) ?? ""
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "dock_switch", target: id))
            }
        }
        workspaceObservers = [enter, exit, dock]
    }

    private func removeWorkspaceObservers() {
        let center = NotificationCenter.default
        for obs in workspaceObservers {
            center.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    private func installWakeObserverIfNeeded() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: "system_wake"))
            }
        }
    }

    private func removeWakeObserver() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func installAgentObserverIfNeeded() {
        guard agentObserver == nil else { return }
        agentObserver = NotificationCenter.default.addObserver(
            forName: .maitilsAgentNotiEvent,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let trigger = note.userInfo?["trigger"] as? String else { return }
            let source = (note.userInfo?["source"] as? String) ?? ""
            let names = (note.userInfo?["names"] as? [String]) ?? []
            Task { @MainActor [weak self] in
                self?.dispatchEvent(UrlHookEventDTO(trigger: trigger, target: source, targetNames: names))
            }
        }
    }

    private func removeAgentObserver() {
        if let agentObserver {
            NotificationCenter.default.removeObserver(agentObserver)
            self.agentObserver = nil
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
                self.dispatchEvent(UrlHookEventDTO(trigger: nowAC ? "power_ac" : "power_battery"))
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

    // MARK: - Event Dispatch, Lazy Context & Loop Guard

    private func dispatchEvent(_ event: UrlHookEventDTO) {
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
            let ctx = await self.buildContext(for: candidateRules)
            let actions = RustRuntime.evaluateUrlHook(config: self.config, event: event, context: ctx)
            for action in actions {
                self.executeAction(action, ignoreCooldown: false)
            }
        }
    }

    private func buildContext(for candidateRules: [UrlHookRuleDTO]) async -> UrlHookContextDTO {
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

        // Lazily query browser active tab domain ONLY when a candidate rule inspects browser_domain.
        var browserDomain = ""
        let needsBrowser = candidateRules.contains { rule in
            rule.conditions.contains { $0.kind == "browser_domain" }
        }
        if needsBrowser {
            let candidates: [String]
            if BrowserSupport.safariApps[frontBundle] != nil || BrowserSupport.chromiumApps[frontBundle] != nil {
                candidates = [frontBundle]
            } else {
                candidates = NSWorkspace.shared.runningApplications.compactMap { app in
                    guard let bid = app.bundleIdentifier else { return nil }
                    return (BrowserSupport.safariApps[bid] != nil || BrowserSupport.chromiumApps[bid] != nil) ? bid : nil
                }
            }
            for bid in candidates {
                if let urlStr = await browserProvider.activeTabURL(for: bid),
                   let host = URL(string: urlStr)?.host,
                   !host.isEmpty {
                    browserDomain = host
                    break
                }
            }
        }

        return UrlHookContextDTO(
            runningApps: runningApps,
            frontmostApp: frontBundle,
            frontmostNames: frontNames,
            mediaPlaying: isPlayingNow,
            browserDomain: browserDomain,
            activeWorkspace: WorkspaceFlowRegistry.shared.active?.activeWorkspaceID ?? "",
            onAcPower: Self.readOnACPower(),
            agentActive: AgentNotiStateRegistry.shared.isAgentActive
        )
    }

    private func executeAction(_ action: UrlHookActionDTO, ignoreCooldown: Bool) {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        if !ignoreCooldown && config.cooldownMs > 0,
           let lastMs = lastRuleFireMs[action.ruleID],
           nowMs &- lastMs < UInt64(config.cooldownMs) {
            return
        }
        lastRuleFireMs[action.ruleID] = nowMs
        cancelTasks(for: action.ruleID)

        var tasks: [Task<Void, Never>] = []
        for link in action.links {
            let delayNs = UInt64(max(0, link.delayMs)) * 1_000_000
            let rawURL = link.url
            let ruleName = action.ruleName
            let branch = action.branch.uppercased()
            let task = Task { @MainActor [weak self] in
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                self.openLink(rawURL, ruleName: ruleName, branch: branch)
            }
            tasks.append(task)
        }
        pendingRuleTasks[action.ruleID] = tasks
        statusIsWarning = false
        lastActionNote = "Fired '\(action.ruleName)' (\(action.branch.uppercased()), \(action.links.count) link\(action.links.count == 1 ? "" : "s"))"
        notifyChanged()
    }

    private func openLink(_ rawURL: String, ruleName: String, branch: String) {
        guard let url = URL(string: rawURL) else { return }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "maitils" || scheme == "maitils-dev" {
            guard activeDispatchDepth < config.maxLoopDepth else {
                statusIsWarning = true
                lastActionNote = "Loop guard blocked \(rawURL)"
                notifyChanged()
                return
            }
            activeDispatchDepth += 1
            defer { activeDispatchDepth -= 1 }
            if MusicSpotlightRegistry.shared.handleURL(url, bypassExternalGate: true) {
                return
            }
            if KeepAwakeRegistry.shared.handleURL(url, bypassExternalGate: true) {
                return
            }
            if WorkspaceFlowRegistry.shared.handleURL(url, bypassExternalGate: true) {
                return
            }
        }
        NSWorkspace.shared.open(url)
        lastActionNote = "\(ruleName) (\(branch)) → \(rawURL)"
    }

    private func cancelTasks(for ruleID: String) {
        if let existing = pendingRuleTasks.removeValue(forKey: ruleID) {
            for t in existing { t.cancel() }
        }
    }

    private func cancelAllPendingTasks() {
        for list in pendingRuleTasks.values {
            for t in list { t.cancel() }
        }
        pendingRuleTasks.removeAll()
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
