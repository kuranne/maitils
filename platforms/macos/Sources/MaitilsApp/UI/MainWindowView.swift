import AppKit
import MaitilsBridge
import SwiftUI

/// Primary single-column window with a native macOS 27 Liquid Glass unified toolbar.
struct MainWindowView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var router: SettingsRouter
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var clipboard: ClipboardController

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    var body: some View {
        NavigationStack {
            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("")
                .toolbarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        HStack(spacing: 8) {
                            Image(nsImage: NSApp.applicationIconImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 20, height: 20)
                            Text("Maitils")
                                .font(.headline)
                            Text(appVersion)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 4)
                    }

                    ToolbarItem(placement: .principal) {
                        Picker("Section", selection: $router.selection) {
                            Text("Features").tag(SidebarDestination.features)
                            Text("Shortcuts").tag(SidebarDestination.shortcuts)
                            Text("General").tag(SidebarDestination.general)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 280)
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            appModel.clipboardPopup.toggle(preferExternalApp: true)
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                        }
                        .help("Open Clipboard History")
                        .disabled(!clipboard.isEnabled)

                        Button {
                            appModel.reloadAllConfigs()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .help("Reload Config Files")
                    }
                }
        }
        .searchable(
            text: $router.searchText,
            placement: .toolbar,
            prompt: "Search features"
        )
        .frame(minWidth: 620, minHeight: 460)
        .sheet(item: $router.activeFeatureSheet) { item in
            featureSheetView(for: item.id)
        }
    }

    /// Detail pane matching the active segmented toolbar tab.
    @ViewBuilder
    private var detailView: some View {
        switch router.selection {
        case .features:
            FeatureHubView(
                muactln: muactln,
                superKey: superKey,
                clipboard: clipboard,
                router: router
            )
        case .shortcuts:
            KeyboardShortcutsView(
                clipboard: clipboard,
                superKey: superKey,
                router: router
            )
        case .general:
            GeneralSettingsView(
                appModel: appModel,
                muactln: muactln,
                superKey: superKey,
                clipboard: clipboard
            )
        }
    }

    /// Modal configuration popup shown when the user clicks `ⓘ` on a feature row.
    @ViewBuilder
    private func featureSheetView(for id: String) -> some View {
        switch id {
        case "music-action":
            MuactlnView(controller: muactln)
        case "superkey":
            SuperKeyView(controller: superKey)
        case "clipboard":
            ClipboardView(controller: clipboard) {
                appModel.clipboardPopup.show(preferExternalApp: true)
            }
        default:
            EmptyView()
        }
    }
}
