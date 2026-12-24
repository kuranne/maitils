import MaitilsBridge
import SwiftUI

/// Grouped list of available and installed `.maitilsplugin` features with Install / Toggle / `ⓘ`.
struct FeatureHubView: View {
    @ObservedObject var plugins: PluginHostManager
    let router: SettingsRouter

    private var groupedEntries: [(category: String, items: [PluginCatalogEntryDTO])] {
        let grouped = Dictionary(grouping: plugins.displayEntries(), by: \.category)
        return grouped.keys.sorted().map { category in
            (category: category, items: grouped[category] ?? [])
        }
    }

    var body: some View {
        Form {
            if let error = plugins.lastError {
                Section {
                    HStack(spacing: 8) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Retry") {
                            Task { await plugins.refreshCatalog() }
                        }
                        .controlSize(.small)
                    }
                }
            }

            if groupedEntries.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Text("No plugins found")
                            .foregroundStyle(.secondary)
                        Button("Refresh Catalog") {
                            Task { await plugins.refreshCatalog() }
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                ForEach(Array(groupedEntries.enumerated()), id: \.element.category) { idx, group in
                    Section {
                        ForEach(group.items) { entry in
                            if let loaded = plugins.loadedPlugins[entry.id] {
                                SettingsFeatureRow(
                                    title: entry.name,
                                    systemImage: entry.systemImage,
                                    tint: settingsTintColor(for: entry.tint),
                                    needsAttention: loaded.needsAttention,
                                    isEnabled: Binding(
                                        get: { loaded.isEnabled },
                                        set: { loaded.isEnabled = $0 }
                                    ),
                                    onInspect: { router.openFeatureSheet(entry.id) }
                                )
                            } else {
                                SettingsInstallableFeatureRow(
                                    title: entry.name,
                                    systemImage: entry.systemImage,
                                    tint: settingsTintColor(for: entry.tint),
                                    summary: entry.summary,
                                    isInstalling: plugins.busyPluginIDs.contains(entry.id),
                                    onInstall: {
                                        Task { await plugins.install(entry: entry) }
                                    }
                                )
                            }
                        }
                    } header: {
                        Text(group.category)
                    } footer: {
                        if idx == groupedEntries.count - 1 {
                            Text("Click Install to download a plugin, or ⓘ on any installed plugin to configure or uninstall it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground().ignoresSafeArea())
    }
}
