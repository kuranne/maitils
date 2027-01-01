import AppKit
import Darwin
import Foundation

/// Unified event-driven watcher for `~/.cache/maitils/agent-noti.json` (plus legacy `agent-meter.json`)
/// and single-pass incremental JSONL tailing for Antigravity, Claude Code, and Codex sessions.
///
/// Emits both token usage updates (`MeterUpdate`) using accurate per-line timestamp rolling windows
/// and lifecycle alerts (`Signal`: `done` / `approval` / `error`) with automatic source app learning.
/// All JSONL file I/O and parsing execute off the main thread inside `AgentNotiLogScanner` using
/// chunked byte-offset streaming, byte pre-filtering, and `autoreleasepool` to keep memory flat.
@MainActor
final class AgentNotiWatcher {
    struct MeterUpdate: Sendable {
        let source: String
        let used: UInt64
        let limit: UInt64
        let delta: UInt64
    }

    struct Signal: Sendable {
        let source: String
        let state: String
        let title: String?
        let subtitle: String?
        let targetApp: String?
        let isForeground: Bool
    }

    fileprivate struct ScanConfig: Sendable {
        let meterEnabled: Bool
        let pingEnabled: Bool
        let watchAntigravity: Bool
        let watchClaude: Bool
        let watchCodex: Bool
        let defaultLimit: UInt64
        let usageBasis: String
        let quotaWindowHours: Int
    }

    fileprivate struct SignalEvent: Sendable {
        let source: String
        let state: String
    }

    fileprivate struct ScanOutcome: Sendable {
        var meterUpdates: [MeterUpdate] = []
        var signals: [SignalEvent] = []
        var activeSources: [String] = []
    }

    static var defaultFeedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/maitils/agent-noti.json")
    }

    static var legacyFeedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/maitils/agent-meter.json")
    }

    private let onMeterUpdate: @MainActor (MeterUpdate) -> Void
    private let onSignal: @MainActor (Signal) -> Void
    private let scanner = AgentNotiLogScanner()

    private var feedSource: DispatchSourceFileSystemObject?
    private var feedDirSource: DispatchSourceFileSystemObject?
    private var feedFD: Int32 = -1
    private var feedDirFD: Int32 = -1
    private var scanTask: Task<Void, Never>?

    private var lastFeedUsed: UInt64 = 0
    private var lastFeedSource: String = ""
    private var lastFeedFingerprint: String = ""
    private var lastActiveAppBySource: [String: String] = [:]
    private var lastSignalDateByKey: [String: Date] = [:]

    private var isRunning = false
    private var meterEnabled = true
    private var pingEnabled = true
    private var watchFeed = true
    private var watchAntigravity = true
    private var watchClaude = true
    private var watchCodex = true
    private var defaultLimit: UInt64 = 200_000
    private var usageBasis: String = "subscription"
    private var quotaWindowHours: Int = 5
    private var cooldownSecs: Double = 5.0

    init(
        onMeterUpdate: @escaping @MainActor (MeterUpdate) -> Void,
        onSignal: @escaping @MainActor (Signal) -> Void
    ) {
        self.onMeterUpdate = onMeterUpdate
        self.onSignal = onSignal
    }

    func configure(
        enabled: Bool,
        meterEnabled: Bool,
        pingEnabled: Bool,
        watchFeed: Bool,
        watchAntigravity: Bool,
        watchClaude: Bool,
        watchCodex: Bool,
        defaultLimit: UInt64,
        usageBasis: String = "subscription",
        quotaWindowHours: Int = 5,
        cooldownSecs: Double = 5.0
    ) {
        self.meterEnabled = meterEnabled
        self.pingEnabled = pingEnabled
        self.watchFeed = watchFeed
        self.watchAntigravity = watchAntigravity
        self.watchClaude = watchClaude
        self.watchCodex = watchCodex
        self.defaultLimit = max(1_000, defaultLimit)
        self.usageBasis = (usageBasis == "context") ? "context" : "subscription"
        self.quotaWindowHours = max(1, quotaWindowHours)
        self.cooldownSecs = max(0.0, cooldownSecs)

        let hasActiveFeature = meterEnabled || pingEnabled
        guard enabled, hasActiveFeature else {
            stop()
            return
        }
        isRunning = true

        if watchFeed {
            startFeedWatcher()
        } else {
            stopFeedWatcher()
        }

        if watchAntigravity || watchClaude || watchCodex {
            startLogWatcher()
        } else {
            stopLogWatcher()
        }
    }

    func stop() {
        isRunning = false
        stopFeedWatcher()
        stopLogWatcher()
        lastSignalDateByKey.removeAll()
    }

    // MARK: - Feed Watcher

    private func startFeedWatcher() {
        stopFeedWatcher()
        let feedURL = Self.defaultFeedURL
        let dirURL = feedURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let dirFD = open(dirURL.path, O_EVTONLY)
        if dirFD >= 0 {
            feedDirFD = dirFD
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .rename],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.readFeedFile()
                }
            }
            source.setCancelHandler {
                close(dirFD)
            }
            source.resume()
            feedDirSource = source
        }

        attachFeedFileSource(at: feedURL.path)
    }

    private func attachFeedFileSource(at path: String) {
        feedSource?.cancel()
        feedSource = nil
        feedFD = -1

        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        feedFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.readFeedFile()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        feedSource = source
    }

    private func newestExistingFeedURL() -> URL? {
        let primary = Self.defaultFeedURL
        let legacy = Self.legacyFeedURL
        let primaryDate = fileModificationDate(primary)
        let legacyDate = fileModificationDate(legacy)

        switch (primaryDate, legacyDate) {
        case (let p?, let l?):
            return p >= l ? primary : legacy
        case (_?, nil):
            return primary
        case (nil, _?):
            return legacy
        case (nil, nil):
            return nil
        }
    }

    private func fileModificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]).contentModificationDate
    }

    private func readFeedFile() {
        guard isRunning, watchFeed else { return }
        if feedSource == nil {
            attachFeedFileSource(at: Self.defaultFeedURL.path)
        }
        guard let url = newestExistingFeedURL(),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fingerprint = "\(url.lastPathComponent)|\(mtime)|\(data.count)|\(data.hashValue)"
        guard fingerprint != lastFeedFingerprint else { return }
        lastFeedFingerprint = fingerprint

        let source = (json["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "agent"
        let sourceKey = Self.canonicalSourceKey(source)

        // Optional lifecycle ping signal
        if pingEnabled, let rawState = (json["state"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawState.isEmpty {
            let title = json["title"] as? String
            let subtitle = json["subtitle"] as? String
            let explicitApp = (json["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetApp = (explicitApp?.isEmpty == false) ? explicitApp : lastActiveAppBySource[sourceKey]
            onSignal(
                Signal(
                    source: source,
                    state: rawState,
                    title: title,
                    subtitle: subtitle,
                    targetApp: targetApp,
                    isForeground: isTargetAppForeground(targetApp)
                )
            )
        }

        // Optional token meter update
        guard meterEnabled else { return }
        let explicitDelta = (json["delta"] as? NSNumber)?.uint64Value

        if let remPct = (json["remaining_percent"] as? NSNumber)?.doubleValue {
            let clamped = max(0, min(100, remPct))
            let limit: UInt64 = 10_000
            let used = UInt64(((100.0 - clamped) * 100.0).rounded())
            let delta = explicitDelta ?? 100
            lastFeedSource = source
            lastFeedUsed = used
            onMeterUpdate(MeterUpdate(source: source, used: used, limit: limit, delta: delta))
            return
        }
        if let usedPct = (json["used_percent"] as? NSNumber)?.doubleValue {
            let clamped = max(0, min(100, usedPct))
            let limit: UInt64 = 10_000
            let used = UInt64((clamped * 100.0).rounded())
            let delta = explicitDelta ?? 100
            lastFeedSource = source
            lastFeedUsed = used
            onMeterUpdate(MeterUpdate(source: source, used: used, limit: limit, delta: delta))
            return
        }

        let used = (json["used"] as? NSNumber)?.uint64Value ?? 0
        let rawLimit = (json["limit"] as? NSNumber)?.uint64Value ?? 0

        let delta: UInt64
        if let explicitDelta, explicitDelta > 0 {
            delta = explicitDelta
        } else if source == lastFeedSource && used > lastFeedUsed {
            delta = used - lastFeedUsed
        } else if used > 0 && lastFeedSource != source {
            delta = used
        } else {
            delta = 0
        }

        lastFeedSource = source
        lastFeedUsed = used

        guard delta > 0 else { return }
        let limit = rawLimit > 0 ? rawLimit : (usageBasis == "subscription" ? 0 : defaultLimit)
        onMeterUpdate(MeterUpdate(source: source, used: used, limit: limit, delta: delta))
    }

    private func stopFeedWatcher() {
        feedSource?.cancel()
        feedSource = nil
        feedFD = -1
        feedDirSource?.cancel()
        feedDirSource = nil
        feedDirFD = -1
    }

    // MARK: - Background Log Watcher

    private func currentScanConfig() -> ScanConfig {
        ScanConfig(
            meterEnabled: meterEnabled,
            pingEnabled: pingEnabled,
            watchAntigravity: watchAntigravity,
            watchClaude: watchClaude,
            watchCodex: watchCodex,
            defaultLimit: defaultLimit,
            usageBasis: usageBasis,
            quotaWindowHours: quotaWindowHours
        )
    }

    private func startLogWatcher() {
        guard scanTask == nil else { return }
        scanTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, self.isRunning else { break }
                let config = self.currentScanConfig()
                let outcome = await self.scanner.scan(config: config)
                guard !Task.isCancelled, self.isRunning else { break }
                self.apply(outcome: outcome)
            }
        }
    }

    private func stopLogWatcher() {
        scanTask?.cancel()
        scanTask = nil
        let scanner = self.scanner
        Task {
            await scanner.reset()
        }
    }

    private func apply(outcome: ScanOutcome) {
        for sourceKey in outcome.activeSources {
            recordFrontmostApp(for: sourceKey)
        }
        for update in outcome.meterUpdates {
            onMeterUpdate(update)
        }
        for signal in outcome.signals {
            emitLogSignal(source: signal.source, state: signal.state)
        }
    }

    private func recordFrontmostApp(for sourceKey: String) {
        if let bid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, !bid.isEmpty {
            lastActiveAppBySource[sourceKey] = bid
        }
    }

    private func emitLogSignal(source: String, state: String) {
        let now = Date()
        let key = "\(source)|\(state)"
        if let last = lastSignalDateByKey[key], now.timeIntervalSince(last) < cooldownSecs {
            return
        }
        lastSignalDateByKey[key] = now

        let targetApp = lastActiveAppBySource[Self.canonicalSourceKey(source)]
        onSignal(
            Signal(
                source: source,
                state: state,
                title: nil,
                subtitle: nil,
                targetApp: targetApp,
                isForeground: isTargetAppForeground(targetApp)
            )
        )
    }

    private func isTargetAppForeground(_ targetApp: String?) -> Bool {
        guard let target = targetApp?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty,
              let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return false
        }
        return front.caseInsensitiveCompare(target) == .orderedSame
    }

    // MARK: - Helpers

    fileprivate static func canonicalSourceKey(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("antigravity") { return "antigravity" }
        if lower.hasPrefix("claude") { return "claude" }
        if lower.hasPrefix("codex") { return "codex" }
        return lower.isEmpty ? "agent" : lower
    }

    /// Returns deduplicated normalized aliases so URL Hook target filters match either
    /// display labels (e.g. `"Claude Code"`) or short names (e.g. `"claude"`).
    static func sourceAliases(for rawSource: String) -> [String] {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lower = trimmed.lowercased()
        var aliases: [String] = []
        func appendUnique(_ value: String) {
            if !value.isEmpty && !aliases.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                aliases.append(value)
            }
        }
        appendUnique(trimmed)
        appendUnique(lower)
        if lower.contains("claude") {
            appendUnique("claude")
            appendUnique("Claude Code")
        } else if lower.contains("antigravity") || lower.contains("gemini") {
            appendUnique("antigravity")
            appendUnique("Antigravity")
        } else if lower.contains("codex") {
            appendUnique("codex")
            appendUnique("Codex")
        }
        return aliases
    }
}

/// Off-main-thread JSONL tailer and rolling-window token accountant.
///
/// Streams only newly appended bytes in 64 KB chunks, pre-filters lines before calling
/// `JSONSerialization`, and wraps per-line parsing in `autoreleasepool` so large transcripts
/// never inflate process memory or block the main run loop.
private actor AgentNotiLogScanner {
    private struct TokenEntry {
        let ts: TimeInterval
        let tokens: UInt64
    }

    private struct WindowCacheEntry {
        var mtime: Date
        var offset: UInt64
        var entries: [TokenEntry]
    }

    private enum LogSource: String {
        case antigravity
        case claude
        case codex
    }

    private static let sevenDaysSeconds: TimeInterval = 7 * 24 * 3600
    private static let antigravityApprovalTools: Set<String> = [
        "ask_question",
        "notify_user",
        "request_approval",
    ]
    private static let claudeApprovalTools: Set<String> = [
        "AskUserQuestion",
        "ExitPlanMode",
    ]
    private static let codexDoneTypes: Set<String> = [
        "task_complete",
        "agent_message",
    ]
    private static let codexApprovalTypes: Set<String> = [
        "exec_approval_request",
        "apply_patch_approval_request",
        "request_user_input",
    ]
    private static let codexErrorTypes: Set<String> = [
        "error",
        "turn_aborted",
    ]
    private static let readChunkSize = 65_536
    private static let maxLineBytes = 4 * 1024 * 1024
    private static let newlineByte: UInt8 = 0x0A
    private static let inputTokensNeedle = Data("\"input_tokens\"".utf8)
    private static let outputTokensNeedle = Data("\"output_tokens\"".utf8)
    private static let usageNeedle = Data("\"usage\"".utf8)

    // Instance-owned formatters stay strictly isolated to this actor (safe under Swift 6).
    private let isoFormatterFractional: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private let isoFormatterStandard: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()

    private var logOffsets: [String: UInt64] = [:]
    private var logTotals: [String: UInt64] = [:]
    private var windowCaches: [LogSource: [String: WindowCacheEntry]] = [:]

    func reset() {
        logOffsets.removeAll()
        logTotals.removeAll()
        windowCaches.removeAll()
    }

    func scan(config: AgentNotiWatcher.ScanConfig) -> AgentNotiWatcher.ScanOutcome {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cutoff = Date().addingTimeInterval(-Double(config.quotaWindowHours) * 3600.0)
        let sevenDayCutoff = Date().addingTimeInterval(-Self.sevenDaysSeconds)
        let needsWindowSum = config.meterEnabled && config.usageBasis == "subscription"

        var outcome = AgentNotiWatcher.ScanOutcome()

        if config.watchAntigravity {
            let root = home.appendingPathComponent(".gemini/antigravity/brain")
            if let file = newestAntigravityTranscript(under: root) {
                scanAntigravity(
                    file: file,
                    root: root,
                    config: config,
                    needsWindowSum: needsWindowSum,
                    cutoff: cutoff,
                    cacheSince: sevenDayCutoff,
                    outcome: &outcome
                )
            }
        }
        if config.watchClaude {
            let root = home.appendingPathComponent(".claude/projects")
            if let file = newestJSONL(under: root) {
                scanGeneric(
                    file: file,
                    root: root,
                    source: .claude,
                    config: config,
                    needsWindowSum: needsWindowSum,
                    cutoff: cutoff,
                    cacheSince: sevenDayCutoff,
                    outcome: &outcome
                )
            }
        }
        if config.watchCodex {
            let root = home.appendingPathComponent(".codex/sessions")
            if let file = newestJSONL(under: root) {
                scanGeneric(
                    file: file,
                    root: root,
                    source: .codex,
                    config: config,
                    needsWindowSum: needsWindowSum,
                    cutoff: cutoff,
                    cacheSince: sevenDayCutoff,
                    outcome: &outcome
                )
            }
        }

        return outcome
    }

    // MARK: - Incremental Tailers

    private func scanAntigravity(
        file url: URL,
        root: URL,
        config: AgentNotiWatcher.ScanConfig,
        needsWindowSum: Bool,
        cutoff: Date,
        cacheSince: Date,
        outcome: inout AgentNotiWatcher.ScanOutcome
    ) {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64 else {
            return
        }

        // First sighting jumps to EOF so opening Maitils never triggers a stale HUD or alert.
        guard let prevOffset = logOffsets[path] else {
            logOffsets[path] = fileSize
            return
        }
        let startOffset = fileSize < prevOffset ? 0 : prevOffset
        guard fileSize > startOffset else { return }

        var delta: UInt64 = 0
        var latestContextUsed: UInt64 = 0
        var detectedModel = ""
        var sourceLabel = "antigravity"
        var pendingSignal: String?
        var sawUserInput = false

        let nextOffset = forEachCompleteLine(in: url, fromOffset: startOffset) { line in
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                return
            }
            let type = (obj["type"] as? String) ?? ""
            let status = (obj["status"] as? String) ?? ""

            if type == "USER_INPUT" {
                sawUserInput = true
            }

            if config.pingEnabled {
                if status == "ERROR" || type == "ERROR" {
                    pendingSignal = "error"
                } else if type == "PLANNER_RESPONSE" {
                    if let toolCalls = obj["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                        let needsApproval = toolCalls.contains { tc in
                            let name = (tc["name"] as? String)
                                ?? ((tc["function"] as? [String: Any])?["name"] as? String)
                                ?? ""
                            return Self.antigravityApprovalTools.contains(name)
                        }
                        if needsApproval {
                            pendingSignal = "approval"
                        }
                    } else if status == "DONE" {
                        let content = (obj["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !content.isEmpty {
                            pendingSignal = "done"
                        }
                    }
                }
            }

            if config.meterEnabled {
                let inp = (obj["input_tokens"] as? NSNumber)?.uint64Value ?? 0
                let cache = (obj["cache_read_tokens"] as? NSNumber)?.uint64Value ?? 0
                let out = (obj["output_tokens"] as? NSNumber)?.uint64Value ?? 0
                let contextTotal = inp + cache + out
                let fresh = inp + out
                if contextTotal > 0 {
                    delta += fresh > 0 ? fresh : contextTotal
                    latestContextUsed = contextTotal
                    if let model = obj["model"] as? String {
                        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            detectedModel = trimmed
                            sourceLabel = "antigravity (\(trimmed))"
                        }
                    }
                }
            }
        }

        if let nextOffset {
            logOffsets[path] = nextOffset
        }
        if sawUserInput {
            outcome.activeSources.append("antigravity")
        }

        if config.meterEnabled && delta > 0 {
            if needsWindowSum {
                let totalUsed = sumAntigravityWindowTokens(under: root, since: cutoff, cacheSince: cacheSince)
                outcome.meterUpdates.append(
                    AgentNotiWatcher.MeterUpdate(source: sourceLabel, used: totalUsed, limit: 0, delta: delta)
                )
            } else if config.usageBasis == "subscription" {
                outcome.meterUpdates.append(
                    AgentNotiWatcher.MeterUpdate(source: sourceLabel, used: delta, limit: 0, delta: delta)
                )
            } else {
                let used = latestContextUsed > 0 ? latestContextUsed : delta
                let limit = Self.inferredContextLimit(forModel: detectedModel, fallback: 1_000_000)
                outcome.meterUpdates.append(
                    AgentNotiWatcher.MeterUpdate(source: sourceLabel, used: used, limit: limit, delta: delta)
                )
            }
        }

        if let pendingSignal {
            outcome.signals.append(AgentNotiWatcher.SignalEvent(source: "antigravity", state: pendingSignal))
        }
    }

    private func scanGeneric(
        file url: URL,
        root: URL,
        source: LogSource,
        config: AgentNotiWatcher.ScanConfig,
        needsWindowSum: Bool,
        cutoff: Date,
        cacheSince: Date,
        outcome: inout AgentNotiWatcher.ScanOutcome
    ) {
        let path = url.path
        let sourceLabel = source.rawValue
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64 else {
            return
        }

        // First sighting jumps to EOF so opening Maitils never triggers a stale HUD or alert.
        guard let prevOffset = logOffsets[path] else {
            logOffsets[path] = fileSize
            logTotals[path] = 0
            return
        }
        let startOffset = fileSize < prevOffset ? 0 : prevOffset
        guard fileSize > startOffset else { return }

        var delta: UInt64 = 0
        var pendingSignal: String?
        var sawUserMessage = false

        let nextOffset = forEachCompleteLine(in: url, fromOffset: startOffset) { line in
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                return
            }
            let result: (signal: String?, sawUser: Bool) = switch source {
            case .claude:
                inspectClaudeLine(obj, pingEnabled: config.pingEnabled)
            case .codex:
                inspectCodexLine(obj, pingEnabled: config.pingEnabled)
            case .antigravity:
                (nil, false)
            }
            if result.sawUser {
                sawUserMessage = true
            }
            if let sig = result.signal {
                pendingSignal = sig
            }
            if config.meterEnabled {
                delta += Self.extractGenericTokens(from: obj)
            }
        }

        if let nextOffset {
            logOffsets[path] = nextOffset
        }
        if sawUserMessage {
            outcome.activeSources.append(sourceLabel)
        }

        if config.meterEnabled && delta > 0 {
            let nextTotal = (logTotals[path] ?? 0) + delta
            logTotals[path] = nextTotal
            if needsWindowSum {
                let totalUsed = sumJSONLWindowTokens(under: root, source: source, since: cutoff, cacheSince: cacheSince)
                outcome.meterUpdates.append(
                    AgentNotiWatcher.MeterUpdate(source: sourceLabel, used: totalUsed, limit: 0, delta: delta)
                )
            } else if config.usageBasis == "subscription" {
                outcome.meterUpdates.append(
                    AgentNotiWatcher.MeterUpdate(source: sourceLabel, used: nextTotal, limit: 0, delta: delta)
                )
            } else {
                outcome.meterUpdates.append(
                    AgentNotiWatcher.MeterUpdate(source: sourceLabel, used: nextTotal, limit: config.defaultLimit, delta: delta)
                )
            }
        }

        if let pendingSignal {
            outcome.signals.append(AgentNotiWatcher.SignalEvent(source: sourceLabel, state: pendingSignal))
        }
    }

    // MARK: - Rolling Window Accounting (Incremental Byte-Offset Cache)

    private func sumAntigravityWindowTokens(under brainRoot: URL, since cutoff: Date, cacheSince: Date) -> UInt64 {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            windowCaches[.antigravity] = nil
            return 0
        }
        let cutoffTs = cutoff.timeIntervalSince1970
        let cacheCutoffTs = cacheSince.timeIntervalSince1970
        var seenPaths = Set<String>()
        var total: UInt64 = 0
        for child in children {
            let candidate = child.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let vals = try? candidate.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            seenPaths.insert(candidate.path)
            let size = UInt64(vals.fileSize ?? 0)
            total += cachedWindowTokens(
                url: candidate,
                source: .antigravity,
                mtime: modified,
                size: size,
                cutoffTs: cutoffTs,
                cacheCutoffTs: cacheCutoffTs
            )
        }
        pruneCache(for: .antigravity, keeping: seenPaths)
        return total
    }

    private func sumJSONLWindowTokens(
        under root: URL,
        source: LogSource,
        since cutoff: Date,
        cacheSince: Date
    ) -> UInt64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let enumerator = fm.enumerator(
                  at: root,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            windowCaches[source] = nil
            return 0
        }
        let cutoffTs = cutoff.timeIntervalSince1970
        let cacheCutoffTs = cacheSince.timeIntervalSince1970
        var seenPaths = Set<String>()
        var total: UInt64 = 0
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            seenPaths.insert(url.path)
            let size = UInt64(vals.fileSize ?? 0)
            total += cachedWindowTokens(
                url: url,
                source: source,
                mtime: modified,
                size: size,
                cutoffTs: cutoffTs,
                cacheCutoffTs: cacheCutoffTs
            )
        }
        pruneCache(for: source, keeping: seenPaths)
        return total
    }

    /// Incrementally parses only newly appended bytes for each JSONL file and caches
    /// compact `(timestamp, tokens)` pairs for the last 7 days.
    private func cachedWindowTokens(
        url: URL,
        source: LogSource,
        mtime: Date,
        size: UInt64,
        cutoffTs: TimeInterval,
        cacheCutoffTs: TimeInterval
    ) -> UInt64 {
        let key = url.path
        var sourceCache = windowCaches[source] ?? [:]
        var entry = sourceCache[key] ?? WindowCacheEntry(mtime: mtime, offset: 0, entries: [])

        if size < entry.offset {
            entry.offset = 0
            entry.entries.removeAll(keepingCapacity: false)
        }

        if size == entry.offset && mtime == entry.mtime {
            // Exact cache hit: zero disk I/O.
        } else if size > entry.offset {
            let fallbackTs = mtime.timeIntervalSince1970
            let isAntigravity = (source == .antigravity)
            var appended: [TokenEntry] = []

            let nextOffset = forEachCompleteLine(in: url, fromOffset: entry.offset) { line in
                if isAntigravity {
                    guard line.range(of: Self.inputTokensNeedle) != nil
                        || line.range(of: Self.outputTokensNeedle) != nil else {
                        return
                    }
                } else {
                    guard line.range(of: Self.usageNeedle) != nil else {
                        return
                    }
                }
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                    return
                }
                let tokens = isAntigravity
                    ? Self.extractAntigravityTokens(from: obj)
                    : Self.extractGenericTokens(from: obj)
                guard tokens > 0 else { return }
                let ts = parseLineTimestamp(from: obj) ?? fallbackTs
                if ts >= cacheCutoffTs {
                    appended.append(TokenEntry(ts: ts, tokens: tokens))
                }
            }

            if let nextOffset {
                entry.offset = nextOffset
            }
            entry.mtime = mtime
            if !appended.isEmpty {
                entry.entries.append(contentsOf: appended)
            }
            if !entry.entries.isEmpty {
                entry.entries.removeAll { $0.ts < cacheCutoffTs }
            }
            sourceCache[key] = entry
            windowCaches[source] = sourceCache
        } else {
            entry.mtime = mtime
            if !entry.entries.isEmpty {
                entry.entries.removeAll { $0.ts < cacheCutoffTs }
            }
            sourceCache[key] = entry
            windowCaches[source] = sourceCache
        }

        return entry.entries.reduce(into: UInt64(0)) { acc, item in
            if item.ts >= cutoffTs {
                acc &+= item.tokens
            }
        }
    }

    private func pruneCache(for source: LogSource, keeping seenPaths: Set<String>) {
        guard var cache = windowCaches[source] else { return }
        if seenPaths.isEmpty {
            cache.removeAll()
        } else {
            cache = cache.filter { seenPaths.contains($0.key) }
        }
        windowCaches[source] = cache.isEmpty ? nil : cache
    }

    /// Streams complete `\n`-terminated lines starting at `startOffset` in 64 KB chunks.
    /// Returns the new byte offset immediately past the last processed byte (or past skipped
    /// bytes of an oversized single line), leaving any partial trailing line for the next tick.
    private func forEachCompleteLine(
        in url: URL,
        fromOffset startOffset: UInt64,
        handler: (Data) -> Void
    ) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: startOffset)
        } catch {
            return nil
        }

        var consumedBytes = startOffset
        var pending = Data()
        var droppingOversizedLine = false

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: Self.readChunkSize)
            } catch {
                return consumedBytes
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }

            var lineStart = chunk.startIndex
            while let nlIndex = chunk[lineStart...].firstIndex(of: Self.newlineByte) {
                let segment = chunk[lineStart..<nlIndex]
                if droppingOversizedLine {
                    consumedBytes &+= UInt64(segment.count + 1)
                    droppingOversizedLine = false
                    pending = Data()
                } else {
                    let lineData: Data
                    if pending.isEmpty {
                        lineData = Data(segment)
                        consumedBytes &+= UInt64(segment.count + 1)
                    } else {
                        pending.append(segment)
                        lineData = pending
                        consumedBytes &+= UInt64(pending.count + 1)
                        pending = Data()
                    }
                    if !lineData.isEmpty {
                        autoreleasepool {
                            handler(lineData)
                        }
                    }
                }
                lineStart = chunk.index(after: nlIndex)
            }

            if lineStart < chunk.endIndex {
                let tail = chunk[lineStart..<chunk.endIndex]
                if droppingOversizedLine {
                    // Advance past discarded oversized bytes so the next tick does not re-scan them.
                    consumedBytes &+= UInt64(tail.count)
                } else if pending.count + tail.count > Self.maxLineBytes {
                    consumedBytes &+= UInt64(pending.count + tail.count)
                    pending = Data()
                    droppingOversizedLine = true
                } else {
                    pending.append(tail)
                }
            }
        }

        return consumedBytes
    }

    // MARK: - Discovery

    /// Checks only direct conversation directories to avoid enumerating media/artifacts.
    private func newestAntigravityTranscript(under brainRoot: URL) -> URL? {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var newestURL: URL?
        var newestDate: Date = .distantPast
        for child in children {
            let candidate = child.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let vals = try? candidate.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate else {
                continue
            }
            if modified > newestDate {
                newestDate = modified
                newestURL = candidate
            }
        }
        return newestURL
    }

    private func newestJSONL(under root: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let enumerator = fm.enumerator(
                  at: root,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return nil
        }

        var newestURL: URL?
        var newestDate: Date = .distantPast
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate else {
                continue
            }
            if modified > newestDate {
                newestDate = modified
                newestURL = url
            }
        }
        return newestURL
    }

    // MARK: - Line Inspection & Parsing Helpers

    private func inspectClaudeLine(_ obj: [String: Any], pingEnabled: Bool) -> (signal: String?, sawUser: Bool) {
        let type = (obj["type"] as? String) ?? ""
        let subtype = (obj["subtype"] as? String) ?? ""

        if type == "user" {
            return (nil, true)
        }
        guard pingEnabled else { return (nil, false) }

        if type == "result" && ((obj["is_error"] as? Bool) == true || subtype == "error") {
            return ("error", false)
        }
        if subtype == "permission_request" {
            return ("approval", false)
        }
        if type == "assistant", let message = obj["message"] as? [String: Any] {
            let contentBlocks = message["content"] as? [[String: Any]] ?? []
            var hasToolUse = false
            for block in contentBlocks where (block["type"] as? String) == "tool_use" {
                hasToolUse = true
                if let name = block["name"] as? String, Self.claudeApprovalTools.contains(name) {
                    return ("approval", false)
                }
            }
            if !hasToolUse && (message["stop_reason"] as? String) == "end_turn" {
                return ("done", false)
            }
        }
        return (nil, false)
    }

    private func inspectCodexLine(_ obj: [String: Any], pingEnabled: Bool) -> (signal: String?, sawUser: Bool) {
        guard (obj["type"] as? String) == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              let pType = payload["type"] as? String else {
            return (nil, false)
        }
        if pType == "user_message" {
            return (nil, true)
        }
        guard pingEnabled else { return (nil, false) }

        if Self.codexErrorTypes.contains(pType) {
            return ("error", false)
        }
        if Self.codexApprovalTypes.contains(pType) {
            return ("approval", false)
        }
        if Self.codexDoneTypes.contains(pType) {
            return ("done", false)
        }
        return (nil, false)
    }

    private func parseLineTimestamp(from obj: [String: Any]) -> TimeInterval? {
        for key in ["created_at", "timestamp"] {
            if let raw = obj[key] as? String {
                if let date = isoFormatterFractional.date(from: raw) ?? isoFormatterStandard.date(from: raw) {
                    return date.timeIntervalSince1970
                }
            } else if let num = obj[key] as? NSNumber {
                let value = num.doubleValue
                if value > 0 {
                    // Normalize millisecond epochs (> year 3000 in seconds) to seconds.
                    return value > 10_000_000_000 ? value / 1000.0 : value
                }
            }
        }
        return nil
    }

    private static func extractAntigravityTokens(from obj: [String: Any]) -> UInt64 {
        let inp = (obj["input_tokens"] as? NSNumber)?.uint64Value ?? 0
        let out = (obj["output_tokens"] as? NSNumber)?.uint64Value ?? 0
        return inp + out
    }

    private static func extractGenericTokens(from obj: [String: Any]) -> UInt64 {
        // Claude Code format: message.usage.{input_tokens, output_tokens}
        if let msg = obj["message"] as? [String: Any],
           let usage = msg["usage"] as? [String: Any] {
            let inp = (usage["input_tokens"] as? NSNumber)?.uint64Value ?? 0
            let out = (usage["output_tokens"] as? NSNumber)?.uint64Value ?? 0
            return inp + out
        }
        // Generic / Codex format: usage.{input_tokens, output_tokens, total_tokens}
        if let usage = obj["usage"] as? [String: Any] {
            if let total = (usage["total_tokens"] as? NSNumber)?.uint64Value {
                return total
            }
            let inp = (usage["input_tokens"] as? NSNumber)?.uint64Value ?? 0
            let out = (usage["output_tokens"] as? NSNumber)?.uint64Value ?? 0
            return inp + out
        }
        return 0
    }

    private static func inferredContextLimit(forModel model: String, fallback: UInt64) -> UInt64 {
        let lower = model.lowercased()
        if lower.contains("gemini") || lower.contains("antigravity") || lower.contains("1m") {
            return 1_000_000
        }
        return fallback
    }
}
