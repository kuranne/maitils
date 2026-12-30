import Foundation
import Observation

/// Top-level toolbar destination (`Installed` | `Store` | `Shortcuts` | `Settings`).
public enum SidebarDestination: Hashable, Sendable {
    case installed
    case store
    case shortcuts
    case settings

    /// Visual left-to-right index used for directional tab transitions.
    public var tabIndex: Int {
        switch self {
        case .installed: return 0
        case .store: return 1
        case .shortcuts: return 2
        case .settings: return 3
        }
    }
}

/// Sidebar sections inside the `Settings` pane.
public enum SettingsSidebarSection: String, CaseIterable, Hashable, Sendable, Identifiable {
    case general
    case permissions
    case pluginsAndConfig
    case diagnosticsAndAbout

    public var id: String { rawValue }
}

/// Snapshot of top-level navigation state recorded in global Back/Forward history.
public struct NavigationEntry: Equatable, Sendable {
    public let selection: SidebarDestination
    public let installedPath: [String]
    public let shortcutScope: String
    public let settingsSection: SettingsSidebarSection

    public init(
        selection: SidebarDestination,
        installedPath: [String],
        shortcutScope: String,
        settingsSection: SettingsSidebarSection = .general
    ) {
        self.selection = selection
        self.installedPath = installedPath
        self.shortcutScope = shortcutScope
        self.settingsSection = settingsSection
    }
}

/// Coordinates unified toolbar tab selection, global Back/Forward history, shared toolbar search,
/// `Installed` drill-down, `Shortcuts` scope, and `Settings` sidebar navigation.
@Observable
@MainActor
public final class SettingsRouter {
    private static let maxHistoryDepth = 50

    /// Currently selected top-level toolbar tab.
    public var selection: SidebarDestination = .installed

    /// `NavigationStack` path for drilled-down plugin settings pages inside `Installed`.
    public var installedPath: [String] = []

    /// Active left-sidebar plugin ID selected in Shortcuts (empty auto-selects the first installed plugin).
    public var selectedShortcutScope: String = ""

    /// Active left-sidebar section selected in Settings.
    public var selectedSettingsSection: SettingsSidebarSection = .general

    /// Global history stack behind the toolbar `<` Back button.
    public private(set) var backStack: [NavigationEntry] = []

    /// Global history stack behind the toolbar `>` Forward button.
    public private(set) var forwardStack: [NavigationEntry] = []

    /// Whether the global `<` Back button is enabled.
    public var canGoBack: Bool { !backStack.isEmpty }

    /// Whether the global `>` Forward button is enabled.
    public var canGoForward: Bool { !forwardStack.isEmpty }

    /// Active query entered into the unified toolbar search field.
    public var searchText: String = ""

    /// Controls presentation/focus of the collapsible toolbar search field (`⌘F`).
    public var isSearchPresented: Bool = false

    private var currentEntry: NavigationEntry {
        NavigationEntry(
            selection: selection,
            installedPath: installedPath,
            shortcutScope: selectedShortcutScope,
            settingsSection: selectedSettingsSection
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

    /// Navigates to `destination` while keeping the active toolbar search query presented.
    public func navigateKeepingSearch(to destination: SidebarDestination) {
        recordNavigation {
            installedPath.removeAll()
            selection = destination
        }
        isSearchPresented = true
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

    /// Selects a sidebar section inside `Settings` while recording global history.
    public func selectSettingsSection(_ section: SettingsSidebarSection) {
        recordNavigation {
            selectedSettingsSection = section
        }
    }

    /// Navigates to `Settings` focused on `section`.
    public func openSettings(_ section: SettingsSidebarSection = .general) {
        recordNavigation {
            selectedSettingsSection = section
            selection = .settings
        }
    }

    /// Opens and focuses the unified toolbar search field (`⌘F`).
    public func activateSearch() {
        isSearchPresented = true
    }

    /// Clears the active search query and collapses the toolbar search field.
    public func clearSearch() {
        searchText = ""
        isSearchPresented = false
    }

    /// Steps backward to the previous global navigation state.
    public func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(currentEntry)
        selection = previous.selection
        installedPath = previous.installedPath
        selectedShortcutScope = previous.shortcutScope
        selectedSettingsSection = previous.settingsSection
    }

    /// Steps forward to the next global navigation state.
    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentEntry)
        selection = next.selection
        installedPath = next.installedPath
        selectedShortcutScope = next.shortcutScope
        selectedSettingsSection = next.settingsSection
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
