import MaitilsBridge
import SwiftUI

/// Dynamic Shortcuts tab aggregating shortcut sections contributed by installed plugins.
struct KeyboardShortcutsView: View {
    @ObservedObject var plugins: PluginHostManager

    private var sections: [(id: String, view: AnyView)] {
        plugins.loadedPlugins
            .sorted { $0.key < $1.key }
            .compactMap { id, plugin in
                plugin.makeShortcutsSectionView().map { (id: id, view: $0) }
            }
    }

    var body: some View {
        Form {
            if sections.isEmpty {
                Section {
                    VStack(spacing: 6) {
                        Text("No shortcuts available")
                            .font(.headline)
                        Text("Install Clipboard or Super Key from Features to configure shortcuts.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            } else {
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
