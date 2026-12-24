import AppKit
import ApplicationServices
import MaitilsBridge
import SwiftUI

/// Application-wide settings pane modeled after Apple System Settings → General.
struct GeneralSettingsView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var plugins: PluginHostManager

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    var body: some View {
        Form {
            startupSection
            permissionsSection
            pluginsSection
            configurationSection
            applicationSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground().ignoresSafeArea())
    }

    private var startupSection: some View {
        Section("Startup") {
            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { appModel.launchAtLogin },
                    set: { appModel.setLaunchAtLogin($0) }
                )
            )

            Text("Closing the window hides Maitils from the Dock while keeping it running in the background. Reopen Maitils from Spotlight or Applications, or press ⌘Q to quit.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = appModel.launchAtLoginError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var permissionsSection: some View {
        Section("Permissions") {
            HStack(spacing: 8) {
                Text("Accessibility")
                HoverInfoButton(
                    text: "Required for Super Key event interception and Clipboard auto-paste (⌘V).",
                    arrowEdge: .trailing,
                    iconSize: 13
                )
                Spacer()
                if hasAccessibility {
                    SettingsStatusText(text: "Granted")
                } else {
                    HStack(spacing: 6) {
                        SettingsStatusText(text: "Required", isWarning: true)
                        Button("Grant…") {
                            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(options)
                            plugins.refreshPermissions()
                        }
                        .controlSize(.small)
                        Button("Open Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var pluginsSection: some View {
        Section("Plugins") {
            SettingsCompactDetailRows(
                title: "Plugins directory",
                value: plugins.pluginsDir,
                caption: "\(plugins.installedInfo.count) installed. Uninstalling removes the bundle from disk while keeping its TOML settings.",
                secondaryButtonTitle: "Refresh",
                onSecondaryAction: {
                    Task { await plugins.refreshCatalog() }
                },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { plugins.openPluginsDirectory() }
            )

            VStack(alignment: .leading, spacing: 6) {
                Text("Plugin Catalogs")
                    .font(.subheadline)
                SettingsEditableListBox(
                    items: plugins.registryURLs,
                    emptyPlaceholder: "No catalogs configured",
                    iconName: "shippingbox",
                    addPrompt: "https://example.com/catalog.json",
                    onAdd: { plugins.addRegistryURL($0) },
                    onRemove: { plugins.removeRegistryURL($0) }
                )
            }
            .padding(.top, 4)
        }
    }

    private var configurationSection: some View {
        Section("Configuration") {
            SettingsCompactDetailRows(
                title: "Config directory",
                value: appModel.configDir,
                caption: "Each module stores its own TOML file and reloads automatically when edited.",
                secondaryButtonTitle: "Reload",
                onSecondaryAction: { appModel.reloadAllConfigs() },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { appModel.openConfigDirectory() }
            )

            if let error = appModel.lastConfigError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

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
