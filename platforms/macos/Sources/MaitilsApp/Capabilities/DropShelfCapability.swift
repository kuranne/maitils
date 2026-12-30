import AppKit
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Process-wide weak registry allowing `AppIntents` to invoke the live `DropShelfCapability`.
@MainActor
final class DropShelfRegistry {
    static let shared = DropShelfRegistry()
    weak var active: DropShelfCapability?
    private init() {}
}

/// Native macOS host capability powering the pure-Rust `Drop Shelf` plugin (`kuranne/drop-shelf`).
///
/// Zero idle overhead when disabled: shake monitoring and hotkeys start only while enabled.
@Observable
@MainActor
final class DropShelfCapability: HostPluginCapability {
    static let defaultToggleHotkey = HotkeyBindingDTO(
        keyCode: 1, // 'S'
        modifiers: 2, // ALT (Option)
        display: "⌥S",
        enabled: true
    )

    let id = "kuranne/drop-shelf"

    @ObservationIgnored private let runtime: RustRuntime
    @ObservationIgnored private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4453) // 'MTDS'
    @ObservationIgnored private let shakeDetector = DragShakeDetector()
    @ObservationIgnored private let toastController = DockToastController()
    @ObservationIgnored private let subject = PassthroughSubject<Void, Never>()
    @ObservationIgnored private var panelController: DropShelfPanelController!

    private(set) var stateRevision: UInt64 = 0
    private(set) var items: [ShelfItem] = []
    private var configPath: String = ""
    private var values: [String: Any] = [:]
    private var enabled: Bool = false
    private var hotkeyErrorMessage: String?

    var isEnabled: Bool {
        get { enabled }
        set {
            guard enabled != newValue else { return }
            enabled = newValue
            if !newValue {
                panelController.hide()
            }
            persistConfig()
            syncHotkeys()
            syncShakeMonitor()
            notifyChanged()
        }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    var shakeToShow: Bool {
        (values["shake_to_show"] as? Bool) ?? true
    }

    var shakeSensitivity: DragShakeDetector.Sensitivity {
        DragShakeDetector.Sensitivity(rawValue: (values["shake_sensitivity"] as? String) ?? "normal") ?? .normal
    }

    var autoRemoveAfterDrag: Bool {
        (values["auto_remove_after_drag"] as? Bool) ?? true
    }

    var autoHideWhenEmpty: Bool {
        (values["auto_hide_when_empty"] as? Bool) ?? true
    }

    var defaultTextExtension: String {
        ShelfFileExporter.normalizeExtension((values["default_text_extension"] as? String) ?? "txt")
    }

    var allowUrlTriggers: Bool {
        (values["allow_url_triggers"] as? Bool) ?? false
    }

    var toggleHotkey: HotkeyBindingDTO {
        get { readHotkey(key: "toggle_hotkey", fallback: Self.defaultToggleHotkey) }
        set {
            writeHotkey(key: "toggle_hotkey", binding: newValue)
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

        self.panelController = DropShelfPanelController(capability: self)
        self.shakeDetector.onShakeDetected = { [weak self] in
            guard let self, self.enabled, self.shakeToShow else { return }
            self.panelController.show(nearCursor: true, tab: .shelf)
        }

        DropShelfRegistry.shared.active = self
        syncHotkeys()
        syncShakeMonitor()
    }

    // MARK: - HostPluginCapability

    func contextJSON() -> String {
        let clipboardConnected = (PluginBus.shared.invokeService(capability: "clipboard.history", action: "is_available") as? Bool) ?? false
        let dict: [String: Any] = [
            "enabled": enabled,
            "item_count": items.count,
            "clipboard_connected": clipboardConnected,
            "shake_to_show": shakeToShow,
            "shake_sensitivity": shakeSensitivity.rawValue,
            "auto_remove_after_drag": autoRemoveAfterDrag,
            "auto_hide_when_empty": autoHideWhenEmpty,
            "default_text_extension": defaultTextExtension,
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
                case ("shake_to_show", .bool(let v)):
                    values[key] = v
                    persistConfig()
                    syncShakeMonitor()
                case ("auto_remove_after_drag", .bool(let v)),
                     ("auto_hide_when_empty", .bool(let v)),
                     ("allow_url_triggers", .bool(let v)):
                    values[key] = v
                    persistConfig()
                case ("shake_sensitivity", .string(let v)):
                    values[key] = v
                    persistConfig()
                    syncShakeMonitor()
                case ("default_text_extension", .string(let v)):
                    values[key] = ShelfFileExporter.normalizeExtension(v)
                    persistConfig()
                default:
                    break
                }
            case .capabilityAction(let action):
                switch action {
                case "toggle_shelf":
                    panelController.toggle()
                case "clear_shelf":
                    clearAll()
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
            case .resetDefaults:
                values = Self.defaultConfigValues(enabled: enabled)
                persistConfig()
                syncHotkeys()
                syncShakeMonitor()
            default:
                break
            }
        }
        notifyChanged()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(DropShelfShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        if let loaded = runtime.readPluginConfig(id: id) {
            configPath = loaded.path
            values = loaded.config
            enabled = (loaded.config["enabled"] as? Bool) ?? enabled
            syncHotkeys()
            syncShakeMonitor()
            notifyChanged()
        }
    }

    func refreshPermissionStatus() {}

    func shutdown() {
        panelController.hide()
        hotkeyManager.unregisterAll()
        shakeDetector.stop()
        ShelfFileExporter.cleanupExportDirectory()
        if DropShelfRegistry.shared.active === self {
            DropShelfRegistry.shared.active = nil
        }
    }

    // MARK: - PluginBus Integrations

    func onBusTopologyChanged() {
        panelController.refreshClipboardAvailability()
        notifyChanged()
    }

    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? {
        guard capability == "shelf.drop" else { return nil }
        switch action {
        case "is_available":
            return enabled
        case "open":
            guard enabled else { return false }
            panelController.show(nearCursor: true, tab: .shelf)
            return true
        case "toggle":
            guard enabled else { return false }
            panelController.toggle()
            return true
        case "add_item":
            guard enabled, let kind = payload["kind"] as? String else { return false }
            switch kind {
            case "text":
                if let content = payload["content"] as? String {
                    addText(content)
                    return true
                }
            case "files":
                if let paths = payload["paths"] as? [String] {
                    for p in paths { addFile(path: p) }
                    return true
                }
            case "image":
                if let imagePath = payload["image_path"] as? String {
                    addImage(fromPath: imagePath, suggestedName: "clipboard-image")
                    return true
                }
            default:
                break
            }
            return false
        case "clear":
            clearAll()
            return true
        default:
            return nil
        }
    }

    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO? {
        switch id {
        case "kuranne/drop-shelf.has_items":
            return .bool(!items.isEmpty)
        case "kuranne/drop-shelf.item.count":
            return .bool(Self.matchesCountExpr(items.count, expr: value))
        default:
            return nil
        }
    }

    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        switch action {
        case "toggle_shelf":
            panelController.toggle()
            return .success("Toggled Drop Shelf")
        case "show_shelf":
            panelController.show(nearCursor: true, tab: .shelf)
            return .success("Opened Drop Shelf")
        case "add_file":
            guard case .string(let path) = params["path"], !path.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'path'"))
            }
            addFile(path: path)
            panelController.show(nearCursor: true, tab: .shelf)
            return .success("Added file to Shelf")
        case "add_text":
            guard case .string(let text) = params["text"], !text.isEmpty else {
                return .failure(PluginBridgeError("Missing string parameter 'text'"))
            }
            addText(text)
            panelController.show(nearCursor: true, tab: .shelf)
            return .success("Added text to Shelf")
        case "clear_shelf":
            clearAll()
            return .success("Cleared Drop Shelf")
        default:
            return .failure(PluginBridgeError("Unsupported Drop Shelf action '\(action)'"))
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
        case "toggle":
            panelController.toggle()
            return true
        case "show":
            panelController.show(nearCursor: true, tab: .shelf)
            return true
        case "add-file":
            guard !arg.isEmpty else { return false }
            addFile(path: arg)
            panelController.show(nearCursor: true, tab: .shelf)
            return true
        case "add-text":
            guard !arg.isEmpty else { return false }
            addText(arg)
            panelController.show(nearCursor: true, tab: .shelf)
            return true
        case "clear":
            clearAll()
            return true
        default:
            return false
        }
    }

    // MARK: - Shelf Item Operations

    func openShelf() {
        panelController.show(nearCursor: true, tab: .shelf)
    }

    func addFile(path: String) {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if items.contains(where: { if case .file(let existing) = $0.kind { return existing == url }; return false }) {
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let item = ShelfItem(
            kind: .file(url: url),
            displayName: url.lastPathComponent,
            subtitle: url.deletingLastPathComponent().lastPathComponent,
            byteSize: size
        )
        appendItem(item)
    }

    func addText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preview = trimmed.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let display = preview.count > 44 ? String(preview.prefix(44)) + "…" : preview
        let item = ShelfItem(
            kind: .text(content: text),
            displayName: display,
            subtitle: "Text · Exports as .\(defaultTextExtension)",
            byteSize: Data(text.utf8).count
        )
        appendItem(item)
    }

    func addImage(data: Data, suggestedName: String) {
        guard !data.isEmpty else { return }
        let item = ShelfItem(
            kind: .image(pngData: data, suggestedName: suggestedName),
            displayName: "\(suggestedName).png",
            subtitle: "Image · \(max(1, data.count / 1024)) KB",
            byteSize: data.count
        )
        appendItem(item)
    }

    func addImage(fromPath path: String, suggestedName: String) {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else { return }
        addImage(data: data, suggestedName: suggestedName)
    }

    func addURL(_ url: URL, title: String = "") {
        let display = title.isEmpty ? (url.host ?? url.absoluteString) : title
        let item = ShelfItem(
            kind: .url(url: url, title: title),
            displayName: display,
            subtitle: url.absoluteString
        )
        appendItem(item)
    }

    func ingestPasteboard(_ pb: NSPasteboard) -> Bool {
        var added = false
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            for url in urls {
                addFile(path: url.path)
            }
            return true
        }
        if let png = pb.data(forType: .png) {
            addImage(data: png, suggestedName: "Image \(items.count + 1)")
            added = true
        } else if let tiff = pb.data(forType: .tiff),
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) {
            addImage(data: png, suggestedName: "Image \(items.count + 1)")
            added = true
        } else if let urlStr = pb.string(forType: .URL), let url = URL(string: urlStr) {
            addURL(url)
            added = true
        } else if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               let host = url.host, !host.isEmpty {
                addURL(url)
            } else {
                addText(text)
            }
            added = true
        }
        return added
    }

    func removeItems(ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        notifyChanged()
    }

    func clearAll() {
        guard !items.isEmpty else { return }
        items.removeAll()
        ShelfFileExporter.cleanupExportDirectory()
        PluginBus.shared.emitTrigger(id: "kuranne/drop-shelf.cleared")
        notifyChanged()
    }

    func copyItemToClipboard(_ item: ShelfItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.kind {
        case .file(let url):
            pb.writeObjects([url as NSURL])
        case .text(let content):
            pb.setString(content, forType: .string)
        case .image(let data, _):
            pb.setData(data, forType: .png)
        case .url(let url, _):
            pb.setString(url.absoluteString, forType: .string)
        }
    }

    func copyAllToClipboard() {
        guard !items.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        let fileURLs = items.compactMap { item -> NSURL? in
            if case .file(let url) = item.kind { return url as NSURL }
            return nil
        }
        if fileURLs.count == items.count {
            pb.writeObjects(fileURLs)
        } else {
            let texts = items.compactMap(\.textRepresentation)
            pb.setString(texts.joined(separator: "\n"), forType: .string)
        }
        toastController.show(
            DockToastMessage(title: "Copied \(items.count) items", subtitle: "Drop Shelf", systemImage: "doc.on.doc", tint: "indigo"),
            duration: 1.5
        )
    }

    // MARK: - Private Helpers

    private func appendItem(_ item: ShelfItem) {
        items.append(item)
        PluginBus.shared.emitTrigger(
            id: "kuranne/drop-shelf.item.added",
            target: item.displayName,
            targetNames: [item.displayName, item.kindLabel]
        )
        notifyChanged()
    }

    private func syncShakeMonitor() {
        shakeDetector.sensitivity = shakeSensitivity
        if enabled && shakeToShow {
            shakeDetector.start()
        } else {
            shakeDetector.stop()
        }
    }

    private func syncHotkeys() {
        guard enabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }
        var regs: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        if toggleHotkey.enabled && toggleHotkey.modifiers != 0 {
            regs.append((id: 1, binding: toggleHotkey, handler: { [weak self] in
                self?.panelController.toggle()
            }))
        }
        let failed = hotkeyManager.replaceBindings(regs)
        hotkeyErrorMessage = failed.isEmpty ? nil : "Could not register Drop Shelf hotkey."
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
            "shake_to_show": true,
            "shake_sensitivity": "normal",
            "auto_remove_after_drag": true,
            "auto_hide_when_empty": true,
            "default_text_extension": "txt",
            "allow_url_triggers": false,
            "toggle_hotkey": [
                "key_code": Int(defaultToggleHotkey.keyCode),
                "modifiers": Int(defaultToggleHotkey.modifiers),
                "display": defaultToggleHotkey.display,
                "enabled": defaultToggleHotkey.enabled,
            ],
        ]
    }

    private static func matchesCountExpr(_ count: Int, expr: String) -> Bool {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let (op, numStr): (String, String)
        if trimmed.hasPrefix(">=") {
            (op, numStr) = (">=", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix("<=") {
            (op, numStr) = ("<=", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix("==") {
            (op, numStr) = ("==", String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix(">") {
            (op, numStr) = (">", String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces))
        } else if trimmed.hasPrefix("<") {
            (op, numStr) = ("<", String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces))
        } else {
            (op, numStr) = ("==", trimmed)
        }
        guard let target = Int(numStr) else { return false }
        switch op {
        case ">=": return count >= target
        case "<=": return count <= target
        case ">": return count > target
        case "<": return count < target
        default: return count == target
        }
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

/// Shortcut recorder section contributed to the host `Shortcuts` tab for `kuranne/drop-shelf`.
private struct DropShelfShortcutsSection: View {
    let capability: DropShelfCapability

    var body: some View {
        let _ = capability.stateRevision
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        Section {
            ShortcutDisclosureGroup(title: "Drop Shelf") {
                ShortcutRecorderRow(
                    title: isTH ? "เปิด/ปิด Drop Shelf" : "Toggle Drop Shelf",
                    infoText: isTH
                        ? "เปิดหรือซ่อนหน้าต่าง Shelf ลอยใกล้เคอร์เซอร์"
                        : "Shows or hides the floating Shelf near the cursor.",
                    binding: Binding(
                        get: { capability.toggleHotkey },
                        set: { capability.toggleHotkey = $0 }
                    ),
                    onClear: { capability.toggleHotkey = DropShelfCapability.defaultToggleHotkey }
                )
            }
            if let error = capability.hotkeyError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}
