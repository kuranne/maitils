import AppKit
import MaitilsBridge
import SwiftUI

/// Application-wide settings pane modeled after Apple System Settings → General.
struct GeneralSettingsView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var clipboard: ClipboardController

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var hasAccessibility: Bool {
        superKey.hasAccessibilityPermission || clipboard.hasAccessibilityPermission
    }

    var body: some View {
        Form {
            startupSection
            permissionsSection
            configurationSection
            applicationSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground())
        .navigationTitle("General")
        .onAppear {
            appModel.refreshLoginItemStatus()
            superKey.refreshPermissionStatus()
            clipboard.refreshPermissionStatus()
        }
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
                            superKey.requestAccessibilityPermission()
                            clipboard.refreshPermissionStatus()
                        }
                        .controlSize(.small)
                        Button("Open Settings") {
                            superKey.openAccessibilitySettings()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var configurationSection: some View {
        Section("Configuration") {
            SettingsCompactDetailRows(
                title: "Config directory",
                value: muactln.configDir,
                caption: "Each module stores its own TOML file and reloads automatically when edited.",
                secondaryButtonTitle: "Reload",
                onSecondaryAction: { appModel.reloadAllConfigs() },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { muactln.openConfigDirectory() }
            )

            if let error = muactln.lastConfigError {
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
