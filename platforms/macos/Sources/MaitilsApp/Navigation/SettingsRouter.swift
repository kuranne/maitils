import Foundation

/// Represents a navigable destination in Maitils's main sidebar.
public enum SidebarDestination: Hashable, Sendable {
    case featureHub
    case module(String)
    case general
}

/// Coordinates programmatic navigation and sidebar search across the main window.
@MainActor
public final class SettingsRouter: ObservableObject {
    /// Currently selected sidebar destination.
    @Published public var selection: SidebarDestination? = .featureHub

    /// Active query entered into the sidebar search field.
    @Published public var searchText: String = ""

    /// Creates a router focused on the Feature Hub.
    public init() {}

    /// Navigates directly to `destination`.
    public func navigate(to destination: SidebarDestination) {
        selection = destination
    }
}
