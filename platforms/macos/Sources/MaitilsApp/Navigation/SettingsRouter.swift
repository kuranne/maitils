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

    /// History stack enabling forward (`>`) navigation after popping from `installedPath`.
    @Published public var installedForwardStack: [String] = []

    /// Whether the `<` back button can pop from `installedPath`.
    public var canGoBackInstalled: Bool { !installedPath.isEmpty }

    /// Whether the `>` forward button can re-open a recently popped plugin.
    public var canGoForwardInstalled: Bool { !installedForwardStack.isEmpty }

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
            installedForwardStack.removeAll()
            installedPath = [moduleID]
        }
    }

    /// Pops the current plugin from `installedPath` and records it on `installedForwardStack`.
    public func goBackInstalled() {
        guard let current = installedPath.popLast() else { return }
        installedForwardStack.append(current)
    }

    /// Re-pushes the most recently backed-out plugin onto `installedPath`.
    public func goForwardInstalled() {
        guard let next = installedForwardStack.popLast() else { return }
        installedPath.append(next)
    }

    /// Switches to `Shortcuts` and selects `pluginID` in the left sidebar.
    public func openPluginShortcuts(_ pluginID: String) {
        selectedShortcutScope = pluginID
        selection = .shortcuts
    }

    /// Removes `moduleID` from the navigation and forward stacks (for example, after uninstalling).
    public func popInstalledPlugin(_ moduleID: String) {
        installedPath.removeAll { $0 == moduleID }
        installedForwardStack.removeAll { $0 == moduleID }
    }
}
