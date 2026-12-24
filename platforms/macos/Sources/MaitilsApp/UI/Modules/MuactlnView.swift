import MaitilsBridge
import SwiftUI

/// Modal System Settings-style configuration sheet for the `Music Action` module.
struct MuactlnView: View {
    @ObservedObject var controller: MuactlnController
    @Environment(\.dismiss) private var dismiss

    private static let delayFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimum = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    var body: some View {
        SettingsSheetContainer(
            title: "Music Action",
            subtitle: "Runs custom links when whitelisted music apps or browser tabs play or pause.",
            systemImage: "music.note",
            tint: .orange,
            helpText: "Listens to system media playback via MediaRemoteAdapter and opens any URL scheme (shortcuts://, https://, custom://). Add apps to Run Only When Running to prevent firing unless at least one watched app is open.",
            isEnabled: $controller.isEnabled,
            onResetDefaults: { controller.resetDefaults() },
            onDone: {
                controller.commitPendingEditsImmediately()
                dismiss()
            }
        ) {
            statusSection
            linksSection
            watchListSection
            whitelistsSection
            configSection
        }
        .onAppear {
            controller.refreshStatus()
        }
    }

    private var statusSection: some View {
        Section("Status") {
            LabeledContent("Media State") {
                Text("\(controller.isPlayingNow ? "Playing" : "Paused") • \(controller.currentSourceLabel)")
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Adapter Stream") {
                SettingsStatusText(
                    text: controller.isStreamRunning ? "Active" : "Stopped",
                    isWarning: controller.isEnabled && !controller.isStreamRunning
                )
            }

            LabeledContent("Watched Apps") {
                watchedAppsStatusText
            }

            LabeledContent("Last Event") {
                Text(controller.lastActionNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private var watchedAppsStatusText: some View {
        if controller.requiredRunningApps.isEmpty {
            SettingsStatusText(text: "Any (Always)")
        } else if !controller.activeWatchedApps.isEmpty {
            SettingsStatusText(
                text: "Active (\(controller.activeWatchedApps.count)/\(controller.requiredRunningApps.count))"
            )
        } else {
            SettingsStatusText(
                text: "Waiting (0/\(controller.requiredRunningApps.count))",
                isWarning: true
            )
        }
    }

    private var linksSection: some View {
        Section {
            LabeledContent("Play Link") {
                HStack(spacing: 8) {
                    TextField("", text: $controller.playURL, prompt: Text("shortcuts://... or https://..."))
                        .labelsHidden()
                        .font(.system(.callout, design: .monospaced))
                        .onSubmit { controller.commitPendingEditsImmediately() }
                    Button("Test") { controller.applyNow(play: true) }
                        .controlSize(.small)
                }
            }

            LabeledContent("Pause Link") {
                HStack(spacing: 8) {
                    TextField("", text: $controller.pauseURL, prompt: Text("shortcuts://... or https://..."))
                        .labelsHidden()
                        .font(.system(.callout, design: .monospaced))
                        .onSubmit { controller.commitPendingEditsImmediately() }
                    Button("Test") { controller.applyNow(play: false) }
                        .controlSize(.small)
                }
            }

            LabeledContent("Play Delay (sec)") {
                TextField("", value: $controller.playDelay, formatter: Self.delayFormatter, prompt: Text("3"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }

            LabeledContent("Pause Delay (sec)") {
                TextField("", value: $controller.pauseDelay, formatter: Self.delayFormatter, prompt: Text("3"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }
        } header: {
            SettingsSectionHeader(
                title: "Trigger Links",
                infoText: "Accepts any valid URL scheme (for example https://, shortcuts://, or a custom app scheme). Leave blank to skip triggering that state."
            )
        }
    }

    private var watchListSection: some View {
        Section {
            SettingsEditableListBox(
                items: controller.requiredRunningApps,
                emptyPlaceholder: "Always run (no watched apps)",
                iconName: "eye",
                addPrompt: "e.g. app.wallpapermachine",
                extraButtonTitle: "Pick App…",
                onAdd: { controller.addRequiredRunningApp($0) },
                onExtraAction: { controller.pickAppForWatchList() },
                onRemove: { controller.removeRequiredRunningApp($0) }
            )
        } header: {
            SettingsSectionHeader(
                title: "Run Only When Running",
                infoText: "Trigger links only fire when at least one app in this watch list is currently running (bundle ID or app name). Leave empty to always run."
            )
        }
    }

    private var whitelistsSection: some View {
        Group {
            Section {
                SettingsEditableListBox(
                    items: controller.appWhitelist,
                    emptyPlaceholder: "No apps whitelisted",
                    iconName: "app",
                    addPrompt: "e.g. com.spotify.client",
                    extraButtonTitle: "Pick App…",
                    onAdd: { controller.addApp($0) },
                    onExtraAction: { controller.pickAppForWhitelist() },
                    onRemove: { controller.removeApp($0) }
                )
            } header: {
                SettingsSectionHeader(
                    title: "Whitelisted Apps",
                    infoText: "Matches either bundle identifiers or localized application names."
                )
            }

            Section {
                SettingsEditableListBox(
                    items: controller.websiteWhitelist,
                    emptyPlaceholder: "No websites whitelisted",
                    iconName: "globe",
                    addPrompt: "e.g. youtube.com",
                    onAdd: { controller.addWebsite($0) },
                    onRemove: { controller.removeWebsite($0) }
                )
            } header: {
                SettingsSectionHeader(
                    title: "Whitelisted Websites",
                    infoText: "Supported browsers: Safari, Safari TP, Chrome, Chrome Canary, Arc, Brave, Edge, Vivaldi, and Opera."
                )
            }
        }
    }

    private var configSection: some View {
        Section("Configuration") {
            SettingsCompactDetailRows(
                title: "music-action.toml",
                value: controller.muactlnConfigPath,
                caption: "Edits on disk reload automatically.",
                secondaryButtonTitle: "Reveal",
                onSecondaryAction: { controller.revealMuactlnConfigInFinder() },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { controller.openMuactlnConfigFile() }
            )

            if let error = controller.lastConfigError, error.contains("music-action.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
