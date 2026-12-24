import AppKit
import MaitilsBridge
import SwiftUI

/// Primary single-column window with a native macOS 27 Liquid Glass unified toolbar.
struct MainWindowView: View {
    // Observe only router and plugin revisions so background events never thrash the toolbar.
    let appModel: AppModel
    @ObservedObject var router: SettingsRouter
    @ObservedObject var plugins: PluginHostManager

    private static let toolbarAppIcon: NSImage = {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size)
        image.lockFocus()
        NSApp.applicationIconImage?.draw(in: NSRect(origin: .zero, size: size))
        image.unlockFocus()
        return image
    }()

    private static let appVersion: String = {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }()

    private var toolbarActions: [(id: String, view: AnyView)] {
        plugins.loadedPlugins
            .sorted { $0.key < $1.key }
            .compactMap { id, plugin in
                plugin.makeToolbarActionView().map { (id: id, view: $0) }
            }
    }

    var body: some View {
        detailView
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsCanvasBackground().ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    HStack(spacing: 7) {
                        Image(nsImage: Self.toolbarAppIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20)
                        Text("Maitils")
                            .font(.headline)
                        Text(Self.appVersion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItem(placement: .principal) {
                    Picker("Section", selection: $router.selection) {
                        Text("Features").tag(SidebarDestination.features)
                        Text("Shortcuts").tag(SidebarDestination.shortcuts)
                        Text("General").tag(SidebarDestination.general)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    ForEach(toolbarActions, id: \.id) { item in
                        item.view
                    }

                    Button {
                        appModel.reloadAllConfigs()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Reload Config Files")
                }
            }
            .frame(minWidth: 620, minHeight: 460)
            .sheet(item: $router.activeFeatureSheet) { item in
                if let plugin = plugins.loadedPlugins[item.id] {
                    plugin.makeSettingsSheetView {
                        plugins.uninstall(pluginID: item.id)
                    }
                }
            }
    }

    @ViewBuilder
    private var detailView: some View {
        switch router.selection {
        case .features:
            FeatureHubView(plugins: plugins, router: router)
        case .shortcuts:
            KeyboardShortcutsView(plugins: plugins)
        case .general:
            GeneralSettingsView(appModel: appModel, plugins: plugins)
        }
    }
}
