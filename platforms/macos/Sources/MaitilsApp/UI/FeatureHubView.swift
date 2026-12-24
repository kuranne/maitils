import MaitilsBridge
import SwiftUI

/// Grouped System Settings-style list of built-in features with inline toggles and `ⓘ` popups.
struct FeatureHubView: View {
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var clipboard: ClipboardController
    @ObservedObject var router: SettingsRouter

    private var matchingIDs: Set<String> {
        let query = router.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return ["music-action", "superkey", "clipboard"]
        }
        return Set(muactln.searchModules(query: query).map(\.id))
    }

    private var showMediaSection: Bool {
        matchingIDs.contains("music-action")
    }

    private var showInputSection: Bool {
        matchingIDs.contains("superkey") || matchingIDs.contains("clipboard")
    }

    var body: some View {
        Form {
            if !showMediaSection && !showInputSection {
                ContentUnavailableView.search(text: router.searchText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
            } else {
                if showMediaSection {
                    Section("Media & Automation") {
                        SettingsFeatureRow(
                            title: "Music Action",
                            systemImage: "music.note",
                            tint: .orange,
                            isEnabled: $muactln.isEnabled,
                            onInspect: { router.openFeatureSheet("music-action") }
                        )
                    }
                }

                if showInputSection {
                    Section {
                        if matchingIDs.contains("superkey") {
                            SettingsFeatureRow(
                                title: "Super Key",
                                systemImage: "command",
                                tint: .indigo,
                                needsAttention: superKey.isEnabled && !superKey.hasAccessibilityPermission,
                                isEnabled: $superKey.isEnabled,
                                onInspect: { router.openFeatureSheet("superkey") }
                            )
                        }

                        if matchingIDs.contains("clipboard") {
                            SettingsFeatureRow(
                                title: "Clipboard",
                                systemImage: "doc.on.clipboard",
                                tint: .cyan,
                                needsAttention: clipboard.isEnabled && !clipboard.hasAccessibilityPermission,
                                isEnabled: $clipboard.isEnabled,
                                onInspect: { router.openFeatureSheet("clipboard") }
                            )
                        }
                    } header: {
                        Text("Input & Productivity")
                    } footer: {
                        Text("Click ⓘ on any feature to configure its settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground())
        .onAppear {
            superKey.refreshPermissionStatus()
            clipboard.refreshPermissionStatus()
        }
    }
}
