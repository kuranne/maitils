import AppIntents
import Foundation

private func requireActiveAudioRouter() async -> AudioRouterCapability? {
    await MainActor.run {
        guard let cap = AudioRouterRegistry.shared.active, cap.isEnabled else {
            return nil
        }
        return cap
    }
}

/// Spotlight / Apple Shortcuts entity representing a connected audio output device.
struct AudioOutputDeviceEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Audio Output Device"
    static let defaultQuery = AudioOutputDeviceQuery()

    let id: String
    let name: String
    let transport: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(transport)",
            image: .init(systemName: transport == "Bluetooth" ? "airpodspro" : "speaker.wave.2.fill")
        )
    }
}

struct AudioOutputDeviceQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [AudioOutputDeviceEntity] {
        let all = await MainActor.run {
            AudioRouterRegistry.shared.active?.outputDeviceEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [AudioOutputDeviceEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await MainActor.run {
            AudioRouterRegistry.shared.active?.outputDeviceEntities() ?? []
        }
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(query) || $0.transport.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [AudioOutputDeviceEntity] {
        await MainActor.run {
            AudioRouterRegistry.shared.active?.outputDeviceEntities() ?? []
        }
    }
}

/// Spotlight / Apple Shortcuts entity representing a connected audio input device.
struct AudioInputDeviceEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Audio Input Device"
    static let defaultQuery = AudioInputDeviceQuery()

    let id: String
    let name: String
    let transport: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(transport)",
            image: .init(systemName: "mic.fill")
        )
    }
}

struct AudioInputDeviceQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [AudioInputDeviceEntity] {
        let all = await MainActor.run {
            AudioRouterRegistry.shared.active?.inputDeviceEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [AudioInputDeviceEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await MainActor.run {
            AudioRouterRegistry.shared.active?.inputDeviceEntities() ?? []
        }
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(query) || $0.transport.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [AudioInputDeviceEntity] {
        await MainActor.run {
            AudioRouterRegistry.shared.active?.inputDeviceEntities() ?? []
        }
    }
}

/// Switches macOS default audio output device.
struct SwitchAudioOutputIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Audio Output"
    static let description = IntentDescription(
        "Switches the default macOS audio output device.",
        categoryName: "Audio Router",
        searchKeywords: ["audio", "speaker", "output", "headphones", "airpods"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Output Device")
    var device: AudioOutputDeviceEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Switch output to \(\.$device)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveAudioRouter() else {
            return .result(dialog: "Audio Router is disabled in Maitils.")
        }
        let ok = await MainActor.run { cap.selectOutput(query: device.id, showToast: true) }
        return .result(dialog: ok ? "Output switched to \(device.name)." : "Could not switch output to \(device.name).")
    }
}

/// Switches macOS default microphone input device.
struct SwitchAudioInputIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Audio Input"
    static let description = IntentDescription(
        "Switches the default macOS microphone input device.",
        categoryName: "Audio Router",
        searchKeywords: ["audio", "mic", "microphone", "input"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Input Device")
    var device: AudioInputDeviceEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Switch microphone to \(\.$device)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveAudioRouter() else {
            return .result(dialog: "Audio Router is disabled in Maitils.")
        }
        let ok = await MainActor.run { cap.selectInput(query: device.id, manualOverride: true, showToast: true) }
        return .result(dialog: ok ? "Microphone switched to \(device.name)." : "Could not switch microphone to \(device.name).")
    }
}

/// Toggles global microphone mute.
struct ToggleMicMuteIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Microphone Mute"
    static let description = IntentDescription(
        "Toggles global microphone mute with automatic gain-zero fallback.",
        categoryName: "Audio Router",
        searchKeywords: ["audio", "mic", "microphone", "mute", "unmute"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveAudioRouter() else {
            return .result(dialog: "Audio Router is disabled in Maitils.")
        }
        let muted = await MainActor.run { cap.toggleMicMute(showToast: true) }
        return .result(dialog: muted ? "Microphone muted." : "Microphone unmuted.")
    }
}

/// Explicitly mutes or unmutes the default microphone.
struct SetMicMuteIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Microphone Mute"
    static let description = IntentDescription(
        "Mutes or unmutes the default macOS microphone.",
        categoryName: "Audio Router",
        searchKeywords: ["audio", "mic", "microphone", "mute", "unmute"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Muted", default: true)
    var muted: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$muted, .equalTo, true) {
            Summary("Mute microphone")
        } otherwise: {
            Summary("Unmute microphone")
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveAudioRouter() else {
            return .result(dialog: "Audio Router is disabled in Maitils.")
        }
        let ok = await MainActor.run { cap.setMicMuted(muted, showToast: true) }
        if !ok {
            return .result(dialog: "Could not change microphone mute state.")
        }
        return .result(dialog: muted ? "Microphone muted." : "Microphone unmuted.")
    }
}

/// Reapplies the configured Mic Guard priority order immediately.
struct ReapplyMicGuardIntent: AppIntent {
    static let title: LocalizedStringResource = "Reapply Mic Guard"
    static let description = IntentDescription(
        "Switches the default microphone back to the highest-priority connected device.",
        categoryName: "Audio Router",
        searchKeywords: ["audio", "mic", "guard", "priority", "bluetooth", "airpods"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveAudioRouter() else {
            return .result(dialog: "Audio Router is disabled in Maitils.")
        }
        let result = await MainActor.run { cap.reapplyMicGuard(clearManualOverride: true, showToast: true) }
        return .result(dialog: "\(result)")
    }
}
