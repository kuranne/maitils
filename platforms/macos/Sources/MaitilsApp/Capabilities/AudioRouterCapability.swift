import AppKit
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Process-wide weak registry allowing `AppIntents` to invoke the live `AudioRouterCapability`.
@MainActor
final class AudioRouterRegistry {
    static let shared = AudioRouterRegistry()
    weak var active: AudioRouterCapability?
    private init() {}
}

/// Native macOS host capability powering the pure-Rust `Audio Router` plugin (`kuranne/audio-router`).
///
/// Features:
/// - Event-driven CoreAudio HAL monitoring (zero polling; stopped immediately on disable/unload/quit).
/// - Priority-based Mic Guard protecting headphones against Bluetooth HFP hijacking.
/// - Global microphone mute (hardware mute with gain-zero fallback and auto-restore on disable/quit).
/// - Floating Quick Switcher (`OverlayListController`, default `⌥A`) and toggle mic mute (`⌥⇧M`).
/// - Full ABI v5 Neutral `PluginBus` integration (`Automation`, `Workspace Flow`, URL actions).
@Observable
@MainActor
final class AudioRouterCapability: HostPluginCapability {
    static let defaultSwitcherHotkey = HotkeyBindingDTO(
        keyCode: 0, // 'A'
        modifiers: 2, // ALT (Option)
        display: "⌥A",
        enabled: true
    )

    static let defaultMicMuteHotkey = HotkeyBindingDTO(
        keyCode: 46, // 'M'
        modifiers: 10, // ALT (2) | SHIFT (8)
        display: "⌥⇧M",
        enabled: true
    )

    let id = "kuranne/audio-router"

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let onDispatchEvent: @MainActor (PluginUiEventDTO) -> Void
    @ObservationIgnored private let coreAudio = CoreAudioManager()
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4152) // 'MTAR'
    @ObservationIgnored private let overlayController = OverlayListController()
    @ObservationIgnored private let toastController = DockToastController()
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()

    private(set) var stateRevision: UInt64 = 0
    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var activeTriggers: Set<String> = []
    private var lastSnapshot: AudioSystemSnapshot = .empty
    private var manualOverrideInputUID: String?
    private var globalMicMuted: Bool = false
    private var lastMuteMethod: MicMuteMethod?
    private var workspaceMicMuteOverride: String?
    private var workspaceMicGuardOverride: String?
    private var lastAction: String = ""
    private var hotkeyErrorMessage: String?

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            if !newValue {
                overlayController.hide()
                if globalMicMuted {
                    coreAudio.restoreAllMuteOverrides()
                    globalMicMuted = false
                    lastMuteMethod = nil
                }
                manualOverrideInputUID = nil
                workspaceMicMuteOverride = nil
                workspaceMicGuardOverride = nil
            }
            persistConfig()
            syncHotkeys()
            syncMonitoringLifecycle()
            if newValue {
                lastSnapshot = coreAudio.currentSnapshot()
                if effectiveMicGuardEnabled {
                    _ = reapplyMicGuard(clearManualOverride: false, showToast: false)
                }
            }
            notifyChanged()
        }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var micGuardEnabled: Bool {
        (values["mic_guard_enabled"] as? Bool) ?? true
    }

    var effectiveMicGuardEnabled: Bool {
        switch workspaceMicGuardOverride {
        case "on": return true
        case "off": return false
        default: return micGuardEnabled
        }
    }

    var skipBluetoothMic: Bool {
        (values["skip_bluetooth_mic"] as? Bool) ?? true
    }

    var micPriority: [String] {
        (values["mic_priority"] as? [String]) ?? []
    }

    var showToast: Bool {
        (values["show_toast"] as? Bool) ?? true
    }

    var toastPosition: DockToastPosition {
        ((values["toast_position"] as? String) == "dock") ? .dock : .notch
    }

    var allowUrlTriggers: Bool {
        (values["allow_url_triggers"] as? Bool) ?? false
    }

    var switcherHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "switcher_hotkey", fallback: Self.defaultSwitcherHotkey) }
        set {
            writeHotkey(key: "switcher_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var micMuteHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "mic_mute_hotkey", fallback: Self.defaultMicMuteHotkey) }
        set {
            writeHotkey(key: "mic_mute_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var hotkeyError: String? { hotkeyErrorMessage }

    init(
        runtime: RustRuntime,
        onDispatchEvent: @escaping @MainActor (PluginUiEventDTO) -> Void
    ) {
        self.runtime = runtime
        self.onDispatchEvent = onDispatchEvent

        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                self.enabled = persistedEnabled
            }
        } else {
            self.values = Self.defaultConfigValues(enabled: false)
            persistConfig()
        }

        coreAudio.onEvent = { [weak self] event in
            self?.handleCoreAudioEvent(event)
        }

        AudioRouterRegistry.shared.active = self
        lastSnapshot = coreAudio.currentSnapshot()
        syncHotkeys()
        syncMonitoringLifecycle()
    }

    // MARK: - HostPluginCapability

    func contextJSON() -> String {
        let snapshot = coreAudio.currentSnapshot()
        lastSnapshot = snapshot
        let defaultOut = snapshot.defaultOutput
        let defaultIn = snapshot.defaultInput
        let isMuted = currentMicMuted(in: snapshot)

        let outputsJSON: [[String: Any]] = snapshot.outputs.map { dev in
            [
                "uid": dev.uid,
                "name": dev.name,
                "transport": dev.transport,
                "is_bluetooth": dev.isBluetooth,
                "is_default": dev.uid == snapshot.defaultOutputUID,
            ]
        }
        let inputsJSON: [[String: Any]] = snapshot.inputs.map { dev in
            [
                "uid": dev.uid,
                "name": dev.name,
                "transport": dev.transport,
                "is_bluetooth": dev.isBluetooth,
                "is_default": dev.uid == snapshot.defaultInputUID,
            ]
        }

        let dict: [String: Any] = [
            "enabled": enabled,
            "current_output_name": defaultOut?.name ?? "",
            "current_output_uid": defaultOut?.uid ?? "",
            "current_input_name": defaultIn?.name ?? "",
            "current_input_uid": defaultIn?.uid ?? "",
            "mic_muted": isMuted,
            "mute_method": lastMuteMethod?.rawValue ?? "",
            "mic_guard_enabled": micGuardEnabled,
            "skip_bluetooth_mic": skipBluetoothMic,
            "mic_priority": micPriority,
            "show_toast": showToast,
            "toast_position": toastPosition.rawValue,
            "allow_url_triggers": allowUrlTriggers,
            "last_action": lastAction,
            "config_path": configPath,
            "outputs": outputsJSON,
            "inputs": inputsJSON,
        ]
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)):
                    isEnabled = v
                case ("mic_guard_enabled", .bool(let v)):
                    values[key] = v
                    persistConfig()
                    if v && enabled {
                        _ = reapplyMicGuard(clearManualOverride: false, showToast: false)
                    }
                case ("skip_bluetooth_mic", .bool(let v)):
                    values[key] = v
                    persistConfig()
                    if v && enabled && effectiveMicGuardEnabled {
                        _ = reapplyMicGuard(clearManualOverride: false, showToast: false)
                    }
                case ("show_toast", .bool(let v)),
                     ("allow_url_triggers", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("toast_position", .string(let v)):
                    values[key] = (v == "dock") ? "dock" : "notch"
                    persistConfig()
                default:
                    break
                }
            case .listAdd(let key, let value) where key == "mic_priority":
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                var list = micPriority
                if !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    list.append(trimmed)
                    values["mic_priority"] = list
                    persistConfig()
                }
            case .listRemove(let key, let value) where key == "mic_priority":
                var list = micPriority
                list.removeAll { $0 == value }
                values["mic_priority"] = list
                persistConfig()
            case .listReplace(let key, let oldValue, let newValue) where key == "mic_priority":
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                var list = micPriority
                if let idx = list.firstIndex(of: oldValue) {
                    list[idx] = trimmed
                    values["mic_priority"] = list
                    persistConfig()
                }
            case .listMove(let key, let fromIndex, let toIndex) where key == "mic_priority":
                var list = micPriority
                guard list.indices.contains(fromIndex), toIndex >= 0, toIndex <= list.count else { continue }
                let item = list.remove(at: fromIndex)
                let clamped = min(toIndex, list.count)
                list.insert(item, at: clamped)
                values["mic_priority"] = list
                persistConfig()
            case .showOverlayList(let list):
                overlayController.show(list: list) { [weak self] itemID in
                    self?.onDispatchEvent(.selectOverlayItem(id: itemID))
                }
            case .showToast(let toast):
                let pos: DockToastPosition = (toast.position == "dock") ? .dock : .notch
                toastController.show(
                    DockToastMessage(
                        title: toast.title,
                        subtitle: toast.subtitle,
                        systemImage: toast.systemImage,
                        tint: toast.tint,
                        position: pos
                    ),
                    duration: max(1.0, toast.durationSecs)
                )
            case .capabilityAction(let action):
                handleCapabilityAction(action)
            case .resetDefaults:
                values = Self.defaultConfigValues(enabled: enabled)
                manualOverrideInputUID = nil
                persistConfig()
                syncHotkeys()
                lastAction = "Reset defaults"
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(AudioRouterShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            if let persistedEnabled = loaded.config["enabled"] as? Bool {
                enabled = persistedEnabled
            }
            syncHotkeys()
            syncMonitoringLifecycle()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {}

    func shutdown() {
        overlayController.hide()
        hotkeyManager.unregisterAll()
        coreAudio.restoreAllMuteOverrides()
        coreAudio.stopMonitoring()
        globalMicMuted = false
        lastMuteMethod = nil
        manualOverrideInputUID = nil
        if AudioRouterRegistry.shared.active === self {
            AudioRouterRegistry.shared.active = nil
        }
    }

    // MARK: - PluginBus Integrations

    func onTriggerInterestChanged(activeTriggers: Set<String>) {
        self.activeTriggers = activeTriggers
        syncMonitoringLifecycle()
    }

    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO? {
        let snapshot = coreAudio.currentSnapshot()
        switch id {
        case "kuranne/audio-router.output.is":
            guard let dev = snapshot.defaultOutput else { return .bool(false) }
            return .bool(Self.device(dev, matches: value))
        case "kuranne/audio-router.input.is":
            guard let dev = snapshot.defaultInput else { return .bool(false) }
            return .bool(Self.device(dev, matches: value))
        case "kuranne/audio-router.mic.muted":
            return .bool(currentMicMuted(in: snapshot))
        default:
            return nil
        }
    }

    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] {
        let snapshot = coreAudio.currentSnapshot()
        switch sourceKey {
        case "kuranne/audio-router.outputs":
            return snapshot.outputs.map {
                LocalizedOptionDTO(value: $0.uid, label: "\($0.name) (\($0.transport))")
            }
        case "kuranne/audio-router.inputs":
            return snapshot.inputs.map {
                LocalizedOptionDTO(value: $0.uid, label: "\($0.name) (\($0.transport))")
            }
        default:
            return []
        }
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        switch action {
        case "set_output":
            guard case .string(let query) = params["device"], !query.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'device'"))
            }
            return selectOutput(query: query, showToast: true)
                ? .success("Switched output")
                : .failure(PluginBridgeError("Output device '\(query)' not found"))
        case "set_input":
            guard case .string(let query) = params["device"], !query.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'device'"))
            }
            return selectInput(query: query, manualOverride: true, showToast: true)
                ? .success("Switched input")
                : .failure(PluginBridgeError("Input device '\(query)' not found"))
        case "set_mic_mute":
            guard case .bool(let muted) = params["muted"] else {
                return .failure(PluginBridgeError("Missing boolean parameter 'muted'"))
            }
            return setMicMuted(muted, showToast: true)
                ? .success(muted ? "Microphone muted" : "Microphone unmuted")
                : .failure(PluginBridgeError("Failed to change microphone mute state"))
        case "toggle_mic_mute":
            let muted = toggleMicMute(showToast: true)
            return .success(muted ? "Microphone muted" : "Microphone unmuted")
        case "set_mic_guard":
            guard case .bool(let on) = params["enabled"] else {
                return .failure(PluginBridgeError("Missing boolean parameter 'enabled'"))
            }
            values["mic_guard_enabled"] = on
            persistConfig()
            if on && enabled {
                _ = reapplyMicGuard(clearManualOverride: false, showToast: false)
            }
            notifyChanged()
            return .success(on ? "Mic Guard enabled" : "Mic Guard disabled")
        case "reapply_mic_guard":
            let msg = reapplyMicGuard(clearManualOverride: true, showToast: true)
            return .success(msg)
        case "open_switcher":
            openSwitcher()
            return .success("Opened Audio Switcher")
        default:
            return .failure(PluginBridgeError("Unsupported Audio Router action '\(action)'"))
        }
    }

    func currentOverrideValue(id: String) -> String? {
        let snapshot = coreAudio.currentSnapshot()
        switch id {
        case "kuranne/audio-router.output":
            return snapshot.defaultOutputUID
        case "kuranne/audio-router.input":
            return snapshot.defaultInputUID
        default:
            return nil
        }
    }

    func applyOverride(id: String, value: String) -> String? {
        switch id {
        case "kuranne/audio-router.output":
            guard value != "keep" else { return nil }
            return selectOutput(query: value, showToast: false)
                ? nil
                : "Audio output '\(value)' is not connected"
        case "kuranne/audio-router.input":
            guard value != "keep" else { return nil }
            return selectInput(query: value, manualOverride: true, showToast: false)
                ? nil
                : "Audio input '\(value)' is not connected"
        case "kuranne/audio-router.mic_mute":
            if value == "keep" {
                if workspaceMicMuteOverride != nil {
                    workspaceMicMuteOverride = nil
                    coreAudio.restoreAllMuteOverrides()
                    globalMicMuted = false
                    lastMuteMethod = nil
                    notifyChanged()
                }
                return nil
            }
            workspaceMicMuteOverride = value
            let targetMuted = (value == "mute")
            let ok = setMicMuted(targetMuted, showToast: false)
            return ok ? nil : "Could not apply microphone mute override"
        case "kuranne/audio-router.mic_guard":
            if value == "keep" {
                workspaceMicGuardOverride = nil
            } else {
                workspaceMicGuardOverride = value
                if value == "on" && enabled {
                    _ = reapplyMicGuard(clearManualOverride: false, showToast: false)
                }
            }
            notifyChanged()
            return nil
        default:
            return nil
        }
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "palette.widget" else { return nil }
        switch action {
        case "get_widgets":
            guard enabled else { return nil }
            let outputName = lastSnapshot.defaultOutput?.name ?? "Audio"
            let inputName = lastSnapshot.defaultInput?.name ?? "Microphone"
            let subtitle = globalMicMuted ? "Mic Muted" : inputName
            let widget: [String: Any] = [
                "kind": "maitils.widget.tile/1",
                "id": "kuranne/audio-router.widget",
                "plugin_id": id,
                "title": outputName,
                "subtitle": subtitle,
                "system_image": globalMicMuted ? "mic.slash.fill" : "speaker.wave.2.fill",
                "tint": globalMicMuted ? "red" : "blue",
                "payload": [
                    "buttons": [
                        [
                            "id": "toggle_mic_mute",
                            "label": globalMicMuted ? "Unmute" : "Mute Mic",
                            "system_image": globalMicMuted ? "mic.fill" : "mic.slash.fill",
                        ],
                        [
                            "id": "open_switcher",
                            "label": "Switch",
                            "system_image": "hifispeaker.2",
                        ],
                    ],
                ],
            ]
            return [widget]
        case "invoke_widget_action":
            guard enabled, let actionID = payload["action_id"] as? String else { return false }
            switch actionID {
            case "toggle_mic_mute":
                _ = toggleMicMute(showToast: showToast)
                return true
            case "open_switcher":
                openSwitcher()
                return true
            default:
                return false
            }
        default:
            return nil
        }
    }

    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool {
        guard enabled else { return false }
        guard allowUrlTriggers || bypassExternalGate else { return false }
        let arg = args.joined(separator: "/").removingPercentEncoding ?? args.joined(separator: "/")

        switch action {
        case "switcher":
            openSwitcher()
            return true
        case "output":
            guard !arg.isEmpty else { return false }
            return selectOutput(query: arg, showToast: true)
        case "input":
            guard !arg.isEmpty else { return false }
            return selectInput(query: arg, manualOverride: true, showToast: true)
        case "mute":
            return setMicMuted(true, showToast: true)
        case "unmute":
            return setMicMuted(false, showToast: true)
        case "toggle-mute":
            _ = toggleMicMute(showToast: true)
            return true
        case "reapply-guard":
            _ = reapplyMicGuard(clearManualOverride: true, showToast: true)
            return true
        default:
            return false
        }
    }

    // MARK: - Actions & Intents Helpers

    func openSwitcher() {
        onDispatchEvent(.triggerAction(id: "open_switcher"))
    }

    func outputDeviceEntities() -> [AudioOutputDeviceEntity] {
        coreAudio.currentSnapshot().outputs.map {
            AudioOutputDeviceEntity(id: $0.uid, name: $0.name, transport: $0.transport)
        }
    }

    func inputDeviceEntities() -> [AudioInputDeviceEntity] {
        coreAudio.currentSnapshot().inputs.map {
            AudioInputDeviceEntity(id: $0.uid, name: $0.name, transport: $0.transport)
        }
    }

    @discardableResult
    func selectOutput(query: String, showToast shouldToast: Bool) -> Bool {
        let snapshot = coreAudio.currentSnapshot()
        guard let target = Self.findDevice(in: snapshot.outputs, query: query) else {
            return false
        }
        let ok = coreAudio.setDefaultOutput(deviceID: target.id)
        if ok {
            lastAction = "Output → \(target.name)"
            if shouldToast {
                presentToast(
                    title: target.name,
                    subtitle: "Audio Output",
                    systemImage: target.isBluetooth ? "airpodspro" : "speaker.wave.2.fill",
                    tint: "teal"
                )
            }
            notifyChanged()
        }
        return ok
    }

    @discardableResult
    func selectInput(query: String, manualOverride: Bool, showToast shouldToast: Bool) -> Bool {
        let snapshot = coreAudio.currentSnapshot()
        guard let target = Self.findDevice(in: snapshot.inputs, query: query) else {
            return false
        }
        let previousUID = snapshot.defaultInputUID
        let ok = coreAudio.setDefaultInput(deviceID: target.id, suppressGuard: true)
        if ok {
            if manualOverride {
                manualOverrideInputUID = target.uid
            }
            if globalMicMuted {
                if let previousUID, previousUID != target.uid {
                    coreAudio.clearSavedMute(for: previousUID)
                }
                let result = coreAudio.setInputMuted(true, for: target.id, uid: target.uid)
                if result.ok {
                    lastMuteMethod = result.method
                }
            }
            lastAction = "Input → \(target.name)"
            if shouldToast {
                presentToast(
                    title: target.name,
                    subtitle: "Microphone",
                    systemImage: "mic.fill",
                    tint: "teal"
                )
            }
            notifyChanged()
        }
        return ok
    }

    @discardableResult
    func setMicMuted(_ muted: Bool, showToast shouldToast: Bool) -> Bool {
        let snapshot = coreAudio.currentSnapshot()
        guard let input = snapshot.defaultInput else {
            if shouldToast {
                presentToast(
                    title: "No Microphone Connected",
                    subtitle: "Audio Router",
                    systemImage: "mic.slash",
                    tint: "orange"
                )
            }
            return false
        }

        let res = coreAudio.setInputMuted(muted, for: input.id, uid: input.uid)
        guard res.ok else {
            if shouldToast {
                presentToast(
                    title: "Mute Unsupported",
                    subtitle: input.name,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: "orange"
                )
            }
            return false
        }

        globalMicMuted = muted
        lastMuteMethod = muted ? res.method : nil
        lastAction = muted ? "Mic muted (\(input.name))" : "Mic unmuted (\(input.name))"

        PluginBus.shared.emitTrigger(
            id: muted ? "kuranne/audio-router.mic.muted" : "kuranne/audio-router.mic.unmuted",
            target: input.uid,
            targetNames: [input.name, input.uid]
        )

        if shouldToast {
            let subtitle: String = if muted, res.method == .inputGainFallback {
                "\(input.name) · Gain = 0%"
            } else {
                input.name
            }
            presentToast(
                title: muted ? "Microphone Muted" : "Microphone Live",
                subtitle: subtitle,
                systemImage: muted ? "mic.slash.fill" : "mic.fill",
                tint: muted ? "red" : "green"
            )
        }
        notifyChanged()
        return true
    }

    @discardableResult
    func toggleMicMute(showToast shouldToast: Bool) -> Bool {
        let snapshot = coreAudio.currentSnapshot()
        let next = !currentMicMuted(in: snapshot)
        _ = setMicMuted(next, showToast: shouldToast)
        return currentMicMuted(in: coreAudio.currentSnapshot())
    }

    @discardableResult
    func reapplyMicGuard(clearManualOverride: Bool, showToast shouldToast: Bool) -> String {
        if clearManualOverride {
            manualOverrideInputUID = nil
        }
        let snapshot = coreAudio.currentSnapshot()
        guard let targetUID = Self.resolvePreferredMic(
            inputs: snapshot.inputs,
            currentUID: snapshot.defaultInputUID,
            priority: micPriority,
            skipBluetooth: skipBluetoothMic,
            manualOverrideUID: manualOverrideInputUID
        ), let target = snapshot.inputs.first(where: { $0.uid == targetUID }) else {
            return "Preferred microphone is already active."
        }

        let ok = selectInput(query: target.uid, manualOverride: false, showToast: false)
        if ok {
            lastAction = "Mic Guard → \(target.name)"
            if shouldToast {
                presentToast(
                    title: target.name,
                    subtitle: "Mic Guard",
                    systemImage: "shield.lefthalf.filled",
                    tint: "teal"
                )
            }
            notifyChanged()
            return "Mic Guard switched input to \(target.name)."
        }
        return "Could not switch microphone to \(target.name)."
    }

    // MARK: - CoreAudio Events

    private func handleCoreAudioEvent(_ event: CoreAudioManager.Event) {
        let prev = lastSnapshot
        let next = coreAudio.currentSnapshot()
        lastSnapshot = next

        switch event {
        case .devicesChanged:
            let prevUIDs = Set((prev.outputs + prev.inputs).map(\.uid))
            let added = (next.outputs + next.inputs).filter { !prevUIDs.contains($0.uid) }
            var emitted = Set<String>()
            for dev in added where emitted.insert(dev.uid).inserted {
                PluginBus.shared.emitTrigger(
                    id: "kuranne/audio-router.device.connected",
                    target: dev.uid,
                    targetNames: [dev.name, dev.uid]
                )
            }

            // Clear manual override if that device disconnected or a higher-priority device connected.
            if let overrideUID = manualOverrideInputUID {
                let stillConnected = next.inputs.contains { $0.uid == overrideUID }
                if !stillConnected {
                    manualOverrideInputUID = nil
                } else if let overrideIdx = Self.priorityIndex(forUID: overrideUID, in: next.inputs, priority: micPriority) {
                    let newlyAddedHigher = added.contains { dev in
                        guard dev.hasInput,
                              let idx = Self.priorityIndex(forUID: dev.uid, in: next.inputs, priority: micPriority) else {
                            return false
                        }
                        return idx < overrideIdx
                    }
                    if newlyAddedHigher {
                        manualOverrideInputUID = nil
                    }
                } else {
                    let newlyAddedAnyPriority = added.contains { dev in
                        dev.hasInput && Self.priorityIndex(forUID: dev.uid, in: next.inputs, priority: micPriority) != nil
                    }
                    if newlyAddedAnyPriority {
                        manualOverrideInputUID = nil
                    }
                }
            }

            if enabled && effectiveMicGuardEnabled && !coreAudio.isInputGuardSuppressed {
                _ = reapplyMicGuard(clearManualOverride: false, showToast: true)
            }
            notifyChanged()

        case .defaultOutputChanged:
            if next.defaultOutputUID != prev.defaultOutputUID, let out = next.defaultOutput {
                PluginBus.shared.emitTrigger(
                    id: "kuranne/audio-router.output.changed",
                    target: out.uid,
                    targetNames: [out.name, out.uid]
                )
            }
            notifyChanged()

        case .defaultInputChanged:
            if enabled && effectiveMicGuardEnabled && !coreAudio.isInputGuardSuppressed {
                let targetUID = Self.resolvePreferredMic(
                    inputs: next.inputs,
                    currentUID: next.defaultInputUID,
                    priority: micPriority,
                    skipBluetooth: skipBluetoothMic,
                    manualOverrideUID: manualOverrideInputUID
                )
                if let targetUID, let target = next.inputs.first(where: { $0.uid == targetUID }) {
                    let previousUID = next.defaultInputUID
                    if coreAudio.setDefaultInput(deviceID: target.id, suppressGuard: true) {
                        if globalMicMuted {
                            if let previousUID, previousUID != target.uid {
                                coreAudio.clearSavedMute(for: previousUID)
                            }
                            let res = coreAudio.setInputMuted(true, for: target.id, uid: target.uid)
                            if res.ok { lastMuteMethod = res.method }
                        }
                        lastAction = "Mic Guard → \(target.name)"
                        presentToast(
                            title: target.name,
                            subtitle: "Mic Guard",
                            systemImage: "shield.lefthalf.filled",
                            tint: "teal"
                        )
                        notifyChanged()
                        return
                    }
                }
            }

            if globalMicMuted,
               let prevUID = prev.defaultInputUID,
               let newIn = next.defaultInput,
               prevUID != newIn.uid {
                coreAudio.clearSavedMute(for: prevUID)
                let res = coreAudio.setInputMuted(true, for: newIn.id, uid: newIn.uid)
                if res.ok { lastMuteMethod = res.method }
            }

            if next.defaultInputUID != prev.defaultInputUID, let input = next.defaultInput {
                PluginBus.shared.emitTrigger(
                    id: "kuranne/audio-router.input.changed",
                    target: input.uid,
                    targetNames: [input.name, input.uid]
                )
            }
            notifyChanged()
        }
    }

    // MARK: - Mic Guard Policy (mirrors pure-Rust `resolve_preferred_mic`)

    private static func priorityIndex(
        forUID uid: String,
        in inputs: [AudioDeviceSnapshot],
        priority: [String]
    ) -> Int? {
        guard let dev = inputs.first(where: { $0.uid == uid }) else { return nil }
        for (idx, entry) in priority.enumerated() where device(dev, matches: entry) {
            return idx
        }
        return nil
    }

    private static func resolvePreferredMic(
        inputs: [AudioDeviceSnapshot],
        currentUID: String?,
        priority: [String],
        skipBluetooth: Bool,
        manualOverrideUID: String?
    ) -> String? {
        guard !inputs.isEmpty else { return nil }
        if let manualOverrideUID, inputs.contains(where: { $0.uid == manualOverrideUID }) {
            return nil
        }

        for entry in priority {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let exact = inputs.first(where: {
                $0.uid == trimmed || $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return exact.uid == currentUID ? nil : exact.uid
            }
            let lower = trimmed.lowercased()
            if let partial = inputs.first(where: { $0.name.lowercased().contains(lower) }) {
                return partial.uid == currentUID ? nil : partial.uid
            }
        }

        if skipBluetooth {
            let currentIsBT = currentUID.flatMap { uid in inputs.first { $0.uid == uid } }?.isBluetooth ?? false
            if currentIsBT {
                let fallback = inputs
                    .filter { !$0.isBluetooth }
                    .min { a, b in
                        let rankA = (a.transport == "USB") ? 0 : ((a.transport == "Built-in") ? 1 : 2)
                        let rankB = (b.transport == "USB") ? 0 : ((b.transport == "Built-in") ? 1 : 2)
                        return rankA < rankB
                    }
                if let fallback {
                    return fallback.uid == currentUID ? nil : fallback.uid
                }
            }
        }

        return nil
    }

    private static func device(_ device: AudioDeviceSnapshot, matches query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if device.uid == trimmed { return true }
        let lower = trimmed.lowercased()
        let nameLower = device.name.lowercased()
        return nameLower == lower || nameLower.contains(lower)
    }

    private static func findDevice(in devices: [AudioDeviceSnapshot], query: String) -> AudioDeviceSnapshot? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = devices.first(where: {
            $0.uid == trimmed || $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return exact
        }
        let lower = trimmed.lowercased()
        return devices.first(where: { $0.name.lowercased().contains(lower) })
    }

    // MARK: - Helpers

    private func handleCapabilityAction(_ action: String) {
        if action == "toggle_mic_mute" {
            _ = toggleMicMute(showToast: true)
        } else if action == "reapply_mic_guard" {
            _ = reapplyMicGuard(clearManualOverride: true, showToast: true)
        } else if action == "reveal_config" {
            if !configPath.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
            }
        } else if action == "open_config" {
            if !configPath.isEmpty {
                NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
            }
        } else if action.hasPrefix("select_output:") {
            let uid = String(action.dropFirst("select_output:".count))
            _ = selectOutput(query: uid, showToast: true)
        } else if action.hasPrefix("select_input:") {
            let uid = String(action.dropFirst("select_input:".count))
            _ = selectInput(query: uid, manualOverride: true, showToast: true)
        }
    }

    private func currentMicMuted(in snapshot: AudioSystemSnapshot) -> Bool {
        if globalMicMuted { return true }
        guard let input = snapshot.defaultInput else { return false }
        return coreAudio.isInputMuted(deviceID: input.id, uid: input.uid)
    }

    private func presentToast(title: String, subtitle: String?, systemImage: String, tint: String) {
        guard showToast else { return }
        toastController.show(
            DockToastMessage(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage,
                tint: tint,
                position: toastPosition
            ),
            duration: 1.8
        )
    }

    private func syncMonitoringLifecycle() {
        if enabled || !activeTriggers.isEmpty {
            coreAudio.startMonitoring()
        } else {
            coreAudio.stopMonitoring()
        }
    }

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }

        var registrations: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        if switcherHotkey.enabled && switcherHotkey.modifiers != 0 {
            registrations.append((
                id: 1,
                binding: switcherHotkey,
                handler: { [weak self] in self?.openSwitcher() }
            ))
        }
        if micMuteHotkey.enabled && micMuteHotkey.modifiers != 0 {
            registrations.append((
                id: 2,
                binding: micMuteHotkey,
                handler: { [weak self] in _ = self?.toggleMicMute(showToast: true) }
            ))
        }

        let failed = hotkeyManager.replaceBindings(registrations)
        if failed.isEmpty {
            hotkeyErrorMessage = nil
        } else {
            let labels = failed.keys.sorted().map { $0 == 1 ? "Audio Switcher" : "Toggle Mic Mute" }
            hotkeyErrorMessage = "Could not register hotkey: \(labels.joined(separator: ", "))."
        }
    }

    private func readHotkey(key: String, fallback: HotkeyBindingDTO) -> HotkeyBindingDTO {
        guard let dict = values[key] as? [String: Any],
              let keyCode = dict["key_code"] as? Int,
              let modifiers = dict["modifiers"] as? Int,
              let display = dict["display"] as? String else {
            return fallback
        }
        return HotkeyBindingDTO(
            keyCode: UInt16(keyCode),
            modifiers: UInt8(modifiers),
            display: display,
            enabled: (dict["enabled"] as? Bool) ?? true
        )
    }

    private func writeHotkey(key: String, binding: HotkeyBindingDTO) {
        values[key] = [
            "key_code": Int(binding.keyCode),
            "modifiers": Int(binding.modifiers),
            "display": binding.display,
            "enabled": binding.enabled,
        ]
    }

    private static func defaultConfigValues(enabled: Bool) -> [String: Any] {
        [
            "enabled": enabled,
            "mic_guard_enabled": true,
            "skip_bluetooth_mic": true,
            "mic_priority": [String](),
            "show_toast": true,
            "toast_position": "notch",
            "allow_url_triggers": false,
            "switcher_hotkey": [
                "key_code": Int(defaultSwitcherHotkey.keyCode),
                "modifiers": Int(defaultSwitcherHotkey.modifiers),
                "display": defaultSwitcherHotkey.display,
                "enabled": defaultSwitcherHotkey.enabled,
            ],
            "mic_mute_hotkey": [
                "key_code": Int(defaultMicMuteHotkey.keyCode),
                "modifiers": Int(defaultMicMuteHotkey.modifiers),
                "display": defaultMicMuteHotkey.display,
                "enabled": defaultMicMuteHotkey.enabled,
            ],
        ]
    }

    private func persistConfig() {
        values["enabled"] = enabled
        _ = runtime.writePluginConfig(id: id, config: values)
        if configPath.isEmpty, let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
        }
    }

    private func notifyChanged() {
        stateRevision &+= 1
        subject.send()
    }
}

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/audio-router`.
private struct AudioRouterShortcutsSection: View {
    let capability: AudioRouterCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(title: "Audio Router") {
                ShortcutRecorderRow(
                    title: isTH ? "เปิด Popup สลับอุปกรณ์เสียง" : "Open Audio Switcher",
                    infoText: isTH
                        ? "เปิดหน้าต่างค้นหาและสลับลำโพง ไมโครโฟน หรือปิดเสียงไมค์อย่างรวดเร็ว"
                        : "Opens the floating popup to search and switch speakers, microphones, or mute state.",
                    binding: Binding(
                        get: { capability.switcherHotkey },
                        set: { capability.switcherHotkey = $0 }
                    ),
                    onClear: {
                        capability.switcherHotkey = AudioRouterCapability.defaultSwitcherHotkey
                    }
                )
                ShortcutRecorderRow(
                    title: isTH ? "สลับปิด/เปิดเสียงไมโครโฟน" : "Toggle Microphone Mute",
                    infoText: isTH
                        ? "ปิดหรือเปิดเสียงไมโครโฟนเริ่มต้นทั้งระบบ (ใช้ Gain = 0% อัตโนมัติถ้าอุปกรณ์ไม่รองรับ Hardware Mute)"
                        : "Mutes or unmutes the default microphone globally (uses Gain = 0% fallback when hardware mute is unavailable).",
                    binding: Binding(
                        get: { capability.micMuteHotkey },
                        set: { capability.micMuteHotkey = $0 }
                    ),
                    onClear: {
                        capability.micMuteHotkey = AudioRouterCapability.defaultMicMuteHotkey
                    }
                )
            }

            if let error = capability.hotkeyError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
