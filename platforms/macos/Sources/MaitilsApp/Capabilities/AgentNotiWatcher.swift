import AppKit
import Darwin
import Foundation

extension Notification.Name {
    static let maitilsAgentNotiEvent = Notification.Name("MaitilsAgentNotiEvent")
}

/// Shared lightweight state bridging `Agent Noti` activity with `URL Hook` rules.
@MainActor
final class AgentNotiStateRegistry {
    static let shared = AgentNotiStateRegistry()

    var isAgentActive: Bool = false
    private(set) var urlHookNeedsAgentEvents: Bool = false
    var onUrlHookInterestChanged: (@MainActor () -> Void)?

    private init() {}

    func setUrlHookNeedsAgentEvents(_ needed: Bool) {
        guard urlHookNeedsAgentEvents != needed else { return }
        urlHookNeedsAgentEvents = needed
        onUrlHookInterestChanged?()
    }
}

/// Unified event-driven watcher for `~/.cache/maitils/agent-noti.json` (plus legacy `agent-meter.json`)
/// and single-pass incremental JSONL tailing for Antigravity, Claude Code, and Codex sessions.
///
/// Emits both token usage updates (`MeterUpdate`) using accurate per-line timestamp rolling windows
/// and lifecycle alerts (`Signal`: `done` / `approval` / `error`) with automatic source app learning.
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

    private struct TokenEntry {
        let ts: TimeInterval
        let tokens: UInt64
    }

    static var defaultFeedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/maitils/agent-noti.json")
    }

    static var legacyFeedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/maitils/agent-meter.json")
    }

    private static let sevenDaysSeconds: TimeInterval = 7 * 24 * 3600

    private static let isoFormatterFractional: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private static let isoFormatterStandard: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()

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

    private let onMeterUpdate: @MainActor (MeterUpdate) -> Void
    private let onSignal: @MainActor (Signal) -> Void

    private var feedSource: DispatchSourceFileSystemObject?
    private var feedDirSource: DispatchSourceFileSystemObject?
    private var feedFD: Int32 = -1
    private var feedDirFD: Int32 = -1
    private var logTimer: DispatchSourceTimer?

    private var lastFeedUsed: UInt64 = 0
    private var lastFeedSource: String = ""
    private var lastFeedFingerprint: String = ""
    private var logOffsets: [String: UInt64] = [:]
    private var logTotals: [String: UInt64] = [:]
    private var windowCache: [String: (mtime: Date, size: UInt64, entries: [TokenEntry])] = [:]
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
        windowCache.removeAll()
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

    // MARK: - Log Watcher (Single Pass for Meter + Signals)

    private func startLogWatcher() {
        guard logTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.scanLatestLogs()
            }
        }
        timer.resume()
        logTimer = timer
    }

    private func stopLogWatcher() {
        logTimer?.cancel()
        logTimer = nil
    }

    private func scanLatestLogs() {
        guard isRunning else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cutoff = Date().addingTimeInterval(-Double(quotaWindowHours) * 3600.0)
        let sevenDayCutoff = Date().addingTimeInterval(-Self.sevenDaysSeconds)
        let needsWindowSum = meterEnabled && usageBasis == "subscription"

        if watchAntigravity {
            let root = home.appendingPathComponent(".gemini/antigravity/brain")
            if let file = newestAntigravityTranscript(under: root) {
                let windowSum = needsWindowSum
                    ? sumAntigravityWindowTokens(under: root, since: cutoff, cacheSince: sevenDayCutoff)
                    : nil
                readIncrementalAntigravityJSONL(file, windowUsed: windowSum)
            }
        }
        if watchClaude {
            let root = home.appendingPathComponent(".claude/projects")
            if let file = newestJSONL(under: root) {
                let windowSum = needsWindowSum
                    ? sumJSONLWindowTokens(under: root, since: cutoff, cacheSince: sevenDayCutoff)
                    : nil
                readIncrementalJSONL(file, sourceLabel: "claude", windowUsed: windowSum)
            }
        }
        if watchCodex {
            let root = home.appendingPathComponent(".codex/sessions")
            if let file = newestJSONL(under: root) {
                let windowSum = needsWindowSum
                    ? sumJSONLWindowTokens(under: root, since: cutoff, cacheSince: sevenDayCutoff)
                    : nil
                readIncrementalJSONL(file, sourceLabel: "codex", windowUsed: windowSum)
            }
        }
    }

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

    private func sumAntigravityWindowTokens(under brainRoot: URL, since cutoff: Date, cacheSince: Date) -> UInt64 {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let cutoffTs = cutoff.timeIntervalSince1970
        let cacheCutoffTs = cacheSince.timeIntervalSince1970
        var total: UInt64 = 0
        for child in children {
            let candidate = child.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let vals = try? candidate.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            let size = UInt64(vals.fileSize ?? 0)
            total += cachedWindowTokens(
                url: candidate,
                mtime: modified,
                size: size,
                antigravity: true,
                cutoffTs: cutoffTs,
                cacheCutoffTs: cacheCutoffTs
            )
        }
        return total
    }

    private func sumJSONLWindowTokens(under root: URL, since cutoff: Date, cacheSince: Date) -> UInt64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let enumerator = fm.enumerator(
                  at: root,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        let cutoffTs = cutoff.timeIntervalSince1970
        let cacheCutoffTs = cacheSince.timeIntervalSince1970
        var total: UInt64 = 0
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            let size = UInt64(vals.fileSize ?? 0)
            total += cachedWindowTokens(
                url: url,
                mtime: modified,
                size: size,
                antigravity: false,
                cutoffTs: cutoffTs,
                cacheCutoffTs: cacheCutoffTs
            )
        }
        return total
    }

    /// Parses and caches per-line `(timestamp, tokens)` entries for the last 7 days so multi-day
    /// conversations accurately count only lines inside the active 5h or 7d rolling window.
    private func cachedWindowTokens(
        url: URL,
        mtime: Date,
        size: UInt64,
        antigravity: Bool,
        cutoffTs: TimeInterval,
        cacheCutoffTs: TimeInterval
    ) -> UInt64 {
        let key = url.path
        let entries: [TokenEntry]
        if let hit = windowCache[key], hit.mtime == mtime && hit.size == size {
            entries = hit.entries
        } else {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else {
                return 0
            }
            let fallbackTs = mtime.timeIntervalSince1970
            var parsed: [TokenEntry] = []
            for line in text.split(separator: "\n") {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    continue
                }
                let tokens = antigravity
                    ? Self.extractAntigravityTokens(from: obj)
                    : Self.extractGenericTokens(from: obj)
                guard tokens > 0 else { continue }
                let ts = Self.parseLineTimestamp(from: obj) ?? fallbackTs
                if ts >= cacheCutoffTs {
                    parsed.append(TokenEntry(ts: ts, tokens: tokens))
                }
            }
            windowCache[key] = (mtime: mtime, size: size, entries: parsed)
            entries = parsed
        }
        return entries.reduce(into: UInt64(0)) { acc, entry in
            if entry.ts >= cutoffTs {
                acc &+= entry.tokens
            }
        }
    }

    private func readIncrementalAntigravityJSONL(_ url: URL, windowUsed: UInt64?) {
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
        guard fileSize > prevOffset, let handle = try? FileHandle(forReadingFrom: url) else {
            return
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: prevOffset)
            let data = try handle.readToEnd() ?? Data()
            logOffsets[path] = prevOffset + UInt64(data.count)
            guard let text = String(data: data, encoding: .utf8) else { return }

            var delta: UInt64 = 0
            var latestContextUsed: UInt64 = 0
            var detectedModel = ""
            var sourceLabel = "antigravity"
            var pendingSignal: String?

            for line in text.split(separator: "\n") {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    continue
                }
                let type = (obj["type"] as? String) ?? ""
                let status = (obj["status"] as? String) ?? ""

                if type == "USER_INPUT" {
                    recordFrontmostApp(for: "antigravity")
                }

                if pingEnabled {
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

                if meterEnabled {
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

            if meterEnabled && delta > 0 {
                if usageBasis == "subscription" {
                    let totalUsed = windowUsed ?? delta
                    onMeterUpdate(MeterUpdate(source: sourceLabel, used: totalUsed, limit: 0, delta: delta))
                } else {
                    let used = latestContextUsed > 0 ? latestContextUsed : delta
                    let limit = Self.inferredContextLimit(forModel: detectedModel, fallback: 1_000_000)
                    onMeterUpdate(MeterUpdate(source: sourceLabel, used: used, limit: limit, delta: delta))
                }
            }

            if let pendingSignal {
                emitLogSignal(source: "antigravity", state: pendingSignal)
            }
        } catch {
            return
        }
    }

    private func readIncrementalJSONL(_ url: URL, sourceLabel: String, windowUsed: UInt64?) {
        let path = url.path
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
        guard fileSize > prevOffset, let handle = try? FileHandle(forReadingFrom: url) else {
            return
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: prevOffset)
            let data = try handle.readToEnd() ?? Data()
            logOffsets[path] = prevOffset + UInt64(data.count)
            guard let text = String(data: data, encoding: .utf8) else { return }

            var delta: UInt64 = 0
            var pendingSignal: String?
            for line in text.split(separator: "\n") {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    continue
                }
                if sourceLabel == "claude" {
                    if let sig = inspectClaudeLine(obj) {
                        pendingSignal = sig
                    }
                } else if sourceLabel == "codex" {
                    if let sig = inspectCodexLine(obj) {
                        pendingSignal = sig
                    }
                }
                if meterEnabled {
                    delta += Self.extractGenericTokens(from: obj)
                }
            }

            if meterEnabled && delta > 0 {
                let nextTotal = (logTotals[path] ?? 0) + delta
                logTotals[path] = nextTotal
                if usageBasis == "subscription" {
                    let totalUsed = windowUsed ?? nextTotal
                    onMeterUpdate(MeterUpdate(source: sourceLabel, used: totalUsed, limit: 0, delta: delta))
                } else {
                    onMeterUpdate(MeterUpdate(source: sourceLabel, used: nextTotal, limit: defaultLimit, delta: delta))
                }
            }

            if let pendingSignal {
                emitLogSignal(source: sourceLabel, state: pendingSignal)
            }
        } catch {
            return
        }
    }

    private func inspectClaudeLine(_ obj: [String: Any]) -> String? {
        let type = (obj["type"] as? String) ?? ""
        let subtype = (obj["subtype"] as? String) ?? ""

        if type == "user" {
            recordFrontmostApp(for: "claude")
            return nil
        }
        guard pingEnabled else { return nil }

        if type == "result" && ((obj["is_error"] as? Bool) == true || subtype == "error") {
            return "error"
        }
        if subtype == "permission_request" {
            return "approval"
        }
        if type == "assistant", let message = obj["message"] as? [String: Any] {
            let contentBlocks = message["content"] as? [[String: Any]] ?? []
            var hasToolUse = false
            for block in contentBlocks where (block["type"] as? String) == "tool_use" {
                hasToolUse = true
                if let name = block["name"] as? String, Self.claudeApprovalTools.contains(name) {
                    return "approval"
                }
            }
            if !hasToolUse && (message["stop_reason"] as? String) == "end_turn" {
                return "done"
            }
        }
        return nil
    }

    private func inspectCodexLine(_ obj: [String: Any]) -> String? {
        guard (obj["type"] as? String) == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              let pType = payload["type"] as? String else {
            return nil
        }
        if pType == "user_message" {
            recordFrontmostApp(for: "codex")
            return nil
        }
        guard pingEnabled else { return nil }

        if Self.codexErrorTypes.contains(pType) {
            return "error"
        }
        if Self.codexApprovalTypes.contains(pType) {
            return "approval"
        }
        if Self.codexDoneTypes.contains(pType) {
            return "done"
        }
        return nil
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

    // MARK: - Parsing Helpers

    private static func canonicalSourceKey(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("antigravity") { return "antigravity" }
        if lower.hasPrefix("claude") { return "claude" }
        if lower.hasPrefix("codex") { return "codex" }
        return lower.isEmpty ? "agent" : lower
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

    private static func parseLineTimestamp(from obj: [String: Any]) -> TimeInterval? {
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

    private static func inferredContextLimit(forModel model: String, fallback: UInt64) -> UInt64 {
        let lower = model.lowercased()
        if lower.contains("gemini") || lower.contains("antigravity") || lower.contains("1m") {
            return 1_000_000
        }
        return fallback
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
