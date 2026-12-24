import MaitilsBridge
import SwiftUI

/// Dynamic Shortcuts tab hosting global plugin toggle shortcuts and plugin-contributed shortcut sections.
struct KeyboardShortcutsView: View {
    @ObservedObject var plugins: PluginHostManager

    private var installedEntries: [PluginCatalogEntryDTO] {
        plugins.installedEntries()
    }

    private var sections: [(id: String, view: AnyView)] {
        plugins.loadedPlugins
            .sorted { $0.key < $1.key }
            .compactMap { id, plugin in
                plugin.makeShortcutsSectionView().map { (id: id, view: $0) }
            }
    }

    var body: some View {
        Form {
            if installedEntries.isEmpty && sections.isEmpty {
                Section {
                    VStack(spacing: 6) {
                        Text("No shortcuts available")
                            .font(.headline)
                        Text("Install plugins from Store to configure shortcuts and global toggles.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            } else {
                if !installedEntries.isEmpty {
                    Section {
                        ForEach(installedEntries) { entry in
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

                        if let error = plugins.toggleHotkeyError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } header: {
                        SettingsSectionHeader(
                            title: "Plugin Toggles",
                            infoText: "Assign a global shortcut to turn any installed plugin on or off from anywhere. Click a pill and press a key combination, or Esc to cancel."
                        )
                    }
                }

                ForEach(sections, id: \.id) { section in
                    section.view
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground().ignoresSafeArea())
    }
}
