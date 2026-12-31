import AppKit
import Foundation
import MaitilsBridge

/// Presentation style for Command Palette (expanded in PR 2 with `desktopCurtain`).
enum PalettePresentationMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case glassStage = "glass_stage"
    case desktopCurtain = "desktop_curtain"

    var id: String { rawValue }
}

/// Grid layout mode determining column count and notch zone boundaries.
enum PaletteGridLayoutMode: String, Sendable {
    case glassStage = "glass_stage"
    case desktopCurtain = "desktop_curtain"

    var columnCount: Int {
        switch self {
        case .glassStage: return 8
        case .desktopCurtain: return 16
        }
    }

    /// Valid contiguous cell range containing `slot` (prevents widgets from straddling the notch).
    func zoneBounds(for slot: Int) -> Range<Int> {
        switch self {
        case .glassStage:
            return 0..<8
        case .desktopCurtain:
            return slot < 8 ? 0..<8 : 8..<16
        }
    }
}

/// Persisted variable-span placement for a single `palette.widget` inside the grid.
struct PaletteWidgetPlacement: Identifiable, Equatable, Codable, Sendable {
    let id: String
    var slot: Int
    var span: Int
}

/// Lightweight host callbacks injected by `AppModel` / `PluginHostManager` so the optional
/// `kuranne/command-palette` plugin can invoke host commands without bloating `maitils-core`.
struct HostCommandCallbacks: Sendable {
    struct LoadedPluginSummary: Identifiable, Sendable {
        let id: String
        let name: String
        let systemImage: String
        let isEnabled: Bool
    }

    var openMainTab: @MainActor (SidebarDestination) -> Void = { _ in }
    var openFeatureSheet: @MainActor (String) -> Void = { _ in }
    var reloadAllConfigs: @MainActor () -> Void = {}
    var checkForUpdates: @MainActor () -> Void = {}
    var listLoadedPlugins: @MainActor () -> [LoadedPluginSummary] = { [] }
    var setPluginEnabled: @MainActor (String, Bool) -> Void = { _, _ in }
}

/// Source category for ranking and icon/action dispatch inside Command Palette.
enum PaletteItemCategory: String, Codable, Sendable {
    case calculator
    case pluginAction = "plugin_action"
    case dynamicPluginAction = "dynamic_plugin_action"
    case hostCommand = "host_command"
    case app
    case providerItem = "provider_item"
}

/// Prefix mode returned by Rust `fuzzy::extract_prefix`.
enum PaletteQueryPrefix: String, Codable, Sendable {
    case all
    case calculator
    case apps
    case pluginActions = "plugin_actions"
    case menuActionProvider = "menu_action_provider"
    case clipboardProvider = "clipboard_provider"
}

/// Pending inline argument chip session for parameterized `PluginBus` actions.
struct PaletteInlineArgSession: Equatable, Sendable {
    let itemID: String
    let pluginID: String
    let pluginName: String
    let action: String
    let title: String
    let systemImage: String
    let paramKey: String
    let paramLabel: String
    let paramPlaceholder: String
    var argText: String = ""
}

/// Payload executed when the user triggers a `PaletteItem`.
enum PaletteActionPayload: Sendable {
    case pluginAction(pluginID: String, action: String, params: [String: PluginJSONValueDTO])
    case pluginActionNeedsArg(
        pluginID: String,
        pluginName: String,
        action: String,
        paramKey: String,
        paramLabel: String,
        paramPlaceholder: String
    )
    case openApp(path: String)
    case openMainTab(SidebarDestination)
    case openPluginSettings(pluginID: String)
    case togglePlugin(pluginID: String, targetEnabled: Bool)
    case reloadAllConfigs
    case checkForUpdates
    case copyText(String)
    case providerExecute(pluginID: String, capability: String, itemID: String, payload: [String: String])
}

/// Indexed command entry rendered in the Command Palette results list.
struct PaletteItem: Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let keywords: String
    let category: PaletteItemCategory
    let systemImage: String
    let appIconPath: String?
    let badgeText: String?
    let urlExample: String?
    let ownerPluginID: String?
    let payload: PaletteActionPayload

    var needsInlineArg: Bool {
        if case .pluginActionNeedsArg = payload { return true }
        return false
    }
}

/// Serialized candidate sent to Rust `kuranne.palette.rank/1`.
struct PaletteRankCandidateDTO: Encodable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let keywords: String
    let category: String
}

/// Serialized frecency counter sent to / returned from Rust.
struct PaletteFrecencyEntryDTO: Codable, Equatable, Sendable {
    let id: String
    let count: Int
    let lastUsedEpochSecs: UInt64

    enum CodingKeys: String, CodingKey {
        case id, count
        case lastUsedEpochSecs = "last_used_epoch_secs"
    }
}

/// Calculator result returned by Rust `kuranne.palette.eval_calc/1`.
struct PaletteCalcResultDTO: Codable, Equatable, Sendable {
    let expression: String
    let formatted: String
    let copyValue: String
    let kind: String

    enum CodingKeys: String, CodingKey {
        case expression, formatted, kind
        case copyValue = "copy_value"
    }
}

/// Ranked entry returned by Rust `kuranne.palette.rank/1`.
struct PaletteRankedItemDTO: Codable, Equatable, Sendable {
    let id: String
    let score: Int64
}

/// Full ranking response returned by Rust `kuranne.palette.rank/1`.
struct PaletteRankResponseDTO: Decodable, Sendable {
    let ok: Bool
    let prefix: PaletteQueryPrefix
    let items: [PaletteRankedItemDTO]
}
