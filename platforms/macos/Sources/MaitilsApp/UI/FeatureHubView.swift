import MaitilsBridge
import SwiftUI

/// GNOME Extensions-style list of installed `.maitilsplugin` bundles with chevron drill-down settings.
struct FeatureHubView: View {
    @ObservedObject var plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter

    private var groupedEntries: [(category: String, items: [PluginCatalogEntryDTO])] {
        let grouped = Dictionary(grouping: plugins.installedEntries(), by: \.category)
        return grouped.keys.sorted().map { category in
            (category: category, items: grouped[category] ?? [])
        }
    }

    var body: some View {
        NavigationStack(path: $router.installedPath) {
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
                        VStack(spacing: 10) {
                            Image(systemName: "puzzlepiece.extension")
                                .font(.system(size: 30))
                                .foregroundStyle(.secondary)
                            Text("No Plugins Installed")
                                .font(.headline)
                            Text("Browse the Store to discover and install extensions.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Browse Store") {
                                router.navigate(to: .store)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .padding(.top, 2)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    }
                } else {
                    ForEach(Array(groupedEntries.enumerated()), id: \.element.category) { idx, group in
                        Section {
                            ForEach(group.items) { entry in
                                if let loaded = plugins.loadedPlugins[entry.id] {
                                    SettingsFeatureRow(
                                        title: entry.name,
                                        subtitle: "v\(entry.version)",
                                        systemImage: entry.systemImage,
                                        tint: settingsTintColor(for: entry.tint),
                                        needsAttention: loaded.needsAttention,
                                        isEnabled: Binding(
                                            get: { loaded.isEnabled },
                                            set: { loaded.isEnabled = $0 }
                                        ),
                                        onInspect: { router.openFeatureSheet(entry.id) }
                                    )
                                }
                            }
                        } header: {
                            Text(group.category)
                        } footer: {
                            if idx == groupedEntries.count - 1 {
                                Text("Click a plugin row or › to configure or uninstall it. Visit Store to install more plugins.")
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
            .navigationTitle("")
            .navigationDestination(for: String.self) { pluginID in
                if let plugin = plugins.loadedPlugins[pluginID] {
                    let displayName = plugins.installedInfo[pluginID]?.manifest.name ?? pluginID
                    plugin.makeSettingsSheetView {
                        plugins.uninstall(pluginID: pluginID)
                        router.popInstalledPlugin(pluginID)
                    }
                    .navigationTitle(displayName)
                } else {
                    ContentUnavailableView(
                        "Plugin Unavailable",
                        systemImage: "puzzlepiece.extension",
                        description: Text("This plugin is no longer installed.")
                    )
                    .background(SettingsCanvasBackground().ignoresSafeArea())
                }
            }
        }
    }
}
