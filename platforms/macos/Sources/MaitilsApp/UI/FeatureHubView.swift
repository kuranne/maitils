import MaitilsBridge
import SwiftUI

/// Grouped System Settings-style list of built-in features with inline toggles and `ⓘ` popups.
struct FeatureHubView: View {
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var clipboard: ClipboardController
    @ObservedObject var router: SettingsRouter

    var body: some View {
        Form {
            Section("Media & Automation") {
                SettingsFeatureRow(
                    title: "Music Action",
                    systemImage: "music.note",
                    tint: .orange,
                    isEnabled: $muactln.isEnabled,
                    onInspect: { router.openFeatureSheet("music-action") }
                )
            }

            Section {
                SettingsFeatureRow(
                    title: "Super Key",
                    systemImage: "command",
                    tint: .indigo,
                    needsAttention: superKey.isEnabled && !superKey.hasAccessibilityPermission,
                    isEnabled: $superKey.isEnabled,
                    onInspect: { router.openFeatureSheet("superkey") }
                )

                SettingsFeatureRow(
                    title: "Clipboard",
                    systemImage: "doc.on.clipboard",
                    tint: .cyan,
                    needsAttention: clipboard.isEnabled && !clipboard.hasAccessibilityPermission,
                    isEnabled: $clipboard.isEnabled,
                    onInspect: { router.openFeatureSheet("clipboard") }
                )
            } header: {
                Text("Input & Productivity")
            } footer: {
                Text("Click ⓘ on any feature to configure its settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground())
        .navigationTitle("Features")
        .onAppear {
            superKey.refreshPermissionStatus()
            clipboard.refreshPermissionStatus()
        }
    }
}
