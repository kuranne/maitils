import MaitilsBridge
import SwiftUI

/// GNOME Extensions-style list of installed `.maitilsplugin` bundles with chevron drill-down settings.
///
/// Avoids a nested `NavigationStack` so the enclosing `MainWindowView`'s `.searchable(placement: .toolbar)`
/// stays visible and active on the `Installed` tab.
struct FeatureHubView: View {
    let plugins: PluginHostManager
    let router: SettingsRouter

    var body: some View {
        ZStack {
            if let pluginID = router.installedPath.last {
                Group {
                    if let plugin = plugins.loadedPlugins[pluginID] {
                        plugin.makeSettingsSheetView {
                            plugins.uninstall(pluginID: pluginID)
                            router.popInstalledPlugin(pluginID)
                        }
                    } else {
                        ContentUnavailableView(
                            L10n.tr("Plugin Unavailable"),
                            systemImage: "puzzlepiece.extension",
                            description: Text(L10n.tr("This plugin is no longer installed."))
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(SettingsCanvasBackground())
                    }
                }
                .id("detail-\(pluginID)")
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 18)),
                        removal: .opacity.combined(with: .offset(x: 18))
                    )
                )
            } else {
                InstalledPluginsListView(plugins: plugins, router: router)
                    .id("list")
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .offset(x: -14)),
                            removal: .opacity.combined(with: .offset(x: -14))
                        )
                    )
            }
        }
        .clipped()
        .animation(.spring(duration: 0.24, bounce: 0.0), value: router.installedPath)
        .onChange(of: router.searchText) { _, newValue in
            if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !router.installedPath.isEmpty {
                router.installedPath.removeAll()
            }
        }
    }
}

/// Observes `PluginHostManager` independently so list rows stay live without tearing down pushed settings views.
private struct InstalledPluginsListView: View {
    let plugins: PluginHostManager
    let router: SettingsRouter

    private var trimmedSearch: String {
        router.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var groupedEntries: [(category: String, items: [PluginCatalogEntryDTO])] {
        let filtered = plugins.installedEntries().filter { entry in
            guard !trimmedSearch.isEmpty else { return true }
            return entry.name.lowercased().contains(trimmedSearch)
                || entry.id.lowercased().contains(trimmedSearch)
                || entry.category.lowercased().contains(trimmedSearch)
                || entry.summary.lowercased().contains(trimmedSearch)
        }
        let grouped = Dictionary(grouping: filtered, by: \.category)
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
                        Button(L10n.tr("Retry")) {
                            Task { await plugins.refreshCatalog() }
                        }
                        .controlSize(.small)
                    }
                }
            }

            let updatable = plugins.updatableEntries()
            if !updatable.isEmpty {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(String(format: L10n.tr("%d plugin update(s) available"), updatable.count))
                            .font(.callout.weight(.medium))
                        Spacer()
                        if plugins.isUpdatingAll {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button(L10n.tr("Update All")) {
                                Task { await plugins.updateAllPlugins() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }
            }

            if groupedEntries.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: trimmedSearch.isEmpty ? "puzzlepiece.extension" : "magnifyingglass")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text(trimmedSearch.isEmpty ? L10n.tr("No Plugins Installed") : L10n.tr("No matching plugins"))
                            .font(.headline)
                        Text(
                            trimmedSearch.isEmpty
                                ? L10n.tr("Browse the Store to discover and install extensions.")
                                : L10n.tr("Try searching for this plugin in the Store.")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            if trimmedSearch.isEmpty {
                                Button(L10n.tr("Browse Store")) {
                                    router.navigate(to: .store)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button(L10n.tr("Search in Store")) {
                                    router.navigateKeepingSearch(to: .store)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                Button(L10n.tr("Clear Search")) {
                                    router.clearSearch()
                                }
                                .controlSize(.small)
                            }
                        }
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
                                let installedVersion = plugins.installedInfo[entry.id]?.version ?? entry.version
                                let hasUpdate = plugins.isUpdateAvailable(for: entry.id)
                                let subtitle = hasUpdate ? "v\(installedVersion) → v\(entry.version)" : "v\(installedVersion)"
                                HStack(spacing: 8) {
                                    SettingsFeatureRow(
                                        title: entry.name,
                                        subtitle: subtitle,
                                        systemImage: entry.systemImage,
                                        tint: settingsTintColor(for: entry.tint),
                                        needsAttention: loaded.needsAttention,
                                        attentionLabel: L10n.tr("Permission Required"),
                                        isEnabled: Binding(
                                            get: { loaded.isEnabled },
                                            set: { loaded.isEnabled = $0 }
                                        ),
                                        onInspect: { router.openFeatureSheet(entry.id) }
                                    )
                                    if hasUpdate, let latest = plugins.catalogEntry(for: entry.id) {
                                        if plugins.busyPluginIDs.contains(entry.id) {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Button(L10n.tr("Update")) {
                                                Task { await plugins.install(entry: latest) }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        }
                                    }
                                }
                            } else {
                                HStack(spacing: 12) {
                                    SettingsIconBadge(
                                        systemImage: entry.systemImage,
                                        tint: settingsTintColor(for: entry.tint).opacity(0.6),
                                        size: 28
                                    )

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name)
                                            .font(.body)
                                        Text(plugins.loadErrors[entry.id] ?? "Incompatible plugin version")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                            .lineLimit(2)
                                    }

                                    Spacer(minLength: 8)

                                    if plugins.busyPluginIDs.contains(entry.id) {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        if plugins.quarantinedPlugins[entry.id] != nil {
                                            Button(L10n.tr("Re-enable")) {
                                                plugins.reenableQuarantinedPlugin(entry.id)
                                            }
                                            .controlSize(.small)
                                        }
                                        if let latest = plugins.catalogEntry(for: entry.id),
                                           latest.isSupportedOnCurrentPlatform,
                                           latest.pluginAPIVersion == MaitilsPluginABI.currentVersion {
                                            Button(L10n.tr("Update")) {
                                                Task { await plugins.install(entry: latest) }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        }

                                        Button(L10n.tr("Remove"), role: .destructive) {
                                            plugins.uninstall(pluginID: entry.id)
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    } header: {
                        Text(group.category)
                    } footer: {
                        if idx == groupedEntries.count - 1 {
                            Text(L10n.tr("Click a plugin row or › to configure or uninstall it. Visit Store to install more plugins."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background(SettingsCanvasBackground().ignoresSafeArea())
    }
}
