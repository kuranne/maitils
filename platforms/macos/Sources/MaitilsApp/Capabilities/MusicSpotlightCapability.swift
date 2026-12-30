import AppIntents
import AppKit
import Combine
import CoreSpotlight
import Foundation
import MaitilsBridge
import SwiftUI
import UniformTypeIdentifiers

/// Snapshot of the currently playing track returned by `SpotifyBridge` without OAuth.
struct SpotifyTrackSnapshot: Sendable, Equatable {
    let trackID: String
    let uri: String
    let title: String
    let artist: String
    let album: String
    let artworkURL: String
    let durationSec: Double
    let positionSec: Double
    let isPlaying: Bool
    let volume: Int
    let shuffling: Bool
    let repeating: Bool

    var webURL: String? {
        if let id = uri.split(separator: ":").last, uri.hasPrefix("spotify:track:") {
            return "https://open.spotify.com/track/\(id)"
        }
        if uri.hasPrefix("https://") || uri.hasPrefix("http://") {
            return uri
        }
        return nil
    }

    var shortTrackKey: String {
        if !trackID.isEmpty {
            return trackID
                .replacingOccurrences(of: ":", with: "_")
                .replacingOccurrences(of: "/", with: "_")
        }
        return uri
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
    }
}

/// Persisted-in-memory recent track item indexed into CoreSpotlight.
private struct RecentTrackRecord: Sendable {
    let key: String
    let uri: String
    let title: String
    let artist: String
    let album: String
    let durationSec: Double
    let artworkData: Data?
    let playedAt: Date
}

/// Shared registry exposing the active `MusicSpotlightCapability` to `AppIntents` and `AppDelegate`.
@MainActor
final class MusicSpotlightRegistry {
    static let shared = MusicSpotlightRegistry()
    weak var active: MusicSpotlightCapability?

    private init() {}

    func handleSpotlightActivity(identifier: String) -> Bool {
        guard let active else { return false }
        return active.handleSpotlightActivity(identifier: identifier)
    }
}

/// Lightweight Apple Events adapter for Spotify desktop playback (zero polling, never force-launches on reads).
actor SpotifyBridge {
    static let shared = SpotifyBridge()

    private let maxCachedArtworks = 32
    private var artworkCache: [String: Data] = [:]
    private var artworkOrder: [String] = []

    private static let fieldSeparator = "\u{1E}"

    func isPlayerRunning(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    func fetchCurrentTrack(bundleID: String, appName: String) -> SpotifyTrackSnapshot? {
        guard isPlayerRunning(bundleID: bundleID) else { return nil }
        let escapedApp = escapeAppleScript(appName)
        let sep = Self.fieldSeparator
        let script = """
        tell application "\(escapedApp)"
            set pState to (player state as string)
            if pState is "stopped" then
                return "STOPPED"
            end if
            set tID to ""
            try
                set tID to (id of current track as string)
            end try
            set tName to (name of current track as string)
            set tArtist to (artist of current track as string)
            set tAlbum to (album of current track as string)
            set tArt to ""
            try
                set tArt to (artwork url of current track as string)
            end try
            set tDur to (duration of current track as real) / 1000.0
            set tPos to (player position as real)
            set tVol to (sound volume as integer)
            set tShuf to (shuffling as boolean)
            set tRep to (repeating as boolean)
            return pState & "\(sep)" & tID & "\(sep)" & tName & "\(sep)" & tArtist & "\(sep)" & tAlbum & "\(sep)" & tArt & "\(sep)" & (tDur as string) & "\(sep)" & (tPos as string) & "\(sep)" & (tVol as string) & "\(sep)" & (tShuf as string) & "\(sep)" & (tRep as string)
        end tell
        """
        guard let output = runAppleScript(script),
              !output.isEmpty,
              output != "STOPPED" else {
            return nil
        }

        let parts = output.components(separatedBy: sep)
        guard parts.count >= 11 else { return nil }
        let rawID = parts[1]
        let isSpotify = rawID.hasPrefix("spotify:")
            || bundleID.lowercased().contains("spotify")
            || appName.lowercased().contains("spotify")
        let trackID: String
        if let last = rawID.split(separator: ":").last, rawID.hasPrefix("spotify:track:") {
            trackID = String(last)
        } else {
            trackID = rawID
        }
        let resolvedURI: String
        if rawID.hasPrefix("spotify:") {
            resolvedURI = rawID
        } else if isSpotify && !trackID.isEmpty {
            resolvedURI = "spotify:track:\(trackID)"
        } else {
            resolvedURI = rawID
        }
        return SpotifyTrackSnapshot(
            trackID: trackID,
            uri: resolvedURI,
            title: parts[2],
            artist: parts[3],
            album: parts[4],
            artworkURL: parts[5],
            durationSec: Double(parts[6].replacingOccurrences(of: ",", with: ".")) ?? 0,
            positionSec: Double(parts[7].replacingOccurrences(of: ",", with: ".")) ?? 0,
            isPlaying: parts[0].lowercased() == "playing",
            volume: Int(parts[8]) ?? 0,
            shuffling: parts[9].lowercased() == "true",
            repeating: parts[10].lowercased() == "true"
        )
    }

    func fetchArtwork(urlString: String) async -> Data? {
        guard !urlString.isEmpty,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        if let cached = artworkCache[urlString] {
            return cached
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return nil }
            artworkCache[urlString] = data
            artworkOrder.append(urlString)
            if artworkOrder.count > maxCachedArtworks {
                let evicted = artworkOrder.removeFirst()
                artworkCache.removeValue(forKey: evicted)
            }
            return data
        } catch {
            return nil
        }
    }

    func clearArtworkCache() {
        artworkCache.removeAll()
        artworkOrder.removeAll()
    }

    func play(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        return runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to play"#) != nil
    }

    func pause(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        return runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to pause"#) != nil
    }

    func playPause(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        return runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to playpause"#) != nil
    }

    func nextTrack(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        return runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to next track"#) != nil
    }

    func previousTrack(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        return runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to previous track"#) != nil
    }

    func toggleShuffle(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        let app = escapeAppleScript(appName)
        return runAppleScript("""
        tell application "\(app)"
            set shuffling to (not shuffling)
            return (shuffling as string)
        end tell
        """) != nil
    }

    func toggleRepeat(bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        let app = escapeAppleScript(appName)
        return runAppleScript("""
        tell application "\(app)"
            set repeating to (not repeating)
            return (repeating as string)
        end tell
        """) != nil
    }

    func setVolume(_ volume: Int, bundleID: String, appName: String) -> Bool {
        guard isPlayerRunning(bundleID: bundleID) else { return false }
        let clamped = max(0, min(100, volume))
        return runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to set sound volume to \#(clamped)"#) != nil
    }

    func playTrack(uri: String, appName: String) -> Bool {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let app = escapeAppleScript(appName)
        let escapedURI = escapeAppleScript(trimmed)
        return runAppleScript("""
        tell application "\(app)"
            activate
            play track "\(escapedURI)"
        end tell
        """) != nil
    }

    func openApp(bundleID: String, appName: String) {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        _ = runAppleScript(#"tell application "\#(escapeAppleScript(appName))" to activate"#)
    }

    private func runAppleScript(_ source: String) -> String? {
        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let result = script.executeAndReturnError(&errorDict)
        if errorDict != nil { return nil }
        return result.stringValue
    }

    private func escapeAppleScript(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Host capability backing the pure-Rust `music-spotlight` plugin (CoreSpotlight + AppIntents).
@MainActor
final class MusicSpotlightCapability: HostPluginCapability {
    let id = "kuranne/music-spotlight"
    static let spotlightDomainID = "local.kuranne.maitils.music-spotlight"
    static let nowPlayingItemID = "maitils.music-spotlight.now-playing"
    static let recentItemPrefix = "maitils.music-spotlight.recent."

    static let defaultBundleID = "com.spotify.client"
    static let defaultAppName = "Spotify"
    static let defaultKeywords = ["now playing", "spotify", "music", "เพลง"]

    private let runtime: RustRuntime
    private let onDispatchEvent: (PluginUiEventDTO) -> Void
    private let subject = PassthroughSubject<Void, Never>()
    private var notificationObserver: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?

    private var config: [String: Any] = [:]
    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            persistConfig()
            if isEnabled {
                startObserver()
                refreshNowPlaying()
            } else {
                stopObserver()
                clearSpotlightIndex()
            }
            subject.send()
        }
    }

    private(set) var currentSnapshot: SpotifyTrackSnapshot?
    private(set) var currentArtworkData: Data?
    private var recentTracks: [RecentTrackRecord] = []
    private var playbackStateNote: String = "Idle"
    private var statusIsWarning: Bool = false

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var targetBundleID: String {
        let raw = (config["target_app_bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? Self.defaultBundleID : raw
    }

    var targetAppName: String {
        let raw = (config["target_app_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? Self.defaultAppName : raw
    }

    private var indexNowPlaying: Bool {
        (config["index_now_playing"] as? Bool) ?? true
    }

    private var indexRecentTracks: Bool {
        (config["index_recent_tracks"] as? Bool) ?? true
    }

    private var fetchArtworkEnabled: Bool {
        (config["fetch_artwork"] as? Bool) ?? true
    }

    private var allowUrlTriggers: Bool {
        (config["allow_url_triggers"] as? Bool) ?? false
    }

    private var maxRecentTracks: Int {
        max(5, min(100, (config["max_recent_tracks"] as? Int) ?? 20))
    }

    private var nowPlayingAction: String {
        (config["now_playing_action"] as? String) ?? "open_app"
    }

    private var spotlightKeywords: [String] {
        if let list = config["spotlight_keywords"] as? [String] {
            return list
        }
        return Self.defaultKeywords
    }

    init(runtime: RustRuntime, onDispatchEvent: @escaping (PluginUiEventDTO) -> Void = { _ in }) {
        self.runtime = runtime
        self.onDispatchEvent = onDispatchEvent
        loadConfig()
        MusicSpotlightRegistry.shared.active = self
        MusicSpotlightShortcuts.updateAppShortcutParameters()
        if isEnabled {
            startObserver()
            refreshNowPlaying()
        }
    }

    func contextJSON() -> String {
        let nowPlayingLabel: String
        if let snap = currentSnapshot {
            nowPlayingLabel = snap.artist.isEmpty ? snap.title : "\(snap.title) — \(snap.artist)"
        } else {
            nowPlayingLabel = "Nothing playing"
        }

        let dict: [String: Any] = [
            "enabled": isEnabled,
            "now_playing_label": nowPlayingLabel,
            "playback_state_label": playbackStateNote,
            "recent_count_label": "\(recentTracks.count)",
            "status_is_warning": statusIsWarning,
            "index_now_playing": indexNowPlaying,
            "index_recent_tracks": indexRecentTracks,
            "fetch_artwork": fetchArtworkEnabled,
            "allow_url_triggers": allowUrlTriggers,
            "max_recent_tracks": maxRecentTracks,
            "now_playing_action": nowPlayingAction,
            "target_app_bundle_id": targetBundleID,
            "target_app_name": targetAppName,
            "spotlight_keywords": spotlightKeywords,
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
        var shouldRefresh = false
        var shouldRestartObserver = false

        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)):
                    isEnabled = v
                case ("index_now_playing", .bool(let v)):
                    config[key] = v
                    shouldRefresh = true
                case ("index_recent_tracks", .bool(let v)):
                    config[key] = v
                    shouldRefresh = true
                case ("fetch_artwork", .bool(let v)):
                    config[key] = v
                    if !v { currentArtworkData = nil }
                    shouldRefresh = true
                case ("allow_url_triggers", .bool(let v)):
                    config[key] = v
                case ("max_recent_tracks", .int(let v)):
                    config[key] = max(5, min(100, v))
                    trimRecentTracks()
                    shouldRefresh = true
                case ("now_playing_action", .string(let v)):
                    config[key] = v
                case ("target_app_bundle_id", .string(let v)):
                    config[key] = v
                    shouldRestartObserver = true
                    shouldRefresh = true
                case ("target_app_name", .string(let v)):
                    config[key] = v
                    shouldRefresh = true
                default:
                    break
                }
                persistConfig()
            case .listAdd(let key, let value) where key == "spotlight_keywords":
                var list = spotlightKeywords
                if !list.contains(value) {
                    list.append(value)
                    config[key] = list
                    persistConfig()
                    shouldRefresh = true
                }
            case .listRemove(let key, let value) where key == "spotlight_keywords":
                var list = spotlightKeywords
                list.removeAll { $0 == value }
                config[key] = list
                persistConfig()
                shouldRefresh = true
            case .listReplace(let key, let oldValue, let newValue) where key == "spotlight_keywords":
                var list = spotlightKeywords
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty,
                   let idx = list.firstIndex(of: oldValue),
                   !list.enumerated().contains(where: { $0.offset != idx && $0.element == trimmed }) {
                    list[idx] = trimmed
                    config[key] = list
                    persistConfig()
                    shouldRefresh = true
                }
            case .listMove(let key, let fromIndex, let toIndex) where key == "spotlight_keywords":
                var list = spotlightKeywords
                if list.indices.contains(fromIndex), list.indices.contains(toIndex), fromIndex != toIndex {
                    let item = list.remove(at: fromIndex)
                    list.insert(item, at: toIndex)
                    config[key] = list
                    persistConfig()
                    shouldRefresh = true
                }
            case .capabilityAction(let action):
                switch action {
                case "refresh_spotlight":
                    refreshNowPlaying()
                case "clear_recent_tracks":
                    clearRecentHistory()
                default:
                    break
                }
            case .resetDefaults:
                config = [
                    "enabled": true,
                    "index_now_playing": true,
                    "index_recent_tracks": true,
                    "fetch_artwork": true,
                    "allow_url_triggers": false,
                    "max_recent_tracks": 20,
                    "now_playing_action": "open_app",
                    "target_app_bundle_id": Self.defaultBundleID,
                    "target_app_name": Self.defaultAppName,
                    "spotlight_keywords": Self.defaultKeywords,
                ]
                persistConfig()
                isEnabled = true
                shouldRestartObserver = true
                shouldRefresh = true
            default:
                break
            }
        }

        if shouldRestartObserver && isEnabled {
            stopObserver()
            startObserver()
        }
        if shouldRefresh && isEnabled {
            refreshNowPlaying()
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? { nil }
    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id)?.config,
           NSDictionary(dictionary: loaded).isEqual(to: config) {
            return
        }
        loadConfig()
        if isEnabled {
            stopObserver()
            startObserver()
            refreshNowPlaying()
        } else {
            stopObserver()
            clearSpotlightIndex()
        }
        subject.send()
    }

    func refreshPermissionStatus() {
        if isEnabled {
            refreshNowPlaying()
        }
    }

    func shutdown() {
        refreshTask?.cancel()
        refreshTask = nil
        stopObserver()
        clearSpotlightIndex()
        Task { await SpotifyBridge.shared.clearArtworkCache() }
        if MusicSpotlightRegistry.shared.active === self {
            MusicSpotlightRegistry.shared.active = nil
        }
    }

    func refreshNowPlaying() {
        guard isEnabled else { return }
        refreshTask?.cancel()
        let bundleID = targetBundleID
        let appName = targetAppName
        let shouldFetchArt = fetchArtworkEnabled

        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot = await SpotifyBridge.shared.fetchCurrentTrack(bundleID: bundleID, appName: appName)
            guard !Task.isCancelled else { return }

            guard let snapshot else {
                let isRunning = await SpotifyBridge.shared.isPlayerRunning(bundleID: bundleID)
                self.currentSnapshot = nil
                self.currentArtworkData = nil
                self.playbackStateNote = isRunning ? "Stopped" : "\(appName) is not running"
                self.statusIsWarning = false
                self.removeNowPlayingItem()
                self.subject.send()
                return
            }

            let artworkData: Data?
            if shouldFetchArt && !snapshot.artworkURL.isEmpty {
                artworkData = await SpotifyBridge.shared.fetchArtwork(urlString: snapshot.artworkURL)
            } else {
                artworkData = nil
            }
            guard !Task.isCancelled else { return }

            self.currentSnapshot = snapshot
            self.currentArtworkData = artworkData
            self.playbackStateNote = snapshot.isPlaying ? "Playing" : "Paused"
            self.statusIsWarning = false
            self.recordRecentIfNeeded(snapshot: snapshot, artworkData: artworkData)
            self.syncSpotlightIndex()
            self.subject.send()
        }
    }

    func fetchFreshSnapshotForIntent() async -> (SpotifyTrackSnapshot?, Data?) {
        let bundleID = targetBundleID
        let appName = targetAppName
        let snapshot = await SpotifyBridge.shared.fetchCurrentTrack(bundleID: bundleID, appName: appName)
        guard let snapshot else {
            return (nil, nil)
        }
        let art = fetchArtworkEnabled
            ? await SpotifyBridge.shared.fetchArtwork(urlString: snapshot.artworkURL)
            : nil
        currentSnapshot = snapshot
        currentArtworkData = art
        playbackStateNote = snapshot.isPlaying ? "Playing" : "Paused"
        recordRecentIfNeeded(snapshot: snapshot, artworkData: art)
        syncSpotlightIndex()
        subject.send()
        return (snapshot, art)
    }

    func copyCurrentTrackLink() async -> String? {
        let (snapshot, _) = await fetchFreshSnapshotForIntent()
        guard let link = snapshot?.webURL else { return nil }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        return link
    }

    func openTargetPlayer() async {
        await SpotifyBridge.shared.openApp(bundleID: targetBundleID, appName: targetAppName)
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        guard isEnabled else {
            return .failure(PluginBridgeError("Music Spotlight is disabled"))
        }
        let bundleID = targetBundleID
        let appName = targetAppName

        let operation: (@Sendable () async -> Bool)?
        let summary: String
        switch action {
        case "play":
            operation = { await SpotifyBridge.shared.play(bundleID: bundleID, appName: appName) }
            summary = "Music play"
        case "pause":
            operation = { await SpotifyBridge.shared.pause(bundleID: bundleID, appName: appName) }
            summary = "Music pause"
        case "toggle":
            operation = { await SpotifyBridge.shared.playPause(bundleID: bundleID, appName: appName) }
            summary = "Music toggle"
        case "next":
            operation = { await SpotifyBridge.shared.nextTrack(bundleID: bundleID, appName: appName) }
            summary = "Next track"
        case "previous":
            operation = { await SpotifyBridge.shared.previousTrack(bundleID: bundleID, appName: appName) }
            summary = "Previous track"
        case "set_volume":
            let rawLevel: Int
            if case .int(let v) = params["volume"] {
                rawLevel = v
            } else if case .double(let d) = params["volume"] {
                rawLevel = Int(d)
            } else {
                return .failure(PluginBridgeError("Missing integer parameter 'volume'"))
            }
            let clamped = max(0, min(100, rawLevel))
            operation = { await SpotifyBridge.shared.setVolume(clamped, bundleID: bundleID, appName: appName) }
            summary = "Music volume \(clamped)%"
        default:
            return .failure(PluginBridgeError("Unsupported Music Spotlight action '\(action)'"))
        }

        guard let operation else {
            return .failure(PluginBridgeError("Unsupported action"))
        }
        Task { @MainActor [weak self] in
            let ok = await operation()
            if ok {
                try? await Task.sleep(for: .milliseconds(250))
                self?.refreshNowPlaying()
            }
        }
        return .success(summary)
    }

    /// Handles `maitils://kuranne/music-spotlight/<action>[/<arg>]` via `PluginBus`.
    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard isEnabled, bypassExternalGate || allowUrlTriggers else { return false }
        let bundleID = targetBundleID
        let appName = targetAppName

        let operation: (@Sendable () async -> Bool)?
        switch action {
        case "play":
            operation = { await SpotifyBridge.shared.play(bundleID: bundleID, appName: appName) }
        case "pause":
            operation = { await SpotifyBridge.shared.pause(bundleID: bundleID, appName: appName) }
        case "toggle", "playpause", "play-pause", "play_pause":
            operation = { await SpotifyBridge.shared.playPause(bundleID: bundleID, appName: appName) }
        case "next":
            operation = { await SpotifyBridge.shared.nextTrack(bundleID: bundleID, appName: appName) }
        case "previous", "prev":
            operation = { await SpotifyBridge.shared.previousTrack(bundleID: bundleID, appName: appName) }
        case "volume":
            guard let rawLevel = args.first.flatMap(Int.init)
                ?? (query["level"] ?? query["value"]).flatMap(Int.init) else {
                return false
            }
            let clamped = max(0, min(100, rawLevel))
            operation = { await SpotifyBridge.shared.setVolume(clamped, bundleID: bundleID, appName: appName) }
        default:
            return false
        }

        guard let operation else { return false }
        Task { @MainActor [weak self] in
            let ok = await operation()
            if ok {
                try? await Task.sleep(for: .milliseconds(250))
                self?.refreshNowPlaying()
            }
        }
        return true
    }

    func handleSpotlightActivity(identifier: String) -> Bool {
        guard isEnabled else { return false }
        if identifier == Self.nowPlayingItemID {
            switch nowPlayingAction {
            case "play_pause":
                Task {
                    _ = await SpotifyBridge.shared.playPause(bundleID: targetBundleID, appName: targetAppName)
                    try? await Task.sleep(for: .milliseconds(250))
                    refreshNowPlaying()
                }
            case "copy_link":
                Task { _ = await copyCurrentTrackLink() }
            default:
                Task { await openTargetPlayer() }
            }
            return true
        }

        if identifier.hasPrefix(Self.recentItemPrefix) {
            let key = String(identifier.dropFirst(Self.recentItemPrefix.count))
            if let record = recentTracks.first(where: { $0.key == key }) {
                let appName = targetAppName
                Task {
                    _ = await SpotifyBridge.shared.playTrack(uri: record.uri, appName: appName)
                    try? await Task.sleep(for: .milliseconds(350))
                    refreshNowPlaying()
                }
                return true
            }
        }
        return false
    }

    private func startObserver() {
        stopObserver()
        let name = NSNotification.Name("\(targetBundleID).PlaybackStateChanged")
        notificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNowPlaying()
            }
        }
    }

    private func stopObserver() {
        if let observer = notificationObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            notificationObserver = nil
        }
    }

    private func recordRecentIfNeeded(snapshot: SpotifyTrackSnapshot, artworkData: Data?) {
        guard indexRecentTracks, !snapshot.uri.isEmpty else { return }
        let key = snapshot.shortTrackKey
        recentTracks.removeAll { $0.key == key }
        recentTracks.insert(
            RecentTrackRecord(
                key: key,
                uri: snapshot.uri,
                title: snapshot.title,
                artist: snapshot.artist,
                album: snapshot.album,
                durationSec: snapshot.durationSec,
                artworkData: artworkData,
                playedAt: Date()
            ),
            at: 0
        )
        trimRecentTracks()
    }

    private func trimRecentTracks() {
        if recentTracks.count > maxRecentTracks {
            recentTracks.removeSubrange(maxRecentTracks...)
        }
    }

    private func clearRecentHistory() {
        let ids = recentTracks.map { Self.recentItemPrefix + $0.key }
        recentTracks.removeAll()
        if !ids.isEmpty {
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: ids, completionHandler: nil)
            Task {
                try? await CSSearchableIndex.default().deleteAppEntities(identifiedBy: ids, ofType: MusicTrackEntity.self)
            }
        }
        subject.send()
    }

    private func removeNowPlayingItem() {
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [Self.nowPlayingItemID], completionHandler: nil)
        Task {
            try? await CSSearchableIndex.default().deleteAppEntities(identifiedBy: [Self.nowPlayingItemID], ofType: MusicTrackEntity.self)
        }
    }

    private func clearSpotlightIndex() {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.spotlightDomainID], completionHandler: nil)
        Task {
            try? await CSSearchableIndex.default().deleteAppEntities(ofType: MusicTrackEntity.self)
        }
    }

    /// Returns live Now Playing and recent tracks as `IndexedEntity` items for Spotlight search.
    func indexedEntities() -> [MusicTrackEntity] {
        var entities: [MusicTrackEntity] = []

        if indexNowPlaying, let snap = currentSnapshot {
            let stateLabel = snap.isPlaying ? "Playing" : "Paused"
            var keywords = spotlightKeywords
            keywords.append(contentsOf: [snap.title, snap.artist, snap.album, targetAppName].filter { !$0.isEmpty })
            entities.append(
                MusicTrackEntity(
                    id: Self.nowPlayingItemID,
                    title: snap.title,
                    artist: snap.artist,
                    album: snap.album,
                    status: stateLabel,
                    keywords: Array(Set(keywords)),
                    artworkData: currentArtworkData,
                    durationSec: snap.durationSec
                )
            )
        }

        if indexRecentTracks {
            for record in recentTracks {
                let keywords = [record.title, record.artist, record.album, "recent", targetAppName].filter { !$0.isEmpty }
                entities.append(
                    MusicTrackEntity(
                        id: Self.recentItemPrefix + record.key,
                        title: record.title,
                        artist: record.artist,
                        album: record.album,
                        status: "Recent · \(targetAppName)",
                        keywords: Array(Set(keywords)),
                        artworkData: record.artworkData,
                        durationSec: record.durationSec
                    )
                )
            }
        }

        return entities
    }

    private func syncSpotlightIndex() {
        let entities = indexedEntities()
        var items: [CSSearchableItem] = []

        if !indexNowPlaying || currentSnapshot == nil {
            removeNowPlayingItem()
        }

        for entity in entities {
            let attr = entity.attributeSet
            attr.associateAppEntity(entity)
            let item = CSSearchableItem(
                uniqueIdentifier: entity.id,
                domainIdentifier: Self.spotlightDomainID,
                attributeSet: attr
            )
            let ttl: TimeInterval = (entity.id == Self.nowPlayingItemID)
                ? 60 * 60 * 24
                : 60 * 60 * 24 * 7
            item.expirationDate = Date().addingTimeInterval(ttl)
            items.append(item)
        }

        guard !entities.isEmpty else { return }

        Task { [weak self] in
            do {
                try await CSSearchableIndex.default().indexAppEntities(entities)
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.statusIsWarning = true
                    self.playbackStateNote = "Spotlight error: \(error.localizedDescription)"
                    self.subject.send()
                }
            }
        }

        CSSearchableIndex.default().indexSearchableItems(items) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.statusIsWarning = true
                    self.playbackStateNote = "Spotlight error: \(error.localizedDescription)"
                } else if let snap = self.currentSnapshot {
                    self.statusIsWarning = false
                    self.playbackStateNote = snap.isPlaying ? "Playing" : "Paused"
                }
                self.subject.send()
            }
        }
    }

    private func loadConfig() {
        if let loaded = runtime.readPluginConfig(id: id)?.config {
            config = loaded
        } else {
            config = [
                "enabled": true,
                "index_now_playing": true,
                "index_recent_tracks": true,
                "fetch_artwork": true,
                "max_recent_tracks": 20,
                "now_playing_action": "open_app",
                "target_app_bundle_id": Self.defaultBundleID,
                "target_app_name": Self.defaultAppName,
                "spotlight_keywords": Self.defaultKeywords,
            ]
        }
        isEnabled = (config["enabled"] as? Bool) ?? true
    }

    private func persistConfig() {
        config["enabled"] = isEnabled
        runtime.writePluginConfig(id: id, config: config)
    }
}
