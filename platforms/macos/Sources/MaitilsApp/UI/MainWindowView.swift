import MaitilsBridge
import SwiftUI

/// Primary split-view window hosting the sidebar, Feature Hub, module panes, and general settings.
struct MainWindowView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var router: SettingsRouter
    @ObservedObject var muactln: MuactlnController
    @ObservedObject var superKey: SuperKeyController

    private var isSearching: Bool {
        !router.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sidebarModules: [ModuleDescriptorDTO] {
        muactln.searchModules(query: router.searchText).filter { descriptor in
            // Disabled modules stay tucked inside Feature Hub unless explicitly searched for.
            isSearching || isModuleEnabled(descriptor.id)
        }
    }

    private var showFeatureHubRow: Bool {
        guard isSearching else { return true }
        let query = router.searchText
        return "Feature Hub".localizedCaseInsensitiveContains(query)
            || "modules".localizedCaseInsensitiveContains(query)
            || "overview".localizedCaseInsensitiveContains(query)
    }

    private var showGeneralRow: Bool {
        guard isSearching else { return true }
        let query = router.searchText
        return "General".localizedCaseInsensitiveContains(query)
            || "settings".localizedCaseInsensitiveContains(query)
            || "config".localizedCaseInsensitiveContains(query)
            || "toml".localizedCaseInsensitiveContains(query)
            || "login".localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $router.selection) {
                if showFeatureHubRow {
                    Section("Overview") {
                        Label("Feature Hub", systemImage: "square.grid.2x2")
                            .tag(SidebarDestination.featureHub)
                    }
                }

                if !sidebarModules.isEmpty {
                    Section("Modules") {
                        ForEach(sidebarModules) { descriptor in
                            moduleSidebarRow(descriptor)
                                .tag(SidebarDestination.module(descriptor.id))
                        }
                    }
                }

                if showGeneralRow {
                    Section("Application") {
                        Label("General", systemImage: "gearshape")
                            .tag(SidebarDestination.general)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
            .searchable(
                text: $router.searchText,
                placement: .sidebar,
                prompt: "Search modules & settings"
            )
        } detail: {
            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    /// Renders a sidebar entry for a module along with its live status dot.
    @ViewBuilder
    private func moduleSidebarRow(_ descriptor: ModuleDescriptorDTO) -> some View {
        HStack(spacing: 8) {
            Label(descriptor.name, systemImage: descriptor.systemImage)
            Spacer(minLength: 4)
            Circle()
                .fill(statusColor(for: descriptor.id))
                .frame(width: 7, height: 7)
                .help(statusText(for: descriptor.id))
        }
    }

    /// Renders the detail pane corresponding to the current sidebar selection.
    @ViewBuilder
    private var detailView: some View {
        switch router.selection ?? .featureHub {
        case .featureHub:
            FeatureHubView(muactln: muactln, superKey: superKey, router: router)
        case .module("muactln"):
            MuactlnView(controller: muactln)
        case .module("superkey"):
            SuperKeyView(controller: superKey)
        case .general:
            GeneralSettingsView(appModel: appModel, muactln: muactln)
        default:
            FeatureHubView(muactln: muactln, superKey: superKey, router: router)
        }
    }

    /// Returns whether the module identified by `id` is currently enabled.
    private func isModuleEnabled(_ id: String) -> Bool {
        switch id {
        case "muactln": return muactln.isEnabled
        case "superkey": return superKey.isEnabled
        default: return false
        }
    }

    /// Returns the runtime status badge label for `id`.
    private func statusText(for id: String) -> String {
        switch id {
        case "muactln": return muactln.statusBadgeText
        case "superkey": return superKey.statusBadgeText
        default: return "Disabled"
        }
    }

    /// Maps a module's runtime state to its sidebar dot color.
    private func statusColor(for id: String) -> Color {
        if !isModuleEnabled(id) {
            return .secondary.opacity(0.45)
        }
        let text = statusText(for: id)
        if text == "Running" {
            return .green
        }
        return .orange
    }
}
