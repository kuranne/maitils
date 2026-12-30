import AppKit
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Native macOS host capability powering the pure-Rust `Screen OCR & QR` plugin (`kuranne/screen-ocr`).
///
/// Zero idle overhead: registers only global hotkeys while enabled (no timers or background watchers).
@Observable
@MainActor
final class ScreenOCRCapability: HostPluginCapability {
    static let defaultCaptureHotkey = HotkeyBindingDTO(
        keyCode: 31, // 'O'
        modifiers: 10, // ALT (2) | SHIFT (8)
        display: "⌥⇧O",
        enabled: true
    )

    let id = "kuranne/screen-ocr"

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4F43) // 'MTOC'
    @ObservationIgnored private let selectionOverlay = ScreenSelectionOverlayController()
    @ObservationIgnored private let toastController = DockToastController()
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()

    private(set) var stateRevision: UInt64 = 0
    private(set) var hasScreenRecording: Bool = VisionOCRService.hasScreenRecordingPermission()
    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var lastResult: String = ""
    private var lastKind: String = ""
    private var lastSafeURL: URL?
    private var isCaptureInProgress: Bool = false
    private var activeTask: Task<Void, Never>?
    private var hotkeyErrorMessage: String?

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            if !newValue {
                selectionOverlay.cancel()
                activeTask?.cancel()
                activeTask = nil
                isCaptureInProgress = false
            }
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var needsAttention: Bool { enabled && !hasScreenRecording }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var accurate: Bool {
        (values["recognition_level"] as? String) != "fast"
    }

    var autoDetectLanguages: Bool {
        (values["auto_detect_languages"] as? Bool) ?? true
    }

    var languages: [String] {
        let raw = (values["languages"] as? [String]) ?? []
        return raw.isEmpty ? ["th-TH", "en-US"] : raw
    }

    var keepLineBreaks: Bool {
        (values["keep_line_breaks"] as? Bool) ?? true
    }

    var scanQRCodes: Bool {
        (values["scan_qr_codes"] as? Bool) ?? true
    }

    var autoOpenQRURLs: Bool {
        (values["auto_open_qr_urls"] as? Bool) ?? false
    }

    var showToast: Bool {
        (values["show_toast"] as? Bool) ?? true
    }

    var toastPosition: DockToastPosition {
        ((values["toast_position"] as? String) == "dock") ? .dock : .notch
    }

    var playSound: Bool {
        (values["play_sound"] as? Bool) ?? false
    }

    var allowUrlTriggers: Bool {
        (values["allow_url_triggers"] as? Bool) ?? false
    }

    var captureHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "capture_hotkey", fallback: Self.defaultCaptureHotkey) }
        set {
            writeHotkey(key: "capture_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var clipboardHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "clipboard_hotkey", fallback: .unassigned) }
        set {
            writeHotkey(key: "clipboard_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var qrHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "qr_hotkey", fallback: .unassigned) }
        set {
            writeHotkey(key: "qr_hotkey", binding: newValue)
            persistConfig()
            syncHotkeys()
            notifyChanged()
        }
    }

    var hotkeyError: String? { hotkeyErrorMessage }

    init(runtime: RustRuntime) {
        self.runtime = runtime
        if let loaded = runtime.readPluginConfig(id: id) {
            self.configPath = loaded.path
            self.values = loaded.config
            self.enabled = (loaded.config["enabled"] as? Bool) ?? false
        } else {
            self.values = Self.defaultConfigValues(enabled: false)
            persistConfig()
        }
        syncHotkeys()
    }

    // MARK: - HostPluginCapability

    func contextJSON() -> String {
        let dict: [String: Any] = [
            "enabled": enabled,
            "has_screen_recording": hasScreenRecording,
            "last_result": lastResult,
            "last_kind": lastKind,
            "last_safe_url": lastSafeURL?.absoluteString ?? "",
            "recognition_level": accurate ? "accurate" : "fast",
            "auto_detect_languages": autoDetectLanguages,
            "languages": languages,
            "keep_line_breaks": keepLineBreaks,
            "scan_qr_codes": scanQRCodes,
            "auto_open_qr_urls": autoOpenQRURLs,
            "show_toast": showToast,
            "toast_position": toastPosition.rawValue,
            "play_sound": playSound,
            "allow_url_triggers": allowUrlTriggers,
            "config_path": configPath,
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
                case ("auto_detect_languages", .bool(let v)),
                     ("keep_line_breaks", .bool(let v)),
                     ("scan_qr_codes", .bool(let v)),
                     ("auto_open_qr_urls", .bool(let v)),
                     ("show_toast", .bool(let v)),
                     ("play_sound", .bool(let v)),
                     ("allow_url_triggers", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("recognition_level", .string(let v)):
                    values[key] = (v == "fast") ? "fast" : "accurate"
                    persistConfig()
                case ("toast_position", .string(let v)):
                    values[key] = (v == "dock") ? "dock" : "notch"
                    persistConfig()
                default:
                    break
                }
            case .listAdd(let key, let value) where key == "languages":
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                var list = (values["languages"] as? [String]) ?? ["th-TH", "en-US"]
                if !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    list.append(trimmed)
                    values["languages"] = list
                    persistConfig()
                }
            case .listRemove(let key, let value) where key == "languages":
                var list = (values["languages"] as? [String]) ?? ["th-TH", "en-US"]
                list.removeAll { $0 == value }
                values["languages"] = list
                persistConfig()
            case .listReplace(let key, let oldValue, let newValue) where key == "languages":
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                var list = (values["languages"] as? [String]) ?? ["th-TH", "en-US"]
                if let idx = list.firstIndex(of: oldValue) {
                    list[idx] = trimmed
                    values["languages"] = list
                    persistConfig()
                }
            case .listMove(let key, let fromIndex, let toIndex) where key == "languages":
                var list = (values["languages"] as? [String]) ?? ["th-TH", "en-US"]
                guard list.indices.contains(fromIndex), toIndex >= 0, toIndex <= list.count else { continue }
                let item = list.remove(at: fromIndex)
                list.insert(item, at: min(toIndex, list.count))
                values["languages"] = list
                persistConfig()
            case .capabilityAction(let action):
                handleCapabilityAction(action)
            case .resetDefaults:
                values = Self.defaultConfigValues(enabled: enabled)
                persistConfig()
                syncHotkeys()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(ScreenOCRShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            enabled = (loaded.config["enabled"] as? Bool) ?? enabled
            syncHotkeys()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {
        let granted = VisionOCRService.hasScreenRecordingPermission()
        if granted != hasScreenRecording {
            hasScreenRecording = granted
            notifyChanged()
        }
    }

    func shutdown() {
        selectionOverlay.cancel()
        activeTask?.cancel()
        activeTask = nil
        isCaptureInProgress = false
        hotkeyManager.unregisterAll()
    }

    // MARK: - PluginBus Integrations

    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO? {
        switch id {
        case "kuranne/screen-ocr.last.contains":
            let needle = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !needle.isEmpty else { return .bool(false) }
            return .bool(lastResult.localizedCaseInsensitiveContains(needle))
        case "kuranne/screen-ocr.last.is_url":
            return .bool(lastSafeURL != nil)
        default:
            return nil
        }
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        let modeRaw: String = {
            if case .string(let m) = params["mode"] { return m }
            return "smart"
        }()
        let mode = OCRScanMode(rawValue: modeRaw) ?? .smart

        switch action {
        case "capture_screen":
            startScreenCapture(mode: mode)
            return .success("Started screen capture")
        case "scan_clipboard":
            startClipboardScan(mode: mode)
            return .success("Scanning clipboard image")
        case "scan_image_file":
            guard case .string(let path) = params["path"], !path.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'path'"))
            }
            guard let img = VisionOCRService.fileCGImage(at: path) else {
                return .failure(PluginBridgeError("Could not read image file '\(path)'"))
            }
            startImageScan(img, mode: mode, sourceLabel: URL(fileURLWithPath: path).lastPathComponent)
            return .success("Scanning image file")
        default:
            return .failure(PluginBridgeError("Unsupported Screen OCR action '\(action)'"))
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
        case "capture":
            startScreenCapture(mode: .smart)
            return true
        case "capture-qr":
            startScreenCapture(mode: .qrOnly)
            return true
        case "clipboard":
            startClipboardScan(mode: .smart)
            return true
        case "scan-file":
            guard !arg.isEmpty, let img = VisionOCRService.fileCGImage(at: arg) else {
                return false
            }
            startImageScan(img, mode: .smart, sourceLabel: URL(fileURLWithPath: arg).lastPathComponent)
            return true
        default:
            return false
        }
    }

    // MARK: - Capture & Recognition

    func startScreenCapture(mode: OCRScanMode = .smart) {
        guard enabled, !isCaptureInProgress else { return }
        refreshPermissionStatus()
        guard hasScreenRecording else {
            VisionOCRService.requestScreenRecordingPermission()
            refreshPermissionStatus()
            presentToast(
                title: "Screen Recording Required",
                subtitle: "Enable Maitils in Privacy & Security → Screen Recording, then restart",
                systemImage: "exclamationmark.triangle.fill",
                tint: "orange"
            )
            return
        }
        isCaptureInProgress = true
        let opts = currentScanOptions(mode: mode)
        let modeLabel: String = switch mode {
        case .qrOnly: "QR / Barcode"
        case .textOnly: "OCR Text"
        case .smart: "OCR & QR"
        }

        activeTask = Task { @MainActor [weak self] in
            defer {
                self?.isCaptureInProgress = false
                self?.activeTask = nil
            }
            guard let self else { return }
            guard let selection = await self.selectionOverlay.selectRegion(modeLabel: modeLabel) else {
                return // User cancelled with Esc or clicked without dragging.
            }
            guard !Task.isCancelled else { return }
            guard let image = await VisionOCRService.captureRegionImage(selection: selection) else {
                self.presentToast(
                    title: "Capture Failed",
                    subtitle: "Verify Screen Recording permission and restart Maitils",
                    systemImage: "exclamationmark.triangle.fill",
                    tint: "orange"
                )
                return
            }
            guard !Task.isCancelled else { return }
            let result = await VisionOCRService.recognize(cgImage: image, options: opts)
            self.handleScanResult(result, emptyMessage: mode == .qrOnly ? "No QR or barcode found" : "No text or QR found")
        }
    }

    func startClipboardScan(mode: OCRScanMode = .smart) {
        guard enabled, !isCaptureInProgress else { return }
        guard let image = VisionOCRService.clipboardCGImage() else {
            presentToast(
                title: "No Image in Clipboard",
                subtitle: "Screen OCR & QR",
                systemImage: "doc.on.clipboard",
                tint: "orange"
            )
            return
        }
        startImageScan(image, mode: mode, sourceLabel: "Clipboard")
    }

    private func startImageScan(_ image: CGImage, mode: OCRScanMode, sourceLabel: String) {
        guard enabled, !isCaptureInProgress else { return }
        isCaptureInProgress = true
        let opts = currentScanOptions(mode: mode)

        activeTask = Task { @MainActor [weak self] in
            defer {
                self?.isCaptureInProgress = false
                self?.activeTask = nil
            }
            let result = await VisionOCRService.recognize(cgImage: image, options: opts)
            self?.handleScanResult(result, emptyMessage: "No text or QR found in \(sourceLabel)")
        }
    }

    private func handleScanResult(_ result: VisionScanResult?, emptyMessage: String) {
        guard let result else {
            presentToast(
                title: emptyMessage,
                subtitle: "Screen OCR & QR",
                systemImage: "text.viewfinder",
                tint: "orange"
            )
            return
        }

        lastResult = result.content
        lastKind = result.kindDisplayLabel
        lastSafeURL = result.safeWebURL

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(result.content, forType: .string)

        let snippet = VisionOCRService.previewSnippet(result.content, maxChars: 64)
        var didOpenURL = false
        if case .qr = result.kind {
            if autoOpenQRURLs, let url = result.safeWebURL {
                NSWorkspace.shared.open(url)
                didOpenURL = true
            }
            PluginBus.shared.emitTrigger(
                id: "kuranne/screen-ocr.qr.detected",
                target: result.content,
                targetNames: [result.content, snippet]
            )
        } else {
            PluginBus.shared.emitTrigger(
                id: "kuranne/screen-ocr.text.captured",
                target: snippet,
                targetNames: [result.content, snippet]
            )
        }

        if playSound {
            NSSound(named: "Pop")?.play()
        }

        let isQR: Bool = {
            if case .qr = result.kind { return true }
            return false
        }()
        let subtitle = didOpenURL ? "Copied & opened link" : "Copied · \(result.kindDisplayLabel)"
        presentToast(
            title: snippet,
            subtitle: subtitle,
            systemImage: isQR ? "qrcode.viewfinder" : "text.viewfinder",
            tint: "purple"
        )
        notifyChanged()
    }

    // MARK: - Helpers

    private func handleCapabilityAction(_ action: String) {
        switch action {
        case "request_screen_recording":
            VisionOCRService.requestScreenRecordingPermission()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshPermissionStatus()
            }
        case "open_screen_recording_settings":
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        case "capture_screen":
            startScreenCapture(mode: .smart)
        case "scan_clipboard":
            startClipboardScan(mode: .smart)
        case "copy_last":
            guard !lastResult.isEmpty else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(lastResult, forType: .string)
            presentToast(
                title: "Copied Last Result",
                subtitle: VisionOCRService.previewSnippet(lastResult, maxChars: 48),
                systemImage: "doc.on.doc",
                tint: "purple"
            )
        case "open_last_url":
            guard let url = lastSafeURL else { return }
            NSWorkspace.shared.open(url)
        case "reveal_config":
            if !configPath.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
            }
        case "open_config":
            if !configPath.isEmpty {
                NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
            }
        default:
            break
        }
    }

    private func currentScanOptions(mode: OCRScanMode) -> VisionScanOptions {
        VisionScanOptions(
            mode: mode,
            accurate: accurate,
            autoDetectLanguage: autoDetectLanguages,
            languages: languages,
            keepLineBreaks: keepLineBreaks,
            scanBarcodes: scanQRCodes
        )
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
            duration: 2.2
        )
    }

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }

        var items: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        if captureHotkey.enabled && captureHotkey.modifiers != 0 {
            items.append((id: 1, binding: captureHotkey, handler: { [weak self] in
                self?.startScreenCapture(mode: .smart)
            }))
        }
        if clipboardHotkey.enabled && clipboardHotkey.modifiers != 0 {
            items.append((id: 2, binding: clipboardHotkey, handler: { [weak self] in
                self?.startClipboardScan(mode: .smart)
            }))
        }
        if qrHotkey.enabled && qrHotkey.modifiers != 0 {
            items.append((id: 3, binding: qrHotkey, handler: { [weak self] in
                self?.startScreenCapture(mode: .qrOnly)
            }))
        }

        let failed = hotkeyManager.replaceBindings(items)
        if failed.isEmpty {
            hotkeyErrorMessage = nil
        } else {
            let names = failed.keys.sorted().map {
                switch $0 {
                case 1: "Capture Screen"
                case 2: "Scan Clipboard"
                default: "Capture QR Only"
                }
            }
            hotkeyErrorMessage = "Could not register hotkey: \(names.joined(separator: ", "))."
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
            "recognition_level": "accurate",
            "auto_detect_languages": true,
            "languages": ["th-TH", "en-US"],
            "keep_line_breaks": true,
            "scan_qr_codes": true,
            "auto_open_qr_urls": false,
            "show_toast": true,
            "toast_position": "notch",
            "play_sound": false,
            "allow_url_triggers": false,
            "capture_hotkey": [
                "key_code": Int(defaultCaptureHotkey.keyCode),
                "modifiers": Int(defaultCaptureHotkey.modifiers),
                "display": defaultCaptureHotkey.display,
                "enabled": defaultCaptureHotkey.enabled,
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

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/screen-ocr`.
private struct ScreenOCRShortcutsSection: View {
    let capability: ScreenOCRCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(title: "Screen OCR & QR") {
                ShortcutRecorderRow(
                    title: isTH ? "จับภาพหน้าจออ่านข้อความ / QR" : "Capture Screen (OCR & QR)",
                    infoText: isTH
                        ? "เปิด crosshair เลือกพื้นที่หน้าจอเพื่อตรวจ QR หรืออ่านข้อความไทย/อังกฤษ"
                        : "Select any screen area to decode QR/barcodes or extract Thai/English text.",
                    binding: Binding(
                        get: { capability.captureHotkey },
                        set: { capability.captureHotkey = $0 }
                    ),
                    onClear: { capability.captureHotkey = ScreenOCRCapability.defaultCaptureHotkey }
                )
                ShortcutRecorderRow(
                    title: isTH ? "สแกนรูปภาพจาก Clipboard" : "Scan Clipboard Image",
                    infoText: nil,
                    binding: Binding(
                        get: { capability.clipboardHotkey },
                        set: { capability.clipboardHotkey = $0 }
                    ),
                    onClear: { capability.clipboardHotkey = .unassigned }
                )
                ShortcutRecorderRow(
                    title: isTH ? "จับภาพสแกน QR / บาร์โค้ดอย่างเดียว" : "Capture QR / Barcode Only",
                    infoText: nil,
                    binding: Binding(
                        get: { capability.qrHotkey },
                        set: { capability.qrHotkey = $0 }
                    ),
                    onClear: { capability.qrHotkey = .unassigned }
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
