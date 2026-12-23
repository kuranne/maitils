import MaitilsBridge
import SwiftUI

/// Modal System Settings-style configuration sheet for the `Muactln` module.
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
            title: "Muactln",
            subtitle: "Runs custom links or WallpaperMachine scenes when whitelisted music apps play or pause.",
            systemImage: "music.note",
            tint: .orange,
            helpText: "Listens to system media playback via MediaRemoteAdapter. Trigger links accept any URL scheme or a bare WallpaperMachine ID; wallpapermachine:// links only run when WallpaperMachine.app is already open.",
            isEnabled: $controller.isEnabled,
            onResetDefaults: { controller.resetDefaults() },
            onDone: {
                controller.commitPendingEditsImmediately()
                dismiss()
            }
        ) {
            statusSection
            linksSection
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
                SettingsStatusPill(
                    text: controller.isStreamRunning ? "Active" : "Stopped",
                    color: controller.isStreamRunning ? .green : (controller.isEnabled ? .orange : .secondary)
                )
            }

            LabeledContent("WallpaperMachine.app") {
                SettingsStatusPill(
                    text: controller.isWallpaperMachineRunning ? "Running" : "Stopped",
                    color: controller.isWallpaperMachineRunning ? .green : .secondary
                )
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

    private var linksSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Play Link", text: $controller.playURL, prompt: Text("wallpapermachine://... or https://..."))
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit { controller.commitPendingEditsImmediately() }
                Button("Test") { controller.applyNow(play: true) }
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("Pause Link", text: $controller.pauseURL, prompt: Text("shortcuts://... or scene ID"))
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit { controller.commitPendingEditsImmediately() }
                Button("Test") { controller.applyNow(play: false) }
                    .controlSize(.small)
            }

            LabeledContent("Play Delay (sec)") {
                TextField("3", value: $controller.playDelay, formatter: Self.delayFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }

            LabeledContent("Pause Delay (sec)") {
                TextField("3", value: $controller.pauseDelay, formatter: Self.delayFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }
        } header: {
            SettingsSectionHeader(
                title: "Trigger Links",
                infoText: "Accepts any URL scheme (https://, shortcuts://, wallpapermachine://) or a bare numeric WallpaperMachine ID."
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
                title: "muactln.toml",
                value: controller.muactlnConfigPath,
                caption: "Edits on disk reload automatically.",
                secondaryButtonTitle: "Reveal",
                onSecondaryAction: { controller.revealMuactlnConfigInFinder() },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { controller.openMuactlnConfigFile() }
            )

            if let error = controller.lastConfigError, error.contains("muactln.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
