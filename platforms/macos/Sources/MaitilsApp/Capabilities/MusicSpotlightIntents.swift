import AppKit
import AppIntents
import SwiftUI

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

                HStack(spacing: 12) {
                    Button(intent: MusicSpotlightToggleShuffleIntent()) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(snapshot.shuffling ? Color.accentColor : Color.secondary)
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(snapshot.shuffling ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button(intent: MusicSpotlightPreviousTrackIntent()) {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color.primary.opacity(0.08)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)

                    Button(intent: MusicSpotlightPlayPauseIntent()) {
                        Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.accentColor))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)

                    Button(intent: MusicSpotlightNextTrackIntent()) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color.primary.opacity(0.08)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button(intent: MusicSpotlightToggleRepeatIntent()) {
                        Image(systemName: "repeat")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(snapshot.repeating ? Color.accentColor : Color.secondary)
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(snapshot.repeating ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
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

/// Reloadable Spotlight snippet intent displaying the live Now Playing card.
struct MusicSpotlightNowPlayingSnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Now Playing Card"

    func perform() async throws -> some IntentResult & ShowsSnippetView {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(
                view: MusicSpotlightCardView(snapshot: nil, artworkData: nil, appName: "Spotify")
            )
        }
        let (snapshot, artworkData) = await cap.fetchFreshSnapshotForIntent()
        let appName = await MainActor.run { cap.targetAppName }
        return .result(
            view: MusicSpotlightCardView(snapshot: snapshot, artworkData: artworkData, appName: appName)
        )
    }
}

/// Spotlight action displaying the interactive Now Playing snippet card.
struct MusicSpotlightNowPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "Now Playing"
    static let description = IntentDescription("Shows the currently playing track with interactive playback controls in Spotlight.")
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetIntent {
        guard let cap = await requireActiveMusicSpotlight() else {
            return .result(
                dialog: "Music Spotlight is disabled or not installed in Maitils.",
                snippetIntent: MusicSpotlightNowPlayingSnippetIntent()
            )
        }
        let (snapshot, _) = await cap.fetchFreshSnapshotForIntent()
        let appName = await MainActor.run { cap.targetAppName }
        let dialog: IntentDialog = if let snapshot {
            "\(snapshot.title) — \(snapshot.artist)"
        } else {
            "Nothing is currently playing in \(appName)."
        }
        return .result(
            dialog: dialog,
            snippetIntent: MusicSpotlightNowPlayingSnippetIntent()
        )
    }
}

/// Toggles Play / Pause in the configured music player.
struct MusicSpotlightPlayPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Play / Pause"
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
            intent: MusicSpotlightCopyLinkIntent(),
            phrases: [
                "Copy track link in \(.applicationName)"
            ],
            shortTitle: "Copy Track Link",
            systemImageName: "link"
        )
    }
}
