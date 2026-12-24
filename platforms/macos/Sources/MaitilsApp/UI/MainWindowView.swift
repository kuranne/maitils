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
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
    }()

    private static let isDevChannel: Bool = {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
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
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    HStack(spacing: 7) {
                        Image(nsImage: Self.toolbarAppIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20)
                        Text("Maitils")
                            .font(.headline)
                        if Self.isDevChannel {
                            Text("Dev")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        Text(Self.appVersion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItem(placement: .principal) {
                    Picker(
                        "Section",
                        selection: Binding(
                            get: { router.selection },
                            set: { newTab in
                                router.installedPath.removeAll()
                                router.selection = newTab
                            }
                        )
                    ) {
                        Text("Installed").tag(SidebarDestination.installed)
                        Text("Store").tag(SidebarDestination.store)
                        Text("Shortcuts").tag(SidebarDestination.shortcuts)
                        Text("General").tag(SidebarDestination.general)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            if !router.installedPath.isEmpty {
                                router.installedPath.removeAll()
                            }
                        }
                    )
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
            .frame(minWidth: 660, minHeight: 480)
    }

    @ViewBuilder
    private var detailView: some View {
        switch router.selection {
        case .installed:
            FeatureHubView(plugins: plugins, router: router)
        case .store:
            PluginStoreView(plugins: plugins, router: router)
        case .shortcuts:
            KeyboardShortcutsView(plugins: plugins)
        case .general:
            GeneralSettingsView(appModel: appModel, plugins: plugins)
        }
    }
}
