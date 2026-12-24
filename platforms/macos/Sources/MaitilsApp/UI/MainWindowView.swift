import MaitilsBridge
import SwiftUI

/// Primary split-view window modeled after Apple System Settings with modal feature `.sheet` popups.
struct MainWindowView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var router: SettingsRouter
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var clipboard: ClipboardController

    private var isSearching: Bool {
        !router.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var matchingModules: [ModuleDescriptorDTO] {
        guard isSearching else { return [] }
        return muactln.searchModules(query: router.searchText)
    }

    private var showFeaturesRow: Bool {
        guard isSearching else { return true }
        let query = router.searchText
        return "Features".localizedCaseInsensitiveContains(query)
            || "modules".localizedCaseInsensitiveContains(query)
            || "plugins".localizedCaseInsensitiveContains(query)
    }

    private var showShortcutsRow: Bool {
        guard isSearching else { return true }
        let query = router.searchText
        return "Keyboard Shortcuts".localizedCaseInsensitiveContains(query)
            || "hotkey".localizedCaseInsensitiveContains(query)
            || "shortcut".localizedCaseInsensitiveContains(query)
            || "fifo".localizedCaseInsensitiveContains(query)
            || "lifo".localizedCaseInsensitiveContains(query)
    }

    private var showGeneralRow: Bool {
        guard isSearching else { return true }
        let query = router.searchText
        return "General".localizedCaseInsensitiveContains(query)
            || "settings".localizedCaseInsensitiveContains(query)
            || "config".localizedCaseInsensitiveContains(query)
            || "toml".localizedCaseInsensitiveContains(query)
            || "login".localizedCaseInsensitiveContains(query)
            || "permission".localizedCaseInsensitiveContains(query)
            || "accessibility".localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $router.selection) {
                if showFeaturesRow {
                    sidebarRow("Features", systemImage: "square.grid.2x2.fill", tint: .blue)
                        .tag(SidebarDestination.features)
                }

                if showShortcutsRow {
                    sidebarRow("Keyboard Shortcuts", systemImage: "keyboard.fill", tint: .indigo)
                        .tag(SidebarDestination.shortcuts)
                }

                if showGeneralRow {
                    sidebarRow("General", systemImage: "gearshape.fill", tint: .gray)
                        .tag(SidebarDestination.general)
                }

                if !matchingModules.isEmpty {
                    Section("Matching Features") {
                        ForEach(matchingModules) { descriptor in
                            Button {
                                router.navigate(to: .features)
                                router.openFeatureSheet(descriptor.id)
                            } label: {
                                sidebarRow(
                                    descriptor.name,
                                    systemImage: descriptor.systemImage,
                                    tint: accentColor(for: descriptor.id)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 205, ideal: 225, max: 270)
            .searchable(
                text: $router.searchText,
                placement: .sidebar,
                prompt: "Search"
            )
        } detail: {
            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, minHeight: 540)
        .sheet(item: $router.activeFeatureSheet) { item in
            featureSheetView(for: item.id)
        }
    }

    /// Renders a single System Settings sidebar item with a dark-glass squircle icon.
    private func sidebarRow(_ title: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            SettingsIconBadge(systemImage: systemImage, tint: tint, size: 22)
            Text(title)
        }
    }

    /// Detail pane matching the selected sidebar item.
    @ViewBuilder
    private var detailView: some View {
        switch router.selection ?? .features {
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

    private func accentColor(for id: String) -> Color {
        switch id {
        case "music-action": return .orange
        case "superkey": return .indigo
        case "clipboard": return .cyan
        default: return .accentColor
        }
    }
}
