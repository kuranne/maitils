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

    private var locale: String {
        plugins.effectiveLocale
    }

    private func t(_ key: String) -> String {
        L10n.tr(key, locale: locale)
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
        Section(t("Startup")) {
            Picker(
                t("Language"),
                selection: Binding(
                    get: { plugins.languageSetting },
                    set: { plugins.setLanguage($0) }
                )
            ) {
                ForEach(AppLocale.availableOptions) { option in
                    Text(option.id == "system" ? t(option.label) : option.label)
                        .tag(option.id)
                }
            }

            Toggle(
                t("Launch at Login"),
                isOn: Binding(
                    get: { appModel.launchAtLogin },
                    set: { appModel.setLaunchAtLogin($0) }
                )
            )

            Text(t("Closing the window hides Maitils from the Dock while keeping it running in the background. Reopen Maitils from Spotlight or Applications, or press ⌘Q to quit."))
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
        Section(t("Permissions")) {
            HStack(spacing: 8) {
                Text(t("Accessibility"))
                HoverInfoButton(
                    text: "Required for Super Key event interception and Clipboard auto-paste (⌘V).",
                    arrowEdge: .trailing,
                    iconSize: 13
                )
                Spacer()
                if hasAccessibility {
                    SettingsStatusText(text: t("Granted"))
                } else {
                    HStack(spacing: 6) {
                        SettingsStatusText(text: t("Required"), isWarning: true)
                        Button(t("Grant…")) {
                            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(options)
                            plugins.refreshPermissions()
                        }
                        .controlSize(.small)
                        Button(t("Open Settings")) {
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
        Section(t("Plugins")) {
            SettingsCompactDetailRows(
                title: t("Plugins directory"),
                value: plugins.pluginsDir,
                caption: "\(plugins.installedInfo.count) installed. Uninstalling removes the bundle from disk while keeping its TOML settings.",
                secondaryButtonTitle: t("Refresh"),
                onSecondaryAction: {
                    Task { await plugins.refreshCatalog() }
                },
                primaryButtonTitle: t("Open…"),
                onPrimaryAction: { plugins.openPluginsDirectory() }
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(t("Plugin Catalogs"))
                    .font(.subheadline)
                SettingsEditableListBox(
                    items: plugins.registryURLs,
                    emptyPlaceholder: t("No catalogs configured"),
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
        Section(t("Configuration")) {
            SettingsCompactDetailRows(
                title: "Config directory",
                value: appModel.configDir,
                caption: "Each module stores its own TOML file and reloads automatically when edited.",
                secondaryButtonTitle: t("Reload"),
                onSecondaryAction: { appModel.reloadAllConfigs() },
                primaryButtonTitle: t("Open…"),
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
        Section(t("Application")) {
            LabeledContent(t("Version")) {
                Text(versionString)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(t("Quit Maitils")) {
                    appModel.shutdown()
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
    }
}
