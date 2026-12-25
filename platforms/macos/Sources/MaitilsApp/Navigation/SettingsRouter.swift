import Foundation

/// Top-level toolbar destination (`Installed` | `Store` | `Shortcuts` | `General`).
public enum SidebarDestination: Hashable, Sendable {
    case installed
    case store
    case shortcuts
    case general

    /// Visual left-to-right index used for directional tab transitions.
    public var tabIndex: Int {
        switch self {
        case .installed: return 0
        case .store: return 1
        case .shortcuts: return 2
        case .general: return 3
        }
    }
}

/// Coordinates unified toolbar tab selection, search, `Installed` drill-down, and `Shortcuts` scope.
@MainActor
public final class SettingsRouter: ObservableObject {
    /// Currently selected top-level toolbar tab.
    @Published public var selection: SidebarDestination = .installed

    /// `NavigationStack` path for drilled-down plugin settings pages inside `Installed`.
    @Published public var installedPath: [String] = []

    /// Active left-sidebar plugin ID selected in Shortcuts (empty auto-selects the first installed plugin).
    @Published public var selectedShortcutScope: String = ""

    /// Active query entered into the search field.
    @Published public var searchText: String = ""

    /// Creates a router focused on the `Installed` pane.
    public init() {}

    /// Navigates directly to `destination`.
    public func navigate(to destination: SidebarDestination) {
        selection = destination
    }

    /// Switches to `Installed` and drills into the settings page for `moduleID`.
    public func openFeatureSheet(_ moduleID: String) {
        selection = .installed
        if installedPath.last != moduleID {
            installedPath = [moduleID]
        }
    }

    /// Switches to `Shortcuts` and selects `pluginID` in the left sidebar.
    public func openPluginShortcuts(_ pluginID: String) {
        selectedShortcutScope = pluginID
        selection = .shortcuts
    }

    /// Removes `moduleID` from the navigation stack (for example, after uninstalling).
    public func popInstalledPlugin(_ moduleID: String) {
        installedPath.removeAll { $0 == moduleID }
    }
}
