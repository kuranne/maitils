import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

/// Native macOS controller connecting the Rust runtime core to AppKit, MediaRemoteAdapter, and SwiftUI.
@MainActor
public final class MuactlnController: ObservableObject {
    /// Shared thread-safe Rust core runtime handle.
    public let runtime: RustRuntime

    /// Root Maitils XDG configuration directory.
    @Published public private(set) var configDir: String = ""

    /// Resolved path to `general.toml`.
    @Published public private(set) var generalConfigPath: String = ""

    /// Resolved path to `modules/muactln.toml`.
    @Published public private(set) var muactlnConfigPath: String = ""

    /// Most recent configuration load or save error message, if any.
    @Published public private(set) var lastConfigError: String?

    /// Timestamp of the last successful TOML write to disk.
    @Published public private(set) var lastSavedDate: Date?

    /// Built-in module descriptors returned by the Rust registry.
    @Published public private(set) var descriptors: [ModuleDescriptorDTO] = []

    /// Whether `Muactln` actively listens for media events and triggers links.
    @Published public var isEnabled: Bool = true {
        didSet {
            guard !suppressUpdates, oldValue != isEnabled else { return }
            handleEnabledTransition(isEnabled)
            schedulePersist(immediate: true)
        }
    }

    /// Trigger URL or bare WallpaperMachine ID opened when playback starts.
    @Published public var playURL: String = "" {
        didSet {
            guard !suppressUpdates else { return }
            schedulePersist(immediate: false)
        }
    }

    /// Trigger URL or bare WallpaperMachine ID opened when playback pauses or stops.
    @Published public var pauseURL: String = "" {
        didSet {
            guard !suppressUpdates else { return }
            schedulePersist(immediate: false)
        }
    }

    /// Multiple Play trigger links with optional per-link delay offsets in seconds.
    @Published public private(set) var playLinks: [HookLinkDTO] = []

    /// Multiple Pause trigger links with optional per-link delay offsets in seconds.
    @Published public private(set) var pauseLinks: [HookLinkDTO] = []

    /// Formatted Play link entries for UI display, falling back to legacy `playURL` when empty.
    public var effectivePlayLinkEntries: [String] {
        if !playLinks.isEmpty {
            return playLinks.map(\.formattedEntry)
        }
        let legacy = playURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return legacy.isEmpty ? [] : [legacy]
    }

    /// Formatted Pause link entries for UI display, falling back to legacy `pauseURL` when empty.
    public var effectivePauseLinkEntries: [String] {
        if !pauseLinks.isEmpty {
            return pauseLinks.map(\.formattedEntry)
        }
        let legacy = pauseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return legacy.isEmpty ? [] : [legacy]
    }

    /// Delay in seconds before firing `playURL`.
    @Published public var playDelay: Double = 3.0 {
        didSet {
            let clamped = max(0, playDelay)
            if clamped != playDelay {
                playDelay = clamped
                return
            }
            guard !suppressUpdates else { return }
            schedulePersist(immediate: false)
        }
    }

    /// Delay in seconds before firing `pauseURL`.
    @Published public var pauseDelay: Double = 3.0 {
        didSet {
            let clamped = max(0, pauseDelay)
            if clamped != pauseDelay {
                pauseDelay = clamped
                return
            }
            guard !suppressUpdates else { return }
            schedulePersist(immediate: false)
        }
    }

    /// Application bundle identifiers or localized names allowed to trigger links.
    @Published public private(set) var appWhitelist: [String] = []

    /// Lowercased browser domain substrings allowed to trigger links.
    @Published public private(set) var websiteWhitelist: [String] = []

    /// Optional watch list: trigger links only fire when at least one listed app is running.
    @Published public private(set) var requiredRunningApps: [String] = []

    /// Entries from `requiredRunningApps` that are currently running.
    @Published public private(set) var activeWatchedApps: [String] = []

    /// Path to `mediaremote-adapter.pl`.
    @Published public var adapterScript: String = "" {
        didSet {
            guard !suppressUpdates else { return }
            schedulePersist(immediate: false)
        }
    }

    /// Path to `MediaRemoteAdapter.framework`.
    @Published public var adapterFramework: String = "" {
        didSet {
            guard !suppressUpdates else { return }
            schedulePersist(immediate: false)
        }
    }

    /// Display label of the most recent active or matched media source.
    @Published public private(set) var currentSourceLabel: String = "Idle"

    /// Whether media playback is currently active.
    @Published public private(set) var isPlayingNow: Bool = false

    /// Human-readable description of the most recent event or action.
    @Published public private(set) var lastActionNote: String = "Waiting for media event"

    /// Whether the MediaRemoteAdapter streaming subprocess is currently running.
    @Published public private(set) var isStreamRunning: Bool = false

    /// Short status badge text displayed in Feature Hub cards.
    public var statusBadgeText: String {
        if !isEnabled {
            return "Disabled"
        }
        return isStreamRunning ? "Running" : "Idle"
    }

    /// Count of enabled built-in modules.
    public var enabledModuleCount: Int {
        isEnabled ? 1 : 0
    }

    private let browserTabProvider: any BrowserTabURLProvider
    private let autoStartStream: Bool
    private let watchConfigFiles: Bool

    private var configWatcher: ConfigFileWatcher?
    private var suppressUpdates = false
    private var pendingSaveTask: Task<Void, Never>?
    private var pendingTriggerTasks: [Task<Void, Never>] = []
    private var streamRestartTask: Task<Void, Never>?
    private var streamProcess: Process?
    private var streamBuffer = Data()
    private var isTerminating = false
    private var eventSequence: UInt64 = 0
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []

    /// Creates a controller wired to `runtime`, starting media streaming and config file watching when enabled.
    public init(
        runtime: RustRuntime,
        browserTabProvider: any BrowserTabURLProvider = AppleScriptBrowserTabProvider(),
        autoStartStream: Bool = true,
        watchConfigFiles: Bool = true
    ) {
        self.runtime = runtime
        self.browserTabProvider = browserTabProvider
        self.autoStartStream = autoStartStream
        self.watchConfigFiles = watchConfigFiles

        if let initial = runtime.getState() {
            applySnapshot(initial)
        }

        refreshWatchedAppsStatus()
        observeWorkspaceApps()
        startConfigWatcherIfNeeded()

        if isEnabled && autoStartStream {
            startMediaStream()
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
    }

    /// Queries the Rust registry for modules matching `query`.
    public func searchModules(query: String) -> [ModuleDescriptorDTO] {
        runtime.searchModules(query: query)
    }

    /// Refreshes watched-app running status and latest Rust runtime snapshot.
    public func refreshStatus() {
        if let state = runtime.getState() {
            applySnapshot(state)
        }
        refreshWatchedAppsStatus()
    }

    /// Immediately commits any debounced text/number edits to disk and applies them right away.
    public func commitPendingEditsImmediately() {
        flushPendingSave()
    }

    /// Reloads all per-module TOML files from disk via Rust and applies changes immediately.
    public func reloadFromDisk() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard let result = runtime.reloadConfig() else { return }
        applyOperationResult(result, isExternalReload: true)
    }

    /// Applies a reload result dispatched by an external shared `ConfigFileWatcher`.
    public func applyExternalReload(_ result: OperationResultDTO) {
        if !result.changed && result.ok && lastConfigError == nil {
            return
        }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        applyOperationResult(result, isExternalReload: true)
    }

    /// Opens the root Maitils XDG configuration directory in Finder.
    public func openConfigDirectory() {
        guard !configDir.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configDir, isDirectory: true))
    }

    /// Opens `general.toml` in the user's default text/TOML editor.
    public func openGeneralConfigFile() {
        openFile(at: generalConfigPath)
    }

    /// Reveals `general.toml` in Finder.
    public func revealGeneralConfigInFinder() {
        revealFile(at: generalConfigPath)
    }

    /// Opens `modules/muactln.toml` in the user's default text/TOML editor.
    public func openMuactlnConfigFile() {
        openFile(at: muactlnConfigPath)
    }

    /// Reveals `modules/muactln.toml` in Finder.
    public func revealMuactlnConfigInFinder() {
        revealFile(at: muactlnConfigPath)
    }

    /// Parses and appends a Play link (optionally with `| <sec>s` delay), seeding from legacy `playURL` first.
    public func addPlayLink(_ raw: String) {
        guard let parsed = HookLinkDTO.parseEntry(raw) else { return }
        flushPendingSave()
        if playLinks.isEmpty {
            let legacy = playURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacy.isEmpty {
                playLinks.append(HookLinkDTO(url: legacy, delay: 0.0))
            }
        }
        guard !playLinks.contains(parsed) else { return }
        playLinks.append(parsed)
        playURL = playLinks.first?.url ?? ""
        persistNow()
    }

    /// Removes a matching Play link entry (formatted or raw URL) and persists immediately.
    public func removePlayLink(_ entry: String) {
        flushPendingSave()
        if playLinks.isEmpty {
            let legacy = playURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacy.isEmpty && (entry == legacy || HookLinkDTO.parseEntry(entry)?.url == legacy) {
                playURL = ""
                persistNow()
            }
            return
        }
        let before = playLinks.count
        playLinks.removeAll { $0.formattedEntry == entry || $0.url == entry }
        guard playLinks.count != before else { return }
        playURL = playLinks.first?.url ?? ""
        persistNow()
    }

    /// Parses and appends a Pause link (optionally with `| <sec>s` delay), seeding from legacy `pauseURL` first.
    public func addPauseLink(_ raw: String) {
        guard let parsed = HookLinkDTO.parseEntry(raw) else { return }
        flushPendingSave()
        if pauseLinks.isEmpty {
            let legacy = pauseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacy.isEmpty {
                pauseLinks.append(HookLinkDTO(url: legacy, delay: 0.0))
            }
        }
        guard !pauseLinks.contains(parsed) else { return }
        pauseLinks.append(parsed)
        pauseURL = pauseLinks.first?.url ?? ""
        persistNow()
    }

    /// Removes a matching Pause link entry (formatted or raw URL) and persists immediately.
    public func removePauseLink(_ entry: String) {
        flushPendingSave()
        if pauseLinks.isEmpty {
            let legacy = pauseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacy.isEmpty && (entry == legacy || HookLinkDTO.parseEntry(entry)?.url == legacy) {
                pauseURL = ""
                persistNow()
            }
            return
        }
        let before = pauseLinks.count
        pauseLinks.removeAll { $0.formattedEntry == entry || $0.url == entry }
        guard pauseLinks.count != before else { return }
        pauseURL = pauseLinks.first?.url ?? ""
        persistNow()
    }

    /// Adds an app whitelist entry through Rust, saves TOML, and applies immediately.
    public func addApp(_ entry: String) {
        flushPendingSave()
        if let result = runtime.addApp(entry) {
            applyOperationResult(result, isExternalReload: false)
        }
    }

    /// Opens an application picker panel and adds the selected app's bundle ID (or name).
    public func pickAppForWhitelist() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add App"

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            if let bundleID = Bundle(url: url)?.bundleIdentifier {
                addApp(bundleID)
            } else {
                addApp(url.deletingPathExtension().lastPathComponent)
            }
        }
    }

    /// Removes an app whitelist entry through Rust, saves TOML, and applies immediately.
    public func removeApp(_ entry: String) {
        flushPendingSave()
        if let result = runtime.removeApp(entry) {
            applyOperationResult(result, isExternalReload: false)
        }
    }

    /// Normalizes and adds a website whitelist entry through Rust, saves TOML, and applies immediately.
    public func addWebsite(_ entry: String) {
        flushPendingSave()
        if let result = runtime.addWebsite(entry) {
            applyOperationResult(result, isExternalReload: false)
        }
    }

    /// Removes a website whitelist entry through Rust, saves TOML, and applies immediately.
    public func removeWebsite(_ entry: String) {
        flushPendingSave()
        if let result = runtime.removeWebsite(entry) {
            applyOperationResult(result, isExternalReload: false)
        }
    }

    /// Adds an app bundle ID or name to the `Run Only When Running` watch list and persists immediately.
    public func addRequiredRunningApp(_ entry: String) {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !requiredRunningApps.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }
        flushPendingSave()
        requiredRunningApps.append(trimmed)
        refreshWatchedAppsStatus()
        persistNow()
    }

    /// Removes an app entry from the `Run Only When Running` watch list and persists immediately.
    public func removeRequiredRunningApp(_ entry: String) {
        let before = requiredRunningApps.count
        requiredRunningApps.removeAll { $0 == entry }
        guard requiredRunningApps.count != before else { return }
        flushPendingSave()
        refreshWatchedAppsStatus()
        persistNow()
    }

    /// Opens an application picker panel and adds the selected app to `requiredRunningApps`.
    public func pickAppForWatchList() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Watch App"

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            if let bundleID = Bundle(url: url)?.bundleIdentifier {
                addRequiredRunningApp(bundleID)
            } else {
                addRequiredRunningApp(url.deletingPathExtension().lastPathComponent)
            }
        }
    }

    /// Restores default `Muactln` settings (preserving `enabled`) through Rust and applies immediately.
    public func resetDefaults() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        if let result = runtime.resetDefaults() {
            applyOperationResult(result, isExternalReload: false)
        }
    }

    /// Fires the play or pause trigger immediately for GUI testing.
    public func applyNow(play: Bool) {
        flushPendingSave()
        guard let decision = runtime.prepareManualTrigger(isPlay: play) else { return }
        executeDecision(decision)
    }

    /// Flushes pending saves, stops watchers/timers, and terminates the media stream subprocess.
    public func shutdown() {
        isTerminating = true
        configWatcher?.stop()
        configWatcher = nil
        flushPendingSave()
        cancelPendingTrigger()
        streamRestartTask?.cancel()
        streamRestartTask = nil
        stopMediaStream()
        removeWorkspaceObservers()
    }

    /// Starts the event-driven config file watcher when enabled and paths are known.
    private func startConfigWatcherIfNeeded() {
        guard watchConfigFiles, !configDir.isEmpty else { return }
        let watcher = ConfigFileWatcher(
            configDir: configDir,
            filePaths: [generalConfigPath, muactlnConfigPath]
        ) { [weak self] in
            self?.handleExternalConfigChange()
        }
        watcher.start()
        configWatcher = watcher
    }

    /// Reloads TOML files after an external disk edit without interrupting unrelated UI edits.
    private func handleExternalConfigChange() {
        guard !isTerminating else { return }
        guard let result = runtime.reloadConfig() else { return }
        if !result.changed && result.ok && lastConfigError == nil {
            return
        }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        applyOperationResult(result, isExternalReload: true)
    }

    /// Applies a mutating or reload result from Rust and triggers all immediate runtime side effects.
    private func applyOperationResult(_ result: OperationResultDTO, isExternalReload: Bool) {
        let wasEnabled = isEnabled
        if isExternalReload || result.error != nil {
            applySnapshot(result.state)
        } else {
            // Keep active typing bindings intact unless the operation modifies arrays/defaults.
            configDir = result.state.configDir
            generalConfigPath = result.state.generalConfigPath
            muactlnConfigPath = result.state.muactlnConfigPath
            lastConfigError = result.error ?? result.state.lastConfigError
            lastSavedDate = result.state.lastSavedUnixMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
            descriptors = result.state.descriptors
            playLinks = result.state.muactlnConfig.playLinks
            pauseLinks = result.state.muactlnConfig.pauseLinks
            appWhitelist = result.state.muactlnConfig.appWhitelist
            websiteWhitelist = result.state.muactlnConfig.websiteWhitelist
            requiredRunningApps = result.state.muactlnConfig.requiredRunningApps
            refreshWatchedAppsStatus()
            currentSourceLabel = result.state.muactlnStatus.currentSourceLabel
            isPlayingNow = result.state.muactlnStatus.isPlayingNow
            lastActionNote = result.state.muactlnStatus.lastActionNote
        }

        if let error = result.error {
            lastConfigError = error
        }

        if wasEnabled != isEnabled {
            handleEnabledTransition(isEnabled)
        } else if result.adapterRestartNeeded && isEnabled && autoStartStream {
            startMediaStream()
        }

        if let lookupBrowser = result.browserLookupBundleID, isEnabled {
            eventSequence &+= 1
            let sequence = eventSequence
            Task { [weak self] in
                guard let self else { return }
                let tabURL = await self.browserTabProvider.activeTabURL(for: lookupBrowser)
                guard sequence == self.eventSequence, self.isEnabled else { return }
                if let decision = self.runtime.reevaluateWithBrowserTab(tabURL) {
                    self.executeDecision(decision)
                }
                self.syncStatusOnly()
            }
        } else if let decision = result.decision {
            if result.changed && decision == .noOp {
                // Drop any stale delayed trigger scheduled under the previous configuration.
                cancelPendingTrigger()
            } else {
                executeDecision(decision)
            }
        }
    }

    /// Copies a Rust runtime snapshot into `@Published` SwiftUI properties without triggering write-back.
    private func applySnapshot(_ snapshot: RuntimeStateSnapshot) {
        suppressUpdates = true
        configDir = snapshot.configDir
        generalConfigPath = snapshot.generalConfigPath
        muactlnConfigPath = snapshot.muactlnConfigPath
        lastConfigError = snapshot.lastConfigError
        lastSavedDate = snapshot.lastSavedUnixMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        descriptors = snapshot.descriptors

        let cfg = snapshot.muactlnConfig
        isEnabled = cfg.enabled
        playURL = cfg.playURL
        pauseURL = cfg.pauseURL
        playLinks = cfg.playLinks
        pauseLinks = cfg.pauseLinks
        playDelay = cfg.playDelay
        pauseDelay = cfg.pauseDelay
        appWhitelist = cfg.appWhitelist
        websiteWhitelist = cfg.websiteWhitelist
        requiredRunningApps = cfg.requiredRunningApps
        adapterScript = cfg.adapterScript
        adapterFramework = cfg.adapterFramework
        refreshWatchedAppsStatus()

        let status = snapshot.muactlnStatus
        currentSourceLabel = status.currentSourceLabel
        isPlayingNow = status.isPlayingNow
        lastActionNote = status.lastActionNote
        suppressUpdates = false
    }

    /// Starts or stops background media monitoring when `isEnabled` changes.
    private func handleEnabledTransition(_ enabled: Bool) {
        if enabled {
            if autoStartStream {
                startMediaStream()
            }
        } else {
            cancelPendingTrigger()
            streamRestartTask?.cancel()
            streamRestartTask = nil
            stopMediaStream()
            isPlayingNow = false
            currentSourceLabel = "Idle"
            lastActionNote = "Module disabled"
        }
    }

    /// Persists edited configuration fields through Rust immediately or after a short typing debounce.
    private func schedulePersist(immediate: Bool) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil

        if immediate {
            persistNow()
            return
        }

        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingSaveTask = nil
            self.persistNow()
        }
    }

    /// Flushes any debounced configuration edit synchronously to Rust.
    private func flushPendingSave() {
        guard let pendingSaveTask else { return }
        pendingSaveTask.cancel()
        self.pendingSaveTask = nil
        persistNow()
    }

    /// Serializes the current form state and saves it via `RustRuntime`, applying any decision immediately.
    private func persistNow() {
        let dto = MuactlnConfigDTO(
            enabled: isEnabled,
            playURL: playURL,
            pauseURL: pauseURL,
            playLinks: playLinks,
            pauseLinks: pauseLinks,
            playDelay: playDelay,
            pauseDelay: pauseDelay,
            appWhitelist: appWhitelist,
            websiteWhitelist: websiteWhitelist,
            requiredRunningApps: requiredRunningApps,
            adapterScript: adapterScript,
            adapterFramework: adapterFramework
        )
        guard let result = runtime.saveMuactlnConfig(dto) else { return }
        applyOperationResult(result, isExternalReload: false)
    }

    /// Opens a file path in the user's default application.
    private func openFile(at path: String) {
        guard !path.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    /// Reveals a file path in Finder.
    private func revealFile(at path: String) {
        guard !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Updates `activeWatchedApps` by matching running macOS apps against `requiredRunningApps`.
    private func refreshWatchedAppsStatus() {
        activeWatchedApps = matchingRunningApps(for: requiredRunningApps)
    }

    /// Returns watch-list entries that match any currently running app by bundle ID or localized name.
    private func matchingRunningApps(for entries: [String]) -> [String] {
        guard !entries.isEmpty else { return [] }
        let running = NSWorkspace.shared.runningApplications
        return entries.filter { entry in
            running.contains { app in
                if let bundleID = app.bundleIdentifier,
                   bundleID.caseInsensitiveCompare(entry) == .orderedSame {
                    return true
                }
                if let name = app.localizedName,
                   name.caseInsensitiveCompare(entry) == .orderedSame {
                    return true
                }
                return false
            }
        }
    }

    /// Observes workspace app launch and termination notifications.
    private func observeWorkspaceApps() {
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWatchedAppsStatus()
            }
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWatchedAppsStatus()
            }
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    /// Removes registered workspace notification observers.
    private func removeWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    /// Starts the `mediaremote-adapter.pl` streaming subprocess via system `/usr/bin/perl`.
    private func startMediaStream() {
        stopMediaStream()
        streamRestartTask?.cancel()
        streamRestartTask = nil

        guard isEnabled, !isTerminating else { return }
        guard FileManager.default.fileExists(atPath: adapterScript),
              FileManager.default.fileExists(atPath: adapterFramework) else {
            lastActionNote = "MediaRemoteAdapter not found at configured path"
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [
            adapterScript,
            adapterFramework,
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
                self?.consumeStreamData(chunk)
            }
        }

        process.terminationHandler = { [weak self] terminatedProcess in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor [weak self] in
                guard let self, self.streamProcess === terminatedProcess else { return }
                self.streamProcess = nil
                self.isStreamRunning = false
                guard !self.isTerminating, self.isEnabled else { return }
                self.scheduleStreamRestart()
            }
        }

        do {
            try process.run()
            streamProcess = process
            isStreamRunning = true
            lastActionNote = "Listening for media events"
        } catch {
            isStreamRunning = false
            lastActionNote = "Stream error: \(error.localizedDescription)"
        }
    }

    /// Restarts the streaming subprocess after a short delay when it exits unexpectedly.
    private func scheduleStreamRestart() {
        streamRestartTask?.cancel()
        streamRestartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, !self.isTerminating, self.isEnabled else { return }
            self.startMediaStream()
        }
    }

    /// Terminates the active media stream subprocess and clears buffered bytes.
    private func stopMediaStream() {
        if let process = streamProcess {
            streamProcess = nil
            if process.isRunning {
                process.terminate()
            }
        }
        isStreamRunning = false
        streamBuffer.removeAll()
    }

    /// Accumulates raw stdout chunks and dispatches complete newline-delimited JSON records.
    private func consumeStreamData(_ data: Data) {
        streamBuffer.append(data)
        while let newlineRange = streamBuffer.firstRange(of: Data([0x0A])) {
            let lineData = streamBuffer.subdata(in: 0..<newlineRange.lowerBound)
            streamBuffer.removeSubrange(0..<newlineRange.upperBound)
            guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
            handleStreamLine(line)
        }
    }

    /// Sends one media event JSON line through Rust (performing async browser tab lookup when requested).
    private func handleStreamLine(_ line: String) {
        eventSequence &+= 1
        let sequence = eventSequence
        let localizedNames = runningAppLocalizedNames(from: line)

        let lookupBrowser = runtime.checkBrowserLookup(
            rawMediaJSON: line,
            localizedNames: localizedNames
        )?.browserBundleID

        if let lookupBrowser {
            Task { [weak self] in
                guard let self else { return }
                let tabURL = await self.browserTabProvider.activeTabURL(for: lookupBrowser)
                // Drop stale AppleScript responses superseded by a newer media event.
                guard sequence == self.eventSequence, self.isEnabled else { return }
                if let decision = self.runtime.processMediaLine(
                    rawMediaJSON: line,
                    localizedNames: localizedNames,
                    browserTabURL: tabURL
                ) {
                    self.executeDecision(decision)
                }
                self.syncStatusOnly()
            }
            return
        }

        if let decision = runtime.processMediaLine(
            rawMediaJSON: line,
            localizedNames: localizedNames,
            browserTabURL: nil
        ) {
            executeDecision(decision)
        }
        syncStatusOnly()
    }

    /// Extracts localized display names for bundle identifiers present in a media event JSON payload.
    private func runningAppLocalizedNames(from jsonLine: String) -> [String] {
        guard let data = jsonLine.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let payload = (root["payload"] as? [String: Any]) ?? root
        let ids = [
            payload["bundleIdentifier"] as? String,
            payload["parentApplicationBundleIdentifier"] as? String,
        ].compactMap { $0 }.filter { !$0.isEmpty }

        return ids.compactMap { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName
        }
    }

    /// Executes a `MuactlnDecisionDTO` returned by the Rust engine.
    private func executeDecision(_ decision: MuactlnDecisionDTO) {
        switch decision {
        case .noOp:
            break
        case .cancel:
            cancelPendingTrigger()
        case .error(let note):
            cancelPendingTrigger()
            lastActionNote = note
        case .schedule(let signature, let delayMs, let links, let label, let requiresAnyRunningApps):
            cancelPendingTrigger()
            let batch = links.isEmpty ? [ScheduledHookLinkDTO(url: signature, delayMs: delayMs)] : links
            pendingTriggerTasks = batch.map { item in
                Task { [weak self] in
                    if item.delayMs > 0 {
                        try? await Task.sleep(nanoseconds: item.delayMs * 1_000_000)
                    }
                    guard !Task.isCancelled, let self else { return }
                    guard let targetURL = URL(string: item.url) else {
                        self.lastActionNote = "Invalid URL"
                        return
                    }
                    self.openTriggerURL(
                        targetURL,
                        rawURL: signature,
                        label: label,
                        requiresAnyRunningApps: requiresAnyRunningApps
                    )
                }
            }
        }
    }

    /// Opens `targetURL` without stealing focus, honoring the optional watched-app guard.
    private func openTriggerURL(
        _ targetURL: URL,
        rawURL: String,
        label: String,
        requiresAnyRunningApps: [String]
    ) {
        if !requiresAnyRunningApps.isEmpty {
            let active = matchingRunningApps(for: requiresAnyRunningApps)
            activeWatchedApps = active
            guard !active.isEmpty else {
                runtime.recordTriggerOutcome(
                    url: rawURL,
                    label: label,
                    errorMessage: nil,
                    skippedNotRunning: true
                )
                syncStatusOnly()
                return
            }
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(targetURL, configuration: config) { [weak self] _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.runtime.recordTriggerOutcome(
                    url: rawURL,
                    label: label,
                    errorMessage: error?.localizedDescription,
                    skippedNotRunning: false
                )
                self.syncStatusOnly()
            }
        }
    }

    /// Refreshes only the live status fields from Rust without touching form bindings.
    private func syncStatusOnly() {
        guard let state = runtime.getState() else { return }
        let status = state.muactlnStatus
        currentSourceLabel = status.currentSourceLabel
        isPlayingNow = status.isPlayingNow
        lastActionNote = status.lastActionNote
    }

    /// Cancels all pending delayed link trigger tasks.
    private func cancelPendingTrigger() {
        for task in pendingTriggerTasks {
            task.cancel()
        }
        pendingTriggerTasks.removeAll()
    }
}
