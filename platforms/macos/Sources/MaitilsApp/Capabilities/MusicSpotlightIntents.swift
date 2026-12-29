import AppKit
import AppIntents
import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

/// Searchable Spotify track entity surfaced directly in macOS Spotlight results without pressing Enter.
struct MusicTrackEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Music Track"
    static let defaultQuery = MusicTrackEntityQuery()

    let id: String

    @Property(title: "Title")
    var title: String

    @Property(title: "Artist")
    var artist: String

    @Property(title: "Album")
    var album: String

    @Property(title: "Status")
    var status: String

    @Property(title: "Keywords")
    var keywords: [String]

    let artworkData: Data?
    let durationSec: Double

    init(
        id: String,
        title: String,
        artist: String,
        album: String,
        status: String,
        keywords: [String],
        artworkData: Data?,
        durationSec: Double
    ) {
        self.id = id
        self.artworkData = artworkData
        self.durationSec = durationSec
        self.title = title
        self.artist = artist
        self.album = album
        self.status = status
        self.keywords = keywords
    }

    var displayRepresentation: DisplayRepresentation {
        let subtitleParts = [artist, status].filter { !$0.isEmpty }
        let subtitle = subtitleParts.isEmpty ? nil : LocalizedStringResource(stringLiteral: subtitleParts.joined(separator: " · "))
        let image: DisplayRepresentation.Image = if let artworkData {
            .init(data: artworkData)
        } else {
            .init(systemName: "music.note")
        }
        return DisplayRepresentation(
            title: "\(title)",
            subtitle: subtitle,
            image: image
        )
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attr = CSSearchableItemAttributeSet(contentType: .audio)
        attr.displayName = title
        attr.title = title
        let parts = [artist, album, status].filter { !$0.isEmpty }
        attr.contentDescription = parts.joined(separator: " · ")
        attr.artist = artist
        attr.album = album
        attr.duration = NSNumber(value: durationSec)
        attr.thumbnailData = artworkData
        attr.keywords = keywords
        return attr
    }
}

/// Resolves live Now Playing and recent tracks for Spotlight entity indexing and search.
struct MusicTrackEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MusicTrackEntity] {
        let all = await MainActor.run {
            MusicSpotlightRegistry.shared.active?.indexedEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [MusicTrackEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await MainActor.run {
            MusicSpotlightRegistry.shared.active?.indexedEntities() ?? []
        }
        guard !query.isEmpty else { return all }
        return all.filter { entity in
            entity.title.lowercased().contains(query)
                || entity.artist.lowercased().contains(query)
                || entity.album.lowercased().contains(query)
                || entity.status.lowercased().contains(query)
                || entity.keywords.contains(where: { $0.lowercased().contains(query) })
        }
    }

    func suggestedEntities() async throws -> [MusicTrackEntity] {
        await MainActor.run {
            MusicSpotlightRegistry.shared.active?.indexedEntities() ?? []
        }
    }
}

private func requireActiveMusicSpotlight() async -> MusicSpotlightCapability? {
    await MainActor.run {
        guard let cap = MusicSpotlightRegistry.shared.active, cap.isEnabled else {
            return nil
        }
        return cap
    }
}

private func formatTrackTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let mins = total / 60
    let secs = total % 60
    return String(format: "%d:%02d", mins, secs)
}

/// Interactive SwiftUI snippet card rendered inside macOS Spotlight for the active track.
struct MusicSpotlightCardView: View {
    let snapshot: SpotifyTrackSnapshot?
    let artworkData: Data?
    let appName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let snapshot {
                HStack(alignment: .center, spacing: 12) {
                    artworkThumbnail
                    VStack(alignment: .leading, spacing: 3) {
                        Text(snapshot.title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(snapshot.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !snapshot.album.isEmpty {
                            Text(snapshot.album)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(snapshot.isPlaying ? "Playing" : "Paused")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(snapshot.isPlaying ? Color.green : Color.secondary)
                }

                VStack(spacing: 4) {
                    ProgressView(
                        value: min(max(snapshot.positionSec, 0), max(snapshot.durationSec, 1)),
                        total: max(snapshot.durationSec, 1)
                    )
                    HStack {
                        Text(formatTrackTime(snapshot.positionSec))
                        Spacer()
                        Text(formatTrackTime(snapshot.durationSec))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Button(intent: MusicSpotlightToggleShuffleIntent()) {
                        Image(systemName: "shuffle")
                            .foregroundStyle(snapshot.shuffling ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button(intent: MusicSpotlightPreviousTrackIntent()) {
                        Image(systemName: "backward.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button(intent: MusicSpotlightPlayPauseIntent()) {
                        Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)

                    Button(intent: MusicSpotlightNextTrackIntent()) {
                        Image(systemName: "forward.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Spacer()

                    Button(intent: MusicSpotlightToggleRepeatIntent()) {
                        Image(systemName: "repeat")
                            .foregroundStyle(snapshot.repeating ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Divider()

                HStack(spacing: 8) {
                    Button(intent: MusicSpotlightCopyLinkIntent()) {
                        Label("Copy Link", systemImage: "link")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button(intent: MusicSpotlightOpenAppIntent()) {
                        Label("Open \(appName)", systemImage: "arrow.up.forward.app")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "music.note")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Nothing Playing")
                            .font(.headline)
                        Text("Open \(appName) and start a track to see it here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(intent: MusicSpotlightOpenAppIntent()) {
                        Text("Open")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 320, maxWidth: .infinity)
    }

    @ViewBuilder
    private var artworkThumbnail: some View {
        if let artworkData, let nsImage = NSImage(data: artworkData) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFill()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .frame(width: 56, height: 56)
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                )
        }
    }
}

/// Spotlight action displaying the interactive Now Playing snippet card.
struct MusicSpotlightNowPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "Now Playing"
    static let description = IntentDescription(
        "Shows the currently playing track with interactive playback controls in Spotlight.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "now playing", "track"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(
                dialog: "Music Spotlight is disabled or not installed in Maitils.",
                view: MusicSpotlightCardView(snapshot: nil, artworkData: nil, appName: "Spotify")
            )
        }
        let (snapshot, artworkData) = await cap.fetchFreshSnapshotForIntent()
        let appName = await MainActor.run { cap.targetAppName }
        let dialog: IntentDialog = if let snapshot {
            "\(snapshot.title) — \(snapshot.artist)"
        } else {
            "Nothing is currently playing in \(appName)."
        }
        return .result(
            dialog: dialog,
            view: MusicSpotlightCardView(snapshot: snapshot, artworkData: artworkData, appName: appName)
        )
    }
}

/// Toggles Play / Pause in the configured music player.
struct MusicSpotlightPlayPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Play / Pause"
    static let description = IntentDescription(
        "Toggles playback in your configured music player.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "play", "pause"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        let (bundleID, appName) = await MainActor.run { (cap.targetBundleID, cap.targetAppName) }
        let ok = await SpotifyBridge.shared.playPause(bundleID: bundleID, appName: appName)
        try? await Task.sleep(for: .milliseconds(250))
        await MainActor.run { cap.refreshNowPlaying() }
        return .result(dialog: ok ? "Toggled playback in \(appName)." : "\(appName) is not running.")
    }
}

/// Skips to the next track.
struct MusicSpotlightNextTrackIntent: AppIntent {
    static let title: LocalizedStringResource = "Next Track"
    static let description = IntentDescription(
        "Skips to the next track in your configured music player.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "next", "skip"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        let (bundleID, appName) = await MainActor.run { (cap.targetBundleID, cap.targetAppName) }
        let ok = await SpotifyBridge.shared.nextTrack(bundleID: bundleID, appName: appName)
        try? await Task.sleep(for: .milliseconds(250))
        await MainActor.run { cap.refreshNowPlaying() }
        return .result(dialog: ok ? "Skipped to next track." : "\(appName) is not running.")
    }
}

/// Returns to the previous track.
struct MusicSpotlightPreviousTrackIntent: AppIntent {
    static let title: LocalizedStringResource = "Previous Track"
    static let description = IntentDescription(
        "Returns to the previous track in your configured music player.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "previous", "back"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        let (bundleID, appName) = await MainActor.run { (cap.targetBundleID, cap.targetAppName) }
        let ok = await SpotifyBridge.shared.previousTrack(bundleID: bundleID, appName: appName)
        try? await Task.sleep(for: .milliseconds(250))
        await MainActor.run { cap.refreshNowPlaying() }
        return .result(dialog: ok ? "Went to previous track." : "\(appName) is not running.")
    }
}

/// Toggles shuffle mode.
struct MusicSpotlightToggleShuffleIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Shuffle"
    static let description = IntentDescription(
        "Toggles shuffle mode in your configured music player.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "shuffle"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        let (bundleID, appName) = await MainActor.run { (cap.targetBundleID, cap.targetAppName) }
        let ok = await SpotifyBridge.shared.toggleShuffle(bundleID: bundleID, appName: appName)
        try? await Task.sleep(for: .milliseconds(200))
        await MainActor.run { cap.refreshNowPlaying() }
        return .result(dialog: ok ? "Toggled shuffle." : "\(appName) is not running.")
    }
}

/// Toggles repeat mode.
struct MusicSpotlightToggleRepeatIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Repeat"
    static let description = IntentDescription(
        "Toggles repeat mode in your configured music player.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "repeat", "loop"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        let (bundleID, appName) = await MainActor.run { (cap.targetBundleID, cap.targetAppName) }
        let ok = await SpotifyBridge.shared.toggleRepeat(bundleID: bundleID, appName: appName)
        try? await Task.sleep(for: .milliseconds(200))
        await MainActor.run { cap.refreshNowPlaying() }
        return .result(dialog: ok ? "Toggled repeat." : "\(appName) is not running.")
    }
}

/// Sets the player volume (0-100).
struct MusicSpotlightSetVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Volume"
    static let description = IntentDescription(
        "Sets the playback volume (0–100) for your configured music player.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "volume", "sound"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Volume", inclusiveRange: (0, 100), requestValueDialog: "Volume (0–100)")
    var volume: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Set Volume to \(\.$volume)%")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        let (bundleID, appName) = await MainActor.run { (cap.targetBundleID, cap.targetAppName) }
        let ok = await SpotifyBridge.shared.setVolume(volume, bundleID: bundleID, appName: appName)
        return .result(dialog: ok ? "Set \(appName) volume to \(volume)%." : "\(appName) is not running.")
    }
}

/// Copies the current track's Spotify web link to the clipboard.
struct MusicSpotlightCopyLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Copy Current Track Link"
    static let description = IntentDescription(
        "Copies the currently playing track's link to the clipboard.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "copy", "link", "url"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        guard let link = await cap.copyCurrentTrackLink() else {
            return .result(dialog: "No track link available right now.")
        }
        return .result(dialog: "Copied \(link)")
    }
}

/// Opens the configured music player application.
struct MusicSpotlightOpenAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Music Player"
    static let description = IntentDescription(
        "Opens your configured music player application.",
        categoryName: "Music Spotlight",
        searchKeywords: ["music", "spotify", "open", "player"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(dialog: "Music Spotlight is disabled in Maitils.")
        }
        await cap.openTargetPlayer()
        let appName = await MainActor.run { cap.targetAppName }
        return .result(dialog: "Opened \(appName).")
    }
}

/// Registers natural Spotlight phrases for `Music Spotlight` actions.
struct MusicSpotlightShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: MusicSpotlightNowPlayingIntent(),
            phrases: [
                "Now playing in \(.applicationName)",
                "Show music in \(.applicationName)"
            ],
            shortTitle: "Now Playing",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: MusicSpotlightPlayPauseIntent(),
            phrases: [
                "Play or pause in \(.applicationName)"
            ],
            shortTitle: "Play / Pause",
            systemImageName: "playpause.fill"
        )
        AppShortcut(
            intent: MusicSpotlightNextTrackIntent(),
            phrases: [
                "Next track in \(.applicationName)"
            ],
            shortTitle: "Next Track",
            systemImageName: "forward.fill"
        )
        AppShortcut(
            intent: MusicSpotlightPreviousTrackIntent(),
            phrases: [
                "Previous track in \(.applicationName)"
            ],
            shortTitle: "Previous Track",
            systemImageName: "backward.fill"
        )
        AppShortcut(
            intent: MusicSpotlightToggleShuffleIntent(),
            phrases: [
                "Toggle shuffle in \(.applicationName)"
            ],
            shortTitle: "Toggle Shuffle",
            systemImageName: "shuffle"
        )
        AppShortcut(
            intent: MusicSpotlightToggleRepeatIntent(),
            phrases: [
                "Toggle repeat in \(.applicationName)"
            ],
            shortTitle: "Toggle Repeat",
            systemImageName: "repeat"
        )
        AppShortcut(
            intent: MusicSpotlightSetVolumeIntent(),
            phrases: [
                "Set volume in \(.applicationName)"
            ],
            shortTitle: "Set Volume",
            systemImageName: "speaker.wave.2.fill"
        )
        AppShortcut(
            intent: RunAutomationRuleIntent(),
            phrases: [
                "Run automation in \(.applicationName)",
                "Trigger automation in \(.applicationName)"
            ],
            shortTitle: "Run Automation",
            systemImageName: "gearshape.2"
        )
        AppShortcut(
            intent: SwitchWorkspaceIntent(),
            phrases: [
                "Switch workspace in \(.applicationName)"
            ],
            shortTitle: "Switch Workspace",
            systemImageName: "rectangle.3.group"
        )
        AppShortcut(
            intent: SwitchDockProfileIntent(),
            phrases: [
                "Switch dock in \(.applicationName)"
            ],
            shortTitle: "Switch Dock",
            systemImageName: "dock.rectangle"
        )
    }
}
