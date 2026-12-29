import AppKit
import MaitilsBridge
import SwiftUI

/// Primary single-column window with a native macOS 27 Liquid Glass unified toolbar.
struct MainWindowView: View {
    // Observe only router so background plugin updates never rebuild or flicker the toolbar.
    let appModel: AppModel
    @ObservedObject var router: SettingsRouter
    let plugins: PluginHostManager

    @State private var transitionDirection: CGFloat = 1
    @State private var lastTabIndex: Int = 0

    private static let toolbarAppIcon: NSImage = {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size)
        image.lockFocus()
        NSApp.applicationIconImage?.draw(in: NSRect(origin: .zero, size: size))
        image.unlockFocus()
        return image
    }()

    private static let appVersion: String = {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6.0"
    }()

    private static let isDevChannel: Bool = {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
    }()

    var body: some View {
        ZStack {
            detailView
                .id(router.selection)
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: transitionDirection * 18)),
                        removal: .opacity.combined(with: .offset(x: -transitionDirection * 12))
                    )
                )
        }
        .clipped()
        .animation(.spring(duration: 0.24, bounce: 0.0), value: router.selection)
        .onChange(of: router.selection) { _, newValue in
            let nextIndex = newValue.tabIndex
            transitionDirection = nextIndex >= lastTabIndex ? 1 : -1
            lastTabIndex = nextIndex
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsCanvasBackground().ignoresSafeArea())
        .navigationTitle("")
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button {
                        withAnimation(.spring(duration: 0.24, bounce: 0.0)) {
                            router.goBack()
                        }
                    } label: {
                        Label(L10n.tr("Back"), systemImage: "chevron.left")
                    }
                    .disabled(!router.canGoBack)
                    .keyboardShortcut("[", modifiers: .command)
                    .help("\(L10n.tr("Back")) (⌘[)")

                    Button {
                        withAnimation(.spring(duration: 0.24, bounce: 0.0)) {
                            router.goForward()
                        }
                    } label: {
                        Label(L10n.tr("Forward"), systemImage: "chevron.right")
                    }
                    .disabled(!router.canGoForward)
                    .keyboardShortcut("]", modifiers: .command)
                    .help("\(L10n.tr("Forward")) (⌘])")
                }

                ToolbarItem(placement: .navigation) {
                    HStack(spacing: 6) {
                        Image(nsImage: Self.toolbarAppIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20)
                        Text("Maitils")
                            .font(.headline)
                        Text(Self.isDevChannel ? "\(Self.appVersion)-dev" : Self.appVersion)
                            .font(Self.isDevChannel ? .caption.weight(.medium) : .caption)
                            .foregroundStyle(Self.isDevChannel ? Color.orange : Color.secondary)
                    }
                    .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItem(placement: .principal) {
                    SettingsSegmentedControl(
                        selection: Binding(
                            get: { router.selection },
                            set: { newTab in
                                transitionDirection = newTab.tabIndex >= lastTabIndex ? 1 : -1
                                lastTabIndex = newTab.tabIndex
                                withAnimation(.spring(duration: 0.24, bounce: 0.0)) {
                                    router.navigate(to: newTab)
                                }
                            }
                        ),
                        options: [
                            SettingsSegmentedOption(value: SidebarDestination.installed, label: L10n.tr("Installed")),
                            SettingsSegmentedOption(value: SidebarDestination.store, label: L10n.tr("Store")),
                            SettingsSegmentedOption(value: SidebarDestination.shortcuts, label: L10n.tr("Shortcuts")),
                            SettingsSegmentedOption(value: SidebarDestination.general, label: L10n.tr("General")),
                        ],
                        style: .toolbar
                    )
                    .fixedSize()
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    ToolbarPluginActionsView(plugins: plugins)

                    Button {
                        appModel.reloadAllConfigs()
                    } label: {
                        Label(L10n.tr("Reload Config"), systemImage: "arrow.clockwise")
                    }
                    .help(L10n.tr("Reload Config Files"))
                }
            }
            .frame(minWidth: 780, minHeight: 500)
    }

    @ViewBuilder
    private var detailView: some View {
        switch router.selection {
        case .installed:
            FeatureHubView(plugins: plugins, router: router)
        case .store:
            PluginStoreView(plugins: plugins, router: router)
        case .shortcuts:
            KeyboardShortcutsView(plugins: plugins, router: router)
        case .general:
            GeneralSettingsView(appModel: appModel, plugins: plugins)
        }
    }
}

/// Observes `plugins` independently so trailing toolbar buttons update without invalidating the title.
private struct ToolbarPluginActionsView: View {
    @ObservedObject var plugins: PluginHostManager

    private var toolbarActions: [(id: String, view: AnyView)] {
        plugins.loadedPlugins
            .sorted { $0.key < $1.key }
            .compactMap { id, plugin in
                plugin.makeToolbarActionView().map { (id: id, view: $0) }
            }
    }

    var body: some View {
        ForEach(toolbarActions, id: \.id) { item in
            item.view
        }
    }
}
