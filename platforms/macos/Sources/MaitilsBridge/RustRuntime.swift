import CMaitilsFFI
import Foundation

/// Static display and search metadata returned by the Rust core registry.
public struct ModuleDescriptorDTO: Identifiable, Codable, Equatable, Sendable {
    /// Stable snake_case module identifier (for example, `"muactln"`).
    public let id: String

    /// Human-readable module name.
    public let name: String

    /// Category label used in the Feature Hub.
    public let category: String

    /// Concise summary explaining what the module does.
    public let summary: String

    /// SF Symbol identifier for macOS.
    public let systemImage: String

    /// Search keywords matched during sidebar search.
    public let searchKeywords: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case category
        case summary
        case systemImage = "system_image"
        case searchKeywords = "search_keywords"
    }
}

/// Configuration for the `Muactln` (*Music activate link*) module.
public struct MuactlnConfigDTO: Codable, Equatable, Sendable {
    /// Whether `Muactln` is actively listening for media events.
    public var enabled: Bool

    /// Trigger URL or bare WallpaperMachine numeric ID opened when playback starts.
    public var playURL: String

    /// Trigger URL or bare WallpaperMachine numeric ID opened when playback pauses or stops.
    public var pauseURL: String

    /// Delay in seconds before firing `playURL`.
    public var playDelay: Double

    /// Delay in seconds before firing `pauseURL`.
    public var pauseDelay: Double

    /// Application bundle identifiers or localized names allowed to trigger links.
    public var appWhitelist: [String]

    /// Lowercased browser domain substrings allowed to trigger links.
    public var websiteWhitelist: [String]

    /// Path to `mediaremote-adapter.pl`.
    public var adapterScript: String

    /// Path to `MediaRemoteAdapter.framework`.
    public var adapterFramework: String

    enum CodingKeys: String, CodingKey {
        case enabled
        case playURL = "play_url"
        case pauseURL = "pause_url"
        case playDelay = "play_delay"
        case pauseDelay = "pause_delay"
        case appWhitelist = "app_whitelist"
        case websiteWhitelist = "website_whitelist"
        case adapterScript = "adapter_script"
        case adapterFramework = "adapter_framework"
    }

    /// Creates a `MuactlnConfigDTO`.
    public init(
        enabled: Bool,
        playURL: String,
        pauseURL: String,
        playDelay: Double,
        pauseDelay: Double,
        appWhitelist: [String],
        websiteWhitelist: [String],
        adapterScript: String,
        adapterFramework: String
    ) {
        self.enabled = enabled
        self.playURL = playURL
        self.pauseURL = pauseURL
        self.playDelay = playDelay
        self.pauseDelay = pauseDelay
        self.appWhitelist = appWhitelist
        self.websiteWhitelist = websiteWhitelist
        self.adapterScript = adapterScript
        self.adapterFramework = adapterFramework
    }
}

/// Live runtime status reported by `MuactlnEngine` in Rust.
public struct MuactlnStatusDTO: Codable, Equatable, Sendable {
    /// Whether the module is enabled.
    public let enabled: Bool

    /// Display label of the most recent active or matched media source.
    public let currentSourceLabel: String

    /// Whether media playback is currently active.
    public let isPlayingNow: Bool

    /// Human-readable description of the latest event or action.
    public let lastActionNote: String

    enum CodingKeys: String, CodingKey {
        case enabled
        case currentSourceLabel = "current_source_label"
        case isPlayingNow = "is_playing_now"
        case lastActionNote = "last_action_note"
    }
}

/// Full runtime snapshot serialized by `maitils-ffi`.
public struct RuntimeStateSnapshot: Codable, Equatable, Sendable {
    /// Root Maitils XDG configuration directory.
    public let configDir: String

    /// Resolved path to `general.toml`.
    public let generalConfigPath: String

    /// Resolved path to `modules/muactln.toml`.
    public let muactlnConfigPath: String

    /// Most recent config load or save error message, if any.
    public let lastConfigError: String?

    /// Unix timestamp in milliseconds of the last successful write.
    public let lastSavedUnixMs: UInt64?

    /// Descriptors for all built-in modules.
    public let descriptors: [ModuleDescriptorDTO]

    /// Active `Muactln` configuration.
    public let muactlnConfig: MuactlnConfigDTO

    /// Live `Muactln` status.
    public let muactlnStatus: MuactlnStatusDTO

    enum CodingKeys: String, CodingKey {
        case configDir = "config_dir"
        case generalConfigPath = "general_config_path"
        case muactlnConfigPath = "muactln_config_path"
        case lastConfigError = "last_config_error"
        case lastSavedUnixMs = "last_saved_unix_ms"
        case descriptors
        case muactlnConfig = "muactln_config"
        case muactlnStatus = "muactln_status"
    }
}

/// Result envelope returned by mutating and reload Rust FFI calls.
public struct OperationResultDTO: Codable, Equatable, Sendable {
    /// True when the operation succeeded.
    public let ok: Bool

    /// True when effective configuration values changed.
    public let changed: Bool

    /// Error message when `ok` is false.
    public let error: String?

    /// True when MediaRemoteAdapter paths changed and the stream subprocess must restart.
    public let adapterRestartNeeded: Bool

    /// Browser bundle ID to inspect when a config change requires checking an active tab.
    public let browserLookupBundleID: String?

    /// Immediate decision to execute right away when configuration changed.
    public let decision: MuactlnDecisionDTO?

    /// Updated runtime state snapshot after the call.
    public let state: RuntimeStateSnapshot

    enum CodingKeys: String, CodingKey {
        case ok
        case changed
        case error
        case adapterRestartNeeded = "adapter_restart_needed"
        case browserLookupBundleID = "browser_lookup_bundle_id"
        case decision
        case state
    }
}

/// Response indicating whether the OS shell must query an active browser tab URL.
public struct BrowserLookupDTO: Codable, Equatable, Sendable {
    /// Browser bundle identifier to query, or nil if no lookup is needed.
    public let browserBundleID: String?

    enum CodingKeys: String, CodingKey {
        case browserBundleID = "browser_bundle_id"
    }
}

/// Action decision returned by Rust `MuactlnEngine`.
public enum MuactlnDecisionDTO: Codable, Equatable, Sendable {
    case noOp
    case cancel(note: String)
    case schedule(url: String, delayMs: UInt64, label: String, requiresRunningBundleID: String?)
    case error(note: String)

    enum CodingKeys: String, CodingKey {
        case kind
        case note
        case url
        case delayMs = "delay_ms"
        case label
        case requiresRunningBundleID = "requires_running_bundle_id"
    }

    /// Decodes a tagged decision JSON object from Rust.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "no_op":
            self = .noOp
        case "cancel":
            self = .cancel(note: try container.decode(String.self, forKey: .note))
        case "schedule":
            self = .schedule(
                url: try container.decode(String.self, forKey: .url),
                delayMs: try container.decode(UInt64.self, forKey: .delayMs),
                label: try container.decode(String.self, forKey: .label),
                requiresRunningBundleID: try container.decodeIfPresent(String.self, forKey: .requiresRunningBundleID)
            )
        case "error":
            self = .error(note: try container.decode(String.self, forKey: .note))
        default:
            self = .error(note: "Unknown decision kind: \(kind)")
        }
    }

    /// Encodes a decision value back into Rust's tagged JSON format.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .noOp:
            try container.encode("no_op", forKey: .kind)
        case .cancel(let note):
            try container.encode("cancel", forKey: .kind)
            try container.encode(note, forKey: .note)
        case .schedule(let url, let delayMs, let label, let requiresRunningBundleID):
            try container.encode("schedule", forKey: .kind)
            try container.encode(url, forKey: .url)
            try container.encode(delayMs, forKey: .delayMs)
            try container.encode(label, forKey: .label)
            try container.encodeIfPresent(requiresRunningBundleID, forKey: .requiresRunningBundleID)
        case .error(let note):
            try container.encode("error", forKey: .kind)
            try container.encode(note, forKey: .note)
        }
    }
}

/// Thread-safe Swift wrapper around the Rust `MaitilsRuntime` C ABI handle.
public final class RustRuntime: @unchecked Sendable {
    private let handle: OpaquePointer
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// Opens a Rust runtime rooted at `configDir`, or the default XDG directory when nil.
    public init?(configDir: String? = nil) {
        let ptr: OpaquePointer?
        if let configDir {
            ptr = configDir.withCString { maitils_runtime_new($0) }
        } else {
            ptr = maitils_runtime_new(nil)
        }
        guard let ptr else { return nil }
        self.handle = ptr
    }

    deinit {
        maitils_runtime_free(handle)
    }

    /// Fetches the current runtime snapshot from Rust.
    public func getState() -> RuntimeStateSnapshot? {
        decodeJSON(maitils_get_state_json(handle), as: RuntimeStateSnapshot.self)
    }

    /// Reloads all per-module TOML files from disk inside Rust.
    public func reloadConfig() -> OperationResultDTO? {
        decodeJSON(maitils_reload_config(handle), as: OperationResultDTO.self)
    }

    /// Saves a `MuactlnConfigDTO` through Rust's atomic per-module TOML store.
    public func saveMuactlnConfig(_ config: MuactlnConfigDTO) -> OperationResultDTO? {
        guard let data = try? encoder.encode(config),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json.withCString { cString in
            decodeJSON(maitils_save_muactln_config_json(handle, cString), as: OperationResultDTO.self)
        }
    }

    /// Adds an app whitelist entry via Rust and saves `modules/muactln.toml`.
    public func addApp(_ entry: String) -> OperationResultDTO? {
        entry.withCString { cString in
            decodeJSON(maitils_muactln_add_app(handle, cString), as: OperationResultDTO.self)
        }
    }

    /// Removes an app whitelist entry via Rust and saves `modules/muactln.toml`.
    public func removeApp(_ entry: String) -> OperationResultDTO? {
        entry.withCString { cString in
            decodeJSON(maitils_muactln_remove_app(handle, cString), as: OperationResultDTO.self)
        }
    }

    /// Normalizes and adds a website whitelist entry via Rust and saves `modules/muactln.toml`.
    public func addWebsite(_ entry: String) -> OperationResultDTO? {
        entry.withCString { cString in
            decodeJSON(maitils_muactln_add_website(handle, cString), as: OperationResultDTO.self)
        }
    }

    /// Removes a website whitelist entry via Rust and saves `modules/muactln.toml`.
    public func removeWebsite(_ entry: String) -> OperationResultDTO? {
        entry.withCString { cString in
            decodeJSON(maitils_muactln_remove_website(handle, cString), as: OperationResultDTO.self)
        }
    }

    /// Restores default `Muactln` settings (preserving `enabled`) via Rust.
    public func resetDefaults() -> OperationResultDTO? {
        decodeJSON(maitils_muactln_reset_defaults(handle), as: OperationResultDTO.self)
    }

    /// Requests an immediate manual play/pause decision from Rust.
    public func prepareManualTrigger(isPlay: Bool) -> MuactlnDecisionDTO? {
        decodeJSON(maitils_muactln_prepare_manual_trigger(handle, isPlay), as: MuactlnDecisionDTO.self)
    }

    /// Checks whether the OS shell needs to inspect an active browser tab URL for `rawMediaJSON`.
    public func checkBrowserLookup(rawMediaJSON: String, localizedNames: [String]) -> BrowserLookupDTO? {
        let namesJSON = encodeNames(localizedNames)
        return rawMediaJSON.withCString { mediaPtr in
            namesJSON.withCString { namesPtr in
                decodeJSON(
                    maitils_muactln_check_browser_lookup(handle, mediaPtr, namesPtr),
                    as: BrowserLookupDTO.self
                )
            }
        }
    }

    /// Evaluates a raw media JSON line and returns the resulting decision.
    public func processMediaLine(
        rawMediaJSON: String,
        localizedNames: [String],
        browserTabURL: String?
    ) -> MuactlnDecisionDTO? {
        let namesJSON = encodeNames(localizedNames)
        return rawMediaJSON.withCString { mediaPtr in
            namesJSON.withCString { namesPtr in
                if let browserTabURL {
                    return browserTabURL.withCString { tabPtr in
                        decodeJSON(
                            maitils_muactln_process_media_line(handle, mediaPtr, namesPtr, tabPtr),
                            as: MuactlnDecisionDTO.self
                        )
                    }
                }
                return decodeJSON(
                    maitils_muactln_process_media_line(handle, mediaPtr, namesPtr, nil),
                    as: MuactlnDecisionDTO.self
                )
            }
        }
    }

    /// Re-evaluates the cached media event immediately using a freshly queried browser tab URL.
    public func reevaluateWithBrowserTab(_ browserTabURL: String?) -> MuactlnDecisionDTO? {
        if let browserTabURL {
            return browserTabURL.withCString { tabPtr in
                decodeJSON(maitils_muactln_reevaluate_with_browser_tab(handle, tabPtr), as: MuactlnDecisionDTO.self)
            }
        }
        return decodeJSON(maitils_muactln_reevaluate_with_browser_tab(handle, nil), as: MuactlnDecisionDTO.self)
    }

    /// Reports the OS outcome of opening (or skipping) a scheduled trigger link back to Rust.
    public func recordTriggerOutcome(
        url: String,
        label: String,
        errorMessage: String?,
        skippedNotRunning: Bool
    ) {
        url.withCString { urlPtr in
            label.withCString { labelPtr in
                if let errorMessage {
                    errorMessage.withCString { errPtr in
                        maitils_muactln_record_trigger_outcome(handle, urlPtr, labelPtr, errPtr, skippedNotRunning)
                    }
                } else {
                    maitils_muactln_record_trigger_outcome(handle, urlPtr, labelPtr, nil, skippedNotRunning)
                }
            }
        }
    }

    /// Searches built-in module descriptors inside Rust.
    public func searchModules(query: String) -> [ModuleDescriptorDTO] {
        query.withCString { queryPtr in
            decodeJSON(maitils_search_modules_json(handle, queryPtr), as: [ModuleDescriptorDTO].self) ?? []
        }
    }

    /// Encodes localized app names as a JSON array string.
    private func encodeNames(_ names: [String]) -> String {
        guard let data = try? encoder.encode(names),
              let string = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return string
    }

    /// Copies, frees, and JSON-decodes a heap-allocated C string returned by Rust.
    private func decodeJSON<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?, as type: T.Type) -> T? {
        guard let ptr else { return nil }
        defer { maitils_string_free(ptr) }
        let string = String(cString: ptr)
        guard let data = string.data(using: .utf8) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }
}
