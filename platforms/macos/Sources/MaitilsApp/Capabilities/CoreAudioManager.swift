import CoreAudio
import Foundation

/// Immutable snapshot of a connected CoreAudio device.
struct AudioDeviceSnapshot: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: String
    let isBluetooth: Bool
    let hasOutput: Bool
    let hasInput: Bool
}

/// Immutable snapshot of the system's connected audio devices and default routes.
struct AudioSystemSnapshot: Equatable, Sendable {
    let outputs: [AudioDeviceSnapshot]
    let inputs: [AudioDeviceSnapshot]
    let defaultOutputUID: String?
    let defaultInputUID: String?

    var defaultOutput: AudioDeviceSnapshot? {
        guard let defaultOutputUID else { return nil }
        return outputs.first { $0.uid == defaultOutputUID }
    }

    var defaultInput: AudioDeviceSnapshot? {
        guard let defaultInputUID else { return nil }
        return inputs.first { $0.uid == defaultInputUID }
    }

    static let empty = AudioSystemSnapshot(
        outputs: [],
        inputs: [],
        defaultOutputUID: nil,
        defaultInputUID: nil
    )
}

/// Describes how the host applied microphone mute for a device.
enum MicMuteMethod: String, Sendable {
    case hardwareMute
    case inputGainFallback
}

/// Event-driven macOS CoreAudio HAL wrapper with zero polling and automatic mute restoration.
///
/// Property listeners register on `kAudioObjectSystemObject` only while monitoring is active
/// and are explicitly removed in `stopMonitoring()`.
@MainActor
final class CoreAudioManager {
    private enum SavedMicState: Sendable {
        case hardwareMute(wasMuted: Bool, elements: [AudioObjectPropertyElement])
        case inputGain(elements: [(element: AudioObjectPropertyElement, value: Float32)])
    }

    enum Event: Sendable {
        case devicesChanged
        case defaultOutputChanged
        case defaultInputChanged
    }

    private let listenerQueue = DispatchQueue(label: "local.kuranne.maitils.coreaudio.listener")
    private nonisolated(unsafe) var listenerBlocks: [(selector: AudioObjectPropertySelector, block: AudioObjectPropertyListenerBlock)] = []
    private var isMonitoring = false
    private var savedMuteStates: [String: SavedMicState] = [:]
    private var suppressInputGuardUntil: ContinuousClock.Instant?

    var onEvent: ((Event) -> Void)?

    var isInputGuardSuppressed: Bool {
        guard let until = suppressInputGuardUntil else { return false }
        return ContinuousClock.now < until
    }

    deinit {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        for entry in listenerBlocks {
            var address = AudioObjectPropertyAddress(
                mSelector: entry.selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(systemObject, &address, listenerQueue, entry.block)
        }
    }

    func startMonitoring() {
        guard !isMonitoring else { return }
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let selectors: [(AudioObjectPropertySelector, Event)] = [
            (kAudioHardwarePropertyDevices, .devicesChanged),
            (kAudioHardwarePropertyDefaultOutputDevice, .defaultOutputChanged),
            (kAudioHardwarePropertyDefaultInputDevice, .defaultInputChanged),
        ]

        var installed: [(selector: AudioObjectPropertySelector, block: AudioObjectPropertyListenerBlock)] = []
        for (selector, event) in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.onEvent?(event)
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(systemObject, &address, listenerQueue, block)
            if status == noErr {
                installed.append((selector: selector, block: block))
            }
        }
        listenerBlocks = installed
        isMonitoring = !installed.isEmpty
    }

    func stopMonitoring() {
        guard isMonitoring || !listenerBlocks.isEmpty else { return }
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        for entry in listenerBlocks {
            var address = AudioObjectPropertyAddress(
                mSelector: entry.selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(systemObject, &address, listenerQueue, entry.block)
        }
        listenerBlocks.removeAll()
        isMonitoring = false
    }

    func currentSnapshot() -> AudioSystemSnapshot {
        let deviceIDs = Self.allDeviceIDs()
        var outputs: [AudioDeviceSnapshot] = []
        var inputs: [AudioDeviceSnapshot] = []

        for deviceID in deviceIDs {
            guard let uid = Self.stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
                  !uid.isEmpty else {
                continue
            }
            let name = Self.stringProperty(deviceID, selector: kAudioObjectPropertyName) ?? uid
            let hasOut = Self.channelCount(deviceID, scope: kAudioObjectPropertyScopeOutput) > 0
            let hasIn = Self.channelCount(deviceID, scope: kAudioObjectPropertyScopeInput) > 0
            guard hasOut || hasIn else { continue }

            let (transportLabel, isBT) = Self.transportInfo(deviceID)
            let snapshot = AudioDeviceSnapshot(
                id: deviceID,
                uid: uid,
                name: name,
                transport: transportLabel,
                isBluetooth: isBT,
                hasOutput: hasOut,
                hasInput: hasIn
            )
            if hasOut { outputs.append(snapshot) }
            if hasIn { inputs.append(snapshot) }
        }

        outputs.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        inputs.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let defaultOutID = Self.defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        let defaultInID = Self.defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let defaultOutUID = defaultOutID.flatMap { id in outputs.first { $0.id == id }?.uid }
        let defaultInUID = defaultInID.flatMap { id in inputs.first { $0.id == id }?.uid }

        return AudioSystemSnapshot(
            outputs: outputs,
            inputs: inputs,
            defaultOutputUID: defaultOutUID,
            defaultInputUID: defaultInUID
        )
    }

    @discardableResult
    func setDefaultOutput(deviceID: AudioDeviceID) -> Bool {
        Self.setDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice, deviceID: deviceID)
    }

    @discardableResult
    func setDefaultInput(deviceID: AudioDeviceID, suppressGuard: Bool = true) -> Bool {
        if suppressGuard {
            suppressInputGuardUntil = ContinuousClock.now.advanced(by: .milliseconds(350))
        }
        return Self.setDefaultDevice(selector: kAudioHardwarePropertyDefaultInputDevice, deviceID: deviceID)
    }

    /// Reads whether an input device is currently muted (hardware mute or gain-zero fallback).
    func isInputMuted(deviceID: AudioDeviceID, uid: String) -> Bool {
        if let muteElements = Self.settableInputElements(deviceID, selector: kAudioDevicePropertyMute) {
            if muteElements.contains(where: { Self.getMute(deviceID, element: $0) == true }) {
                return true
            }
            return false
        }
        if savedMuteStates[uid] != nil {
            return true
        }
        if let gainElements = Self.settableInputElements(deviceID, selector: kAudioDevicePropertyVolumeScalar) {
            let values = gainElements.compactMap { Self.getVolumeScalar(deviceID, element: $0) }
            return !values.isEmpty && values.allSatisfy { $0 <= 0.001 }
        }
        return false
    }

    /// Sets input mute via `kAudioDevicePropertyMute` with `kAudioDevicePropertyVolumeScalar` fallback.
    func setInputMuted(_ muted: Bool, for deviceID: AudioDeviceID, uid: String) -> (ok: Bool, method: MicMuteMethod?) {
        // 1. Hardware mute property path.
        if let muteElements = Self.settableInputElements(deviceID, selector: kAudioDevicePropertyMute) {
            if muted {
                if savedMuteStates[uid] == nil {
                    let wasMuted = muteElements.contains { Self.getMute(deviceID, element: $0) == true }
                    savedMuteStates[uid] = .hardwareMute(wasMuted: wasMuted, elements: muteElements)
                }
                var anyOK = false
                for element in muteElements {
                    if Self.setMute(deviceID, element: element, muted: true) {
                        anyOK = true
                    }
                }
                return (anyOK, anyOK ? .hardwareMute : nil)
            } else {
                var anyOK = false
                for element in muteElements {
                    if Self.setMute(deviceID, element: element, muted: false) {
                        anyOK = true
                    }
                }
                savedMuteStates.removeValue(forKey: uid)
                return (anyOK, anyOK ? .hardwareMute : nil)
            }
        }

        // 2. Fallback: save input gain scalar and set to 0.0.
        if let gainElements = Self.settableInputElements(deviceID, selector: kAudioDevicePropertyVolumeScalar) {
            if muted {
                if savedMuteStates[uid] == nil {
                    let snapshot = gainElements.compactMap { element -> (AudioObjectPropertyElement, Float32)? in
                        guard let current = Self.getVolumeScalar(deviceID, element: element) else { return nil }
                        return (element, current)
                    }
                    savedMuteStates[uid] = .inputGain(elements: snapshot)
                }
                var anyOK = false
                for element in gainElements {
                    if Self.setVolumeScalar(deviceID, element: element, value: 0.0) {
                        anyOK = true
                    }
                }
                return (anyOK, anyOK ? .inputGainFallback : nil)
            } else {
                var anyOK = false
                if case .inputGain(let saved) = savedMuteStates[uid], !saved.isEmpty {
                    for entry in saved {
                        if Self.setVolumeScalar(deviceID, element: entry.element, value: entry.value) {
                            anyOK = true
                        }
                    }
                } else {
                    for element in gainElements {
                        if let current = Self.getVolumeScalar(deviceID, element: element), current <= 0.001 {
                            if Self.setVolumeScalar(deviceID, element: element, value: 0.8) {
                                anyOK = true
                            }
                        } else {
                            anyOK = true
                        }
                    }
                }
                savedMuteStates.removeValue(forKey: uid)
                return (anyOK, anyOK ? .inputGainFallback : nil)
            }
        }

        return (false, nil)
    }

    /// Restores the original hardware mute or input gain for every device muted by this plugin.
    func restoreAllMuteOverrides() {
        guard !savedMuteStates.isEmpty else { return }
        let snapshot = currentSnapshot()
        let devicesByUID = Dictionary(uniqueKeysWithValues: snapshot.inputs.map { ($0.uid, $0) })

        for (uid, state) in savedMuteStates {
            guard let device = devicesByUID[uid] else { continue }
            switch state {
            case .hardwareMute(let wasMuted, let elements):
                for element in elements {
                    _ = Self.setMute(device.id, element: element, muted: wasMuted)
                }
            case .inputGain(let elements):
                for entry in elements {
                    _ = Self.setVolumeScalar(device.id, element: entry.element, value: entry.value)
                }
            }
        }
        savedMuteStates.removeAll()
    }

    /// Releases mute override tracking for a specific device without keeping stale state.
    func clearSavedMute(for uid: String) {
        guard let state = savedMuteStates.removeValue(forKey: uid) else { return }
        let snapshot = currentSnapshot()
        guard let device = snapshot.inputs.first(where: { $0.uid == uid }) else { return }
        switch state {
        case .hardwareMute(let wasMuted, let elements):
            for element in elements {
                _ = Self.setMute(device.id, element: element, muted: wasMuted)
            }
        case .inputGain(let elements):
            for entry in elements {
                _ = Self.setVolumeScalar(device.id, element: entry.element, value: entry.value)
            }
        }
    }

    // MARK: - CoreAudio HAL Helpers

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &ids
        ) == noErr else {
            return []
        }
        return ids
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    private static func setDefaultDevice(selector: AudioObjectPropertySelector, deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            size,
            &id
        ) == noErr
    }

    private static func stringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        // CoreAudio returns a +1 retained CFString for string properties; takeRetainedValue avoids leaks.
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cf = value?.takeRetainedValue() else {
            return nil
        }
        return cf as String
    }

    private static func channelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let bufferListPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func transportInfo(_ deviceID: AudioDeviceID) -> (label: String, isBluetooth: Bool) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return ("Audio", false)
        }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return ("Bluetooth", true)
        case kAudioDeviceTransportTypeBuiltIn:
            return ("Built-in", false)
        case kAudioDeviceTransportTypeUSB:
            return ("USB", false)
        case kAudioDeviceTransportTypeHDMI:
            return ("HDMI", false)
        case kAudioDeviceTransportTypeDisplayPort:
            return ("DisplayPort", false)
        case kAudioDeviceTransportTypeAirPlay:
            return ("AirPlay", false)
        case kAudioDeviceTransportTypeAggregate:
            return ("Aggregate", false)
        case kAudioDeviceTransportTypeVirtual:
            return ("Virtual", false)
        default:
            return ("Audio", false)
        }
    }

    private static func settableInputElements(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> [AudioObjectPropertyElement]? {
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        if isInputPropertySettable(deviceID, selector: selector, element: master) {
            return [master]
        }
        let channels: [AudioObjectPropertyElement] = [1, 2].filter {
            isInputPropertySettable(deviceID, selector: selector, element: $0)
        }
        return channels.isEmpty ? nil : channels
    }

    private static func isInputPropertySettable(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr else {
            return false
        }
        return settable.boolValue
    }

    private static func getMute(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: element
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr else {
            return nil
        }
        return muted != 0
    }

    private static func setMute(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, muted: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: element
        )
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &value) == noErr
    }

    private static func getVolumeScalar(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: element
        )
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func setVolumeScalar(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, value: Float32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: element
        )
        var clamped = max(0.0, min(1.0, value))
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped) == noErr
    }
}
