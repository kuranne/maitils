import MaitilsBridge
import SwiftUI

/// Apple System Settings-style split `Shortcuts` pane with per-plugin icons and collapsible groups.
struct KeyboardShortcutsView: View {
    @ObservedObject var plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter

    @Environment(\.colorScheme) private var colorScheme

    private var installedEntries: [PluginCatalogEntryDTO] {
        plugins.installedEntries()
    }

    private var groupedInstalled: [(category: String, items: [PluginCatalogEntryDTO])] {
        let grouped = Dictionary(grouping: installedEntries, by: \.category)
        return grouped.keys.sorted().map { category in
            (category: category, items: grouped[category] ?? [])
        }
    }

    private var selectedPluginEntry: PluginCatalogEntryDTO? {
        guard router.selectedShortcutScope != "toggles" else { return nil }
        return installedEntries.first { $0.id == router.selectedShortcutScope }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailPane
        }
        .background(SettingsCanvasBackground().ignoresSafeArea())
        .onChange(of: plugins.installedInfo.keys.sorted()) { _, ids in
            if router.selectedShortcutScope != "toggles" && !ids.contains(router.selectedShortcutScope) {
                router.selectedShortcutScope = "toggles"
            }
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                sidebarRow(
                    id: "toggles",
                    title: "Plugin Toggles",
                    systemImage: "switch.2",
                    tint: .blue
                )

                if !installedEntries.isEmpty {
                    Divider()
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)

                    ForEach(installedEntries) { entry in
                        sidebarRow(
                            id: entry.id,
                            title: entry.name,
                            systemImage: entry.systemImage,
                            tint: settingsTintColor(for: entry.tint)
                        )
                    }
                }
            }
            .padding(10)
        }
        .frame(width: 204)
        .background(
            colorScheme == .dark
                ? Color.black.opacity(0.16)
                : Color.black.opacity(0.03)
        )
    }

    private func sidebarRow(
        id: String,
        title: String,
        systemImage: String,
        tint: Color
    ) -> some View {
        let isSelected = (router.selectedShortcutScope == id)
            || (id == "toggles" && selectedPluginEntry == nil)

        return Button {
            router.selectedShortcutScope = id
        } label: {
            HStack(spacing: 9) {
                SettingsIconBadge(
                    systemImage: systemImage,
                    tint: isSelected ? .white : tint,
                    size: 22
                )
                Text(title)
                    .font(.body)
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var detailPane: some View {
        Form {
            Section {
                Text("To change a shortcut, click the key combination, and then type the new keys. Press Esc to cancel.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let entry = selectedPluginEntry {
                pluginDetailSections(for: entry)
            } else {
                allTogglesSections
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var allTogglesSections: some View {
        if installedEntries.isEmpty {
            Section {
                VStack(spacing: 6) {
                    Text("No plugins installed")
                        .font(.headline)
                    Text("Install plugins from Store to assign global toggle shortcuts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            }
        } else {
            Section {
                ForEach(groupedInstalled, id: \.category) { group in
                    ShortcutDisclosureGroup(title: group.category) {
                        ForEach(group.items) { entry in
                            ShortcutRecorderRow(
                                title: entry.name,
                                binding: Binding(
                                    get: { plugins.bindingForPluginToggle(entry.id) },
                                    set: { plugins.setPluginToggleHotkey(pluginID: entry.id, binding: $0) }
                                ),
                                onClear: {
                                    plugins.clearPluginToggleHotkey(pluginID: entry.id)
                                }
                            )
                        }
                    }
                }

                if let error = plugins.toggleHotkeyError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func pluginDetailSections(for entry: PluginCatalogEntryDTO) -> some View {
        Section {
            ShortcutDisclosureGroup(title: "General") {
                ShortcutRecorderRow(
                    title: "Toggle \(entry.name)",
                    infoText: "Turns \(entry.name) on or off globally from any app.",
                    binding: Binding(
                        get: { plugins.bindingForPluginToggle(entry.id) },
                        set: { plugins.setPluginToggleHotkey(pluginID: entry.id, binding: $0) }
                    ),
                    onClear: {
                        plugins.clearPluginToggleHotkey(pluginID: entry.id)
                    }
                )
            }

            if let error = plugins.toggleHotkeyError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if let loaded = plugins.loadedPlugins[entry.id],
           let pluginShortcuts = loaded.makeShortcutsSectionView() {
            pluginShortcuts
        }
    }
}
