import MaitilsBridge
import SwiftUI

/// GNOME Extensions-style list of installed `.maitilsplugin` bundles with chevron drill-down settings.
struct FeatureHubView: View {
    // Keep `plugins` unobserved here so `stateRevision` bumps never rebuild active `.navigationDestination` detail views.
    let plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter
    @State private var isBackHovered = false

    var body: some View {
        NavigationStack(path: $router.installedPath) {
            InstalledPluginsListView(plugins: plugins, router: router)
                .navigationDestination(for: String.self) { pluginID in
                    VStack(spacing: 0) {
                        let pluginName = plugins.installedInfo[pluginID]?.manifest.name
                            ?? plugins.catalogEntry(for: pluginID)?.name
                            ?? pluginID
                        HStack(spacing: 6) {
                            Button {
                                router.popInstalledPlugin(pluginID)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(L10n.tr("Installed"))
                                        .font(.callout.weight(.medium))
                                }
                                .foregroundStyle(isBackHovered ? Color.primary : Color.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isBackHovered ? Color.primary.opacity(0.07) : Color.clear)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                isBackHovered = hovering
                            }
                            .keyboardShortcut("[", modifiers: .command)
                            .help("Back to Installed (⌘[)")

                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)

                            Text(pluginName)
                                .font(.headline)
                                .lineLimit(1)

                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 9)
                        .padding(.bottom, 7)
                        .background(SettingsCanvasBackground())

                        Divider()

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
                    .navigationBarBackButtonHidden(true)
                    .navigationTitle("")
                }
        }
    }
}

/// Observes `PluginHostManager` independently so list rows stay live without tearing down pushed settings views.
private struct InstalledPluginsListView: View {
    @ObservedObject var plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter

    private var groupedEntries: [(category: String, items: [PluginCatalogEntryDTO])] {
        let grouped = Dictionary(grouping: plugins.installedEntries(), by: \.category)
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

            if groupedEntries.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text(L10n.tr("No Plugins Installed"))
                            .font(.headline)
                        Text(L10n.tr("Browse the Store to discover and install extensions."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(L10n.tr("Browse Store")) {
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
        .background(SettingsCanvasBackground().ignoresSafeArea())
    }
}
