import AppKit
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// Shared registry exposing the active `keep-awake` capability to `maitils://keep-awake/...` URL triggers.
@MainActor
final class KeepAwakeRegistry {
    static let shared = KeepAwakeRegistry()
    weak var active: GenericPureRustCapability?

    private init() {}

    func handleURL(_ url: URL, bypassExternalGate: Bool = false) -> Bool {
        active?.handleKeepAwakeURL(url, bypassExternalGate: bypassExternalGate) ?? false
    }
}

/// Snapshot of macOS power source state read from `IOKit.ps`.
struct PowerSourceSnapshot: Sendable {
    let onAC: Bool
    let batteryPercent: Int?
}

/// Manages a native macOS `IOPMAssertion`, optional auto-expiry timer, and optional closed-lid
/// sleep prevention via `pmset -a disablesleep 1/0` with event-driven `IOKit.ps` battery/AC guards
/// and crash recovery.
@MainActor
final class KeepAwakeService {
    private nonisolated static let sudoersTargetPath = "/etc/sudoers.d/maitils-pmset"
    private nonisolated static let pmsetPath = "/usr/bin/pmset"
    private nonisolated static let sudoPath = "/usr/bin/sudo"
    private nonisolated static let osascriptPath = "/usr/bin/osascript"

    private nonisolated static var cacheDirectoryURL: URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("maitils", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/maitils", isDirectory: true)
    }

    private nonisolated static var lidMarkerURL: URL {
        cacheDirectoryURL.appendingPathComponent("keep-awake-lid-active")
    }

    private nonisolated static var sudoersMarkerURL: URL {
        cacheDirectoryURL.appendingPathComponent("keep-awake-sudoers-installed")
    }

    private final class PowerCallbackBox: @unchecked Sendable {
        var handler: (@Sendable () -> Void)?
    }

    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var expiryTimer: DispatchSourceTimer?
    private var expiryDate: Date?

    private var preventLidSleepRequested = false
    private var onlyOnACPower = false
    private var lowBatteryCutoff = 20
    private var lidSleepDisabledByUs = false
    private var desiredLidSleepDisabled = false
    private var isApplyingDisablesleep = false

    private(set) var hasPasswordlessPmset = false
    private(set) var sudoersRuleInstalled = false
    private(set) var needsSleepRestore = false
    private var closedLidStatusNote: String?
    private(set) var closedLidIsWarning = false

    private let pmsetQueue = DispatchQueue(label: "com.maitils.keepawake.pmset")
    private let powerCallbackBox = PowerCallbackBox()
    private nonisolated(unsafe) var powerRunLoopSource: CFRunLoopSource?
    private let onStateChange: @MainActor () -> Void

    init(onStateChange: @escaping @MainActor () -> Void) {
        self.onStateChange = onStateChange
        refreshPmsetPrivilegeStatus()
        checkCrashRecovery()
    }

    deinit {
        powerCallbackBox.handler = nil
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            powerRunLoopSource = nil
        }
    }

    var isActive: Bool { hasAssertion }
    var isPreventLidSleepRequested: Bool { preventLidSleepRequested }
    var closedLidActive: Bool { hasAssertion && preventLidSleepRequested && lidSleepDisabledByUs }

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

    var closedLidStatusSummary: String {
        if needsSleepRestore {
            return closedLidStatusNote ?? "SleepDisabled still active — click Restore Sleep"
        }
        if let note = closedLidStatusNote {
            return note
        }
        if hasAssertion && preventLidSleepRequested {
            if lidSleepDisabledByUs {
                return "Active (Lid-Close Disabled)"
            }
            if isApplyingDisablesleep {
                return "Applying…"
            }
            return "Pending Authorization"
        }
        if preventLidSleepRequested {
            return "Ready (Starts with Keep Awake)"
        }
        return "Off"
    }

    /// Updates assertion state, timer duration, and closed-lid safety settings without needlessly
    /// toggling `pmset -a disablesleep` when only duration or display sleep changes.
    func update(
        active: Bool,
        minutes: Int?,
        allowDisplaySleep: Bool,
        preventLidSleep: Bool = false,
        onlyOnACPower: Bool = false,
        lowBatteryCutoff: Int = 20
    ) {
        self.preventLidSleepRequested = preventLidSleep
        self.onlyOnACPower = onlyOnACPower
        self.lowBatteryCutoff = min(95, max(0, lowBatteryCutoff))

        guard active else {
            release(allowInteractivePrompt: true, synchronousForShutdown: false)
            onStateChange()
            return
        }

        // Refresh the power assertion and expiry timer cleanly.
        releaseAssertionOnly()
        let assertionType = (
            allowDisplaySleep
                ? kIOPMAssertionTypePreventUserIdleSystemSleep
                : kIOPMAssertionTypePreventUserIdleDisplaySleep
        ) as CFString
        let reason = "Maitils Keep Awake" as CFString
        var createdID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            assertionType,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &createdID
        )
        guard status == kIOReturnSuccess else {
            stopPowerMonitoring()
            onStateChange()
            return
        }

        assertionID = createdID
        hasAssertion = true
        scheduleExpiryTimer(minutes: minutes)

        if preventLidSleep {
            startPowerMonitoring()
            evaluatePowerSafety(allowInteractivePrompt: true)
        } else {
            stopPowerMonitoring()
            closedLidStatusNote = nil
            closedLidIsWarning = false
            if lidSleepDisabledByUs || desiredLidSleepDisabled {
                applyDisablesleep(false, allowInteractivePrompt: true)
            }
        }

        onStateChange()
    }

    /// Releases the power assertion, stops power monitoring, and restores `disablesleep 0` if needed.
    func release(allowInteractivePrompt: Bool = true, synchronousForShutdown: Bool = false) {
        releaseAssertionOnly()
        stopPowerMonitoring()

        let shouldRestore = lidSleepDisabledByUs || desiredLidSleepDisabled
        guard shouldRestore else {
            return
        }

        desiredLidSleepDisabled = false
        if synchronousForShutdown {
            let result = pmsetQueue.sync {
                Self.executeDisablesleep(false, allowInteractivePrompt: true)
            }
            if result.succeeded {
                lidSleepDisabledByUs = false
                needsSleepRestore = false
                closedLidStatusNote = nil
                closedLidIsWarning = false
            } else {
                needsSleepRestore = true
                closedLidIsWarning = true
                closedLidStatusNote = "SleepDisabled still active — click Restore Sleep"
            }
        } else {
            applyDisablesleep(false, allowInteractivePrompt: allowInteractivePrompt)
        }
    }

    /// Refreshes whether `/usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0/1` is currently permitted.
    func refreshPmsetPrivilegeStatus() {
        let ruleMarkerExists = FileManager.default.fileExists(atPath: Self.sudoersMarkerURL.path)
        pmsetQueue.async { [weak self] in
            let canDisable0 = Self.checkSudoAllowed(value: "0")
            let canDisable1 = Self.checkSudoAllowed(value: "1")
            let passwordless = canDisable0 && canDisable1
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasPasswordlessPmset = passwordless
                self.sudoersRuleInstalled = ruleMarkerExists && passwordless
                self.onStateChange()
            }
        }
    }

    /// Prompts once for administrator privileges to install a `visudo`-validated rule scoped strictly
    /// to `/usr/bin/pmset -a disablesleep 0` and `/usr/bin/pmset -a disablesleep 1`.
    func installPasswordlessRule() {
        let username = NSUserName()
        guard username.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            closedLidIsWarning = true
            closedLidStatusNote = "Invalid macOS username for sudoers rule"
            onStateChange()
            return
        }

        let target = Self.sudoersTargetPath
        let shellScript = """
        TMP=$(/usr/bin/mktemp /tmp/maitils-pmset.XXXXXX) && \
        printf '%s ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\\n' '\(username)' > "$TMP" && \
        /bin/chmod 0440 "$TMP" && \
        /usr/sbin/visudo -cf "$TMP" && \
        /usr/sbin/chown root:wheel "$TMP" && \
        /bin/mv "$TMP" '\(target)' || { /bin/rm -f "$TMP"; exit 1; }
        """

        pmsetQueue.async { [weak self] in
            let result = Self.runPrivilegedShell(shellScript)
            let can0 = Self.checkSudoAllowed(value: "0")
            let can1 = Self.checkSudoAllowed(value: "1")
            let passwordless = can0 && can1
            if result.succeeded && passwordless {
                Self.writeMarker(Self.sudoersMarkerURL, content: "1\n")
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasPasswordlessPmset = passwordless
                self.sudoersRuleInstalled = result.succeeded && passwordless
                if result.succeeded && passwordless {
                    if self.closedLidIsWarning && !self.needsSleepRestore {
                        self.closedLidIsWarning = false
                        self.closedLidStatusNote = nil
                    }
                } else {
                    self.closedLidIsWarning = true
                    self.closedLidStatusNote = Self.friendlyError(from: result, fallback: "Failed to install passwordless rule")
                }
                self.onStateChange()
            }
        }
    }

    /// Removes `/etc/sudoers.d/maitils-pmset` with an administrator prompt.
    func removePasswordlessRule() {
        let shellScript = "/bin/rm -f '\(Self.sudoersTargetPath)'"
        pmsetQueue.async { [weak self] in
            let result = Self.runPrivilegedShell(shellScript)
            if result.succeeded {
                Self.removeMarker(Self.sudoersMarkerURL)
            }
            let passwordless = Self.checkSudoAllowed(value: "0") && Self.checkSudoAllowed(value: "1")
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasPasswordlessPmset = passwordless
                self.sudoersRuleInstalled = false
                if !result.succeeded {
                    self.closedLidIsWarning = true
                    self.closedLidStatusNote = Self.friendlyError(from: result, fallback: "Failed to remove passwordless rule")
                } else if self.closedLidIsWarning && !self.needsSleepRestore {
                    self.closedLidIsWarning = false
                    self.closedLidStatusNote = nil
                }
                self.onStateChange()
            }
        }
    }

    /// Interactively restores `pmset -a disablesleep 0` (used by the **Restore Sleep** warning button).
    func restoreSystemSleepInteractive() {
        desiredLidSleepDisabled = false
        applyDisablesleep(false, allowInteractivePrompt: true)
    }

    private func releaseAssertionOnly() {
        expiryTimer?.cancel()
        expiryTimer = nil
        expiryDate = nil
        if hasAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            hasAssertion = false
        }
    }

    private func scheduleExpiryTimer(minutes: Int?) {
        guard let minutes, minutes > 0 else {
            expiryDate = nil
            return
        }
        expiryDate = Date().addingTimeInterval(Double(minutes) * 60.0)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(minutes * 60))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.release(allowInteractivePrompt: false, synchronousForShutdown: false)
                self.onStateChange()
            }
        }
        timer.resume()
        expiryTimer = timer
    }

    private func checkCrashRecovery() {
        guard FileManager.default.fileExists(atPath: Self.lidMarkerURL.path) else {
            return
        }
        pmsetQueue.async { [weak self] in
            let sleepDisabled = Self.readSystemSleepDisabled()
            if sleepDisabled == 1 {
                let restore = Self.executeDisablesleep(false, allowInteractivePrompt: false)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if restore.succeeded {
                        self.lidSleepDisabledByUs = false
                        self.needsSleepRestore = false
                        self.closedLidIsWarning = false
                        self.closedLidStatusNote = "Restored system sleep after previous exit"
                    } else {
                        self.lidSleepDisabledByUs = true
                        self.needsSleepRestore = true
                        self.closedLidIsWarning = true
                        self.closedLidStatusNote = "SleepDisabled left active — click Restore Sleep"
                    }
                    self.onStateChange()
                }
            } else {
                Self.removeMarker(Self.lidMarkerURL)
            }
        }
    }

    private func applyDisablesleep(_ disable: Bool, allowInteractivePrompt: Bool) {
        desiredLidSleepDisabled = disable
        if disable && lidSleepDisabledByUs {
            closedLidStatusNote = nil
            closedLidIsWarning = false
            return
        }
        if !disable && !lidSleepDisabledByUs && !needsSleepRestore {
            closedLidStatusNote = nil
            closedLidIsWarning = false
            return
        }

        isApplyingDisablesleep = true
        pmsetQueue.async { [weak self] in
            let result = Self.executeDisablesleep(disable, allowInteractivePrompt: allowInteractivePrompt)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isApplyingDisablesleep = false
                if result.succeeded {
                    self.lidSleepDisabledByUs = disable
                    self.needsSleepRestore = false
                    self.closedLidIsWarning = false
                    self.closedLidStatusNote = nil
                } else if !disable {
                    self.needsSleepRestore = true
                    self.closedLidIsWarning = true
                    self.closedLidStatusNote = allowInteractivePrompt
                        ? Self.friendlyError(from: result, fallback: "SleepDisabled still active — click Restore Sleep")
                        : "SleepDisabled still active — click Restore Sleep"
                } else {
                    self.closedLidIsWarning = true
                    self.closedLidStatusNote = allowInteractivePrompt
                        ? Self.friendlyError(from: result, fallback: "Authorization required")
                        : "Needs authorization (enable passwordless rule)"
                }
                self.onStateChange()
            }
        }
    }

    private func startPowerMonitoring() {
        guard powerRunLoopSource == nil else { return }
        powerCallbackBox.handler = { [weak self] in
            Task { @MainActor [weak self] in
                self?.evaluatePowerSafety(allowInteractivePrompt: false)
            }
        }
        let refcon = Unmanaged.passUnretained(powerCallbackBox).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let box = Unmanaged<PowerCallbackBox>.fromOpaque(context).takeUnretainedValue()
            box.handler?()
        }, refcon)?.takeRetainedValue() else {
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerRunLoopSource = source
    }

    private func stopPowerMonitoring() {
        powerCallbackBox.handler = nil
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            powerRunLoopSource = nil
        }
    }

    private func evaluatePowerSafety(allowInteractivePrompt: Bool) {
        guard hasAssertion && preventLidSleepRequested else { return }
        let snapshot = Self.currentPowerSnapshot()

        if lowBatteryCutoff > 0,
           !snapshot.onAC,
           let pct = snapshot.batteryPercent,
           pct <= lowBatteryCutoff {
            release(allowInteractivePrompt: false, synchronousForShutdown: false)
            closedLidIsWarning = true
            closedLidStatusNote = "Auto-stopped · Battery \(pct)% ≤ \(lowBatteryCutoff)%"
            onStateChange()
            return
        }

        if onlyOnACPower && !snapshot.onAC {
            if lidSleepDisabledByUs || desiredLidSleepDisabled {
                applyDisablesleep(false, allowInteractivePrompt: false)
            }
            closedLidIsWarning = true
            closedLidStatusNote = "Paused · On Battery (AC required)"
            onStateChange()
            return
        }

        closedLidIsWarning = false
        closedLidStatusNote = nil
        applyDisablesleep(true, allowInteractivePrompt: allowInteractivePrompt)
    }

    private nonisolated static func currentPowerSnapshot() -> PowerSourceSnapshot {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return PowerSourceSnapshot(onAC: true, batteryPercent: nil)
        }

        var onAC = true
        var batteryPercent: Int?

        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let state = desc[kIOPSPowerSourceStateKey] as? String {
                onAC = (state == kIOPSACPowerValue)
            }
            if let type = desc[kIOPSTypeKey] as? String,
               type == kIOPSInternalBatteryType,
               let current = desc[kIOPSCurrentCapacityKey] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
               maxCap > 0 {
                batteryPercent = Int((Double(current) / Double(maxCap) * 100.0).rounded())
            }
        }
        return PowerSourceSnapshot(onAC: onAC, batteryPercent: batteryPercent)
    }

    private nonisolated static func checkSudoAllowed(value: String) -> Bool {
        let result = ProcessRunner.run(sudoPath, arguments: ["-n", "-l", pmsetPath, "-a", "disablesleep", value])
        return result.succeeded
    }

    private nonisolated static func readSystemSleepDisabled() -> Int? {
        let result = ProcessRunner.run(pmsetPath, arguments: ["-g"])
        guard result.succeeded else { return nil }
        for line in result.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SleepDisabled") {
                if let last = trimmed.split(whereSeparator: { $0.isWhitespace }).last {
                    return Int(last)
                }
            }
        }
        return nil
    }

    private nonisolated static func executeDisablesleep(_ disable: Bool, allowInteractivePrompt: Bool) -> ProcessResult {
        let value = disable ? "1" : "0"
        let silent = ProcessRunner.run(sudoPath, arguments: ["-n", pmsetPath, "-a", "disablesleep", value])
        let finalResult: ProcessResult
        if silent.succeeded || !allowInteractivePrompt {
            finalResult = silent
        } else {
            finalResult = runPrivilegedShell("\(pmsetPath) -a disablesleep \(value)")
        }

        if finalResult.succeeded {
            if disable {
                writeMarker(lidMarkerURL, content: "1\n")
            } else {
                removeMarker(lidMarkerURL)
            }
        }
        return finalResult
    }

    private nonisolated static func runPrivilegedShell(_ shellScript: String) -> ProcessResult {
        let escaped = shellScript
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        return ProcessRunner.run(osascriptPath, arguments: ["-e", appleScript])
    }

    private nonisolated static func friendlyError(from result: ProcessResult, fallback: String) -> String {
        let combined = result.stderr.isEmpty ? result.stdout : result.stderr
        if combined.contains("-128") || combined.localizedCaseInsensitiveContains("cancel") {
            return "Authorization cancelled"
        }
        return fallback
    }

    private nonisolated static func writeMarker(_ url: URL, content: String) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? content.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    private nonisolated static func removeMarker(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
