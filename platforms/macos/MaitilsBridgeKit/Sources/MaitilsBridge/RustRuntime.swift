import CMaitilsFFI
import Foundation

/// Static display and search metadata returned by the Rust core registry.
public struct ModuleDescriptorDTO: Identifiable, Codable, Equatable, Sendable {
    /// Stable module identifier (`"muactln"`, `"superkey"`, `"clipboard"`).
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

/// Single trigger link paired with an optional per-link delay offset in seconds.
public struct HookLinkDTO: Codable, Equatable, Sendable {
    /// Target URL opened when triggered.
    public var url: String

    /// Additional delay in seconds stacked after the base Play/Pause delay.
    public var delay: Double

    /// Creates a `HookLinkDTO`.
    public init(url: String, delay: Double = 0.0) {
        self.url = url
        self.delay = delay
    }

    /// Formats this link for editable list display (`url` or `url | 2.5s`).
    public var formattedEntry: String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard delay.isFinite, delay > 0 else { return trimmed }
        let rounded = (delay * 100).rounded() / 100
        let formattedDelay = rounded.rounded() == rounded ? String(Int(rounded)) : String(rounded)
        return "\(trimmed) | \(formattedDelay)s"
    }

    /// Parses `"url"`, `"url | 2.5s"`, `"url @ 2.5"`, or `"2.5s url"` into a `HookLinkDTO`.
    public static func parseEntry(_ raw: String) -> HookLinkDTO? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        for sep: Character in ["|", "@"] {
            if let idx = trimmed.lastIndex(of: sep) {
                let left = trimmed[..<idx].trimmingCharacters(in: .whitespacesAndNewlines)
                let right = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsedDelay = parseDelayToken(right), !left.isEmpty {
                    return HookLinkDTO(url: left, delay: parsedDelay)
                }
            }
        }
        if let ws = trimmed.firstIndex(where: { $0.isWhitespace }) {
            let first = trimmed[..<ws].trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = trimmed[ws...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsedDelay = parseDelayToken(first), !rest.isEmpty {
                return HookLinkDTO(url: rest, delay: parsedDelay)
            }
        }
        return HookLinkDTO(url: trimmed, delay: 0.0)
    }

    private static func parseDelayToken(_ raw: String) -> Double? {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if token.hasSuffix("sec") {
            token = String(token.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if token.hasSuffix("s") {
            token = String(token.dropLast(1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !token.isEmpty, let value = Double(token), value.isFinite, value >= 0 else {
            return nil
        }
        return value
    }
}

/// Configuration for the `Super Key` module stored in `modules/superkey.toml`.
public struct SuperKeyConfigDTO: Codable, Equatable, Sendable {
    /// Whether `Super Key` actively intercepts keyboard events.
    public var enabled: Bool

    /// Physical trigger key identifier.
    public var triggerKey: String

    /// Include Shift (`⇧`) in the injected modifier chord.
    public var includeShift: Bool

    /// Action emitted on quick tap.
    public var tapAction: String

    /// Quick-tap press threshold in milliseconds.
    public var tapTimeoutMs: UInt64

    enum CodingKeys: String, CodingKey {
        case enabled
        case triggerKey = "trigger_key"
        case includeShift = "include_shift"
        case tapAction = "tap_action"
        case tapTimeoutMs = "tap_timeout_ms"
    }

    /// Creates a `SuperKeyConfigDTO`.
    public init(
        enabled: Bool,
        triggerKey: String,
        includeShift: Bool,
        tapAction: String,
        tapTimeoutMs: UInt64
    ) {
        self.enabled = enabled
        self.triggerKey = triggerKey
        self.includeShift = includeShift
        self.tapAction = tapAction
        self.tapTimeoutMs = tapTimeoutMs
    }
}

/// Live runtime status reported by `SuperKeyEngine` in Rust.
public struct SuperKeyStatusDTO: Codable, Equatable, Sendable {
    /// Whether the module is enabled.
    public let enabled: Bool

    /// True while the trigger key is held down.
    public let isHeld: Bool

    /// True when another key has been pressed during the current hold.
    public let isChordActive: Bool

    /// Human-readable status description.
    public let lastEventNote: String

    enum CodingKeys: String, CodingKey {
        case enabled
        case isHeld = "is_held"
        case isChordActive = "is_chord_active"
        case lastEventNote = "last_event_note"
    }
}

/// Configurable global hotkey binding mirroring Rust `HotkeyBinding`.
public struct HotkeyBindingDTO: Codable, Equatable, Sendable {
    /// Default `⌥V` binding for the clipboard history popup.
    public static let popupDefault = HotkeyBindingDTO(keyCode: 9, modifiers: 2, display: "⌥V", enabled: true)

    /// Default `⌥⇧V` binding for Always-on FIFO sequential paste.
    public static let fifoPasteDefault = HotkeyBindingDTO(keyCode: 9, modifiers: 10, display: "⌥⇧V", enabled: true)

    /// Default `⌥⇧R` binding for clearing the FIFO queue.
    public static let fifoClearDefault = HotkeyBindingDTO(keyCode: 15, modifiers: 10, display: "⌥⇧R", enabled: true)

    /// Empty placeholder binding representing no shortcut assigned.
    public static let unassigned = HotkeyBindingDTO(keyCode: 0, modifiers: 0, display: "", enabled: false)

    /// macOS virtual key code.
    public var keyCode: UInt16

    /// Modifier bitmask (`CTRL=1, ALT=2, CMD=4, SHIFT=8`).
    public var modifiers: UInt8

    /// Human-readable display text (e.g. `"⌥V"`).
    public var display: String

    /// Whether the global hotkey is active.
    public var enabled: Bool

    enum CodingKeys: String, CodingKey {
        case keyCode = "key_code"
        case modifiers
        case display
        case enabled
    }

    /// Creates a `HotkeyBindingDTO`.
    public init(keyCode: UInt16, modifiers: UInt8, display: String, enabled: Bool) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.display = display
        self.enabled = enabled
    }
}

/// Configuration for the `Clipboard` module stored in `modules/clipboard.toml`.
public struct ClipboardConfigDTO: Codable, Equatable, Sendable {
    /// Whether clipboard monitoring and hotkeys are active.
    public var enabled: Bool

    /// Sequential paste dequeue order (`"fifo"` or `"lifo"`).
    public var sequentialMode: String

    /// Maximum unpinned entries kept in history.
    public var maxHistory: Int

    /// Maximum inline UTF-8 bytes stored for text entries.
    public var maxTextBytes: Int

    /// Maximum image bytes saved under `blobs/`.
    public var maxImageBytes: Int

    /// Whether images under `maxImageBytes` are stored.
    public var storeImages: Bool

    /// Whether history metadata is persisted on disk.
    public var persistHistory: Bool

    /// Polling interval in milliseconds for `NSPasteboard.changeCount`.
    public var pollIntervalMs: UInt64

    /// Source bundle IDs excluded from recording.
    public var ignoredApps: [String]

    /// Global hotkey toggling the Maccy-style history popup.
    public var popupHotkey: HotkeyBindingDTO

    /// Global hotkey pasting the next item in FIFO order.
    public var fifoPasteHotkey: HotkeyBindingDTO

    /// Global hotkey clearing the pending FIFO queue.
    public var fifoClearHotkey: HotkeyBindingDTO

    enum CodingKeys: String, CodingKey {
        case enabled
        case sequentialMode = "sequential_mode"
        case maxHistory = "max_history"
        case maxTextBytes = "max_text_bytes"
        case maxImageBytes = "max_image_bytes"
        case storeImages = "store_images"
        case persistHistory = "persist_history"
        case pollIntervalMs = "poll_interval_ms"
        case ignoredApps = "ignored_apps"
        case popupHotkey = "popup_hotkey"
        case fifoPasteHotkey = "fifo_paste_hotkey"
        case fifoClearHotkey = "fifo_clear_hotkey"
    }

    /// Creates a `ClipboardConfigDTO`.
    public init(
        enabled: Bool,
        sequentialMode: String = "fifo",
        maxHistory: Int,
        maxTextBytes: Int,
        maxImageBytes: Int,
        storeImages: Bool,
        persistHistory: Bool,
        pollIntervalMs: UInt64,
        ignoredApps: [String],
        popupHotkey: HotkeyBindingDTO,
        fifoPasteHotkey: HotkeyBindingDTO,
        fifoClearHotkey: HotkeyBindingDTO
    ) {
        self.enabled = enabled
        self.sequentialMode = sequentialMode
        self.maxHistory = maxHistory
        self.maxTextBytes = maxTextBytes
        self.maxImageBytes = maxImageBytes
        self.storeImages = storeImages
        self.persistHistory = persistHistory
        self.pollIntervalMs = pollIntervalMs
        self.ignoredApps = ignoredApps
        self.popupHotkey = popupHotkey
        self.fifoPasteHotkey = fifoPasteHotkey
        self.fifoClearHotkey = fifoClearHotkey
    }
}

/// Live summary status reported by `ClipboardEngine` in Rust.
public struct ClipboardStatusDTO: Codable, Equatable, Sendable {
    /// Whether the module is enabled.
    public let enabled: Bool

    /// Active sequential paste mode (`"fifo"` or `"lifo"`).
    public let sequentialMode: String

    /// Total history entry count.
    public let itemCount: Int

    /// Pinned entry count.
    public let pinnedCount: Int

    /// Pending Always-on FIFO item count.
    public let fifoCount: Int

    /// Human-readable description of the most recent clipboard event.
    public let lastEventNote: String

    enum CodingKeys: String, CodingKey {
        case enabled
        case sequentialMode = "sequential_mode"
        case itemCount = "item_count"
        case pinnedCount = "pinned_count"
        case fifoCount = "fifo_count"
        case lastEventNote = "last_event_note"
    }
}

/// Result envelope returned by clipboard reordering calls.
public struct ClipboardReorderResultDTO: Codable, Equatable, Sendable {
    /// True when history or queue order changed.
    public let changed: Bool

    /// Updated status counters.
    public let status: ClipboardStatusDTO
}

/// Lightweight record envelope returned by clipboard write calls.
public struct ClipboardRecordResultDTO: Codable, Equatable, Sendable {
    /// True when the item was added or deduplicated into history.
    public let recorded: Bool

    /// Updated status counters.
    public let status: ClipboardStatusDTO
}

/// Lightweight view model displayed in the Maccy-style clipboard popup.
public struct ClipboardEntryViewDTO: Identifiable, Codable, Equatable, Sendable {
    /// Unique entry identifier.
    public let id: UInt64

    /// Creation/update timestamp as Unix epoch milliseconds.
    public let createdUnixMs: UInt64

    /// Optional source app bundle identifier.
    public let sourceApp: String?

    /// Whether the entry is pinned.
    public let pinned: Bool

    /// Single-line display summary.
    public let preview: String

    /// Kind label (`"text"`, `"files"`, or `"image"`).
    public let kindLabel: String

    /// Payload size in bytes (`0` for file references).
    public let byteLen: Int

    /// 1-based FIFO queue badge position (`#1`, `#2`, ...), if queued.
    public let fifoPosition: Int?

    /// Absolute file paths when `kindLabel == "files"`.
    public let filePaths: [String]

    /// Cached image blob path when `kindLabel == "image"`.
    public let imagePath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case createdUnixMs = "created_unix_ms"
        case sourceApp = "source_app"
        case pinned
        case preview
        case kindLabel = "kind_label"
        case byteLen = "byte_len"
        case fifoPosition = "fifo_position"
        case filePaths = "file_paths"
        case imagePath = "image_path"
    }
}

/// Stored payload decoded when pasting an entry.
public enum ClipboardPayloadDTO: Codable, Equatable, Sendable {
    case text(content: String, byteLen: Int)
    case files(paths: [String])
    case image(blobFile: String, mime: String, byteLen: Int)

    enum CodingKeys: String, CodingKey {
        case kind
        case content
        case byteLen = "byte_len"
        case paths
        case blobFile = "blob_file"
        case mime
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "text":
            self = .text(
                content: try container.decode(String.self, forKey: .content),
                byteLen: try container.decode(Int.self, forKey: .byteLen)
            )
        case "files":
            self = .files(paths: try container.decode([String].self, forKey: .paths))
        case "image":
            self = .image(
                blobFile: try container.decode(String.self, forKey: .blobFile),
                mime: try container.decode(String.self, forKey: .mime),
                byteLen: try container.decode(Int.self, forKey: .byteLen)
            )
        default:
            self = .text(content: "", byteLen: 0)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let content, let byteLen):
            try container.encode("text", forKey: .kind)
            try container.encode(content, forKey: .content)
            try container.encode(byteLen, forKey: .byteLen)
        case .files(let paths):
            try container.encode("files", forKey: .kind)
            try container.encode(paths, forKey: .paths)
        case .image(let blobFile, let mime, let byteLen):
            try container.encode("image", forKey: .kind)
            try container.encode(blobFile, forKey: .blobFile)
            try container.encode(mime, forKey: .mime)
            try container.encode(byteLen, forKey: .byteLen)
        }
    }
}

/// Full clipboard entry decoded for paste restoration.
public struct ClipboardEntryDTO: Codable, Equatable, Sendable {
    public let id: UInt64
    public let preview: String
    public let payload: ClipboardPayloadDTO
}

/// Action envelope returned by FIFO dequeue or popup paste lookup.
public enum ClipboardActionDTO: Codable, Equatable, Sendable {
    case paste(entry: ClipboardEntryDTO, resolvedImagePath: String?, note: String)
    case empty(note: String)

    enum CodingKeys: String, CodingKey {
        case kind
        case entry
        case resolvedImagePath = "resolved_image_path"
        case note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "paste":
            self = .paste(
                entry: try container.decode(ClipboardEntryDTO.self, forKey: .entry),
                resolvedImagePath: try container.decodeIfPresent(String.self, forKey: .resolvedImagePath),
                note: try container.decode(String.self, forKey: .note)
            )
        default:
            self = .empty(note: try container.decode(String.self, forKey: .note))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .paste(let entry, let resolvedImagePath, let note):
            try container.encode("paste", forKey: .kind)
            try container.encode(entry, forKey: .entry)
            try container.encodeIfPresent(resolvedImagePath, forKey: .resolvedImagePath)
            try container.encode(note, forKey: .note)
        case .empty(let note):
            try container.encode("empty", forKey: .kind)
            try container.encode(note, forKey: .note)
        }
    }
}

/// Keyboard event kinds forwarded across the zero-allocation Super Key C ABI.
public enum SuperKeyEventKind: UInt8, Sendable {
    case triggerDown = 0
    case triggerUp = 1
    case otherKeyDown = 2
    case otherKeyUp = 3
    case otherModifierChanged = 4
}

/// Value-type decision returned by Rust `maitils_superkey_handle_key`.
public enum SuperKeyAction: Equatable, Sendable {
    case passThrough
    case suppress
    case injectModifiers(UInt8)
    case emitTapKey(UInt16)

    init(raw: MaitilsSuperKeyAction) {
        switch raw.kind {
        case 1:
            self = .suppress
        case 2:
            self = .injectModifiers(raw.modifier_mask)
        case 3:
            self = .emitTapKey(raw.tap_key_code)
        default:
            self = .passThrough
        }
    }
}

/// Permission declared by a plugin and presented to the user before installation.
public struct PluginPermissionDTO: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let reason: String

    public init(id: String, title: String, reason: String) {
        self.id = id
        self.title = title
        self.reason = reason
    }
}

/// Additional `.appex` bundle packaged inside the same companion host `.app`.
public struct AdditionalAppExtensionDTO: Codable, Equatable, Sendable {
    public let appexPath: String
    public let bundleID: String

    enum CodingKeys: String, CodingKey {
        case appexPath = "appex_path"
        case bundleID = "bundle_id"
    }
}

/// Metadata describing a companion macOS `.app` wrapping one or more sandboxed `.appex` extensions.
public struct AppExtensionManifestDTO: Codable, Equatable, Sendable {
    public let companionApp: String
    public let appexPath: String
    public let bundleID: String
    public let configMirrorSubdir: String
    public let extraExtensions: [AdditionalAppExtensionDTO]

    enum CodingKeys: String, CodingKey {
        case companionApp = "companion_app"
        case appexPath = "appex_path"
        case bundleID = "bundle_id"
        case configMirrorSubdir = "config_mirror_subdir"
        case extraExtensions = "extra_extensions"
    }

    /// Returns primary and additional `.appex` targets packaged inside `companionApp`.
    public var allExtensions: [(appexPath: String, bundleID: String)] {
        [(appexPath: appexPath, bundleID: bundleID)]
            + extraExtensions.map { (appexPath: $0.appexPath, bundleID: $0.bundleID) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.companionApp = try container.decode(String.self, forKey: .companionApp)
        self.appexPath = try container.decode(String.self, forKey: .appexPath)
        self.bundleID = try container.decode(String.self, forKey: .bundleID)
        self.configMirrorSubdir = try container.decodeIfPresent(String.self, forKey: .configMirrorSubdir) ?? ""
        self.extraExtensions = try container.decodeIfPresent([AdditionalAppExtensionDTO].self, forKey: .extraExtensions) ?? []
    }
}

/// Helper resolving a localized string from a default EN label and optional translation map.
public func resolveLocalizedManifestText(default en: String, labels: [String: String], locale: String) -> String {
    let target = locale.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !target.isEmpty, target != "en", target != "system" else { return en }
    if let exact = labels[target], !exact.isEmpty { return exact }
    let primary = target.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
    if !primary.isEmpty, let match = labels[primary], !match.isEmpty { return match }
    return en
}

/// Localized option descriptor inside manifest-declared workspace overrides.
public struct LocalizedOptionDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String { value }
    public let value: String
    public let label: String
    public let labels: [String: String]

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public init(value: String, label: String, labels: [String: String] = [:]) {
        self.value = value
        self.label = label
        self.labels = labels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.value = try c.decode(String.self, forKey: .value)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
    }
}

/// Declarative event trigger exported by a plugin manifest.
public struct TriggerContributionDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let labels: [String: String]
    public let group: String
    public let groupLabels: [String: String]
    public let systemImage: String
    public let supportsTarget: Bool
    public let targetPlaceholder: String?
    public let targetPlaceholders: [String: String]

    enum CodingKeys: String, CodingKey {
        case id, label, labels, group
        case groupLabels = "group_labels"
        case systemImage = "system_image"
        case supportsTarget = "supports_target"
        case targetPlaceholder = "target_placeholder"
        case targetPlaceholders = "target_placeholders"
    }

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public func localizedGroup(for locale: String) -> String {
        resolveLocalizedManifestText(default: group, labels: groupLabels, locale: locale)
    }

    public func localizedTargetPlaceholder(for locale: String) -> String {
        resolveLocalizedManifestText(default: targetPlaceholder ?? "Optional filter", labels: targetPlaceholders, locale: locale)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        self.group = try c.decode(String.self, forKey: .group)
        self.groupLabels = try c.decodeIfPresent([String: String].self, forKey: .groupLabels) ?? [:]
        self.systemImage = try c.decodeIfPresent(String.self, forKey: .systemImage) ?? ""
        self.supportsTarget = try c.decodeIfPresent(Bool.self, forKey: .supportsTarget) ?? false
        self.targetPlaceholder = try c.decodeIfPresent(String.self, forKey: .targetPlaceholder)
        self.targetPlaceholders = try c.decodeIfPresent([String: String].self, forKey: .targetPlaceholders) ?? [:]
    }
}

/// Declarative condition predicate exported by a plugin manifest.
public struct ConditionContributionDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let labels: [String: String]
    public let valueKind: String
    public let valuePlaceholder: String?

    enum CodingKeys: String, CodingKey {
        case id, label, labels
        case valueKind = "value_kind"
        case valuePlaceholder = "value_placeholder"
    }

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        self.valueKind = try c.decodeIfPresent(String.self, forKey: .valueKind) ?? "bool"
        self.valuePlaceholder = try c.decodeIfPresent(String.self, forKey: .valuePlaceholder)
    }
}

/// Declarative canonical `maitils://<author>/<plugin>/<action>` URL action.
public struct UrlActionContributionDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String { action }
    public let action: String
    public let label: String
    public let labels: [String: String]
    public let argPlaceholder: String?
    public let example: String

    enum CodingKeys: String, CodingKey {
        case action, label, labels, example
        case argPlaceholder = "arg_placeholder"
    }

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.action = try c.decode(String.self, forKey: .action)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        self.argPlaceholder = try c.decodeIfPresent(String.self, forKey: .argPlaceholder)
        self.example = try c.decode(String.self, forKey: .example)
    }
}

/// Declarative per-workspace plugin setting discovered by `Workspace Flow`.
public struct WorkspaceOverrideContributionDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let labels: [String: String]
    public let group: String
    public let groupLabels: [String: String]
    public let restoreMode: String
    public let defaultValue: String
    public let options: [LocalizedOptionDTO]
    public let dynamicSource: String?

    enum CodingKeys: String, CodingKey {
        case id, label, labels, group, options
        case groupLabels = "group_labels"
        case restoreMode = "restore_mode"
        case defaultValue = "default_value"
        case dynamicSource = "dynamic_source"
    }

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public func localizedGroup(for locale: String) -> String {
        resolveLocalizedManifestText(default: group, labels: groupLabels, locale: locale)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        self.group = try c.decode(String.self, forKey: .group)
        self.groupLabels = try c.decodeIfPresent([String: String].self, forKey: .groupLabels) ?? [:]
        self.restoreMode = try c.decodeIfPresent(String.self, forKey: .restoreMode) ?? "temporary"
        self.defaultValue = try c.decodeIfPresent(String.self, forKey: .defaultValue) ?? "keep"
        self.options = try c.decodeIfPresent([LocalizedOptionDTO].self, forKey: .options) ?? []
        self.dynamicSource = try c.decodeIfPresent(String.self, forKey: .dynamicSource)
    }
}

/// Declarative generic service provider/consumer binding on `PluginBus`.
public struct ServiceContributionDTO: Codable, Equatable, Sendable {
    public let capability: String
    public let role: String
    public let actions: [String]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.capability = try c.decode(String.self, forKey: .capability)
        self.role = try c.decode(String.self, forKey: .role)
        self.actions = try c.decodeIfPresent([String].self, forKey: .actions) ?? []
    }
}

/// Typed parameter specification for a manifest-declared automation action.
public struct AutomationParamSpecDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String { key }
    public let key: String
    public let label: String
    public let labels: [String: String]
    public let kind: String
    public let required: Bool
    public let defaultValue: PluginJSONValueDTO?
    public let placeholder: String?
    public let min: Double?
    public let max: Double?
    public let options: [LocalizedOptionDTO]
    public let dynamicSource: String?

    enum CodingKeys: String, CodingKey {
        case key, label, labels, kind, required, placeholder, min, max, options
        case defaultValue = "default_value"
        case dynamicSource = "dynamic_source"
    }

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.key = try c.decode(String.self, forKey: .key)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        self.kind = try c.decode(String.self, forKey: .kind)
        self.required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        self.defaultValue = try c.decodeIfPresent(PluginJSONValueDTO.self, forKey: .defaultValue)
        self.placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
        self.min = try c.decodeIfPresent(Double.self, forKey: .min)
        self.max = try c.decodeIfPresent(Double.self, forKey: .max)
        self.options = try c.decodeIfPresent([LocalizedOptionDTO].self, forKey: .options) ?? []
        self.dynamicSource = try c.decodeIfPresent(String.self, forKey: .dynamicSource)
    }
}

/// Typed automation action exported by a plugin manifest for `kuranne/automation` (ABI v4).
public struct AutomationActionContributionDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let action: String
    public let label: String
    public let labels: [String: String]
    public let systemImage: String
    public let params: [AutomationParamSpecDTO]

    enum CodingKeys: String, CodingKey {
        case id, action, label, labels, params
        case systemImage = "system_image"
    }

    public func localizedLabel(for locale: String) -> String {
        resolveLocalizedManifestText(default: label, labels: labels, locale: locale)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.action = try c.decode(String.self, forKey: .action)
        self.label = try c.decode(String.self, forKey: .label)
        self.labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        self.systemImage = try c.decodeIfPresent(String.self, forKey: .systemImage) ?? ""
        self.params = try c.decodeIfPresent([AutomationParamSpecDTO].self, forKey: .params) ?? []
    }
}

/// Standard contract schema IDs used across Maitils plugins on the Neutral `PluginBus`.
public enum MaitilsContractTypes {
    public static let automationTriggerV1 = "kuranne/automation.trigger/1"
    public static let automationConditionV1 = "kuranne/automation.condition/1"
    public static let automationActionV1 = "kuranne/automation.action/1"
    public static let workspaceOverrideV1 = "kuranne/workspace-flow.override/1"
    public static let urlActionV1 = "maitils.url.action/1"
    public static let serviceV1 = "maitils.service/1"
}

/// Recursive lossless JSON value used for open `ContractEntry` descriptors and unknown envelopes.
public enum RawJSONValueDTO: Codable, Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([RawJSONValueDTO])
    case object([String: RawJSONValueDTO])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([RawJSONValueDTO].self) { self = .array(a) }
        else if let o = try? c.decode([String: RawJSONValueDTO].self) { self = .object(o) }
        else { self = .null }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }
}

/// Generic domain-agnostic contract entry declared in `PluginManifest` or on the Neutral `PluginBus`.
public struct ContractEntryDTO: Codable, Equatable, Sendable, Identifiable {
    public let contractType: String
    public let id: String
    public let descriptor: RawJSONValueDTO

    enum CodingKeys: String, CodingKey {
        case contractType = "contract_type"
        case id
        case descriptor
    }

    public init(contractType: String, id: String, descriptor: RawJSONValueDTO = .object([:])) {
        self.contractType = contractType
        self.id = id
        self.descriptor = descriptor
    }

    public func decodeDescriptor<T: Decodable>(as type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(descriptor) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

/// Discovered contract entry returned by `RustRuntime.busDiscoverContracts(contractType:)`.
public struct DiscoveredContractDTO: Equatable, Sendable {
    public let contractType: String
    public let entryID: String
    public let ownerID: String
    public let descriptorData: Data

    public func decodeDescriptor<T: Decodable>(as type: T.Type) -> T? {
        try? JSONDecoder().decode(type, from: descriptorData)
    }
}

/// Metadata declared inside `<plugin>.maitilsplugin/Contents/Resources/manifest.toml` (or root `manifest.toml`).
public struct PluginManifestDTO: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let category: String
    public let categories: [String]
    public let version: String
    public let pluginAPIVersion: Int
    public let summary: String
    public let systemImage: String
    public let tint: String
    public let library: String
    public let platforms: [String]
    public let nativeUI: [String: String]
    public let permissions: [PluginPermissionDTO]
    public let appExtension: AppExtensionManifestDTO?
    public let contracts: [ContractEntryDTO]

    /// Dynamic typed projections derived from generic `contracts`.
    public var triggers: [TriggerContributionDTO] {
        contracts
            .filter { $0.contractType == MaitilsContractTypes.automationTriggerV1 }
            .compactMap { $0.decodeDescriptor(as: TriggerContributionDTO.self) }
    }

    public var conditions: [ConditionContributionDTO] {
        contracts
            .filter { $0.contractType == MaitilsContractTypes.automationConditionV1 }
            .compactMap { $0.decodeDescriptor(as: ConditionContributionDTO.self) }
    }

    public var urlActions: [UrlActionContributionDTO] {
        contracts
            .filter { $0.contractType == MaitilsContractTypes.urlActionV1 }
            .compactMap { $0.decodeDescriptor(as: UrlActionContributionDTO.self) }
    }

    public var automationActions: [AutomationActionContributionDTO] {
        contracts
            .filter { $0.contractType == MaitilsContractTypes.automationActionV1 }
            .compactMap { $0.decodeDescriptor(as: AutomationActionContributionDTO.self) }
    }

    public var workspaceOverrides: [WorkspaceOverrideContributionDTO] {
        contracts
            .filter { $0.contractType == MaitilsContractTypes.workspaceOverrideV1 }
            .compactMap { $0.decodeDescriptor(as: WorkspaceOverrideContributionDTO.self) }
    }

    public var services: [ServiceContributionDTO] {
        contracts
            .filter { $0.contractType == MaitilsContractTypes.serviceV1 }
            .compactMap { $0.decodeDescriptor(as: ServiceContributionDTO.self) }
    }

    public func hasPermission(_ permissionID: String) -> Bool {
        permissions.contains { $0.id == permissionID }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case category
        case categories
        case version
        case pluginAPIVersion = "plugin_api_version"
        case summary
        case systemImage = "system_image"
        case tint
        case library
        case platforms
        case nativeUI = "native_ui"
        case permissions
        case appExtension = "app_extension"
        case contracts
    }

    /// Returns `true` when this manifest supports macOS (empty `platforms` means all OSes).
    public var supportsCurrentOS: Bool {
        platforms.isEmpty || platforms.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "macos" }
    }

    /// Returns the optional native UI library filename configured for macOS, if any.
    public var nativeUILibraryForCurrentOS: String? {
        for (key, value) in nativeUI where key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "macos" {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        let primaryCategory = try container.decode(String.self, forKey: .category)
        self.category = primaryCategory
        let decodedCategories = try container.decodeIfPresent([String].self, forKey: .categories) ?? []
        self.categories = decodedCategories.isEmpty ? [primaryCategory].filter { !$0.isEmpty } : decodedCategories
        self.version = try container.decode(String.self, forKey: .version)
        self.pluginAPIVersion = try container.decode(Int.self, forKey: .pluginAPIVersion)
        self.summary = try container.decode(String.self, forKey: .summary)
        self.systemImage = try container.decode(String.self, forKey: .systemImage)
        self.tint = try container.decode(String.self, forKey: .tint)
        self.library = try container.decodeIfPresent(String.self, forKey: .library) ?? ""
        self.platforms = try container.decodeIfPresent([String].self, forKey: .platforms) ?? []
        self.nativeUI = try container.decodeIfPresent([String: String].self, forKey: .nativeUI) ?? [:]
        self.permissions = try container.decodeIfPresent([PluginPermissionDTO].self, forKey: .permissions) ?? []
        self.appExtension = try container.decodeIfPresent(AppExtensionManifestDTO.self, forKey: .appExtension)
        self.contracts = try container.decodeIfPresent([ContractEntryDTO].self, forKey: .contracts) ?? []
    }

    fileprivate static func resolveCategories(primary: String, list: [String]) -> [String] {
        var resolved: [String] = []
        for raw in list {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !resolved.contains(trimmed) {
                resolved.append(trimmed)
            }
        }
        if resolved.isEmpty {
            let trimmedPrimary = primary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrimary.isEmpty {
                resolved.append(trimmedPrimary)
            }
        }
        return resolved
    }
}

/// Error returned by native pure-Rust plugin calls.
public struct PluginBridgeError: Error, Sendable, Equatable {
    public let message: String
    public init(_ message: String) {
        self.message = message
    }
}

/// Envelope returned by Rust `maitils_plugin_*` native loader calls.
public struct NativePluginCallResultDTO: Codable, Equatable, Sendable {
    public let ok: Bool
    public let error: String?
    public let payload: String?
}

/// Button descriptor used inside declarative plugin UI rows.
public struct PluginUiActionButtonDTO: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let disabled: Bool

    enum CodingKeys: String, CodingKey { case id, label, disabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.disabled = try c.decodeIfPresent(Bool.self, forKey: .disabled) ?? false
    }
}

/// Picker option used inside declarative plugin picker rows.
public struct PluginUiPickerOptionDTO: Identifiable, Codable, Equatable, Sendable {
    public var id: String { value }
    public let value: String
    public let label: String
    public let systemImage: String?

    enum CodingKeys: String, CodingKey {
        case value, label
        case systemImage = "system_image"
    }
}

/// Open Capability-ID declarative row emitted by a pure-Rust plugin's `render_ui`.
public enum PluginUiRowDTO: Decodable, Equatable, Sendable {
    case status(label: String, value: String, isWarning: Bool, monospace: Bool)
    case statusWithActions(label: String, value: String, isWarning: Bool, actions: [PluginUiActionButtonDTO])
    case toggle(id: String, label: String, value: Bool, infoText: String?, pathPreview: String?)
    case textField(id: String, label: String, value: String, placeholder: String, actionID: String?, actionLabel: String?)
    case intField(id: String, label: String, value: Int, defaultValue: Int, min: Int, max: Int)
    case doubleField(id: String, label: String, value: Double, defaultValue: Double, min: Double)
    case picker(id: String, label: String, value: String, segmented: Bool, options: [PluginUiPickerOptionDTO])
    case editableList(id: String, emptyPlaceholder: String, icon: String, addPrompt: String, extraActionID: String?, extraActionLabel: String?, asciiOnly: Bool, items: [String])
    case actionBar(leading: [PluginUiActionButtonDTO], trailing: [PluginUiActionButtonDTO])
    case compactDetail(title: String, value: String, caption: String, secondaryActionID: String?, secondaryLabel: String?, primaryActionID: String?, primaryLabel: String?)
    case errorCaption(text: String)
    case unknown(kind: String, payload: RawJSONValueDTO)

    enum EnvelopeKeys: String, CodingKey {
        case kind, payload
    }

    enum PayloadKeys: String, CodingKey {
        case id, label, value, placeholder, options, segmented, items, icon, title, caption, text, leading, trailing, actions, min, max
        case isWarning = "is_warning"
        case infoText = "info_text"
        case pathPreview = "path_preview"
        case monospace
        case actionID = "action_id"
        case actionLabel = "action_label"
        case defaultValue = "default_value"
        case emptyPlaceholder = "empty_placeholder"
        case addPrompt = "add_prompt"
        case extraActionID = "extra_action_id"
        case extraActionLabel = "extra_action_label"
        case asciiOnly = "ascii_only"
        case secondaryActionID = "secondary_action_id"
        case secondaryLabel = "secondary_label"
        case primaryActionID = "primary_action_id"
        case primaryLabel = "primary_label"
    }

    public init(from decoder: Decoder) throws {
        let env = try decoder.container(keyedBy: EnvelopeKeys.self)
        let kind = try env.decode(String.self, forKey: .kind)
        guard let c = try? env.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload) else {
            let raw = (try? env.decode(RawJSONValueDTO.self, forKey: .payload)) ?? .null
            self = .unknown(kind: kind, payload: raw)
            return
        }
        switch kind {
        case "maitils.ui.status/1":
            self = .status(
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(String.self, forKey: .value),
                isWarning: try c.decodeIfPresent(Bool.self, forKey: .isWarning) ?? false,
                monospace: try c.decodeIfPresent(Bool.self, forKey: .monospace) ?? false
            )
        case "maitils.ui.status_with_actions/1":
            self = .statusWithActions(
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(String.self, forKey: .value),
                isWarning: try c.decodeIfPresent(Bool.self, forKey: .isWarning) ?? false,
                actions: try c.decode([PluginUiActionButtonDTO].self, forKey: .actions)
            )
        case "maitils.ui.toggle/1":
            self = .toggle(
                id: try c.decode(String.self, forKey: .id),
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(Bool.self, forKey: .value),
                infoText: try c.decodeIfPresent(String.self, forKey: .infoText),
                pathPreview: try c.decodeIfPresent(String.self, forKey: .pathPreview)
            )
        case "maitils.ui.text_field/1":
            self = .textField(
                id: try c.decode(String.self, forKey: .id),
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(String.self, forKey: .value),
                placeholder: try c.decode(String.self, forKey: .placeholder),
                actionID: try c.decodeIfPresent(String.self, forKey: .actionID),
                actionLabel: try c.decodeIfPresent(String.self, forKey: .actionLabel)
            )
        case "maitils.ui.int_field/1":
            self = .intField(
                id: try c.decode(String.self, forKey: .id),
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(Int.self, forKey: .value),
                defaultValue: try c.decode(Int.self, forKey: .defaultValue),
                min: try c.decode(Int.self, forKey: .min),
                max: try c.decode(Int.self, forKey: .max)
            )
        case "maitils.ui.double_field/1":
            self = .doubleField(
                id: try c.decode(String.self, forKey: .id),
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(Double.self, forKey: .value),
                defaultValue: try c.decode(Double.self, forKey: .defaultValue),
                min: try c.decode(Double.self, forKey: .min)
            )
        case "maitils.ui.picker/1":
            self = .picker(
                id: try c.decode(String.self, forKey: .id),
                label: try c.decode(String.self, forKey: .label),
                value: try c.decode(String.self, forKey: .value),
                segmented: try c.decodeIfPresent(Bool.self, forKey: .segmented) ?? false,
                options: try c.decode([PluginUiPickerOptionDTO].self, forKey: .options)
            )
        case "maitils.ui.editable_list/1":
            self = .editableList(
                id: try c.decode(String.self, forKey: .id),
                emptyPlaceholder: try c.decode(String.self, forKey: .emptyPlaceholder),
                icon: try c.decode(String.self, forKey: .icon),
                addPrompt: try c.decode(String.self, forKey: .addPrompt),
                extraActionID: try c.decodeIfPresent(String.self, forKey: .extraActionID),
                extraActionLabel: try c.decodeIfPresent(String.self, forKey: .extraActionLabel),
                asciiOnly: try c.decodeIfPresent(Bool.self, forKey: .asciiOnly) ?? false,
                items: try c.decode([String].self, forKey: .items)
            )
        case "maitils.ui.action_bar/1":
            self = .actionBar(
                leading: try c.decode([PluginUiActionButtonDTO].self, forKey: .leading),
                trailing: try c.decode([PluginUiActionButtonDTO].self, forKey: .trailing)
            )
        case "maitils.ui.compact_detail/1":
            self = .compactDetail(
                title: try c.decode(String.self, forKey: .title),
                value: try c.decode(String.self, forKey: .value),
                caption: try c.decode(String.self, forKey: .caption),
                secondaryActionID: try c.decodeIfPresent(String.self, forKey: .secondaryActionID),
                secondaryLabel: try c.decodeIfPresent(String.self, forKey: .secondaryLabel),
                primaryActionID: try c.decodeIfPresent(String.self, forKey: .primaryActionID),
                primaryLabel: try c.decodeIfPresent(String.self, forKey: .primaryLabel)
            )
        case "maitils.ui.error_caption/1":
            self = .errorCaption(text: try c.decode(String.self, forKey: .text))
        default:
            let raw = (try? env.decode(RawJSONValueDTO.self, forKey: .payload)) ?? .null
            self = .unknown(kind: kind, payload: raw)
        }
    }
}

/// Logical grouped section inside a declarative plugin UI page.
public struct PluginUiSectionDTO: Decodable, Equatable, Sendable {
    public let title: String?
    public let infoText: String?
    public let rows: [PluginUiRowDTO]

    enum CodingKeys: String, CodingKey {
        case title
        case infoText = "info_text"
        case rows
    }
}

/// Declarative native settings page emitted by a pure-Rust plugin.
public struct PluginUiPageDTO: Decodable, Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let systemImage: String
    public let tint: String
    public let helpText: String
    public let enabled: Bool
    public let sections: [PluginUiSectionDTO]

    enum CodingKeys: String, CodingKey {
        case title, subtitle, tint, enabled, sections
        case systemImage = "system_image"
        case helpText = "help_text"
    }
}

/// Single searchable item rendered inside a native `PluginUiOverlayListDTO` panel.
public struct PluginUiOverlayItemDTO: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let badge: String?
    public let systemImage: String?

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        systemImage: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.systemImage = systemImage
    }

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, badge
        case systemImage = "system_image"
    }
}

/// Raycast-style searchable floating list emitted by a pure-Rust plugin.
public struct PluginUiOverlayListDTO: Codable, Equatable, Sendable {
    public let title: String
    public let placeholder: String
    public let items: [PluginUiOverlayItemDTO]

    public init(title: String, placeholder: String, items: [PluginUiOverlayItemDTO]) {
        self.title = title
        self.placeholder = placeholder
        self.items = items
    }
}

/// Draggable circular floating progress ring or Notch Box HUD emitted by a pure-Rust plugin.
public struct PluginUiFloatingRingDTO: Codable, Equatable, Sendable {
    public let progress: Double
    public let centerText: String
    public let detailText: String?
    public let tint: String
    public let autoHideSecs: Double
    public let posX: Double?
    public let posY: Double?
    public let style: String
    public let title: String?
    public let subtitle: String?
    public let deltaText: String?
    public let usageText: String?

    enum CodingKeys: String, CodingKey {
        case progress, tint, style, title, subtitle
        case centerText = "center_text"
        case detailText = "detail_text"
        case autoHideSecs = "auto_hide_secs"
        case posX = "pos_x"
        case posY = "pos_y"
        case deltaText = "delta_text"
        case usageText = "usage_text"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.progress = try c.decode(Double.self, forKey: .progress)
        self.centerText = try c.decode(String.self, forKey: .centerText)
        self.detailText = try c.decodeIfPresent(String.self, forKey: .detailText)
        self.tint = try c.decode(String.self, forKey: .tint)
        self.autoHideSecs = try c.decode(Double.self, forKey: .autoHideSecs)
        self.posX = try c.decodeIfPresent(Double.self, forKey: .posX)
        self.posY = try c.decodeIfPresent(Double.self, forKey: .posY)
        self.style = try c.decodeIfPresent(String.self, forKey: .style) ?? "ring"
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        self.deltaText = try c.decodeIfPresent(String.self, forKey: .deltaText)
        self.usageText = try c.decodeIfPresent(String.self, forKey: .usageText)
    }
}

/// Liquid Glass notification toast emitted by a pure-Rust plugin (Notch or Dock).
public struct PluginUiToastDTO: Codable, Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let systemImage: String
    public let tint: String
    public let position: String
    public let durationSecs: Double
    public let sound: String?
    public let focusApp: String?

    enum CodingKeys: String, CodingKey {
        case title, subtitle, tint, position, sound
        case systemImage = "system_image"
        case durationSecs = "duration_secs"
        case focusApp = "focus_app"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try c.decode(String.self, forKey: .title)
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        self.systemImage = try c.decode(String.self, forKey: .systemImage)
        self.tint = try c.decode(String.self, forKey: .tint)
        self.position = try c.decodeIfPresent(String.self, forKey: .position) ?? "notch"
        self.durationSecs = try c.decodeIfPresent(Double.self, forKey: .durationSecs) ?? 4.0
        self.sound = try c.decodeIfPresent(String.self, forKey: .sound)
        self.focusApp = try c.decodeIfPresent(String.self, forKey: .focusApp)
    }
}

/// Single condition predicate inside an `Automation` rule mirroring `maitils_core::automation::AutomationCondition`.
public struct AutomationConditionDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: String
    public var value: String
    public var negate: Bool

    enum CodingKeys: String, CodingKey {
        case kind, value, negate
    }

    public init(id: String = UUID().uuidString, kind: String = "system.app.running", value: String = "", negate: Bool = false) {
        self.id = id
        self.kind = kind
        self.value = value
        self.negate = negate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID().uuidString
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "system.app.running"
        self.value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        self.negate = try c.decodeIfPresent(Bool.self, forKey: .negate) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(value, forKey: .value)
        try c.encode(negate, forKey: .negate)
    }

    public func semanticallyEquals(_ other: AutomationConditionDTO) -> Bool {
        kind == other.kind && value == other.value && negate == other.negate
    }
}

/// One sequential step inside an `Automation` rule mirroring tagged `maitils_core::automation::AutomationStep`.
public struct AutomationStepDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: String
    public var url: String
    public var pluginID: String
    public var action: String
    public var params: [String: PluginJSONValueDTO]
    public var target: String
    public var path: String
    public var name: String
    public var input: String
    public var title: String
    public var subtitle: String
    public var position: String
    public var sound: String
    public var seconds: Double
    public var command: String
    public var bundleID: String
    public var operation: String
    public var directValue: String

    enum CodingKeys: String, CodingKey {
        case kind, url, action, params, target, path, name, input, title, subtitle, position, sound, seconds, command, operation
        case pluginID = "plugin_id"
        case bundleID = "bundle_id"
        case directValue = "direct_value"
    }

    public init(
        id: String = UUID().uuidString,
        kind: String,
        url: String = "",
        pluginID: String = "",
        action: String = "",
        params: [String: PluginJSONValueDTO] = [:],
        target: String = "",
        path: String = "",
        name: String = "",
        input: String = "",
        title: String = "",
        subtitle: String = "",
        position: String = "dock",
        sound: String = "",
        seconds: Double = 1.0,
        command: String = "",
        bundleID: String = "",
        operation: String = "command",
        directValue: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.url = url
        self.pluginID = pluginID
        self.action = action
        self.params = params
        self.target = target
        self.path = path
        self.name = name
        self.input = input
        self.title = title
        self.subtitle = subtitle
        self.position = position
        self.sound = sound
        self.seconds = seconds
        self.command = command
        self.bundleID = bundleID
        self.operation = operation
        self.directValue = directValue
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID().uuidString
        let k = try c.decodeIfPresent(String.self, forKey: .kind) ?? "open_url"
        self.kind = k
        self.url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.pluginID = try c.decodeIfPresent(String.self, forKey: .pluginID) ?? ""
        self.action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        self.params = try c.decodeIfPresent([String: PluginJSONValueDTO].self, forKey: .params) ?? [:]
        self.target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.input = try c.decodeIfPresent(String.self, forKey: .input) ?? ""
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        self.position = try c.decodeIfPresent(String.self, forKey: .position) ?? "dock"
        self.sound = try c.decodeIfPresent(String.self, forKey: .sound) ?? ""
        self.seconds = try c.decodeIfPresent(Double.self, forKey: .seconds) ?? 0.0
        self.command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        self.bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? ""
        self.operation = try c.decodeIfPresent(String.self, forKey: .operation) ?? "command"
        self.directValue = try c.decodeIfPresent(String.self, forKey: .directValue) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        switch kind {
        case "open_url":
            try c.encode(url, forKey: .url)
        case "plugin_action":
            try c.encode(pluginID, forKey: .pluginID)
            try c.encode(action, forKey: .action)
            try c.encode(params, forKey: .params)
        case "open_app", "quit_app":
            try c.encode(target, forKey: .target)
        case "open_path":
            try c.encode(path, forKey: .path)
        case "run_shortcut":
            try c.encode(name, forKey: .name)
            try c.encode(input, forKey: .input)
        case "notify":
            try c.encode(title, forKey: .title)
            try c.encode(subtitle, forKey: .subtitle)
            try c.encode(position, forKey: .position)
            try c.encode(sound, forKey: .sound)
        case "wait":
            try c.encode(seconds, forKey: .seconds)
        case "shell":
            try c.encode(command, forKey: .command)
        case "app_command":
            try c.encode(bundleID, forKey: .bundleID)
            try c.encode(operation, forKey: .operation)
            try c.encode(name, forKey: .name)
            try c.encode(directValue, forKey: .directValue)
            try c.encode(params, forKey: .params)
        default:
            break
        }
    }

    public func semanticallyEquals(_ other: AutomationStepDTO) -> Bool {
        guard kind == other.kind else { return false }
        switch kind {
        case "open_url": return url == other.url
        case "plugin_action": return pluginID == other.pluginID && action == other.action && params == other.params
        case "open_app", "quit_app": return target == other.target
        case "open_path": return path == other.path
        case "run_shortcut": return name == other.name && input == other.input
        case "notify": return title == other.title && subtitle == other.subtitle && position == other.position && sound == other.sound
        case "wait": return seconds == other.seconds
        case "shell": return command == other.command
        case "app_command":
            return bundleID == other.bundleID
                && operation == other.operation
                && name == other.name
                && directValue == other.directValue
                && params == other.params
        default: return true
        }
    }
}

/// One `WHEN` → `IF` → `THEN / ELSE` rule mirroring `maitils_core::automation::AutomationRule`.
public struct AutomationRuleDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var trigger: String
    public var triggerTarget: String
    public var matchMode: String
    public var conditionExpr: String
    public var conditions: [AutomationConditionDTO]
    public var stopOnError: Bool
    public var thenActions: [AutomationStepDTO]
    public var elseActions: [AutomationStepDTO]

    enum CodingKeys: String, CodingKey {
        case id, name, enabled, trigger, conditions
        case triggerTarget = "trigger_target"
        case matchMode = "match_mode"
        case conditionExpr = "condition_expr"
        case stopOnError = "stop_on_error"
        case thenActions = "then_actions"
        case elseActions = "else_actions"
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String = "New Rule",
        enabled: Bool = true,
        trigger: String = "system.media.play",
        triggerTarget: String = "",
        matchMode: String = "all",
        conditionExpr: String = "",
        conditions: [AutomationConditionDTO] = [],
        stopOnError: Bool = false,
        thenActions: [AutomationStepDTO] = [],
        elseActions: [AutomationStepDTO] = []
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.trigger = trigger
        self.triggerTarget = triggerTarget
        self.matchMode = matchMode
        self.conditionExpr = conditionExpr
        self.conditions = conditions
        self.stopOnError = stopOnError
        self.thenActions = thenActions
        self.elseActions = elseActions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? "New Rule"
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.trigger = try c.decodeIfPresent(String.self, forKey: .trigger) ?? "system.media.play"
        self.triggerTarget = try c.decodeIfPresent(String.self, forKey: .triggerTarget) ?? ""
        self.matchMode = try c.decodeIfPresent(String.self, forKey: .matchMode) ?? "all"
        self.conditionExpr = try c.decodeIfPresent(String.self, forKey: .conditionExpr) ?? ""
        self.conditions = try c.decodeIfPresent([AutomationConditionDTO].self, forKey: .conditions) ?? []
        self.stopOnError = try c.decodeIfPresent(Bool.self, forKey: .stopOnError) ?? false
        self.thenActions = try c.decodeIfPresent([AutomationStepDTO].self, forKey: .thenActions) ?? []
        self.elseActions = try c.decodeIfPresent([AutomationStepDTO].self, forKey: .elseActions) ?? []
    }
}

/// Top-level `Automation` configuration mirroring `maitils_core::automation::AutomationConfig`.
public struct AutomationConfigDTO: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var cooldownMs: Int
    public var maxLoopDepth: Int
    public var allowShellCommands: Bool
    public var allowUrlTriggers: Bool
    public var adapterScript: String
    public var adapterFramework: String
    public var ruleHotkeys: [String: HotkeyBindingDTO]
    public var rules: [AutomationRuleDTO]

    enum CodingKeys: String, CodingKey {
        case enabled, rules
        case cooldownMs = "cooldown_ms"
        case maxLoopDepth = "max_loop_depth"
        case allowShellCommands = "allow_shell_commands"
        case allowUrlTriggers = "allow_url_triggers"
        case adapterScript = "adapter_script"
        case adapterFramework = "adapter_framework"
        case ruleHotkeys = "rule_hotkeys"
    }

    public init(
        enabled: Bool = true,
        cooldownMs: Int = 400,
        maxLoopDepth: Int = 2,
        allowShellCommands: Bool = false,
        allowUrlTriggers: Bool = false,
        adapterScript: String = "/Applications/WallpaperMachine.app/Contents/Resources/mediaremote-adapter.pl",
        adapterFramework: String = "/Applications/WallpaperMachine.app/Contents/Frameworks/MediaRemoteAdapter.framework",
        ruleHotkeys: [String: HotkeyBindingDTO] = [:],
        rules: [AutomationRuleDTO] = []
    ) {
        self.enabled = enabled
        self.cooldownMs = cooldownMs
        self.maxLoopDepth = maxLoopDepth
        self.allowShellCommands = allowShellCommands
        self.allowUrlTriggers = allowUrlTriggers
        self.adapterScript = adapterScript
        self.adapterFramework = adapterFramework
        self.ruleHotkeys = ruleHotkeys
        self.rules = rules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.cooldownMs = try c.decodeIfPresent(Int.self, forKey: .cooldownMs) ?? 400
        self.maxLoopDepth = try c.decodeIfPresent(Int.self, forKey: .maxLoopDepth) ?? 2
        self.allowShellCommands = try c.decodeIfPresent(Bool.self, forKey: .allowShellCommands) ?? false
        self.allowUrlTriggers = try c.decodeIfPresent(Bool.self, forKey: .allowUrlTriggers) ?? false
        self.adapterScript = try c.decodeIfPresent(String.self, forKey: .adapterScript)
            ?? "/Applications/WallpaperMachine.app/Contents/Resources/mediaremote-adapter.pl"
        self.adapterFramework = try c.decodeIfPresent(String.self, forKey: .adapterFramework)
            ?? "/Applications/WallpaperMachine.app/Contents/Frameworks/MediaRemoteAdapter.framework"
        self.ruleHotkeys = try c.decodeIfPresent([String: HotkeyBindingDTO].self, forKey: .ruleHotkeys) ?? [:]
        self.rules = try c.decodeIfPresent([AutomationRuleDTO].self, forKey: .rules) ?? []
    }

    /// Compares two configs ignoring ephemeral condition and step UUIDs generated during decoding.
    public func semanticallyEquals(_ other: AutomationConfigDTO) -> Bool {
        guard enabled == other.enabled,
              cooldownMs == other.cooldownMs,
              maxLoopDepth == other.maxLoopDepth,
              allowShellCommands == other.allowShellCommands,
              allowUrlTriggers == other.allowUrlTriggers,
              adapterScript == other.adapterScript,
              adapterFramework == other.adapterFramework,
              ruleHotkeys == other.ruleHotkeys,
              rules.count == other.rules.count else {
            return false
        }
        for (lhs, rhs) in zip(rules, other.rules) {
            guard lhs.id == rhs.id,
                  lhs.name == rhs.name,
                  lhs.enabled == rhs.enabled,
                  lhs.trigger == rhs.trigger,
                  lhs.triggerTarget == rhs.triggerTarget,
                  lhs.matchMode == rhs.matchMode,
                  lhs.conditionExpr == rhs.conditionExpr,
                  lhs.stopOnError == rhs.stopOnError,
                  lhs.conditions.count == rhs.conditions.count,
                  lhs.thenActions.count == rhs.thenActions.count,
                  lhs.elseActions.count == rhs.elseActions.count else {
                return false
            }
            for (lc, rc) in zip(lhs.conditions, rhs.conditions) where !lc.semanticallyEquals(rc) {
                return false
            }
            for (ls, rs) in zip(lhs.thenActions, rhs.thenActions) where !ls.semanticallyEquals(rs) {
                return false
            }
            for (ls, rs) in zip(lhs.elseActions, rhs.elseActions) where !ls.semanticallyEquals(rs) {
                return false
            }
        }
        return true
    }

    /// Returns a copy preserving matching condition and step UUIDs from `previous` so SwiftUI rows stay stable.
    public func reconcilingIDs(from previous: AutomationConfigDTO) -> AutomationConfigDTO {
        var copy = self
        let prevRules = Dictionary(previous.rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for rIdx in copy.rules.indices {
            guard let prevRule = prevRules[copy.rules[rIdx].id] else { continue }
            for cIdx in copy.rules[rIdx].conditions.indices where prevRule.conditions.indices.contains(cIdx) {
                copy.rules[rIdx].conditions[cIdx].id = prevRule.conditions[cIdx].id
            }
            for sIdx in copy.rules[rIdx].thenActions.indices where prevRule.thenActions.indices.contains(sIdx) {
                copy.rules[rIdx].thenActions[sIdx].id = prevRule.thenActions[sIdx].id
            }
            for sIdx in copy.rules[rIdx].elseActions.indices where prevRule.elseActions.indices.contains(sIdx) {
                copy.rules[rIdx].elseActions[sIdx].id = prevRule.elseActions[sIdx].id
            }
        }
        return copy
    }
}

extension RustRuntime {
    /// Validates a grouped boolean condition expression (e.g. `"1 & (2 | 3)"`) using `maitils-core`.
    /// Returns `nil` when valid, or a concise human-readable error message.
    public static func validateAutomationConditionExpr(_ expr: String, conditionCount: Int) -> String? {
        getAutomationExt { ext in
            expr.withCString { exprPtr in
                guard let resPtr = ext.pointee.validate_expr?(exprPtr, UInt32(max(0, conditionCount))) else {
                    return "Validation failed"
                }
                defer { maitils_string_free(resPtr) }
                let message = String(cString: resPtr)
                return message.isEmpty ? nil : message
            }
        } ?? "Automation extension unavailable"
    }
}

/// Event input passed into `RustRuntime.evaluateAutomation`.
public struct AutomationEventDTO: Codable, Equatable, Sendable {
    public var trigger: String
    public var target: String
    public var targetNames: [String]

    enum CodingKeys: String, CodingKey {
        case trigger, target
        case targetNames = "target_names"
    }

    public init(trigger: String, target: String = "", targetNames: [String] = []) {
        self.trigger = trigger
        self.target = target
        self.targetNames = targetNames
    }
}

/// Live system context snapshot passed into `RustRuntime.evaluateAutomation`.
public struct AutomationContextDTO: Codable, Equatable, Sendable {
    public var runningApps: [String]
    public var frontmostApp: String
    public var frontmostNames: [String]
    public var mediaPlaying: Bool
    public var browserDomain: String
    public var onAcPower: Bool
    public var pluginConditions: [String: PluginJSONValueDTO]
    public var appProperties: [String: String]

    enum CodingKeys: String, CodingKey {
        case runningApps = "running_apps"
        case frontmostApp = "frontmost_app"
        case frontmostNames = "frontmost_names"
        case mediaPlaying = "media_playing"
        case browserDomain = "browser_domain"
        case onAcPower = "on_ac_power"
        case pluginConditions = "plugin_conditions"
        case appProperties = "app_properties"
    }

    public init(
        runningApps: [String] = [],
        frontmostApp: String = "",
        frontmostNames: [String] = [],
        mediaPlaying: Bool = false,
        browserDomain: String = "",
        onAcPower: Bool = true,
        pluginConditions: [String: PluginJSONValueDTO] = [:],
        appProperties: [String: String] = [:]
    ) {
        self.runningApps = runningApps
        self.frontmostApp = frontmostApp
        self.frontmostNames = frontmostNames
        self.mediaPlaying = mediaPlaying
        self.browserDomain = browserDomain
        self.onAcPower = onAcPower
        self.pluginConditions = pluginConditions
        self.appProperties = appProperties
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.runningApps = try c.decodeIfPresent([String].self, forKey: .runningApps) ?? []
        self.frontmostApp = try c.decodeIfPresent(String.self, forKey: .frontmostApp) ?? ""
        self.frontmostNames = try c.decodeIfPresent([String].self, forKey: .frontmostNames) ?? []
        self.mediaPlaying = try c.decodeIfPresent(Bool.self, forKey: .mediaPlaying) ?? false
        self.browserDomain = try c.decodeIfPresent(String.self, forKey: .browserDomain) ?? ""
        self.onAcPower = try c.decodeIfPresent(Bool.self, forKey: .onAcPower) ?? true
        self.pluginConditions = try c.decodeIfPresent([String: PluginJSONValueDTO].self, forKey: .pluginConditions) ?? [:]
        self.appProperties = try c.decodeIfPresent([String: String].self, forKey: .appProperties) ?? [:]
    }
}

/// Evaluated sequential execution plan returned by `RustRuntime.evaluateAutomation`.
public struct AutomationPlanDTO: Decodable, Equatable, Sendable {
    public let ruleID: String
    public let ruleName: String
    public let branch: String
    public let stopOnError: Bool
    public let steps: [AutomationStepDTO]

    enum CodingKeys: String, CodingKey {
        case branch, steps
        case ruleID = "rule_id"
        case ruleName = "rule_name"
        case stopOnError = "stop_on_error"
    }
}

/// Optional per-workspace OS environment toggles mirroring `maitils_core::workspace::WorkspaceEnvironment`.
public struct WorkspaceEnvironmentDTO: Codable, Equatable, Sendable {
    public var darkMode: String
    public var hideDesktopIcons: String
    public var dockAutohide: String
    public var menubarAutohide: String

    enum CodingKeys: String, CodingKey {
        case darkMode = "dark_mode"
        case hideDesktopIcons = "hide_desktop_icons"
        case dockAutohide = "dock_autohide"
        case menubarAutohide = "menubar_autohide"
    }

    public init(
        darkMode: String = "keep",
        hideDesktopIcons: String = "keep",
        dockAutohide: String = "keep",
        menubarAutohide: String = "keep"
    ) {
        self.darkMode = darkMode
        self.hideDesktopIcons = hideDesktopIcons
        self.dockAutohide = dockAutohide
        self.menubarAutohide = menubarAutohide
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.darkMode = try c.decodeIfPresent(String.self, forKey: .darkMode) ?? "keep"
        self.hideDesktopIcons = try c.decodeIfPresent(String.self, forKey: .hideDesktopIcons) ?? "keep"
        self.dockAutohide = try c.decodeIfPresent(String.self, forKey: .dockAutohide) ?? "keep"
        self.menubarAutohide = try c.decodeIfPresent(String.self, forKey: .menubarAutohide) ?? "keep"
    }
}

/// Bunch + DockFlow workspace definition mirroring `maitils_core::workspace::WorkspaceProfile`.
public struct WorkspaceProfileDTO: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var dockProfile: String
    public var toggleMode: Bool
    public var openApps: [String]
    public var quitApps: [String]
    public var openURLs: [String]
    public var openPaths: [String]
    public var environment: WorkspaceEnvironmentDTO
    public var pluginOverrides: [String: String]
    public var onEnterURLs: [String]
    public var onExitURLs: [String]
    public var onEnterShell: [String]
    public var onExitShell: [String]

    enum CodingKeys: String, CodingKey {
        case id, name
        case dockProfile = "dock_profile"
        case toggleMode = "toggle_mode"
        case openApps = "open_apps"
        case quitApps = "quit_apps"
        case openURLs = "open_urls"
        case openPaths = "open_paths"
        case environment
        case pluginOverrides = "plugin_overrides"
        case onEnterURLs = "on_enter_urls"
        case onExitURLs = "on_exit_urls"
        case onEnterShell = "on_enter_shell"
        case onExitShell = "on_exit_shell"
    }

    public init(
        id: String,
        name: String,
        dockProfile: String = "",
        toggleMode: Bool = true,
        openApps: [String] = [],
        quitApps: [String] = [],
        openURLs: [String] = [],
        openPaths: [String] = [],
        environment: WorkspaceEnvironmentDTO = WorkspaceEnvironmentDTO(),
        pluginOverrides: [String: String] = [:],
        onEnterURLs: [String] = [],
        onExitURLs: [String] = [],
        onEnterShell: [String] = [],
        onExitShell: [String] = []
    ) {
        self.id = id
        self.name = name
        self.dockProfile = dockProfile
        self.toggleMode = toggleMode
        self.openApps = openApps
        self.quitApps = quitApps
        self.openURLs = openURLs
        self.openPaths = openPaths
        self.environment = environment
        self.pluginOverrides = pluginOverrides
        self.onEnterURLs = onEnterURLs
        self.onExitURLs = onExitURLs
        self.onEnterShell = onEnterShell
        self.onExitShell = onExitShell
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.dockProfile = try c.decodeIfPresent(String.self, forKey: .dockProfile) ?? ""
        self.toggleMode = try c.decodeIfPresent(Bool.self, forKey: .toggleMode) ?? true
        self.openApps = try c.decodeIfPresent([String].self, forKey: .openApps) ?? []
        self.quitApps = try c.decodeIfPresent([String].self, forKey: .quitApps) ?? []
        self.openURLs = try c.decodeIfPresent([String].self, forKey: .openURLs) ?? []
        self.openPaths = try c.decodeIfPresent([String].self, forKey: .openPaths) ?? []
        self.environment = try c.decodeIfPresent(WorkspaceEnvironmentDTO.self, forKey: .environment) ?? WorkspaceEnvironmentDTO()
        self.pluginOverrides = try c.decodeIfPresent([String: String].self, forKey: .pluginOverrides) ?? [:]
        self.onEnterURLs = try c.decodeIfPresent([String].self, forKey: .onEnterURLs) ?? []
        self.onExitURLs = try c.decodeIfPresent([String].self, forKey: .onExitURLs) ?? []
        self.onEnterShell = try c.decodeIfPresent([String].self, forKey: .onEnterShell) ?? []
        self.onExitShell = try c.decodeIfPresent([String].self, forKey: .onExitShell) ?? []
    }
}

/// Global settings persisted in `general.toml` (supports multiple plugin registries and toggle shortcuts).
public struct GeneralConfigDTO: Codable, Equatable, Sendable {
    public var pluginRegistryURL: String
    public var pluginRegistryURLs: [String]
    public var pluginToggleHotkeys: [String: HotkeyBindingDTO]
    public var keepDockIconWhenClosed: Bool

    enum CodingKeys: String, CodingKey {
        case pluginRegistryURL = "plugin_registry_url"
        case pluginRegistryURLs = "plugin_registry_urls"
        case pluginToggleHotkeys = "plugin_toggle_hotkeys"
        case keepDockIconWhenClosed = "keep_dock_icon_when_closed"
    }

    public init(
        pluginRegistryURL: String,
        pluginRegistryURLs: [String],
        pluginToggleHotkeys: [String: HotkeyBindingDTO] = [:],
        keepDockIconWhenClosed: Bool = false
    ) {
        self.pluginRegistryURL = pluginRegistryURL
        self.pluginRegistryURLs = pluginRegistryURLs
        self.pluginToggleHotkeys = pluginToggleHotkeys
        self.keepDockIconWhenClosed = keepDockIconWhenClosed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pluginRegistryURL = try c.decode(String.self, forKey: .pluginRegistryURL)
        self.pluginRegistryURLs = try c.decodeIfPresent([String].self, forKey: .pluginRegistryURLs) ?? []
        self.pluginToggleHotkeys = try c.decodeIfPresent([String: HotkeyBindingDTO].self, forKey: .pluginToggleHotkeys) ?? [:]
        self.keepDockIconWhenClosed = try c.decodeIfPresent(Bool.self, forKey: .keepDockIconWhenClosed) ?? false
    }
}

/// Envelope returned by generic per-plugin TOML storage calls.
public struct PluginConfigEnvelopeDTO: Codable, Equatable, Sendable {
    public let ok: Bool
    public let path: String
    public let config: String
    public let error: String?
}

/// Open Capability-ID event sent from the native host renderer to a pure-Rust plugin.
public enum PluginUiEventDTO: Encodable, Sendable {
    case setEnabled(Bool)
    case setBool(id: String, value: Bool)
    case setString(id: String, value: String)
    case setInt(id: String, value: Int)
    case setDouble(id: String, value: Double)
    case addListItem(id: String, value: String)
    case removeListItem(id: String, value: String)
    case editListItem(id: String, oldValue: String, newValue: String)
    case moveListItem(id: String, fromIndex: Int, toIndex: Int)
    case triggerAction(id: String)
    case selectOverlayItem(id: String)
    case transformText(id: String, text: String)
    case meterUpdate(source: String, used: UInt64, limit: UInt64, delta: UInt64)
    case agentSignal(source: String, state: String, title: String?, subtitle: String?, targetApp: String?, isForeground: Bool)
    case savePosition(x: Double, y: Double)
    case resetDefaults

    enum EnvelopeKeys: String, CodingKey {
        case kind, payload
    }

    enum PayloadKeys: String, CodingKey {
        case id, value, text, source, used, limit, delta, x, y, state, title, subtitle
        case targetApp = "target_app"
        case isForeground = "is_foreground"
        case oldValue = "old_value"
        case newValue = "new_value"
        case fromIndex = "from_index"
        case toIndex = "to_index"
    }

    public func encode(to encoder: Encoder) throws {
        var env = encoder.container(keyedBy: EnvelopeKeys.self)
        var c = env.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        switch self {
        case .setEnabled(let value):
            try env.encode("maitils.event.set_enabled/1", forKey: .kind)
            try c.encode(value, forKey: .value)
        case .setBool(let id, let value):
            try env.encode("maitils.event.set_bool/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(value, forKey: .value)
        case .setString(let id, let value):
            try env.encode("maitils.event.set_string/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(value, forKey: .value)
        case .setInt(let id, let value):
            try env.encode("maitils.event.set_int/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(value, forKey: .value)
        case .setDouble(let id, let value):
            try env.encode("maitils.event.set_double/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(value, forKey: .value)
        case .addListItem(let id, let value):
            try env.encode("maitils.event.add_list_item/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(value, forKey: .value)
        case .removeListItem(let id, let value):
            try env.encode("maitils.event.remove_list_item/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(value, forKey: .value)
        case .editListItem(let id, let oldValue, let newValue):
            try env.encode("maitils.event.edit_list_item/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(oldValue, forKey: .oldValue)
            try c.encode(newValue, forKey: .newValue)
        case .moveListItem(let id, let fromIndex, let toIndex):
            try env.encode("maitils.event.move_list_item/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(fromIndex, forKey: .fromIndex)
            try c.encode(toIndex, forKey: .toIndex)
        case .triggerAction(let id):
            try env.encode("maitils.event.trigger_action/1", forKey: .kind)
            try c.encode(id, forKey: .id)
        case .selectOverlayItem(let id):
            try env.encode("maitils.event.select_overlay_item/1", forKey: .kind)
            try c.encode(id, forKey: .id)
        case .transformText(let id, let text):
            try env.encode("maitils.event.transform_text/1", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
        case .meterUpdate(let source, let used, let limit, let delta):
            try env.encode("maitils.event.meter_update/1", forKey: .kind)
            try c.encode(source, forKey: .source)
            try c.encode(used, forKey: .used)
            try c.encode(limit, forKey: .limit)
            try c.encode(delta, forKey: .delta)
        case .agentSignal(let source, let state, let title, let subtitle, let targetApp, let isForeground):
            try env.encode("maitils.event.agent_signal/1", forKey: .kind)
            try c.encode(source, forKey: .source)
            try c.encode(state, forKey: .state)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encodeIfPresent(subtitle, forKey: .subtitle)
            try c.encodeIfPresent(targetApp, forKey: .targetApp)
            try c.encode(isForeground, forKey: .isForeground)
        case .savePosition(let x, let y):
            try env.encode("maitils.event.save_position/1", forKey: .kind)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
        case .resetDefaults:
            try env.encode("maitils.event.reset_defaults/1", forKey: .kind)
        }
    }
}

/// JSON value wrapper for declarative `HostEffect.setField` and generic `PluginBus` condition values.
public enum PluginJSONValueDTO: Codable, Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else { self = .null }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .null: try c.encodeNil()
        }
    }
}

/// Open Capability-ID effect returned by a pure-Rust plugin's `handle_event`.
public enum PluginHostEffectDTO: Decodable, Equatable, Sendable {
    case setField(key: String, value: PluginJSONValueDTO)
    case listAdd(key: String, value: String)
    case listRemove(key: String, value: String)
    case listReplace(key: String, oldValue: String, newValue: String)
    case listMove(key: String, fromIndex: Int, toIndex: Int)
    case capabilityAction(action: String)
    case showOverlayList(list: PluginUiOverlayListDTO)
    case openUrl(url: String)
    case openPath(path: String)
    case revealPath(path: String)
    case keepAwake(
        active: Bool,
        minutes: Int?,
        allowDisplaySleep: Bool,
        preventLidSleep: Bool,
        onlyOnACPower: Bool,
        lowBatteryCutoff: Int
    )
    case replaceSelectedText(text: String, switchInputSource: String?)
    case showFloatingRing(ring: PluginUiFloatingRingDTO)
    case hideFloatingRing
    case showToast(toast: PluginUiToastDTO)
    case playSound(name: String)
    case copyText(text: String)
    case resetDefaults
    case unknown(kind: String, payload: RawJSONValueDTO)

    enum EnvelopeKeys: String, CodingKey {
        case kind, payload
    }

    enum PayloadKeys: String, CodingKey {
        case key, value, action, list, url, path, active, minutes, text, ring, toast, name
        case allowDisplaySleep = "allow_display_sleep"
        case preventLidSleep = "prevent_lid_sleep"
        case onlyOnACPower = "only_on_ac_power"
        case lowBatteryCutoff = "low_battery_cutoff"
        case switchInputSource = "switch_input_source"
        case oldValue = "old_value"
        case newValue = "new_value"
        case fromIndex = "from_index"
        case toIndex = "to_index"
    }

    public init(from decoder: Decoder) throws {
        let env = try decoder.container(keyedBy: EnvelopeKeys.self)
        let kind = try env.decode(String.self, forKey: .kind)
        guard let c = try? env.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload) else {
            let raw = (try? env.decode(RawJSONValueDTO.self, forKey: .payload)) ?? .null
            self = .unknown(kind: kind, payload: raw)
            return
        }
        switch kind {
        case "maitils.effect.set_field/1":
            self = .setField(
                key: try c.decode(String.self, forKey: .key),
                value: try c.decode(PluginJSONValueDTO.self, forKey: .value)
            )
        case "maitils.effect.list_add/1":
            self = .listAdd(
                key: try c.decode(String.self, forKey: .key),
                value: try c.decode(String.self, forKey: .value)
            )
        case "maitils.effect.list_remove/1":
            self = .listRemove(
                key: try c.decode(String.self, forKey: .key),
                value: try c.decode(String.self, forKey: .value)
            )
        case "maitils.effect.list_replace/1":
            self = .listReplace(
                key: try c.decode(String.self, forKey: .key),
                oldValue: try c.decode(String.self, forKey: .oldValue),
                newValue: try c.decode(String.self, forKey: .newValue)
            )
        case "maitils.effect.list_move/1":
            self = .listMove(
                key: try c.decode(String.self, forKey: .key),
                fromIndex: try c.decode(Int.self, forKey: .fromIndex),
                toIndex: try c.decode(Int.self, forKey: .toIndex)
            )
        case "maitils.effect.capability_action/1":
            self = .capabilityAction(action: try c.decode(String.self, forKey: .action))
        case "maitils.effect.show_overlay_list/1":
            self = .showOverlayList(list: try c.decode(PluginUiOverlayListDTO.self, forKey: .list))
        case "maitils.effect.open_url/1":
            self = .openUrl(url: try c.decode(String.self, forKey: .url))
        case "maitils.effect.open_path/1":
            self = .openPath(path: try c.decode(String.self, forKey: .path))
        case "maitils.effect.reveal_path/1":
            self = .revealPath(path: try c.decode(String.self, forKey: .path))
        case "maitils.effect.keep_awake/1":
            self = .keepAwake(
                active: try c.decode(Bool.self, forKey: .active),
                minutes: try c.decodeIfPresent(Int.self, forKey: .minutes),
                allowDisplaySleep: try c.decodeIfPresent(Bool.self, forKey: .allowDisplaySleep) ?? true,
                preventLidSleep: try c.decodeIfPresent(Bool.self, forKey: .preventLidSleep) ?? false,
                onlyOnACPower: try c.decodeIfPresent(Bool.self, forKey: .onlyOnACPower) ?? false,
                lowBatteryCutoff: try c.decodeIfPresent(Int.self, forKey: .lowBatteryCutoff) ?? 0
            )
        case "maitils.effect.replace_selected_text/1":
            self = .replaceSelectedText(
                text: try c.decode(String.self, forKey: .text),
                switchInputSource: try c.decodeIfPresent(String.self, forKey: .switchInputSource)
            )
        case "maitils.effect.show_floating_ring/1":
            self = .showFloatingRing(ring: try c.decode(PluginUiFloatingRingDTO.self, forKey: .ring))
        case "maitils.effect.hide_floating_ring/1":
            self = .hideFloatingRing
        case "maitils.effect.show_toast/1":
            self = .showToast(toast: try c.decode(PluginUiToastDTO.self, forKey: .toast))
        case "maitils.effect.play_sound/1":
            self = .playSound(name: try c.decode(String.self, forKey: .name))
        case "maitils.effect.copy_text/1":
            self = .copyText(text: try c.decode(String.self, forKey: .text))
        case "maitils.effect.reset_defaults/1":
            self = .resetDefaults
        default:
            let raw = (try? env.decode(RawJSONValueDTO.self, forKey: .payload)) ?? .null
            self = .unknown(kind: kind, payload: raw)
        }
    }
}

/// Envelope returned by a pure-Rust plugin's `handle_event`.
public struct PluginActionResponseDTO: Decodable, Equatable, Sendable {
    public let effects: [PluginHostEffectDTO]
}

/// Summary of an installed `.maitilsplugin` bundle discovered on disk.
public struct InstalledPluginDTO: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let version: String
    public let pluginAPIVersion: Int
    public let bundlePath: String
    public let manifest: PluginManifestDTO

    enum CodingKeys: String, CodingKey {
        case id
        case version
        case pluginAPIVersion = "plugin_api_version"
        case bundlePath = "bundle_path"
        case manifest
    }
}

/// Result envelope returned by Rust plugin install/uninstall operations.
public struct PluginOperationResultDTO: Codable, Equatable, Sendable {
    public let ok: Bool
    public let error: String?
    public let installed: InstalledPluginDTO?
    public let removed: Bool
}

/// Per-target artifact entry inside a plugin catalog's `targets` map (e.g. `"macos-arm64"`).
public struct PluginTargetArtifactDTO: Codable, Equatable, Sendable {
    public let downloadURL: String
    public let sha256: String

    enum CodingKeys: String, CodingKey {
        case downloadURL = "download_url"
        case sha256
    }

    public init(downloadURL: String, sha256: String) {
        self.downloadURL = downloadURL
        self.sha256 = sha256
    }
}

/// Quarantine record created when Maitils crashed while loading or rendering a plugin.
public struct QuarantinedPluginDTO: Identifiable, Codable, Equatable, Sendable {
    public var id: String { pluginID }
    public let pluginID: String
    public let phase: String
    public let reason: String
    public let crashedAtUnixMs: UInt64

    enum CodingKeys: String, CodingKey {
        case pluginID = "plugin_id"
        case phase
        case reason
        case crashedAtUnixMs = "crashed_at_unix_ms"
    }
}

/// Entry inside a local or remote plugin `catalog.json`.
public struct PluginCatalogEntryDTO: Identifiable, Codable, Equatable, Sendable {
    /// Canonical target identifier for this macOS host binary (e.g. `"macos-arm64"`).
    public static var currentPlatformTarget: String {
        #if arch(arm64)
        return "macos-arm64"
        #else
        return "macos-x86_64"
        #endif
    }

    public let id: String
    public let name: String
    public let category: String
    public let categories: [String]
    public let version: String
    public let pluginAPIVersion: Int
    public let summary: String
    public let systemImage: String
    public let tint: String
    public let downloadURL: String
    public let sha256: String
    public let platforms: [String]
    public let targets: [String: PluginTargetArtifactDTO]
    public let permissions: [PluginPermissionDTO]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case category
        case categories
        case version
        case pluginAPIVersion = "plugin_api_version"
        case summary
        case systemImage = "system_image"
        case tint
        case downloadURL = "download_url"
        case sha256
        case platforms
        case targets
        case permissions
    }

    /// Resolves the download artifact for `target`, falling back to legacy top-level fields.
    public func resolvedArtifact(
        for target: String = PluginCatalogEntryDTO.currentPlatformTarget
    ) -> PluginTargetArtifactDTO? {
        if let specific = targets[target],
           !specific.downloadURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return specific
        }
        let legacyURL = downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if targets.isEmpty && !legacyURL.isEmpty {
            return PluginTargetArtifactDTO(downloadURL: legacyURL, sha256: sha256)
        }
        return nil
    }

    /// Returns `true` when this catalog entry supports macOS and provides an artifact for this arch.
    public var isSupportedOnCurrentPlatform: Bool {
        let osMatches = platforms.isEmpty || platforms.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "macos"
        }
        return osMatches && resolvedArtifact() != nil
    }

    /// Human-readable OS compatibility summary (e.g. `"All Platforms"`, `"macOS only"`, `"macOS, Linux"`).
    public var platformCompatibilityLabel: String {
        let normalized = platforms
            .map { raw -> String in
                switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "macos": return "macOS"
                case "windows": return "Windows"
                case "linux": return "Linux"
                case let other: return other.isEmpty ? "" : other.capitalized
                }
            }
            .filter { !$0.isEmpty }
        if normalized.isEmpty {
            return "All Platforms"
        }
        if normalized.count == 1 {
            return "\(normalized[0]) only"
        }
        return normalized.joined(separator: ", ")
    }

    public init(
        id: String,
        name: String,
        category: String,
        categories: [String] = [],
        version: String,
        pluginAPIVersion: Int,
        summary: String,
        systemImage: String,
        tint: String,
        downloadURL: String,
        sha256: String,
        platforms: [String] = [],
        targets: [String: PluginTargetArtifactDTO] = [:],
        permissions: [PluginPermissionDTO] = []
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.categories = PluginManifestDTO.resolveCategories(primary: category, list: categories)
        self.version = version
        self.pluginAPIVersion = pluginAPIVersion
        self.summary = summary
        self.systemImage = systemImage
        self.tint = tint
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.platforms = platforms
        self.targets = targets
        self.permissions = permissions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        let primaryCategory = try container.decode(String.self, forKey: .category)
        self.category = primaryCategory
        let decodedCategories = try container.decodeIfPresent([String].self, forKey: .categories) ?? []
        self.categories = PluginManifestDTO.resolveCategories(primary: primaryCategory, list: decodedCategories)
        self.version = try container.decode(String.self, forKey: .version)
        self.pluginAPIVersion = try container.decode(Int.self, forKey: .pluginAPIVersion)
        self.summary = try container.decode(String.self, forKey: .summary)
        self.systemImage = try container.decode(String.self, forKey: .systemImage)
        self.tint = try container.decode(String.self, forKey: .tint)
        self.downloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL) ?? ""
        self.sha256 = try container.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        self.platforms = try container.decodeIfPresent([String].self, forKey: .platforms) ?? []
        self.targets = try container.decodeIfPresent([String: PluginTargetArtifactDTO].self, forKey: .targets) ?? [:]
        self.permissions = try container.decodeIfPresent([PluginPermissionDTO].self, forKey: .permissions) ?? []
    }
}

/// Top-level JSON document published as `catalog.json`.
public struct PluginCatalogDTO: Codable, Equatable, Sendable {
    public let pluginAPIVersion: Int
    public let plugins: [PluginCatalogEntryDTO]

    enum CodingKeys: String, CodingKey {
        case pluginAPIVersion = "plugin_api_version"
        case plugins
    }
}

/// Full runtime snapshot serialized by `maitils-ffi` (ABI v5).
public struct RuntimeStateSnapshot: Codable, Equatable, Sendable {
    public let configDir: String
    public let generalConfigPath: String
    public let superKeyConfigPath: String
    public let clipboardConfigPath: String
    public let pluginsDir: String
    public let pluginRegistryURL: String
    public let pluginRegistryURLs: [String]
    public let pluginToggleHotkeys: [String: HotkeyBindingDTO]
    public let keepDockIconWhenClosed: Bool
    public let pluginAPIVersion: Int
    public let lastConfigError: String?
    public let lastSavedUnixMs: UInt64?
    public let descriptors: [ModuleDescriptorDTO]
    public let superKeyConfig: SuperKeyConfigDTO
    public let superKeyStatus: SuperKeyStatusDTO
    public let clipboardConfig: ClipboardConfigDTO
    public let clipboardStatus: ClipboardStatusDTO

    enum CodingKeys: String, CodingKey {
        case configDir = "config_dir"
        case generalConfigPath = "general_config_path"
        case superKeyConfigPath = "superkey_config_path"
        case clipboardConfigPath = "clipboard_config_path"
        case pluginsDir = "plugins_dir"
        case pluginRegistryURL = "plugin_registry_url"
        case pluginRegistryURLs = "plugin_registry_urls"
        case pluginToggleHotkeys = "plugin_toggle_hotkeys"
        case keepDockIconWhenClosed = "keep_dock_icon_when_closed"
        case pluginAPIVersion = "plugin_api_version"
        case lastConfigError = "last_config_error"
        case lastSavedUnixMs = "last_saved_unix_ms"
        case descriptors
        case superKeyConfig = "superkey_config"
        case superKeyStatus = "superkey_status"
        case clipboardConfig = "clipboard_config"
        case clipboardStatus = "clipboard_status"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.configDir = try c.decode(String.self, forKey: .configDir)
        self.generalConfigPath = try c.decode(String.self, forKey: .generalConfigPath)
        self.superKeyConfigPath = try c.decode(String.self, forKey: .superKeyConfigPath)
        self.clipboardConfigPath = try c.decode(String.self, forKey: .clipboardConfigPath)
        self.pluginsDir = try c.decode(String.self, forKey: .pluginsDir)
        let primaryURL = try c.decode(String.self, forKey: .pluginRegistryURL)
        self.pluginRegistryURL = primaryURL
        self.pluginRegistryURLs = try c.decodeIfPresent([String].self, forKey: .pluginRegistryURLs) ?? (primaryURL.isEmpty ? [] : [primaryURL])
        self.pluginToggleHotkeys = try c.decodeIfPresent([String: HotkeyBindingDTO].self, forKey: .pluginToggleHotkeys) ?? [:]
        self.keepDockIconWhenClosed = try c.decodeIfPresent(Bool.self, forKey: .keepDockIconWhenClosed) ?? false
        self.pluginAPIVersion = try c.decode(Int.self, forKey: .pluginAPIVersion)
        self.lastConfigError = try c.decodeIfPresent(String.self, forKey: .lastConfigError)
        self.lastSavedUnixMs = try c.decodeIfPresent(UInt64.self, forKey: .lastSavedUnixMs)
        self.descriptors = try c.decode([ModuleDescriptorDTO].self, forKey: .descriptors)
        self.superKeyConfig = try c.decode(SuperKeyConfigDTO.self, forKey: .superKeyConfig)
        self.superKeyStatus = try c.decode(SuperKeyStatusDTO.self, forKey: .superKeyStatus)
        self.clipboardConfig = try c.decode(ClipboardConfigDTO.self, forKey: .clipboardConfig)
        self.clipboardStatus = try c.decode(ClipboardStatusDTO.self, forKey: .clipboardStatus)
    }
}

/// Result envelope returned by mutating and reload Rust FFI calls.
public struct OperationResultDTO: Codable, Equatable, Sendable {
    public let ok: Bool
    public let changed: Bool
    public let error: String?
    public let superKeyReconfigureNeeded: Bool
    public let clipboardReconfigureNeeded: Bool
    public let state: RuntimeStateSnapshot

    enum CodingKeys: String, CodingKey {
        case ok
        case changed
        case error
        case superKeyReconfigureNeeded = "superkey_reconfigure_needed"
        case clipboardReconfigureNeeded = "clipboard_reconfigure_needed"
        case state
    }
}

/// Response indicating whether the OS shell must query an active browser tab URL.
public struct BrowserLookupDTO: Codable, Equatable, Sendable {
    public let browserBundleID: String?

    enum CodingKeys: String, CodingKey {
        case browserBundleID = "browser_bundle_id"
    }
}

/// Single normalized trigger link scheduled at a specific millisecond delay.
public struct ScheduledHookLinkDTO: Codable, Equatable, Sendable {
    public let url: String
    public let delayMs: UInt64

    enum CodingKeys: String, CodingKey {
        case url
        case delayMs = "delay_ms"
    }

    public init(url: String, delayMs: UInt64) {
        self.url = url
        self.delayMs = delayMs
    }
}

/// Outcome of a synchronous Neutral `PluginBus` RPC call.
public enum BusRpcResult: Equatable, Sendable {
    case ok(payload: Data, contentType: String)
    case failure(String)
}

private final class BusEventBox: @unchecked Sendable {
    let handler: @Sendable (String, Data, String) -> Void
    init(_ handler: @escaping @Sendable (String, Data, String) -> Void) {
        self.handler = handler
    }
}

private final class BusRpcBox: @unchecked Sendable {
    let handler: @Sendable (String, Data, String) -> BusRpcResult
    init(_ handler: @escaping @Sendable (String, Data, String) -> BusRpcResult) {
        self.handler = handler
    }
}

private final class BusTopologyBox: @unchecked Sendable {
    let handler: @Sendable () -> Void
    init(_ handler: @escaping @Sendable () -> Void) {
        self.handler = handler
    }
}

private final class BusReplyCapture: @unchecked Sendable {
    var result: BusRpcResult = .failure("RPC handler did not invoke reply_fn")
}

private final class BusDiscoverCapture: @unchecked Sendable {
    var items: [DiscoveredContractDTO] = []
}

private func busEventTrampoline(
    topicPtr: UnsafePointer<CChar>?,
    payload: MaitilsByteSlice,
    contentTypePtr: UnsafePointer<CChar>?,
    ext: UnsafePointer<MaitilsExtHeader>?,
    userData: UnsafeMutableRawPointer?
) {
    guard let topicPtr, let userData else { return }
    let box = Unmanaged<BusEventBox>.fromOpaque(userData).takeUnretainedValue()
    let topic = String(cString: topicPtr)
    let data = (payload.ptr != nil && payload.len > 0) ? Data(bytes: payload.ptr!, count: payload.len) : Data()
    let ct = contentTypePtr.map { String(cString: $0) } ?? "application/json"
    box.handler(topic, data, ct)
}

private func busRpcTrampoline(
    endpointPtr: UnsafePointer<CChar>?,
    req: MaitilsByteSlice,
    contentTypePtr: UnsafePointer<CChar>?,
    ext: UnsafePointer<MaitilsExtHeader>?,
    replyFn: MaitilsBusReplyFn?,
    replyCtx: UnsafeMutableRawPointer?,
    userData: UnsafeMutableRawPointer?
) {
    guard let endpointPtr, let userData else { return }
    let box = Unmanaged<BusRpcBox>.fromOpaque(userData).takeUnretainedValue()
    let endpoint = String(cString: endpointPtr)
    let reqData = (req.ptr != nil && req.len > 0) ? Data(bytes: req.ptr!, count: req.len) : Data()
    let ct = contentTypePtr.map { String(cString: $0) } ?? "application/json"
    let reply = box.handler(endpoint, reqData, ct)
    guard let replyFn else { return }
    switch reply {
    case .ok(let data, let respCT):
        data.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
            let slice = MaitilsByteSlice(ptr: ptr, len: data.count)
            respCT.withCString { ctPtr in
                replyFn(true, slice, ctPtr, nil, replyCtx)
            }
        }
    case .failure(let message):
        let empty = MaitilsByteSlice(ptr: nil, len: 0)
        message.withCString { errPtr in
            replyFn(false, empty, nil, errPtr, replyCtx)
        }
    }
}

private func busReplyTrampoline(
    ok: Bool,
    payload: MaitilsByteSlice,
    contentTypePtr: UnsafePointer<CChar>?,
    errorPtr: UnsafePointer<CChar>?,
    userData: UnsafeMutableRawPointer?
) {
    guard let userData else { return }
    let cap = Unmanaged<BusReplyCapture>.fromOpaque(userData).takeUnretainedValue()
    if ok {
        let data = (payload.ptr != nil && payload.len > 0) ? Data(bytes: payload.ptr!, count: payload.len) : Data()
        let ct = contentTypePtr.map { String(cString: $0) } ?? "application/json"
        cap.result = .ok(payload: data, contentType: ct)
    } else {
        let err = errorPtr.map { String(cString: $0) } ?? "RPC error"
        cap.result = .failure(err)
    }
}

private func busDiscoverTrampoline(
    contractTypePtr: UnsafePointer<CChar>?,
    entryIDPtr: UnsafePointer<CChar>?,
    ownerIDPtr: UnsafePointer<CChar>?,
    descriptor: MaitilsByteSlice,
    userData: UnsafeMutableRawPointer?
) {
    guard let contractTypePtr, let entryIDPtr, let ownerIDPtr, let userData else { return }
    let cap = Unmanaged<BusDiscoverCapture>.fromOpaque(userData).takeUnretainedValue()
    let data = (descriptor.ptr != nil && descriptor.len > 0) ? Data(bytes: descriptor.ptr!, count: descriptor.len) : Data()
    cap.items.append(DiscoveredContractDTO(
        contractType: String(cString: contractTypePtr),
        entryID: String(cString: entryIDPtr),
        ownerID: String(cString: ownerIDPtr),
        descriptorData: data
    ))
}

private func busTopologyTrampoline(userData: UnsafeMutableRawPointer?) {
    guard let userData else { return }
    let box = Unmanaged<BusTopologyBox>.fromOpaque(userData).takeUnretainedValue()
    box.handler()
}

/// Thread-safe Swift wrapper around the QueryInterface-first Rust `MaitilsRuntime` C ABI (v5).
public final class RustRuntime: @unchecked Sendable {
    private let handle: OpaquePointer
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    // Cached `struct_size`-validated Core extension vtables.
    private let busExt: UnsafePointer<MaitilsCoreBusV1>
    private let pluginsExt: UnsafePointer<MaitilsCorePluginsV1>
    private let configExt: UnsafePointer<MaitilsCoreConfigV1>
    private let superkeyExt: UnsafePointer<MaitilsCoreSuperKeyV1>
    private let clipboardExt: UnsafePointer<MaitilsCoreClipboardV1>
    private let automationExt: UnsafePointer<MaitilsCoreAutomationV1>
    private let workspaceExt: UnsafePointer<MaitilsCoreWorkspaceV1>

    // Retained C-ABI callback boxes released strictly on unregister / deinit BEFORE runtime free.
    private let callbackLock = NSLock()
    private var eventBoxes: [UInt64: Unmanaged<BusEventBox>] = [:]
    private var rpcBoxes: [String: Unmanaged<BusRpcBox>] = [:]
    private var topologyBoxes: [UInt64: Unmanaged<BusTopologyBox>] = [:]

    private static let staticExtLock = NSLock()
    private nonisolated(unsafe) static var sharedAutomationExt: UnsafePointer<MaitilsCoreAutomationV1>?
    private nonisolated(unsafe) static var sharedWorkspaceExt: UnsafePointer<MaitilsCoreWorkspaceV1>?

    private static func queryExt<T>(_ rt: OpaquePointer, capID: String) -> UnsafePointer<T>? {
        capID.withCString { ptr in
            guard let raw = maitils_runtime_get_extension(rt, ptr) else { return nil }
            let size = raw.load(as: UInt32.self)
            guard Int(size) >= MemoryLayout<T>.size else { return nil }
            return raw.assumingMemoryBound(to: T.self)
        }
    }

    private static func withStatelessRuntime<R>(_ body: (OpaquePointer) -> R) -> R? {
        let probeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-vtable-probe-\(getpid())", isDirectory: true)
            .path
        guard let rt = probeDir.withCString({ maitils_runtime_new($0) }) else { return nil }
        defer { maitils_runtime_free(rt) }
        return body(rt)
    }

    /// Opens a Rust runtime rooted at `configDir`, or the default XDG directory when nil.
    public init?(configDir: String? = nil) {
        let ptr: OpaquePointer?
        if let configDir {
            ptr = configDir.withCString { maitils_runtime_new($0) }
        } else {
            ptr = maitils_runtime_new(nil)
        }
        guard let ptr else { return nil }
        guard let bus: UnsafePointer<MaitilsCoreBusV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_BUS_V1),
              let plugins: UnsafePointer<MaitilsCorePluginsV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_PLUGINS_V1),
              let config: UnsafePointer<MaitilsCoreConfigV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_CONFIG_V1),
              let superkey: UnsafePointer<MaitilsCoreSuperKeyV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_SUPERKEY_V1),
              let clipboard: UnsafePointer<MaitilsCoreClipboardV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_CLIPBOARD_V1),
              let automation: UnsafePointer<MaitilsCoreAutomationV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_AUTOMATION_V1),
              let workspace: UnsafePointer<MaitilsCoreWorkspaceV1> = Self.queryExt(ptr, capID: MAITILS_CAP_CORE_WORKSPACE_V1) else {
            maitils_runtime_free(ptr)
            return nil
        }
        self.handle = ptr
        self.busExt = bus
        self.pluginsExt = plugins
        self.configExt = config
        self.superkeyExt = superkey
        self.clipboardExt = clipboard
        self.automationExt = automation
        self.workspaceExt = workspace
        Self.staticExtLock.lock()
        Self.sharedAutomationExt = automation
        Self.sharedWorkspaceExt = workspace
        Self.staticExtLock.unlock()
    }

    deinit {
        callbackLock.lock()
        let subs = eventBoxes
        let rpcs = rpcBoxes
        let topos = topologyBoxes
        eventBoxes.removeAll()
        rpcBoxes.removeAll()
        topologyBoxes.removeAll()
        callbackLock.unlock()

        for (subID, box) in subs {
            busExt.pointee.unsubscribe?(handle, subID)
            box.release()
        }
        for (ep, box) in rpcs {
            ep.withCString { busExt.pointee.unregister_rpc?(handle, $0) }
            box.release()
        }
        for (watchID, box) in topos {
            busExt.pointee.unwatch_topology?(handle, watchID)
            box.release()
        }
        maitils_runtime_free(handle)
    }

    /// Queries raw Core extension capability support directly for tests and diagnostics.
    public func hasExtension(capabilityID: String) -> Bool {
        capabilityID.withCString { maitils_runtime_get_extension(handle, $0) != nil }
    }

    // MARK: - Neutral Dynamic PluginBus (`maitils.core.bus/1`)

    public func busSubscribe(
        topicPattern: String,
        handler: @escaping @Sendable (String, Data, String) -> Void
    ) -> UInt64 {
        let unmanaged = Unmanaged.passRetained(BusEventBox(handler))
        let subID = topicPattern.withCString { ptr in
            busExt.pointee.subscribe?(handle, ptr, busEventTrampoline, unmanaged.toOpaque()) ?? 0
        }
        guard subID != 0 else {
            unmanaged.release()
            return 0
        }
        callbackLock.lock()
        eventBoxes[subID] = unmanaged
        callbackLock.unlock()
        return subID
    }

    public func busUnsubscribe(_ subID: UInt64) {
        guard subID != 0 else { return }
        busExt.pointee.unsubscribe?(handle, subID)
        callbackLock.lock()
        let box = eventBoxes.removeValue(forKey: subID)
        callbackLock.unlock()
        box?.release()
    }

    @discardableResult
    public func busPublish(topic: String, payload: Data, contentType: String = "application/json") -> Bool {
        topic.withCString { topicPtr in
            contentType.withCString { ctPtr in
                payload.withUnsafeBytes { rawBuf in
                    let slice = MaitilsByteSlice(
                        ptr: rawBuf.bindMemory(to: UInt8.self).baseAddress,
                        len: payload.count
                    )
                    return busExt.pointee.publish?(handle, topicPtr, slice, ctPtr, nil) ?? false
                }
            }
        }
    }

    public func busSubscriberCount(topic: String) -> UInt32 {
        topic.withCString { busExt.pointee.subscriber_count?(handle, $0) ?? 0 }
    }

    @discardableResult
    public func busRegisterRpc(
        endpoint: String,
        handler: @escaping @Sendable (String, Data, String) -> BusRpcResult
    ) -> Bool {
        let unmanaged = Unmanaged.passRetained(BusRpcBox(handler))
        let ok = endpoint.withCString { ptr in
            busExt.pointee.register_rpc?(handle, ptr, busRpcTrampoline, unmanaged.toOpaque()) ?? false
        }
        guard ok else {
            unmanaged.release()
            return false
        }
        callbackLock.lock()
        let previous = rpcBoxes.updateValue(unmanaged, forKey: endpoint)
        callbackLock.unlock()
        previous?.release()
        return true
    }

    public func busUnregisterRpc(endpoint: String) {
        endpoint.withCString { busExt.pointee.unregister_rpc?(handle, $0) }
        callbackLock.lock()
        let box = rpcBoxes.removeValue(forKey: endpoint)
        callbackLock.unlock()
        box?.release()
    }

    public func busCallRpc(
        endpoint: String,
        request: Data,
        contentType: String = "application/json"
    ) -> BusRpcResult {
        let capture = BusReplyCapture()
        let unmanaged = Unmanaged.passUnretained(capture)
        let _ = endpoint.withCString { epPtr in
            contentType.withCString { ctPtr in
                request.withUnsafeBytes { rawBuf in
                    let slice = MaitilsByteSlice(
                        ptr: rawBuf.bindMemory(to: UInt8.self).baseAddress,
                        len: request.count
                    )
                    return busExt.pointee.call_rpc?(
                        handle,
                        epPtr,
                        slice,
                        ctPtr,
                        busReplyTrampoline,
                        unmanaged.toOpaque(),
                        nil
                    ) ?? false
                }
            }
        }
        return capture.result
    }

    @discardableResult
    public func busAdvertiseContract(
        contractType: String,
        entryID: String,
        descriptorJSON: Data
    ) -> Bool {
        contractType.withCString { ctPtr in
            entryID.withCString { idPtr in
                descriptorJSON.withUnsafeBytes { rawBuf in
                    let slice = MaitilsByteSlice(
                        ptr: rawBuf.bindMemory(to: UInt8.self).baseAddress,
                        len: descriptorJSON.count
                    )
                    return busExt.pointee.advertise_contract?(handle, ctPtr, idPtr, slice) ?? false
                }
            }
        }
    }

    public func busWithdrawContract(contractType: String, entryID: String) {
        contractType.withCString { ctPtr in
            entryID.withCString { idPtr in
                busExt.pointee.withdraw_contract?(handle, ctPtr, idPtr)
            }
        }
    }

    public func busDiscoverContracts(contractType: String) -> [DiscoveredContractDTO] {
        let capture = BusDiscoverCapture()
        let unmanaged = Unmanaged.passUnretained(capture)
        contractType.withCString { ctPtr in
            busExt.pointee.discover_contracts?(handle, ctPtr, busDiscoverTrampoline, unmanaged.toOpaque())
        }
        return capture.items
    }

    public func busWatchTopology(handler: @escaping @Sendable () -> Void) -> UInt64 {
        let unmanaged = Unmanaged.passRetained(BusTopologyBox(handler))
        let watchID = busExt.pointee.watch_topology?(handle, busTopologyTrampoline, unmanaged.toOpaque()) ?? 0
        guard watchID != 0 else {
            unmanaged.release()
            return 0
        }
        callbackLock.lock()
        topologyBoxes[watchID] = unmanaged
        callbackLock.unlock()
        return watchID
    }

    public func busUnwatchTopology(_ watchID: UInt64) {
        guard watchID != 0 else { return }
        busExt.pointee.unwatch_topology?(handle, watchID)
        callbackLock.lock()
        let box = topologyBoxes.removeValue(forKey: watchID)
        callbackLock.unlock()
        box?.release()
    }

    // MARK: - Config (`maitils.core.config/1`)

    public func getState() -> RuntimeStateSnapshot? {
        decodeJSON(configExt.pointee.get_state_json?(handle), as: RuntimeStateSnapshot.self)
    }

    public func reloadConfig() -> OperationResultDTO? {
        decodeJSON(configExt.pointee.reload_config?(handle), as: OperationResultDTO.self)
    }

    public func saveGeneralConfig(_ config: GeneralConfigDTO) -> OperationResultDTO? {
        encodeAndCall(config) { json in
            json.withCString { configExt.pointee.save_general_config_json?(handle, $0) }
        }
    }

    public func searchModules(query: String) -> [ModuleDescriptorDTO] {
        query.withCString { queryPtr in
            decodeJSON(configExt.pointee.search_modules_json?(handle, queryPtr), as: [ModuleDescriptorDTO].self) ?? []
        }
    }

    public func readPluginConfig(id: String) -> (path: String, config: [String: Any])? {
        let envelope = id.withCString { idPtr in
            decodeJSON(configExt.pointee.plugin_config_read_json?(handle, idPtr), as: PluginConfigEnvelopeDTO.self)
        }
        guard let envelope, envelope.ok else { return nil }
        guard let data = envelope.config.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (envelope.path, [:])
        }
        return (envelope.path, dict)
    }

    @discardableResult
    public func writePluginConfig(id: String, config: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(config),
              let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        let envelope = id.withCString { idPtr in
            json.withCString { jsonPtr in
                decodeJSON(configExt.pointee.plugin_config_write_json?(handle, idPtr, jsonPtr), as: PluginConfigEnvelopeDTO.self)
            }
        }
        return envelope?.ok ?? false
    }

    // MARK: - Super Key (`maitils.core.superkey/1`)

    public func handleSuperKeyEvent(_ kind: SuperKeyEventKind, timestampMs: UInt64) -> SuperKeyAction {
        let raw = superkeyExt.pointee.handle_key?(handle, kind.rawValue, timestampMs)
            ?? MaitilsSuperKeyAction(kind: 0, modifier_mask: 0, tap_key_code: 0)
        return SuperKeyAction(raw: raw)
    }

    public func resetSuperKeyState() {
        superkeyExt.pointee.reset_state?(handle)
    }

    public func saveSuperKeyConfig(_ config: SuperKeyConfigDTO) -> OperationResultDTO? {
        encodeAndCall(config) { json in
            json.withCString { superkeyExt.pointee.save_config_json?(handle, $0) }
        }
    }

    public func resetSuperKeyDefaults() -> OperationResultDTO? {
        decodeJSON(superkeyExt.pointee.reset_defaults?(handle), as: OperationResultDTO.self)
    }

    // MARK: - Clipboard (`maitils.core.clipboard/1`)

    public func saveClipboardConfig(_ config: ClipboardConfigDTO) -> OperationResultDTO? {
        encodeAndCall(config) { json in
            json.withCString { clipboardExt.pointee.save_config_json?(handle, $0) }
        }
    }

    public func resetClipboardDefaults() -> OperationResultDTO? {
        decodeJSON(clipboardExt.pointee.reset_defaults?(handle), as: OperationResultDTO.self)
    }

    public func recordClipboardText(text: String, sourceApp: String?, nowMs: UInt64) -> ClipboardRecordResultDTO? {
        text.withCString { textPtr in
            if let sourceApp {
                return sourceApp.withCString { srcPtr in
                    decodeJSON(clipboardExt.pointee.record_text?(handle, textPtr, srcPtr, nowMs), as: ClipboardRecordResultDTO.self)
                }
            }
            return decodeJSON(clipboardExt.pointee.record_text?(handle, textPtr, nil, nowMs), as: ClipboardRecordResultDTO.self)
        }
    }

    public func recordClipboardFiles(paths: [String], sourceApp: String?, nowMs: UInt64) -> ClipboardRecordResultDTO? {
        let pathsJSON = encodeStringArray(paths)
        return pathsJSON.withCString { pathsPtr in
            if let sourceApp {
                return sourceApp.withCString { srcPtr in
                    decodeJSON(clipboardExt.pointee.record_files_json?(handle, pathsPtr, srcPtr, nowMs), as: ClipboardRecordResultDTO.self)
                }
            }
            return decodeJSON(clipboardExt.pointee.record_files_json?(handle, pathsPtr, nil, nowMs), as: ClipboardRecordResultDTO.self)
        }
    }

    public func recordClipboardImage(
        data: Data,
        mime: String,
        ext: String,
        sourceApp: String?,
        nowMs: UInt64
    ) -> ClipboardRecordResultDTO? {
        data.withUnsafeBytes { rawBuffer in
            let bytePtr = rawBuffer.bindMemory(to: UInt8.self).baseAddress
            return mime.withCString { mimePtr in
                ext.withCString { extPtr in
                    if let sourceApp {
                        return sourceApp.withCString { srcPtr in
                            decodeJSON(
                                clipboardExt.pointee.record_image?(handle, bytePtr, data.count, mimePtr, extPtr, srcPtr, nowMs),
                                as: ClipboardRecordResultDTO.self
                            )
                        }
                    }
                    return decodeJSON(
                        clipboardExt.pointee.record_image?(handle, bytePtr, data.count, mimePtr, extPtr, nil, nowMs),
                        as: ClipboardRecordResultDTO.self
                    )
                }
            }
        }
    }

    public func searchClipboard(query: String) -> [ClipboardEntryViewDTO] {
        query.withCString { queryPtr in
            decodeJSON(clipboardExt.pointee.search_json?(handle, queryPtr), as: [ClipboardEntryViewDTO].self) ?? []
        }
    }

    public func fifoPasteNext() -> ClipboardActionDTO? {
        decodeJSON(clipboardExt.pointee.fifo_next_json?(handle), as: ClipboardActionDTO.self)
    }

    public func clearClipboardFIFO() -> ClipboardStatusDTO? {
        decodeJSON(clipboardExt.pointee.clear_fifo?(handle), as: ClipboardStatusDTO.self)
    }

    public func moveClipboardEntry(sourceID: UInt64, targetID: UInt64) -> ClipboardReorderResultDTO? {
        decodeJSON(clipboardExt.pointee.move_entry?(handle, sourceID, targetID), as: ClipboardReorderResultDTO.self)
    }

    public func setClipboardCustomOrder(ids: [UInt64]) -> ClipboardReorderResultDTO? {
        guard let data = try? encoder.encode(ids),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json.withCString { ptr in
            decodeJSON(clipboardExt.pointee.set_custom_order_json?(handle, ptr), as: ClipboardReorderResultDTO.self)
        }
    }

    public func getClipboardEntry(id: UInt64) -> ClipboardActionDTO? {
        decodeJSON(clipboardExt.pointee.get_entry_json?(handle, id), as: ClipboardActionDTO.self)
    }

    public func updateClipboardEntryText(id: UInt64, text: String) -> ClipboardReorderResultDTO? {
        text.withCString { ptr in
            decodeJSON(clipboardExt.pointee.update_text?(handle, id, ptr), as: ClipboardReorderResultDTO.self)
        }
    }

    public func toggleClipboardPin(id: UInt64) -> ClipboardStatusDTO? {
        decodeJSON(clipboardExt.pointee.toggle_pin?(handle, id), as: ClipboardStatusDTO.self)
    }

    public func deleteClipboardEntry(id: UInt64) -> ClipboardStatusDTO? {
        decodeJSON(clipboardExt.pointee.delete_entry?(handle, id), as: ClipboardStatusDTO.self)
    }

    public func clearClipboardHistory(keepPinned: Bool) -> ClipboardStatusDTO? {
        decodeJSON(clipboardExt.pointee.clear_history?(handle, keepPinned), as: ClipboardStatusDTO.self)
    }

    public func flushClipboard() {
        clipboardExt.pointee.flush?(handle)
    }

    // MARK: - Plugins (`maitils.core.plugins/1`)

    public func listQuarantinedPlugins() -> [QuarantinedPluginDTO] {
        decodeJSON(pluginsExt.pointee.quarantined_json?(handle), as: [QuarantinedPluginDTO].self) ?? []
    }

    @discardableResult
    public func beginPluginCrashGuard(id: String, phase: String) -> Bool {
        let res = id.withCString { idPtr in
            phase.withCString { phasePtr in
                decodeJSON(
                    pluginsExt.pointee.crash_guard_begin_json?(handle, idPtr, phasePtr),
                    as: NativePluginCallResultDTO.self
                )
            }
        }
        return res?.ok ?? false
    }

    @discardableResult
    public func endPluginCrashGuard(id: String) -> Bool {
        let res = id.withCString { idPtr in
            decodeJSON(
                pluginsExt.pointee.crash_guard_end_json?(handle, idPtr),
                as: NativePluginCallResultDTO.self
            )
        }
        return res?.ok ?? false
    }

    @discardableResult
    public func clearPluginQuarantine(id: String) -> Bool {
        let res = id.withCString { idPtr in
            decodeJSON(
                pluginsExt.pointee.clear_quarantine_json?(handle, idPtr),
                as: NativePluginCallResultDTO.self
            )
        }
        return res?.ok ?? false
    }

    /// Registers the host shell's supported declarative UI/effect capability IDs with Rust core (`M-04`).
    @discardableResult
    public func setSupportedUIKinds(_ kinds: [String]) -> Bool {
        guard Int(pluginsExt.pointee.struct_size) >= MemoryLayout<MaitilsCorePluginsV1>.size,
              let setter = pluginsExt.pointee.set_supported_ui_kinds_json,
              let data = try? JSONEncoder().encode(kinds),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return json.withCString { jsonPtr in
            setter(handle, jsonPtr)
        }
    }

    public func listInstalledPlugins() -> [InstalledPluginDTO] {
        decodeJSON(pluginsExt.pointee.list_installed_json?(handle), as: [InstalledPluginDTO].self) ?? []
    }

    public func installPluginArchive(
        id: String,
        archivePath: String,
        expectedSHA256: String
    ) -> PluginOperationResultDTO? {
        id.withCString { idPtr in
            archivePath.withCString { archivePtr in
                expectedSHA256.withCString { shaPtr in
                    decodeJSON(
                        pluginsExt.pointee.install_archive_json?(handle, idPtr, archivePtr, shaPtr),
                        as: PluginOperationResultDTO.self
                    )
                }
            }
        }
    }

    public func uninstallPlugin(id: String) -> PluginOperationResultDTO? {
        id.withCString { idPtr in
            decodeJSON(pluginsExt.pointee.uninstall_json?(handle, idPtr), as: PluginOperationResultDTO.self)
        }
    }

    public func loadNativePlugin(id: String) -> NativePluginCallResultDTO? {
        id.withCString { idPtr in
            decodeJSON(pluginsExt.pointee.load_json?(handle, idPtr), as: NativePluginCallResultDTO.self)
        }
    }

    public func unloadNativePlugin(id: String) -> NativePluginCallResultDTO? {
        id.withCString { idPtr in
            decodeJSON(pluginsExt.pointee.unload_json?(handle, idPtr), as: NativePluginCallResultDTO.self)
        }
    }

    public func renderPluginUI(id: String, contextJSON: String) -> Result<PluginUiPageDTO, PluginBridgeError> {
        let envelope = id.withCString { idPtr in
            contextJSON.withCString { ctxPtr in
                decodeJSON(
                    pluginsExt.pointee.render_ui_json?(handle, idPtr, ctxPtr),
                    as: NativePluginCallResultDTO.self
                )
            }
        }
        guard let envelope else {
            return .failure(PluginBridgeError("Failed to invoke native plugin render_ui"))
        }
        guard envelope.ok, let payload = envelope.payload, let data = payload.data(using: .utf8) else {
            return .failure(PluginBridgeError(envelope.error ?? "Plugin returned no UI payload"))
        }
        do {
            return .success(try decoder.decode(PluginUiPageDTO.self, from: data))
        } catch {
            return .failure(PluginBridgeError("Failed to decode plugin UI JSON: \(error.localizedDescription)"))
        }
    }

    public func handlePluginEvent(
        id: String,
        contextJSON: String,
        event: PluginUiEventDTO
    ) -> Result<[PluginHostEffectDTO], PluginBridgeError> {
        guard let eventData = try? encoder.encode(event),
              let eventJSON = String(data: eventData, encoding: .utf8) else {
            return .failure(PluginBridgeError("Failed to encode plugin UI event"))
        }
        return handlePluginEventJSON(id: id, contextJSON: contextJSON, eventJSON: eventJSON)
    }

    public func handlePluginEventJSON(
        id: String,
        contextJSON: String,
        eventJSON: String
    ) -> Result<[PluginHostEffectDTO], PluginBridgeError> {
        let envelope = id.withCString { idPtr in
            contextJSON.withCString { ctxPtr in
                eventJSON.withCString { evPtr in
                    decodeJSON(
                        pluginsExt.pointee.handle_event_json?(handle, idPtr, ctxPtr, evPtr),
                        as: NativePluginCallResultDTO.self
                    )
                }
            }
        }
        guard let envelope else {
            return .failure(PluginBridgeError("Failed to invoke native plugin handle_event"))
        }
        guard envelope.ok, let payload = envelope.payload, let data = payload.data(using: .utf8) else {
            return .failure(PluginBridgeError(envelope.error ?? "Plugin returned no event payload"))
        }
        do {
            let response = try decoder.decode(PluginActionResponseDTO.self, from: data)
            return .success(response.effects)
        } catch {
            return .failure(PluginBridgeError("Failed to decode plugin response JSON: \(error.localizedDescription)"))
        }
    }

    // MARK: - Stateless Workspace & Automation Vtable Helpers

    private static func getWorkspaceExt<R>(_ body: (UnsafePointer<MaitilsCoreWorkspaceV1>) -> R) -> R? {
        staticExtLock.lock()
        let cached = sharedWorkspaceExt
        staticExtLock.unlock()
        if let cached { return body(cached) }
        return withStatelessRuntime { rt in
            guard let ext: UnsafePointer<MaitilsCoreWorkspaceV1> = queryExt(rt, capID: MAITILS_CAP_CORE_WORKSPACE_V1) else {
                return nil
            }
            return body(ext)
        } ?? nil
    }

    private static func getAutomationExt<R>(_ body: (UnsafePointer<MaitilsCoreAutomationV1>) -> R) -> R? {
        staticExtLock.lock()
        let cached = sharedAutomationExt
        staticExtLock.unlock()
        if let cached { return body(cached) }
        return withStatelessRuntime { rt in
            guard let ext: UnsafePointer<MaitilsCoreAutomationV1> = queryExt(rt, capID: MAITILS_CAP_CORE_AUTOMATION_V1) else {
                return nil
            }
            return body(ext)
        } ?? nil
    }

    public static func sanitizeWorkspaceID(_ raw: String) -> String? {
        struct Envelope: Decodable { let id: String? }
        return getWorkspaceExt { ext in
            raw.withCString { ptr in
                guard let resPtr = ext.pointee.sanitize_id?(ptr) else { return nil }
                defer { maitils_string_free(resPtr) }
                guard let data = String(cString: resPtr).data(using: .utf8),
                      let env = try? JSONDecoder().decode(Envelope.self, from: data) else {
                    return nil
                }
                return env.id
            }
        } ?? nil
    }

    public static func parseWorkspaceTOML(_ raw: String, fallbackID: String) -> Result<WorkspaceProfileDTO, Error> {
        struct Envelope: Decodable {
            let ok: Bool
            let profile: WorkspaceProfileDTO?
            let error: String?
        }
        return getWorkspaceExt { ext in
            raw.withCString { tomlPtr in
                fallbackID.withCString { fallbackPtr in
                    guard let resPtr = ext.pointee.parse_toml_json?(tomlPtr, fallbackPtr) else {
                        return .failure(Self.bridgeError("Rust workspace TOML parser returned null."))
                    }
                    defer { maitils_string_free(resPtr) }
                    guard let data = String(cString: resPtr).data(using: .utf8),
                          let env = try? JSONDecoder().decode(Envelope.self, from: data) else {
                        return .failure(Self.bridgeError("Failed to decode workspace TOML response."))
                    }
                    if env.ok, let profile = env.profile {
                        return .success(profile)
                    }
                    return .failure(Self.bridgeError(env.error ?? "Invalid workspace TOML."))
                }
            }
        } ?? .failure(Self.bridgeError("Workspace extension unavailable."))
    }

    public static func serializeWorkspaceTOML(_ profile: WorkspaceProfileDTO) -> Result<String, Error> {
        struct Envelope: Decodable {
            let ok: Bool
            let toml: String?
            let error: String?
        }
        guard let encoded = try? JSONEncoder().encode(profile),
              let json = String(data: encoded, encoding: .utf8) else {
            return .failure(Self.bridgeError("Failed to encode workspace profile JSON."))
        }
        return getWorkspaceExt { ext in
            json.withCString { jsonPtr in
                guard let resPtr = ext.pointee.serialize_toml_json?(jsonPtr) else {
                    return .failure(Self.bridgeError("Rust workspace TOML serializer returned null."))
                }
                defer { maitils_string_free(resPtr) }
                guard let data = String(cString: resPtr).data(using: .utf8),
                      let env = try? JSONDecoder().decode(Envelope.self, from: data) else {
                    return .failure(Self.bridgeError("Failed to decode workspace serialize response."))
                }
                if env.ok, let toml = env.toml {
                    return .success(toml)
                }
                return .failure(Self.bridgeError(env.error ?? "Failed to serialize workspace TOML."))
            }
        } ?? .failure(Self.bridgeError("Workspace extension unavailable."))
    }

    public static func evaluateAutomation(
        config: AutomationConfigDTO,
        event: AutomationEventDTO,
        context: AutomationContextDTO
    ) -> [AutomationPlanDTO] {
        let enc = JSONEncoder()
        let dec = JSONDecoder()
        guard let cfgData = try? enc.encode(config),
              let evData = try? enc.encode(event),
              let ctxData = try? enc.encode(context),
              let cfgStr = String(data: cfgData, encoding: .utf8),
              let evStr = String(data: evData, encoding: .utf8),
              let ctxStr = String(data: ctxData, encoding: .utf8) else {
            return []
        }
        return getAutomationExt { ext in
            cfgStr.withCString { cfgPtr in
                evStr.withCString { evPtr in
                    ctxStr.withCString { ctxPtr in
                        guard let resPtr = ext.pointee.evaluate_json?(cfgPtr, evPtr, ctxPtr) else {
                            return []
                        }
                        defer { maitils_string_free(resPtr) }
                        guard let data = String(cString: resPtr).data(using: .utf8) else {
                            return []
                        }
                        return (try? dec.decode([AutomationPlanDTO].self, from: data)) ?? []
                    }
                }
            }
        } ?? []
    }

    public static func migrateLegacyAutomationConfig(configDir: String) -> AutomationConfigDTO? {
        getAutomationExt { ext in
            configDir.withCString { dirPtr in
                guard let resPtr = ext.pointee.migrate_legacy_json?(dirPtr) else {
                    return nil
                }
                defer { maitils_string_free(resPtr) }
                let raw = String(cString: resPtr)
                guard !raw.isEmpty, let data = raw.data(using: .utf8) else {
                    return nil
                }
                return try? JSONDecoder().decode(AutomationConfigDTO.self, from: data)
            }
        } ?? nil
    }

    private static func bridgeError(_ message: String) -> NSError {
        NSError(
            domain: "MaitilsWorkspaceFFI",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func encodeAndCall<T: Encodable>(
        _ value: T,
        _ body: (String) -> UnsafeMutablePointer<CChar>?
    ) -> OperationResultDTO? {
        guard let data = try? encoder.encode(value),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return decodeJSON(body(json), as: OperationResultDTO.self)
    }

    private func encodeStringArray(_ items: [String]) -> String {
        guard let data = try? encoder.encode(items),
              let string = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return string
    }

    private func decodeJSON<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?, as type: T.Type) -> T? {
        guard let ptr else { return nil }
        defer { maitils_string_free(ptr) }
        let string = String(cString: ptr)
        guard let data = string.data(using: .utf8) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }
}
