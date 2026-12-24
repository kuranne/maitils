import AppKit
import Combine
import Foundation
import IOKit.pwr_mgt
import MaitilsBridge
import SwiftUI

/// Host OS capability adapter attached to a loaded pure-Rust plugin.
///
/// Only instantiated while the corresponding plugin bundle is installed and loaded.
@MainActor
protocol HostPluginCapability: AnyObject {
    var id: String { get }
    var isEnabled: Bool { get set }
    var needsAttention: Bool { get }
    var stateChangedPublisher: AnyPublisher<Void, Never> { get }

    /// Serializes live status and config state for the pure-Rust plugin's `render_ui`.
    func contextJSON() -> String

    /// Applies declarative `HostEffect` values emitted by the pure-Rust plugin's `handle_event`.
    func applyEffects(_ effects: [PluginHostEffectDTO])

    /// Optional section contributed to the host's `Shortcuts` tab.
    func makeShortcutsSectionView() -> AnyView?

    /// Optional quick action button contributed to the host's unified toolbar.
    func makeToolbarActionView() -> AnyView?

    /// Dispatches an external TOML reload from the host's shared `ConfigFileWatcher`.
    func applyExternalReload(_ result: OperationResultDTO)

    /// Refreshes cached OS permission state (for example, Accessibility).
    func refreshPermissionStatus()

    /// Stops all listeners, timers, event taps, and subprocesses before unload or quit.
    func shutdown()
}

private func encodeContextDict(_ dict: [String: Any]) -> String {
    guard JSONSerialization.isValidJSONObject(dict),
          let data = try? JSONSerialization.data(withJSONObject: dict),
          let string = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return string
}

/// Host capability backing the pure-Rust `music-action` plugin.
@MainActor
final class MusicActionCapability: HostPluginCapability {
    let id = "music-action"
    private let controller: MuactlnController
    private let subject = PassthroughSubject<Void, Never>()
    private var cancellable: AnyCancellable?

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    init(runtime: RustRuntime) {
        self.controller = MuactlnController(
            runtime: runtime,
            autoStartStream: true,
            watchConfigFiles: false
        )
        cancellable = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subject.send() }
    }

    func contextJSON() -> String {
        var dict: [String: Any] = [
            "enabled": controller.isEnabled,
            "is_playing_now": controller.isPlayingNow,
            "current_source_label": controller.currentSourceLabel,
            "is_stream_running": controller.isStreamRunning,
            "required_running_apps": controller.requiredRunningApps,
            "active_watched_apps": controller.activeWatchedApps,
            "last_action_note": controller.lastActionNote,
            "play_url": controller.playURL,
            "pause_url": controller.pauseURL,
            "play_delay": controller.playDelay,
            "pause_delay": controller.pauseDelay,
            "app_whitelist": controller.appWhitelist,
            "website_whitelist": controller.websiteWhitelist,
            "config_path": controller.muactlnConfigPath,
        ]
        if let err = controller.lastConfigError {
            dict["last_config_error"] = err
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)): controller.isEnabled = v
                case ("play_url", .string(let v)):
                    controller.playURL = v
                    controller.commitPendingEditsImmediately()
                case ("pause_url", .string(let v)):
                    controller.pauseURL = v
                    controller.commitPendingEditsImmediately()
                case ("play_delay", .double(let v)):
                    controller.playDelay = v
                    controller.commitPendingEditsImmediately()
                case ("play_delay", .int(let v)):
                    controller.playDelay = Double(v)
                    controller.commitPendingEditsImmediately()
                case ("pause_delay", .double(let v)):
                    controller.pauseDelay = v
                    controller.commitPendingEditsImmediately()
                case ("pause_delay", .int(let v)):
                    controller.pauseDelay = Double(v)
                    controller.commitPendingEditsImmediately()
                default: break
                }
            case .listAdd(let key, let value):
                switch key {
                case "required_running_apps": controller.addRequiredRunningApp(value)
                case "app_whitelist": controller.addApp(value)
                case "website_whitelist": controller.addWebsite(value)
                default: break
                }
            case .listRemove(let key, let value):
                switch key {
                case "required_running_apps": controller.removeRequiredRunningApp(value)
                case "app_whitelist": controller.removeApp(value)
                case "website_whitelist": controller.removeWebsite(value)
                default: break
                }
            case .capabilityAction(let action):
                switch action {
                case "test_play": controller.applyNow(play: true)
                case "test_pause": controller.applyNow(play: false)
                case "pick_watch_app": controller.pickAppForWatchList()
                case "pick_whitelist_app": controller.pickAppForWhitelist()
                case "reveal_config": controller.revealMuactlnConfigInFinder()
                case "open_config": controller.openMuactlnConfigFile()
                default: break
                }
            case .resetDefaults:
                controller.resetDefaults()
            case .showOverlayList, .openUrl, .openPath, .revealPath, .keepAwake:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? { nil }
    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshStatus()
    }

    func shutdown() {
        controller.shutdown()
    }
}

/// Host capability backing the pure-Rust `superkey` plugin.
@MainActor
final class SuperKeyCapability: HostPluginCapability {
    let id = "superkey"
    private let controller: SuperKeyController
    private let openPluginPage: @MainActor (String) -> Void
    private let subject = PassthroughSubject<Void, Never>()
    private var cancellable: AnyCancellable?

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool {
        controller.isEnabled && !controller.hasAccessibilityPermission
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    init(runtime: RustRuntime, openPluginPage: @escaping @MainActor (String) -> Void) {
        self.controller = SuperKeyController(runtime: runtime)
        self.openPluginPage = openPluginPage
        cancellable = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subject.send() }
    }

    func contextJSON() -> String {
        var dict: [String: Any] = [
            "enabled": controller.isEnabled,
            "status_badge_text": controller.statusBadgeText,
            "has_accessibility": controller.hasAccessibilityPermission,
            "last_event_note": controller.lastEventNote,
            "trigger_key": controller.triggerKey,
            "include_shift": controller.includeShift,
            "tap_action": controller.tapAction,
            "tap_timeout_ms": controller.tapTimeoutMs,
            "config_path": controller.configPath,
        ]
        if let err = controller.lastConfigError {
            dict["last_config_error"] = err
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)): controller.isEnabled = v
                case ("include_shift", .bool(let v)): controller.includeShift = v
                case ("trigger_key", .string(let v)): controller.triggerKey = v
                case ("tap_action", .string(let v)): controller.tapAction = v
                case ("tap_timeout_ms", .int(let v)):
                    controller.tapTimeoutMs = v
                    controller.commitPendingEditsImmediately()
                default: break
                }
            case .capabilityAction(let action):
                switch action {
                case "request_accessibility": controller.requestAccessibilityPermission()
                case "open_accessibility_settings": controller.openAccessibilitySettings()
                case "reveal_config": controller.revealConfigInFinder()
                case "open_config": controller.openConfigFile()
                default: break
                }
            case .resetDefaults:
                controller.resetDefaults()
            case .listAdd, .listRemove, .showOverlayList, .openUrl, .openPath, .revealPath, .keepAwake:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(
            SuperKeyShortcutsSection(
                controller: controller,
                onEdit: { [weak self] in self?.openPluginPage("superkey") }
            )
        )
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshPermissionStatus()
    }

    func shutdown() {
        controller.shutdown()
    }
}

/// Host capability backing the pure-Rust `clipboard` plugin.
@MainActor
final class ClipboardCapability: HostPluginCapability {
    let id = "clipboard"
    private let controller: ClipboardController
    private let popup: ClipboardPopupController
    private let subject = PassthroughSubject<Void, Never>()
    private var cancellable: AnyCancellable?

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool {
        controller.isEnabled && !controller.hasAccessibilityPermission
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    init(runtime: RustRuntime) {
        let clip = ClipboardController(runtime: runtime)
        self.controller = clip
        self.popup = ClipboardPopupController(clipboard: clip)
        cancellable = clip.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subject.send() }
    }

    func contextJSON() -> String {
        var dict: [String: Any] = [
            "enabled": controller.isEnabled,
            "has_accessibility": controller.hasAccessibilityPermission,
            "sequential_mode": controller.sequentialMode,
            "fifo_count": controller.fifoCount,
            "item_count": controller.itemCount,
            "persist_history": controller.persistHistory,
            "store_images": controller.storeImages,
            "max_image_mb": controller.maxImageMB,
            "max_history": controller.maxHistory,
            "max_text_kb": controller.maxTextKB,
            "poll_interval_ms": controller.pollIntervalMs,
            "ignored_apps": controller.ignoredApps,
            "config_path": controller.configPath,
        ]
        if let err = controller.lastConfigError {
            dict["last_config_error"] = err
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)): controller.isEnabled = v
                case ("persist_history", .bool(let v)): controller.persistHistory = v
                case ("store_images", .bool(let v)): controller.storeImages = v
                case ("sequential_mode", .string(let v)): controller.sequentialMode = v
                case ("max_image_mb", .int(let v)):
                    controller.maxImageMB = v
                    controller.commitPendingEditsImmediately()
                case ("max_history", .int(let v)):
                    controller.maxHistory = v
                    controller.commitPendingEditsImmediately()
                case ("max_text_kb", .int(let v)):
                    controller.maxTextKB = v
                    controller.commitPendingEditsImmediately()
                case ("poll_interval_ms", .int(let v)):
                    controller.pollIntervalMs = v
                    controller.commitPendingEditsImmediately()
                default: break
                }
            case .listAdd(let key, let value):
                if key == "ignored_apps" {
                    controller.addIgnoredApp(value)
                }
            case .listRemove(let key, let value):
                if key == "ignored_apps" {
                    controller.removeIgnoredApp(value)
                }
            case .capabilityAction(let action):
                switch action {
                case "request_accessibility": controller.requestAccessibilityPermission()
                case "open_accessibility_settings": controller.openAccessibilitySettings()
                case "open_popup": popup.show(preferExternalApp: true)
                case "paste_next": controller.pasteNextFIFO()
                case "clear_fifo": controller.clearFIFO()
                case "clear_history": controller.clearHistory(keepPinned: true)
                case "reveal_config": controller.revealConfigInFinder()
                case "open_config": controller.openConfigFile()
                default: break
                }
            case .resetDefaults:
                controller.resetDefaults()
            case .showOverlayList, .openUrl, .openPath, .revealPath, .keepAwake:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(ClipboardShortcutsSection(controller: controller))
    }

    func makeToolbarActionView() -> AnyView? {
        AnyView(
            Button { [weak self] in
                self?.popup.toggle(preferExternalApp: true)
            } label: {
                Label("Clipboard History", systemImage: "doc.on.clipboard")
            }
            .help("Open Clipboard History")
        )
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshPermissionStatus()
    }

    func shutdown() {
        popup.hide()
        controller.shutdown()
    }
}

/// Manages a single native macOS `IOPMAssertion` with optional auto-expiry timer (zero polling).
@MainActor
final class KeepAwakeService {
    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var expiryTimer: DispatchSourceTimer?
    private var expiryDate: Date?
    private let onStateChange: @MainActor () -> Void

    init(onStateChange: @escaping @MainActor () -> Void) {
        self.onStateChange = onStateChange
    }

    var isActive: Bool { hasAssertion }

    var statusSummary: String {
        guard hasAssertion else { return "Inactive" }
        guard let expiryDate else { return "Active · Indefinite" }
        let remaining = max(0, expiryDate.timeIntervalSinceNow)
        let minutes = Int(ceil(remaining / 60.0))
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return mins > 0 ? "Active · \(hours)h \(mins)m left" : "Active · \(hours)h left"
        }
        return "Active · \(max(1, minutes)) min left"
    }

    func update(active: Bool, minutes: Int?, allowDisplaySleep: Bool) {
        release()
        guard active else {
            onStateChange()
            return
        }

        let assertionType = (allowDisplaySleep ? kIOPMAssertionTypePreventUserIdleSystemSleep : kIOPMAssertionTypePreventUserIdleDisplaySleep) as CFString
        let reason = "Maitils Keep Awake" as CFString
        var createdID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            assertionType,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &createdID
        )
        guard status == kIOReturnSuccess else {
            onStateChange()
            return
        }

        assertionID = createdID
        hasAssertion = true

        if let minutes, minutes > 0 {
            expiryDate = Date().addingTimeInterval(Double(minutes) * 60.0)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .seconds(minutes * 60))
            timer.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    self?.release()
                    self?.onStateChange()
                }
            }
            timer.resume()
            expiryTimer = timer
        } else {
            expiryDate = nil
        }

        onStateChange()
    }

    func release() {
        expiryTimer?.cancel()
        expiryTimer = nil
        expiryDate = nil
        if hasAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            hasAssertion = false
        }
    }
}

/// Generic capability for pure-Rust plugins backed by TOML storage, `UiOverlayList`, URL/path actions, and `KeepAwakeService`.
@MainActor
final class GenericPureRustCapability: HostPluginCapability {
    let id: String
    private let runtime: RustRuntime
    private let onDispatchEvent: @MainActor (PluginUiEventDTO) -> Void
    private var configPath: String = ""
    private var enabled: Bool = false
    private var values: [String: Any] = [:]
    private let overlayController = OverlayListController()
    private var keepAwakeService: KeepAwakeService!
    private let subject = PassthroughSubject<Void, Never>()

    var isEnabled: Bool {
        get { id == "keep-awake" ? keepAwakeService.isActive : enabled }
        set {
            enabled = newValue
            if id == "keep-awake" {
                let mins = (values["duration_minutes"] as? Int) ?? 0
                let allowDisplay = (values["allow_display_sleep"] as? Bool) ?? true
                keepAwakeService.update(active: newValue, minutes: mins > 0 ? mins : nil, allowDisplaySleep: allowDisplay)
            }
            persistConfig()
            subject.send()
        }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    init(
        id: String,
        runtime: RustRuntime,
        onDispatchEvent: @escaping @MainActor (PluginUiEventDTO) -> Void
    ) {
        self.id = id
        self.runtime = runtime
        self.onDispatchEvent = onDispatchEvent
        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                self.enabled = persistedEnabled
            }
        }
        self.keepAwakeService = KeepAwakeService { [weak self] in
            guard let self else { return }
            if !self.keepAwakeService.isActive && self.id == "keep-awake" {
                self.enabled = false
                self.persistConfig()
            }
            self.subject.send()
        }
    }

    func contextJSON() -> String {
        var dict = values
        dict["enabled"] = enabled
        dict["config_path"] = configPath
        if id == "keep-awake" {
            dict["keep_awake_active"] = keepAwakeService.isActive
            dict["keep_awake_status"] = keepAwakeService.statusSummary
        }
        return encodeContextDict(dict)
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        var dirty = false
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch value {
                case .bool(let v):
                    if key == "enabled" { enabled = v } else { values[key] = v }
                case .int(let v): values[key] = v
                case .double(let v): values[key] = v
                case .string(let v): values[key] = v
                case .null: values.removeValue(forKey: key)
                }
                dirty = true
            case .listAdd(let key, let value):
                var list = values[key] as? [String] ?? []
                if !list.contains(value) { list.append(value) }
                values[key] = list
                dirty = true
            case .listRemove(let key, let value):
                var list = values[key] as? [String] ?? []
                list.removeAll { $0 == value }
                values[key] = list
                dirty = true
            case .showOverlayList(let list):
                overlayController.show(list: list) { [weak self] itemID in
                    Task { @MainActor [weak self] in
                        self?.onDispatchEvent(.selectOverlayItem(id: itemID))
                    }
                }
            case .openUrl(let rawURL):
                if let url = URL(string: rawURL) {
                    NSWorkspace.shared.open(url)
                }
            case .openPath(let path):
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            case .revealPath(let path):
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            case .keepAwake(let active, let minutes, let allowDisplaySleep):
                keepAwakeService.update(active: active, minutes: minutes, allowDisplaySleep: allowDisplaySleep)
            case .resetDefaults:
                values.removeAll()
                enabled = false
                dirty = true
            case .capabilityAction:
                break
            }
        }
        if dirty {
            persistConfig()
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? { nil }

    func makeToolbarActionView() -> AnyView? {
        guard id == "keep-awake" else { return nil }
        return AnyView(
            Button { [weak self] in
                guard let self else { return }
                self.onDispatchEvent(.triggerAction(id: "open_quick_picker"))
            } label: {
                Label(
                    "Keep Awake",
                    systemImage: keepAwakeService.isActive ? "cup.and.saucer.fill" : "cup.and.saucer"
                )
            }
            .help("Keep Awake Duration")
        )
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                enabled = persistedEnabled
            }
            subject.send()
        }
    }

    func refreshPermissionStatus() {}

    func shutdown() {
        overlayController.hide()
        keepAwakeService.release()
    }

    private func persistConfig() {
        var toSave = values
        toSave["enabled"] = enabled
        runtime.writePluginConfig(id: id, config: toSave)
    }
}

/// Summary section contributed to the host `Shortcuts` tab when `superkey` is installed.
private struct SuperKeyShortcutsSection: View {
    @ObservedObject var controller: SuperKeyController
    let onEdit: () -> Void

    private var triggerDisplayName: String {
        switch controller.triggerKey {
        case "right_option": return "Right Option"
        case "right_command": return "Right Command"
        case "right_control": return "Right Control"
        case "left_control": return "Left Control"
        case "caps_lock": return "Caps Lock"
        default: return controller.triggerKey
        }
    }

    private var tapActionName: String {
        switch controller.tapAction {
        case "escape": return "Escape"
        case "caps_lock": return "Caps Lock"
        default: return "None"
        }
    }

    var body: some View {
        Section("Key Mapping") {
            SettingsCompactDetailRows(
                title: "Trigger & Chord",
                value: "\(triggerDisplayName) → \(controller.includeShift ? "⌃ ⌥ ⇧ ⌘" : "⌃ ⌥ ⌘")",
                caption: "Quick tap: \(tapActionName) (\(controller.tapTimeoutMs) ms)",
                primaryButtonTitle: "Edit…",
                onPrimaryAction: onEdit
            )
        }
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab when `clipboard` is installed.
private struct ClipboardShortcutsSection: View {
    @ObservedObject var controller: ClipboardController

    private var sequentialGroupEnabled: Binding<Bool> {
        Binding(
            get: { controller.fifoPasteHotkey.enabled || controller.fifoClearHotkey.enabled },
            set: { newValue in
                controller.fifoPasteHotkey.enabled = newValue
                controller.fifoClearHotkey.enabled = newValue
            }
        )
    }

    var body: some View {
        Section {
            ShortcutDisclosureGroup(title: "History & Popup") {
                ShortcutRecorderRow(
                    title: "History Popup",
                    infoText: "Opens the non-activating clipboard popup. Hold ⌘ inside the popup to drag, press ⌘↑↓, or click items to reorder. Press ⌘M to toggle FIFO/LIFO.",
                    binding: $controller.popupHotkey
                )
            }

            ShortcutDisclosureGroup(
                title: "Sequential Paste",
                groupToggle: sequentialGroupEnabled
            ) {
                ShortcutRecorderRow(
                    title: "Paste Next Item",
                    infoText: "Pastes the next queued item in FIFO or LIFO order. When Super Key uses Right Option (⌥), use Left Option (⌥) or re-record with Super Key.",
                    binding: $controller.fifoPasteHotkey
                )

                ShortcutRecorderRow(
                    title: "Clear Queue",
                    infoText: "Clears pending sequential paste badges without deleting saved clipboard history.",
                    binding: $controller.fifoClearHotkey
                )
            }

            if let error = controller.hotkeyRegistrationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Reset Clipboard shortcuts to their default bindings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") {
                    controller.popupHotkey = .popupDefault
                    controller.fifoPasteHotkey = .fifoPasteDefault
                    controller.fifoClearHotkey = .fifoClearDefault
                }
                .controlSize(.small)
            }
        } header: {
            SettingsSectionHeader(
                title: "Clipboard",
                infoText: "Click any keycap and press a new key combination. Press Esc to cancel."
            )
        }
    }
}
