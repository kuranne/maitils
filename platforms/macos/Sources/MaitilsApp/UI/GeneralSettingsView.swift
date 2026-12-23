import AppKit
import MaitilsBridge
import SwiftUI

/// Application-wide settings pane covering launch behavior, XDG TOML config management, and quitting.
struct GeneralSettingsView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var muactln: MuactlnController

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        Form {
            startupSection
            configurationSection
            applicationSection
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear {
            appModel.refreshLoginItemStatus()
        }
    }

    /// Launch-at-login switch and window-close behavior note.
    private var startupSection: some View {
        Section {
            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { appModel.launchAtLogin },
                    set: { appModel.setLaunchAtLogin($0) }
                )
            )

            if let error = appModel.launchAtLoginError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Startup & Background")
        } footer: {
            Text("Closing the window keeps Maitils running in the background. Click the Dock icon to reopen, or press ⌘Q to quit.")
        }
    }

    /// Per-module XDG TOML config directory display, error banner, and open/reveal/reload controls.
    private var configurationSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Config Directory")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(muactln.configDir)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("General Config")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(muactln.generalConfigPath)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = muactln.lastConfigError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let savedAt = muactln.lastSavedDate {
                LabeledContent("Last Saved") {
                    Text(savedAt.formatted(date: .omitted, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button("Open Config Folder") {
                    muactln.openConfigDirectory()
                }
                Button("Open general.toml") {
                    muactln.openGeneralConfigFile()
                }
                Button("Reveal in Finder") {
                    muactln.revealGeneralConfigInFinder()
                }
                Button("Reload All Configs") {
                    appModel.reloadAllConfigs()
                }
            }
            .controlSize(.small)
        } header: {
            Text("Configuration (Per-Module XDG TOML)")
        } footer: {
            Text("Each module stores its own TOML file under modules/. Edits on disk are watched and applied immediately.")
        }
    }

    /// Application version readout and explicit quit control.
    private var applicationSection: some View {
        Section("Application") {
            LabeledContent("Version") {
                Text(versionString)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Quit Maitils") {
                    appModel.shutdown()
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
    }
}
