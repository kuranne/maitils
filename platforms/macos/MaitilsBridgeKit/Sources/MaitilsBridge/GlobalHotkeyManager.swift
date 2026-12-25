import Carbon.HIToolbox
import Foundation

/// Registers and dispatches global macOS hotkeys via Carbon `RegisterEventHotKey`.
/// Works seamlessly with Option/Control/Command/Shift and our Super Key (`⌃⌥⌘`) chord.
@MainActor
public final class GlobalHotkeyManager {
    /// Callback fired on the main actor when a registered hotkey is pressed.
    public typealias Handler = @MainActor @Sendable () -> Void

    private let signature: OSType

    private final class CallbackBox: @unchecked Sendable {
        let signature: OSType
        var handlers: [UInt32: @Sendable () -> Void] = [:]

        init(signature: OSType) {
            self.signature = signature
        }
    }

    private let callbackBox: CallbackBox
    private nonisolated(unsafe) var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?

    /// Creates an empty hotkey manager using a caller-supplied 4-byte Carbon signature.
    public init(signature: OSType = 0x4D54_4C53) {
        self.signature = signature
        self.callbackBox = CallbackBox(signature: signature)
    }

    deinit {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Replaces all registered global hotkeys with the supplied list of `(id, binding, handler)`.
    /// Returns a map of binding IDs to `OSStatus` codes for any hotkeys that failed to register.
    @discardableResult
    public func replaceBindings(_ items: [(id: UInt32, binding: HotkeyBindingDTO, handler: Handler)]) -> [UInt32: OSStatus] {
        unregisterAll()
        let active = items.filter { $0.binding.enabled && $0.binding.modifiers != 0 }
        guard !active.isEmpty else { return [:] }

        installEventHandlerIfNeeded()

        var failed: [UInt32: OSStatus] = [:]
        for item in active {
            var hotKeyRef: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: signature, id: item.id)
            let status = RegisterEventHotKey(
                UInt32(item.binding.keyCode),
                carbonModifiers(from: item.binding.modifiers),
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if status == noErr, let hotKeyRef {
                hotKeyRefs[item.id] = hotKeyRef
                let mainHandler = item.handler
                callbackBox.handlers[item.id] = {
                    Task { @MainActor in
                        mainHandler()
                    }
                }
            } else {
                failed[item.id] = status
            }
        }
        return failed
    }

    /// Unregisters every active global hotkey without tearing down the shared handler.
    public func unregisterAll() {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        callbackBox.handlers.removeAll()
    }

    /// Installs the Carbon hotkey event handler once for this manager instance.
    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let refcon = Unmanaged.passUnretained(callbackBox).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard err == noErr, hotKeyID.signature == box.signature else {
                return OSStatus(eventNotHandledErr)
            }
            box.handlers[hotKeyID.id]?()
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            refcon,
            &eventHandlerRef
        )
    }

    /// Converts Maitils modifier bitmasks (`CTRL=1, ALT=2, CMD=4, SHIFT=8`) into Carbon modifier flags.
    private func carbonModifiers(from mask: UInt8) -> UInt32 {
        var result: UInt32 = 0
        if (mask & (1 << 0)) != 0 { result |= UInt32(controlKey) }
        if (mask & (1 << 1)) != 0 { result |= UInt32(optionKey) }
        if (mask & (1 << 2)) != 0 { result |= UInt32(cmdKey) }
        if (mask & (1 << 3)) != 0 { result |= UInt32(shiftKey) }
        return result
    }
}
