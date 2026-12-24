import Foundation

/// Top-level sidebar destination matching Apple System Settings structure.
public enum SidebarDestination: Hashable, Sendable {
    case features
    case shortcuts
    case general
}

/// Identifies which feature's configuration `.sheet` popup is currently presented.
public struct FeatureSheetItem: Identifiable, Hashable, Sendable {
    /// Stable module ID (`"muactln"`, `"superkey"`, or `"clipboard"`).
    public let id: String

    /// Creates a sheet presentation item for `id`.
    public init(id: String) {
        self.id = id
    }
}

/// Coordinates unified toolbar tab selection, search, and modal feature sheet presentation.
@MainActor
public final class SettingsRouter: ObservableObject {
    /// Currently selected top-level toolbar tab.
    @Published public var selection: SidebarDestination = .features

    /// Currently presented feature configuration `.sheet`, if any.
    @Published public var activeFeatureSheet: FeatureSheetItem? = nil

    /// Active query entered into the sidebar search field.
    @Published public var searchText: String = ""

    /// Creates a router focused on the Features pane.
    public init() {}

    /// Navigates directly to `destination`.
    public func navigate(to destination: SidebarDestination) {
        selection = destination
    }

    /// Presents the modal configuration `.sheet` for the given `moduleID`.
    public func openFeatureSheet(_ moduleID: String) {
        activeFeatureSheet = FeatureSheetItem(id: moduleID)
    }
}
