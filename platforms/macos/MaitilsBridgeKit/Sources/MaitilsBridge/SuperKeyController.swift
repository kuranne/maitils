import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

/// Shared CoreGraphics event tag marking keystrokes synthesized by Maitils modules.
public enum MaitilsSyntheticEvent {
    /// Magic user-data value so `SuperKeyController`'s `CGEventTap` passes Maitils's own
    /// synthetic keystrokes (quick-tap Escape/CapsLock and Clipboard `⌘V`) through untouched.
    public static let tag: Int64 = 0x4D41_4954_494C_5301
}

/// Hot-path context passed into the `CGEventTap` C callback without actor hops or allocations.
private final class SuperKeyTapContext: @unchecked Sendable {
    /// Device-dependent modifier flag bitmasks for side-specific macOS keys.
    static let rightOptionMask: UInt64 = 0x0000_0040
    static let rightCommandMask: UInt64 = 0x0000_0010
    static let rightControlMask: UInt64 = 0x0000_2000
    static let leftControlMask: UInt64 = 0x0000_0001

    let runtime: RustRuntime
    var triggerKey: String
    var eventTap: CFMachPort?
    private var lastTriggerPressed = false

    init(runtime: RustRuntime, triggerKey: String) {
        self.runtime = runtime
        self.triggerKey = triggerKey
    }

    /// Handles one incoming CoreGraphics keyboard event synchronously on the tap thread.
    func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lastTriggerPressed = false
            runtime.resetSuperKeyState()
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Let our own synthesized Escape / CapsLock / Cmd+V keystrokes bypass the tap.
        if event.getIntegerValueField(.eventSourceUserData) == MaitilsSyntheticEvent.tag {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let timestampMs = UInt64(DispatchTime.now().uptimeNanoseconds / 1_000_000)

        let eventKind: SuperKeyEventKind
        if triggerKey == "caps_lock" {
            // Caps Lock is HID-remapped to F18 (keyCode 79).
            if keyCode == 79 && (type == .keyDown || type == .keyUp) {
                eventKind = (type == .keyDown) ? .triggerDown : .triggerUp
            } else if type == .keyDown {
                eventKind = .otherKeyDown
            } else if type == .keyUp {
                eventKind = .otherKeyUp
            } else {
                eventKind = .otherModifierChanged
            }
        } else {
            guard let (targetCode, targetFlagMask) = modifierSpec(for: triggerKey) else {
                return Unmanaged.passUnretained(event)
            }
            if type == .flagsChanged {
                if keyCode == targetCode {
                    let isDown = (event.flags.rawValue & targetFlagMask) != 0
                    guard isDown != lastTriggerPressed else {
                        return nil
                    }
                    lastTriggerPressed = isDown
                    eventKind = isDown ? .triggerDown : .triggerUp
                } else {
                    eventKind = .otherModifierChanged
                }
            } else if type == .keyDown {
                eventKind = .otherKeyDown
            } else if type == .keyUp {
                eventKind = .otherKeyUp
            } else {
                return Unmanaged.passUnretained(event)
            }
        }

        let action = runtime.handleSuperKeyEvent(eventKind, timestampMs: timestampMs)
        switch action {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .suppress:
            return nil
        case .injectModifiers(let mask):
            event.flags = applyingModifierMask(mask, onto: event.flags)
            return Unmanaged.passUnretained(event)
        case .emitTapKey(let tapKeyCode):
            postSyntheticKey(tapKeyCode)
            return nil
        }
    }

    /// Resets cached side-specific key state when hooks stop or reload.
    func reset() {
        lastTriggerPressed = false
        runtime.resetSuperKeyState()
    }

    /// Maps a configured modifier trigger name to `(virtualKeyCode, deviceFlagMask)`.
    private func modifierSpec(for key: String) -> (UInt16, UInt64)? {
        switch key {
        case "right_option":
            return (61, Self.rightOptionMask)
        case "right_command":
            return (54, Self.rightCommandMask)
        case "right_control":
            return (62, Self.rightControlMask)
        case "left_control":
            return (59, Self.leftControlMask)
        default:
            return nil
        }
    }

    /// Inserts the Rust-supplied Super/Hyper bitmask while preserving physically held modifiers.
    private func applyingModifierMask(_ mask: UInt8, onto existing: CGEventFlags) -> CGEventFlags {
        var flags = existing
        // Clear the raw device-dependent right-option bit so consumers do not see stale Alt state.
        if triggerKey == "right_option" {
            flags.remove(CGEventFlags(rawValue: Self.rightOptionMask))
        }
        if (mask & (1 << 0)) != 0 { flags.insert(.maskControl) }
        if (mask & (1 << 1)) != 0 { flags.insert(.maskAlternate) }
        if (mask & (1 << 2)) != 0 { flags.insert(.maskCommand) }
        if (mask & (1 << 3)) != 0 { flags.insert(.maskShift) }
        return flags
    }

    /// Posts a tagged synthetic press-and-release keystroke for quick taps.
    private func postSyntheticKey(_ keyCode: UInt16) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.setIntegerValueField(.eventSourceUserData, value: MaitilsSyntheticEvent.tag)
            up.setIntegerValueField(.eventSourceUserData, value: MaitilsSyntheticEvent.tag)
            down.post(tap: .cgSessionEventTap)
            up.post(tap: .cgSessionEventTap)
        }
    }
}

/// Native macOS controller for the `Super Key` module (`CGEventTap` + optional `hidutil` remap).
@MainActor
public final class SuperKeyController: ObservableObject {
    /// Shared Rust core runtime handle.
    public let runtime: RustRuntime

    /// Resolved filesystem path to `modules/superkey.toml`.
    @Published public private(set) var configPath: String = ""

    /// Most recent config load or save error message, if any.
    @Published public private(set) var lastConfigError: String?

    /// Whether the Super Key module is enabled.
    @Published public var isEnabled: Bool = true {
        didSet {
            guard !suppressUpdates, oldValue != isEnabled else { return }
            persistNow(reconfigureHooks: true)
        }
    }

    /// Physical trigger key identifier.
    @Published public var triggerKey: String = "right_option" {
        didSet {
            guard !suppressUpdates, oldValue != triggerKey else { return }
            persistNow(reconfigureHooks: true)
        }
    }

    /// Include Shift (`⇧`) in the injected chord (`⌃⌥⇧⌘` Hyper vs `⌃⌥⌘` Super).
    @Published public var includeShift: Bool = false {
        didSet {
            guard !suppressUpdates, oldValue != includeShift else { return }
            persistNow(reconfigureHooks: false)
        }
    }

    /// Quick-tap action (`escape`, `caps_lock`, `none`).
    @Published public var tapAction: String = "escape" {
        didSet {
            guard !suppressUpdates, oldValue != tapAction else { return }
            persistNow(reconfigureHooks: false)
        }
    }

    /// Maximum tap duration in milliseconds (`50...1000`).
    @Published public var tapTimeoutMs: Int = 250 {
        didSet {
            let clamped = min(1000, max(50, tapTimeoutMs))
            if clamped != tapTimeoutMs {
                tapTimeoutMs = clamped
                return
            }
            guard !suppressUpdates else { return }
            scheduleDebouncedPersist()
        }
    }

    /// Whether macOS Accessibility permission has been granted to Maitils.
    @Published public private(set) var hasAccessibilityPermission: Bool = false

    /// Whether the `CGEventTap` hook is currently active on the main run loop.
    @Published public private(set) var isEventTapActive: Bool = false

    /// Human-readable description of the most recent status update.
    @Published public private(set) var lastEventNote: String = "Ready"

    /// Short status badge text displayed in the Feature Hub and sidebar.
    public var statusBadgeText: String {
        if !isEnabled {
            return "Disabled"
        }
        if !hasAccessibilityPermission && enableSystemHooks {
            return "Needs Permission"
        }
        return isEventTapActive ? "Running" : "Idle"
    }

    private let enableSystemHooks: Bool
    private var suppressUpdates = false
    private var pendingSaveTask: Task<Void, Never>?
    private var tapContext: SuperKeyTapContext?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var didApplyHIDRemap = false
    private nonisolated(unsafe) var activeObserver: NSObjectProtocol?

    /// Creates a `SuperKeyController` synchronized with `runtime`.
    public init(runtime: RustRuntime, enableSystemHooks: Bool = true) {
        self.runtime = runtime
        self.enableSystemHooks = enableSystemHooks

        if let snapshot = runtime.getState() {
            applySnapshot(snapshot)
        }

        if enableSystemHooks {
            refreshPermissionStatus()
            observeAppActivation()
            reconfigureSystemHooks()
        }
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    /// Applies an external reload result dispatched by the shared `ConfigFileWatcher`.
    public func applyExternalReload(_ result: OperationResultDTO) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        applySnapshot(result.state)
        if let error = result.error {
            lastConfigError = error
        }
        if result.superKeyReconfigureNeeded && enableSystemHooks {
            reconfigureSystemHooks()
        }
    }

    /// Refreshes Accessibility permission status and activates the tap when newly granted.
    public func refreshPermissionStatus() {
        guard enableSystemHooks else { return }
        let trusted = AXIsProcessTrusted()
        let changed = (trusted != hasAccessibilityPermission)
        hasAccessibilityPermission = trusted
        if changed || (trusted && isEnabled && !isEventTapActive) {
            reconfigureSystemHooks()
        }
    }

    /// Prompts macOS for Accessibility permission via the system dialog.
    public func requestAccessibilityPermission() {
        guard enableSystemHooks else { return }
        // Use the literal key to avoid Swift 6 concurrency warnings on the C global symbol.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissionStatus()
    }

    /// Opens macOS System Settings directly to Privacy & Security → Accessibility.
    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Immediately flushes any debounced tap timeout edits to disk.
    public func commitPendingEditsImmediately() {
        guard let pendingSaveTask else { return }
        pendingSaveTask.cancel()
        self.pendingSaveTask = nil
        persistNow(reconfigureHooks: false)
    }

    /// Opens `modules/superkey.toml` in the user's default editor.
    public func openConfigFile() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
    }

    /// Reveals `modules/superkey.toml` in Finder.
    public func revealConfigInFinder() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
    }

    /// Restores default `Super Key` settings (preserving `enabled`).
    public func resetDefaults() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard let result = runtime.resetSuperKeyDefaults() else { return }
        applySnapshot(result.state)
        if result.superKeyReconfigureNeeded && enableSystemHooks {
            reconfigureSystemHooks()
        }
    }

    /// Flushes pending edits, removes the event tap, and clears any temporary HID remap.
    public func shutdown() {
        commitPendingEditsImmediately()
        stopEventTap()
        clearHIDRemapIfNeeded()
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
    }

    /// Copies the `Super Key` slice of a Rust snapshot into `@Published` properties.
    private func applySnapshot(_ snapshot: RuntimeStateSnapshot) {
        suppressUpdates = true
        configPath = snapshot.superKeyConfigPath
        lastConfigError = snapshot.lastConfigError
        let cfg = snapshot.superKeyConfig
        isEnabled = cfg.enabled
        triggerKey = cfg.triggerKey
        includeShift = cfg.includeShift
        tapAction = cfg.tapAction
        tapTimeoutMs = Int(cfg.tapTimeoutMs)
        lastEventNote = snapshot.superKeyStatus.lastEventNote
        suppressUpdates = false
    }

    /// Schedules a debounced config save for numeric text field edits.
    private func scheduleDebouncedPersist() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingSaveTask = nil
            self.persistNow(reconfigureHooks: false)
        }
    }

    /// Persists `SuperKeyConfigDTO` to Rust and optionally reconfigures macOS event hooks.
    private func persistNow(reconfigureHooks: Bool) {
        let dto = SuperKeyConfigDTO(
            enabled: isEnabled,
            triggerKey: triggerKey,
            includeShift: includeShift,
            tapAction: tapAction,
            tapTimeoutMs: UInt64(min(1000, max(50, tapTimeoutMs)))
        )
        guard let result = runtime.saveSuperKeyConfig(dto) else { return }
        lastConfigError = result.error ?? result.state.lastConfigError
        lastEventNote = result.state.superKeyStatus.lastEventNote

        if (reconfigureHooks || result.superKeyReconfigureNeeded) && enableSystemHooks {
            reconfigureSystemHooks()
        }
    }

    /// Re-attaches `CGEventTap` and updates optional `hidutil` remapping to match current settings.
    private func reconfigureSystemHooks() {
        guard enableSystemHooks else { return }
        stopEventTap()

        guard isEnabled else {
            clearHIDRemapIfNeeded()
            lastEventNote = "Module disabled"
            return
        }

        if triggerKey == "caps_lock" {
            applyCapsLockHIDRemap()
        } else {
            clearHIDRemapIfNeeded()
        }

        hasAccessibilityPermission = AXIsProcessTrusted()
        guard hasAccessibilityPermission else {
            lastEventNote = "Grant Accessibility permission to enable Super Key"
            return
        }

        startEventTap()
    }

    /// Creates and attaches the global `CGEventTap` to the main run loop.
    private func startEventTap() {
        let context = SuperKeyTapContext(runtime: runtime, triggerKey: triggerKey)
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        let eventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let ctx = Unmanaged<SuperKeyTapContext>.fromOpaque(userInfo).takeUnretainedValue()
            return ctx.handle(proxy: proxy, type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: refcon
        ) else {
            isEventTapActive = false
            lastEventNote = "Failed to create CGEventTap (check Accessibility permission)"
            return
        }

        context.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        tapContext = context
        eventTap = tap
        runLoopSource = source
        isEventTapActive = true
        lastEventNote = "Listening"
    }

    /// Detaches and invalidates the active `CGEventTap`.
    private func stopEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        tapContext?.reset()
        tapContext = nil
        isEventTapActive = false
    }

    /// Temporarily remaps Caps Lock (`0x700000039`) to F18 (`0x70000006D`) via `hidutil`.
    private func applyCapsLockHIDRemap() {
        let json = #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0x700000039,"HIDKeyboardModifierMappingDst":0x70000006D}]}"#
        if runHidutil(mappingJSON: json) {
            didApplyHIDRemap = true
        }
    }

    /// Restores default HID key mapping only if Maitils previously applied a Caps Lock remap.
    private func clearHIDRemapIfNeeded() {
        guard didApplyHIDRemap else { return }
        let json = #"{"UserKeyMapping":[]}"#
        if runHidutil(mappingJSON: json) {
            didApplyHIDRemap = false
        }
    }

    /// Invokes `/usr/bin/hidutil property --set <mappingJSON>`.
    private func runHidutil(mappingJSON: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = ["property", "--set", mappingJSON]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            lastEventNote = "hidutil error: \(error.localizedDescription)"
            return false
        }
    }

    /// Re-checks Accessibility permission whenever the user returns to Maitils from System Settings.
    private func observeAppActivation() {
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissionStatus()
            }
        }
    }
}
