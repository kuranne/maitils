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

/// Snapshot of top-level navigation state recorded in global Back/Forward history.
public struct NavigationEntry: Equatable, Sendable {
    public let selection: SidebarDestination
    public let installedPath: [String]
    public let shortcutScope: String

    public init(selection: SidebarDestination, installedPath: [String], shortcutScope: String) {
        self.selection = selection
        self.installedPath = installedPath
        self.shortcutScope = shortcutScope
    }
}

/// Coordinates unified toolbar tab selection, global Back/Forward history, search, `Installed` drill-down, and `Shortcuts` scope.
@MainActor
public final class SettingsRouter: ObservableObject {
    private static let maxHistoryDepth = 50

    /// Currently selected top-level toolbar tab.
    @Published public var selection: SidebarDestination = .installed

    /// `NavigationStack` path for drilled-down plugin settings pages inside `Installed`.
    @Published public var installedPath: [String] = []

    /// Active left-sidebar plugin ID selected in Shortcuts (empty auto-selects the first installed plugin).
    @Published public var selectedShortcutScope: String = ""

    /// Global history stack behind the toolbar `<` Back button.
    @Published public private(set) var backStack: [NavigationEntry] = []

    /// Global history stack behind the toolbar `>` Forward button.
    @Published public private(set) var forwardStack: [NavigationEntry] = []

    /// Whether the global `<` Back button is enabled.
    public var canGoBack: Bool { !backStack.isEmpty }

    /// Whether the global `>` Forward button is enabled.
    public var canGoForward: Bool { !forwardStack.isEmpty }

    /// Active query entered into the search field.
    @Published public var searchText: String = ""

    private var currentEntry: NavigationEntry {
        NavigationEntry(
            selection: selection,
            installedPath: installedPath,
            shortcutScope: selectedShortcutScope
        )
    }

    /// Creates a router focused on the `Installed` pane.
    public init() {}

    private func recordNavigation(_ mutate: () -> Void) {
        let before = currentEntry
        mutate()
        guard currentEntry != before else { return }
        backStack.append(before)
        if backStack.count > Self.maxHistoryDepth {
            backStack.removeFirst(backStack.count - Self.maxHistoryDepth)
        }
        forwardStack.removeAll()
    }

    /// Navigates directly to `destination`, resetting any pushed `Installed` detail page.
    public func navigate(to destination: SidebarDestination) {
        recordNavigation {
            installedPath.removeAll()
            selection = destination
        }
    }

    /// Switches to `Installed` and drills into the settings page for `moduleID`.
    public func openFeatureSheet(_ moduleID: String) {
        recordNavigation {
            selection = .installed
            if installedPath.last != moduleID {
                installedPath = [moduleID]
            }
        }
    }

    /// Switches to `Shortcuts` and selects `pluginID` in the left sidebar.
    public func openPluginShortcuts(_ pluginID: String) {
        recordNavigation {
            selectedShortcutScope = pluginID
            selection = .shortcuts
        }
    }

    /// Selects a plugin scope inside `Shortcuts` while recording global history.
    public func selectShortcutScope(_ pluginID: String) {
        recordNavigation {
            selectedShortcutScope = pluginID
        }
    }

    /// Steps backward to the previous global navigation state.
    public func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(currentEntry)
        selection = previous.selection
        installedPath = previous.installedPath
        selectedShortcutScope = previous.shortcutScope
    }

    /// Steps forward to the next global navigation state.
    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentEntry)
        selection = next.selection
        installedPath = next.installedPath
        selectedShortcutScope = next.shortcutScope
    }

    /// Removes `moduleID` from the navigation and history stacks (for example, after uninstalling).
    public func popInstalledPlugin(_ moduleID: String) {
        installedPath.removeAll { $0 == moduleID }
        backStack.removeAll { $0.installedPath.contains(moduleID) }
        forwardStack.removeAll { $0.installedPath.contains(moduleID) }
        while backStack.last == currentEntry {
            backStack.removeLast()
        }
    }
}
