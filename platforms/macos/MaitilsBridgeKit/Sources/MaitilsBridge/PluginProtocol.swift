import Combine
import Foundation
import SwiftUI

/// ABI constants shared between the Maitils host app and loadable pure-Rust `.maitilsplugin` bundles.
public enum MaitilsPluginABI {
    /// Must match `maitils_abi::MAITILS_ABI_MAJOR` / `maitils_plugin_sdk::PLUGIN_API_VERSION`.
    public static let currentVersion: Int = 5
}

/// Parsed canonical plugin URL (`maitils://<author>/<plugin>/<action>[/<arg>...]`).
public struct MaitilsPluginURL: Equatable, Sendable {
    /// Scoped plugin identifier (`"<author>/<plugin>"`).
    public let pluginID: String

    /// Lowercased action slug (`"enter"`, `"play"`, `"on"`, etc.).
    public let action: String

    /// Remaining path arguments following `<action>`.
    public let args: [String]

    /// Lowercased query parameters attached to the URL.
    public let query: [String: String]

    /// Parses a `maitils://` or `maitils-dev://` URL into canonical components, returning `nil` if invalid.
    public static func parse(_ url: URL) -> MaitilsPluginURL? {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "maitils" || scheme == "maitils-dev" else { return nil }
        guard let author = url.host?.lowercased(), !author.isEmpty else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let pluginName = parts.first?.lowercased(), !pluginName.isEmpty else { return nil }
        let action = parts.dropFirst().first?.lowercased() ?? ""
        guard !action.isEmpty else { return nil }
        let args = Array(parts.dropFirst(2))
        var query: [String: String] = [:]
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                if let val = item.value {
                    query[item.name.lowercased()] = val
                }
            }
        }
        return MaitilsPluginURL(
            pluginID: "\(author)/\(pluginName)",
            action: action,
            args: args,
            query: query
        )
    }
}

/// Host services passed to a plugin factory when instantiating an installed bundle.
@MainActor
public struct MaitilsPluginHostContext {
    /// Shared Rust core runtime handle owned by the host application.
    public let runtime: RustRuntime

    /// Opens the modal configuration `.sheet` for a given plugin ID.
    public let openFeatureSheet: @MainActor (String) -> Void

    /// Creates a plugin host context.
    public init(
        runtime: RustRuntime,
        openFeatureSheet: @escaping @MainActor (String) -> Void
    ) {
        self.runtime = runtime
        self.openFeatureSheet = openFeatureSheet
    }
}

/// Live loaded plugin instance hosted inside the Maitils process.
@MainActor
public protocol MaitilsLoadedPlugin: AnyObject {
    /// Stable lowercase plugin identifier (for example, `"music-hook"`).
    var id: String { get }

    /// Whether the plugin is currently active (toggling off immediately stops hooks/timers).
    var isEnabled: Bool { get set }

    /// True when the plugin is enabled but missing required OS permission.
    var needsAttention: Bool { get }

    /// Emits whenever observable state affecting host rows or badges changes.
    var stateChangedPublisher: AnyPublisher<Void, Never> { get }

    /// Builds the modal `.sheet` settings UI presented when clicking `ⓘ`.
    func makeSettingsSheetView(onUninstall: @escaping @MainActor () -> Void) -> AnyView

    /// Builds an optional section rendered inside the host's `Shortcuts` tab.
    func makeShortcutsSectionView() -> AnyView?

    /// Builds an optional quick action button rendered in the host's unified toolbar.
    func makeToolbarActionView() -> AnyView?

    /// Applies an external TOML reload dispatched by the host's shared `ConfigFileWatcher`.
    func applyExternalReload(_ result: OperationResultDTO)

    /// Refreshes any cached OS permission state (e.g. Accessibility).
    func refreshPermissionStatus()

    /// Stops all listeners, timers, event taps, and subprocesses before uninstall or quit.
    func shutdown()
}

/// Base principal class subclassed by every `.maitilsplugin` bundle entry point.
@MainActor
open class MaitilsPluginFactory: NSObject {
    /// Creates a factory instance invoked by `NSBundle.principalClass`.
    public required override init() {
        super.init()
    }

    /// Host plugin ABI version implemented by this bundle.
    open var pluginAPIVersion: Int {
        MaitilsPluginABI.currentVersion
    }

    /// Instantiates the live plugin wired to `context`.
    open func createPlugin(context: MaitilsPluginHostContext) -> any MaitilsLoadedPlugin {
        fatalError("Subclasses must override createPlugin(context:)")
    }
}
