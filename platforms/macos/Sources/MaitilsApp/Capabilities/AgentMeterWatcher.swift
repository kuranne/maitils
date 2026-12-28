import Darwin
import Foundation

/// Event-driven watcher for the generic JSON feed (`~/.cache/maitils/agent-meter.json`)
/// plus lightweight incremental log reading for local Antigravity / Claude Code / Codex JSONL sessions.
@MainActor
final class AgentMeterWatcher {
    struct Update: Sendable {
        let source: String
        let used: UInt64
        let limit: UInt64
        let delta: UInt64
    }

    static var defaultFeedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/maitils/agent-meter.json")
    }

    private let onUpdate: @MainActor (Update) -> Void
    private var feedSource: DispatchSourceFileSystemObject?
    private var feedDirSource: DispatchSourceFileSystemObject?
    private var feedFD: Int32 = -1
    private var feedDirFD: Int32 = -1
    private var logTimer: DispatchSourceTimer?

    private var lastFeedUsed: UInt64 = 0
    private var lastFeedSource: String = ""
    private var logOffsets: [String: UInt64] = [:]
    private var logTotals: [String: UInt64] = [:]
    private var windowCache: [String: (mtime: Date, size: UInt64, tokens: UInt64)] = [:]
    private var isRunning = false
    private var watchFeed = true
    private var watchAntigravity = true
    private var watchClaude = true
    private var watchCodex = true
    private var defaultLimit: UInt64 = 200_000
    private var usageBasis: String = "subscription"
    private var quotaWindowHours: Int = 5

    init(onUpdate: @escaping @MainActor (Update) -> Void) {
        self.onUpdate = onUpdate
    }

    func configure(
        enabled: Bool,
        watchFeed: Bool,
        watchAntigravity: Bool,
        watchClaude: Bool,
        watchCodex: Bool,
        defaultLimit: UInt64,
        usageBasis: String = "subscription",
        quotaWindowHours: Int = 5
    ) {
        self.watchFeed = watchFeed
        self.watchAntigravity = watchAntigravity
        self.watchClaude = watchClaude
        self.watchCodex = watchCodex
        self.defaultLimit = max(1_000, defaultLimit)
        self.usageBasis = (usageBasis == "context") ? "context" : "subscription"
        self.quotaWindowHours = max(1, quotaWindowHours)

        guard enabled else {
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
    }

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

    private func readFeedFile() {
        guard isRunning, watchFeed else { return }
        let url = Self.defaultFeedURL
        if feedSource == nil {
            attachFeedFileSource(at: url.path)
        }
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        let source = (json["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "agent"
        let explicitDelta = (json["delta"] as? NSNumber)?.uint64Value

        // Support direct percentage payloads (`remaining_percent` or `used_percent`) from external scripts.
        if let remPct = (json["remaining_percent"] as? NSNumber)?.doubleValue {
            let clamped = max(0, min(100, remPct))
            let limit: UInt64 = 10_000
            let used = UInt64(((100.0 - clamped) * 100.0).rounded())
            let delta = explicitDelta ?? 100
            lastFeedSource = source
            lastFeedUsed = used
            onUpdate(Update(source: source, used: used, limit: limit, delta: delta))
            return
        }
        if let usedPct = (json["used_percent"] as? NSNumber)?.doubleValue {
            let clamped = max(0, min(100, usedPct))
            let limit: UInt64 = 10_000
            let used = UInt64((clamped * 100.0).rounded())
            let delta = explicitDelta ?? 100
            lastFeedSource = source
            lastFeedUsed = used
            onUpdate(Update(source: source, used: used, limit: limit, delta: delta))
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
        onUpdate(Update(source: source, used: used, limit: limit, delta: delta))
    }

    private func stopFeedWatcher() {
        feedSource?.cancel()
        feedSource = nil
        feedFD = -1
        feedDirSource?.cancel()
        feedDirSource = nil
        feedDirFD = -1
    }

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

        if watchAntigravity {
            let root = home.appendingPathComponent(".gemini/antigravity/brain")
            if let file = newestAntigravityTranscript(under: root) {
                let windowSum = (usageBasis == "subscription")
                    ? sumAntigravityWindowTokens(under: root, since: cutoff)
                    : nil
                readIncrementalAntigravityJSONL(file, windowUsed: windowSum)
            }
        }
        if watchClaude {
            let root = home.appendingPathComponent(".claude/projects")
            if let file = newestJSONL(under: root) {
                let windowSum = (usageBasis == "subscription")
                    ? sumJSONLWindowTokens(under: root, since: cutoff)
                    : nil
                readIncrementalJSONL(file, sourceLabel: "claude", windowUsed: windowSum)
            }
        }
        if watchCodex {
            let root = home.appendingPathComponent(".codex/sessions")
            if let file = newestJSONL(under: root) {
                let windowSum = (usageBasis == "subscription")
                    ? sumJSONLWindowTokens(under: root, since: cutoff)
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

    private func sumAntigravityWindowTokens(under brainRoot: URL, since cutoff: Date) -> UInt64 {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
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
            total += cachedFileTokens(url: candidate, mtime: modified, size: size, antigravity: true)
        }
        return total
    }

    private func sumJSONLWindowTokens(under root: URL, since cutoff: Date) -> UInt64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let enumerator = fm.enumerator(
                  at: root,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            let size = UInt64(vals.fileSize ?? 0)
            total += cachedFileTokens(url: url, mtime: modified, size: size, antigravity: false)
        }
        return total
    }

    private func cachedFileTokens(url: URL, mtime: Date, size: UInt64, antigravity: Bool) -> UInt64 {
        let key = url.path
        if let hit = windowCache[key], hit.mtime == mtime && hit.size == size {
            return hit.tokens
        }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return 0
        }
        var sum: UInt64 = 0
        for line in text.split(separator: "\n") {
            let lineData = Data(line.utf8)
            if antigravity {
                guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { continue }
                let inp = (obj["input_tokens"] as? NSNumber)?.uint64Value ?? 0
                let out = (obj["output_tokens"] as? NSNumber)?.uint64Value ?? 0
                sum += inp + out
            } else {
                sum += extractTokenDelta(from: lineData)
            }
        }
        windowCache[key] = (mtime: mtime, size: size, tokens: sum)
        return sum
    }

    private func readIncrementalAntigravityJSONL(_ url: URL, windowUsed: UInt64?) {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64 else {
            return
        }

        // First sighting jumps to EOF so opening Maitils never triggers a stale popup.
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
            for line in text.split(separator: "\n") {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    continue
                }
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
            guard delta > 0 else { return }
            if usageBasis == "subscription" {
                let totalUsed = windowUsed ?? delta
                onUpdate(Update(source: sourceLabel, used: totalUsed, limit: 0, delta: delta))
            } else {
                let used = latestContextUsed > 0 ? latestContextUsed : delta
                let limit = Self.inferredContextLimit(forModel: detectedModel, fallback: 1_000_000)
                onUpdate(Update(source: sourceLabel, used: used, limit: limit, delta: delta))
            }
        } catch {
            return
        }
    }

    private static func inferredContextLimit(forModel model: String, fallback: UInt64) -> UInt64 {
        let lower = model.lowercased()
        if lower.contains("gemini") || lower.contains("antigravity") || lower.contains("1m") {
            return 1_000_000
        }
        return fallback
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

    private func readIncrementalJSONL(_ url: URL, sourceLabel: String, windowUsed: UInt64?) {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64 else {
            return
        }

        // First sighting jumps to EOF so opening Maitils never triggers a stale popup.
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
            for line in text.split(separator: "\n") {
                delta += extractTokenDelta(from: Data(line.utf8))
            }
            guard delta > 0 else { return }
            let nextTotal = (logTotals[path] ?? 0) + delta
            logTotals[path] = nextTotal
            if usageBasis == "subscription" {
                let totalUsed = windowUsed ?? nextTotal
                onUpdate(Update(source: sourceLabel, used: totalUsed, limit: 0, delta: delta))
            } else {
                onUpdate(Update(source: sourceLabel, used: nextTotal, limit: defaultLimit, delta: delta))
            }
        } catch {
            return
        }
    }

    private func extractTokenDelta(from lineData: Data) -> UInt64 {
        guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
            return 0
        }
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
}
