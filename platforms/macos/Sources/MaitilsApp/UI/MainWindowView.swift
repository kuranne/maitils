import AppKit
import MaitilsBridge
import SwiftUI

/// Primary single-column window with a native macOS 27 Liquid Glass unified toolbar.
struct MainWindowView: View {
    // Observe only the router here so background module events never re-render the toolbar.
    let appModel: AppModel
    @ObservedObject var router: SettingsRouter
    let muactln: MuactlnController
    let superKey: SuperKeyController
    let clipboard: ClipboardController

    /// Pre-sized toolbar icon cached once so SwiftUI never downsamples the 1024px icon repeatedly.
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
                    Button {
                        appModel.clipboardPopup.toggle(preferExternalApp: true)
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .help("Open Clipboard History")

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
