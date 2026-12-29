import MaitilsBridge
import SwiftUI

/// Apple System Settings-style split `Shortcuts` pane with per-plugin icons and collapsible groups.
struct KeyboardShortcutsView: View {
    @ObservedObject var plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredPluginID: String?

    private var installedEntries: [PluginCatalogEntryDTO] {
        plugins.installedEntries()
    }

    private var selectedPluginEntry: PluginCatalogEntryDTO? {
        installedEntries.first { $0.id == router.selectedShortcutScope } ?? installedEntries.first
    }

    var body: some View {
        Group {
            if installedEntries.isEmpty {
                VStack(spacing: 6) {
                    Text(L10n.tr("No plugins installed"))
                        .font(.headline)
                    Text(L10n.tr("Install plugins from Store to configure shortcuts."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    detailPane
                }
            }
        }
        .background(SettingsCanvasBackground().ignoresSafeArea())
        .onAppear {
            syncSelectedScope(with: installedEntries.map(\.id))
        }
        .onChange(of: plugins.installedInfo.keys.sorted()) { _, _ in
            syncSelectedScope(with: installedEntries.map(\.id))
        }
    }

    private func syncSelectedScope(with ids: [String]) {
        if router.selectedShortcutScope.isEmpty || !ids.contains(router.selectedShortcutScope) {
            router.selectedShortcutScope = ids.first ?? ""
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(installedEntries) { entry in
                    sidebarRow(
                        id: entry.id,
                        title: entry.name,
                        systemImage: entry.systemImage,
                        tint: settingsTintColor(for: entry.tint)
                    )
                }
            }
            .padding(10)
        }
        .frame(width: 204)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .background(
            colorScheme == .dark
                ? Color.white.opacity(0.03)
                : Color.black.opacity(0.025)
        )
    }

    private func sidebarRow(
        id: String,
        title: String,
        systemImage: String,
        tint: Color
    ) -> some View {
        let isSelected = selectedPluginEntry?.id == id
        let isHovered = (!isSelected && hoveredPluginID == id)

        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                router.selectShortcutScope(id)
            }
        } label: {
            HStack(spacing: 9) {
                SettingsIconBadge(
                    systemImage: systemImage,
                    tint: tint,
                    size: 22,
                    isSelected: isSelected
                )
                Text(title)
                    .font(.body.weight(isSelected ? .bold : .regular))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredPluginID = id
            } else if hoveredPluginID == id {
                hoveredPluginID = nil
            }
        }
    }

    private var detailPane: some View {
        Form {
            if let entry = selectedPluginEntry {
                Section {
                    HStack(alignment: .center, spacing: 12) {
                        SettingsIconBadge(
                            systemImage: entry.systemImage,
                            tint: settingsTintColor(for: entry.tint),
                            size: 28
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.headline)
                            Text(L10n.tr("To change a shortcut, click the key combination, and then type the new keys. Press Esc to cancel."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }

                pluginDetailSections(for: entry)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background(SettingsCanvasBackground())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
