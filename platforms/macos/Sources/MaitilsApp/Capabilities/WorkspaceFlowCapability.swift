import AppKit
import Combine
import Foundation
import MaitilsBridge
import SwiftUI

/// Parsed Bunch + DockFlow workspace definition stored at `<configDir>/workspaces/<id>.toml`.
struct WorkspaceProfileData: Sendable, Equatable {
    var id: String
    var name: String
    var dockProfile: String = ""
    var toggleMode: Bool = true
    var openApps: [String] = []
    var quitApps: [String] = []
    var openURLs: [String] = []
    var openPaths: [String] = []
    var darkMode: String = "keep"           // keep | light | dark
    var hideDesktopIcons: String = "keep"   // keep | show | hide
    var dockAutohide: String = "keep"       // keep | on | off
    var onEnterURLs: [String] = []
    var onExitURLs: [String] = []
    var onEnterShell: [String] = []
    var onExitShell: [String] = []
}

/// Shared registry exposing the active `WorkspaceFlowCapability` to `AppIntents`, URL handlers, and hotkeys.
@MainActor
final class WorkspaceFlowRegistry {
    static let shared = WorkspaceFlowRegistry()
    weak var active: WorkspaceFlowCapability?

    private init() {}

    func handleURL(_ url: URL) -> Bool {
        guard let active else { return false }
        return active.handleURL(url)
    }

    func buildDockMenu() -> NSMenu? {
        active?.buildDockMenu()
    }
}

/// Strongly retained NSObject target bridging AppKit `NSMenuItem` actions into `WorkspaceFlowCapability`.
@MainActor
private final class WorkspaceFlowDockMenuTarget: NSObject {
    weak var capability: WorkspaceFlowCapability?

    init(capability: WorkspaceFlowCapability) {
        self.capability = capability
    }

    @objc func selectWorkspace(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        capability?.activateWorkspace(id: id, toggleIfActive: true)
    }

    @objc func selectDockProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        capability?.applyDockProfile(id: id)
    }

    @objc func restoreOriginalDock(_ sender: NSMenuItem) {
        capability?.restoreOriginalDock()
    }

    @objc func openSwitcher(_ sender: NSMenuItem) {
        capability?.showSwitcher()
    }
}

/// Manages native macOS Dock profiles without touching Hot Corners or Mission Control.
final class DockManager: @unchecked Sendable {
    static let dockDomain = "com.apple.dock"
    static let originalProfileID = "original"
    static let managedKeys: [String] = [
        "persistent-apps",
        "persistent-others",
        "autohide",
        "tilesize",
        "orientation",
        "magnification",
        "largesize",
    ]

    let profilesDir: URL

    init(configDir: String) {
        self.profilesDir = URL(fileURLWithPath: configDir, isDirectory: true)
            .appendingPathComponent("dock-profiles", isDirectory: true)
    }

    var hasOriginalBackup: Bool {
        FileManager.default.fileExists(atPath: profileURL(for: Self.originalProfileID).path)
    }

    static func sanitizeID(_ raw: String) -> String? {
        var out = ""
        var prevHyphen = false
        for ch in raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                prevHyphen = false
            } else if (ch == "-" || ch == "_" || ch.isWhitespace) && !prevHyphen && !out.isEmpty {
                out.append("-")
                prevHyphen = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? nil : trimmed
    }

    func profileURL(for id: String) -> URL {
        profilesDir.appendingPathComponent("\(id).plist")
    }

    func listProfiles() -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: profilesDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { $0.pathExtension.lowercased() == "plist" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { $0 != Self.originalProfileID }
            .sorted()
    }

    func currentDockSnapshot() -> [String: Any] {
        var snapshot: [String: Any] = [:]
        for key in Self.managedKeys {
            if let value = CFPreferencesCopyAppValue(key as CFString, Self.dockDomain as CFString) {
                snapshot[key] = value
            }
        }
        return snapshot
    }

    func ensureOriginalBackup() throws {
        guard !hasOriginalBackup else { return }
        try saveSnapshot(currentDockSnapshot(), id: Self.originalProfileID)
    }

    func captureProfile(id: String) throws {
        try saveSnapshot(currentDockSnapshot(), id: id)
    }

    func deleteProfile(id: String) throws {
        guard id != Self.originalProfileID else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Cannot delete original Dock backup."]
            )
        }
        let url = profileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func applyProfile(id: String, restartDock: Bool = true) throws {
        let url = profileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Dock profile '\(id)' not found."]
            )
        }
        if id != Self.originalProfileID {
            try ensureOriginalBackup()
        }
        let data = try Data(contentsOf: url)
        guard let dict = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any] else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Dock profile '\(id)' is not a valid plist."]
            )
        }

        for key in Self.managedKeys {
            if let value = dict[key] {
                CFPreferencesSetAppValue(key as CFString, value as CFPropertyList, Self.dockDomain as CFString)
            } else if dict.keys.contains(key) {
                CFPreferencesSetAppValue(key as CFString, nil, Self.dockDomain as CFString)
            }
        }
        CFPreferencesAppSynchronize(Self.dockDomain as CFString)
        if restartDock {
            Self.restartProcess(named: "Dock")
        }
    }

    func restoreOriginal(restartDock: Bool = true) throws {
        try applyProfile(id: Self.originalProfileID, restartDock: restartDock)
    }

    func addSpacer() throws {
        var apps = (CFPreferencesCopyAppValue("persistent-apps" as CFString, Self.dockDomain as CFString) as? [[String: Any]]) ?? []
        let spacer: [String: Any] = [
            "tile-data": [String: Any](),
            "tile-type": "small-spacer-tile",
        ]
        apps.append(spacer)
        CFPreferencesSetAppValue("persistent-apps" as CFString, apps as CFPropertyList, Self.dockDomain as CFString)
        CFPreferencesAppSynchronize(Self.dockDomain as CFString)
        Self.restartProcess(named: "Dock")
    }

    static func restartProcess(named name: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = [name]
        try? task.run()
        task.waitUntilExit()
    }

    private func saveSnapshot(_ snapshot: [String: Any], id: String) throws {
        try FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .xml, options: 0)
        try data.write(to: profileURL(for: id), options: .atomic)
    }
}

/// Lightweight, dependency-free TOML store for `<configDir>/workspaces/<id>.toml`.
final class WorkspaceStore: @unchecked Sendable {
    let workspacesDir: URL

    init(configDir: String) {
        self.workspacesDir = URL(fileURLWithPath: configDir, isDirectory: true)
            .appendingPathComponent("workspaces", isDirectory: true)
    }

    func fileURL(for id: String) -> URL {
        workspacesDir.appendingPathComponent("\(id).toml")
    }

    func listIDs() -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: workspacesDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { $0.pathExtension.lowercased() == "toml" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    func load(id: String) -> WorkspaceProfileData? {
        let url = fileURL(for: id)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Self.parseTOML(raw, fallbackID: id)
    }

    func save(_ ws: WorkspaceProfileData) throws {
        try FileManager.default.createDirectory(at: workspacesDir, withIntermediateDirectories: true)
        let text = Self.serializeTOML(ws)
        try text.write(to: fileURL(for: ws.id), atomically: true, encoding: .utf8)
    }

    func delete(id: String) throws {
        let url = fileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func serializeTOML(_ ws: WorkspaceProfileData) -> String {
        func quote(_ s: String) -> String {
            let esc = s
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(esc)\""
        }
        func array(_ items: [String]) -> String {
            if items.isEmpty { return "[]" }
            return "[" + items.map(quote).joined(separator: ", ") + "]"
        }
        return """
        # Maitils Workspace Flow profile (Bunch + DockFlow).
        # Edit open_apps, quit_apps, open_urls, open_paths, or enter/exit hooks directly.

        id = \(quote(ws.id))
        name = \(quote(ws.name))
        dock_profile = \(quote(ws.dockProfile))
        toggle_mode = \(ws.toggleMode ? "true" : "false")
        open_apps = \(array(ws.openApps))
        quit_apps = \(array(ws.quitApps))
        open_urls = \(array(ws.openURLs))
        open_paths = \(array(ws.openPaths))
        on_enter_urls = \(array(ws.onEnterURLs))
        on_exit_urls = \(array(ws.onExitURLs))
        on_enter_shell = \(array(ws.onEnterShell))
        on_exit_shell = \(array(ws.onExitShell))

        [environment]
        dark_mode = \(quote(ws.darkMode))
        hide_desktop_icons = \(quote(ws.hideDesktopIcons))
        dock_autohide = \(quote(ws.dockAutohide))
        """
    }

    private static func parseTOML(_ raw: String, fallbackID: String) -> WorkspaceProfileData {
        var ws = WorkspaceProfileData(id: fallbackID, name: fallbackID)
        var section = ""

        var currentKey: String?
        var pendingArray = ""

        func apply(key: String, value: String, section: String) {
            if section == "environment" {
                let s = unquote(value)
                switch key {
                case "dark_mode": ws.darkMode = ["light", "dark"].contains(s) ? s : "keep"
                case "hide_desktop_icons": ws.hideDesktopIcons = ["show", "hide"].contains(s) ? s : "keep"
                case "dock_autohide": ws.dockAutohide = ["on", "off"].contains(s) ? s : "keep"
                default: break
                }
                return
            }

            switch key {
            case "id": ws.id = unquote(value)
            case "name": ws.name = unquote(value)
            case "dock_profile": ws.dockProfile = unquote(value)
            case "toggle_mode": ws.toggleMode = value.trimmingCharacters(in: .whitespaces).lowercased() == "true"
            case "open_apps": ws.openApps = parseStringArray(value)
            case "quit_apps": ws.quitApps = parseStringArray(value)
            case "open_urls": ws.openURLs = parseStringArray(value)
            case "open_paths": ws.openPaths = parseStringArray(value)
            case "on_enter_urls": ws.onEnterURLs = parseStringArray(value)
            case "on_exit_urls": ws.onExitURLs = parseStringArray(value)
            case "on_enter_shell": ws.onEnterShell = parseStringArray(value)
            case "on_exit_shell": ws.onExitShell = parseStringArray(value)
            default: break
            }
        }

        for rawLine in raw.components(separatedBy: .newlines) {
            let line = stripInlineComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if let key = currentKey {
                pendingArray += " " + line
                if line.contains("]") {
                    apply(key: key, value: pendingArray, section: section)
                    currentKey = nil
                    pendingArray = ""
                }
                continue
            }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }

            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("[") && !val.contains("]") {
                currentKey = key
                pendingArray = val
            } else {
                apply(key: key, value: val, section: section)
            }
        }

        if ws.name.isEmpty { ws.name = ws.id }
        return ws
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inQuote = false
        var escaped = false
        var out = ""
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuote {
                out.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuote.toggle()
                out.append(ch)
                continue
            }
            if ch == "#" && !inQuote {
                break
            }
            out.append(ch)
        }
        return out
    }

    private static func unquote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") else {
            return trimmed
        }
        let inner = String(trimmed.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func parseStringArray(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return [] }
        let inner = String(trimmed.dropFirst().dropLast())
        var result: [String] = []
        var buf = ""
        var inQuote = false
        var escaped = false
        for ch in inner {
            if escaped {
                buf.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuote {
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuote.toggle()
                continue
            }
            if ch == "," && !inQuote {
                let item = buf.trimmingCharacters(in: .whitespaces)
                if !item.isEmpty { result.append(item) }
                buf = ""
                continue
            }
            buf.append(ch)
        }
        let last = buf.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { result.append(last) }
        return result
    }
}

/// Applies environment settings, launches/quits apps, opens links/paths, and runs shell hooks.
enum WorkspaceRunner {
    @MainActor
    static func applyEnvironment(
        darkMode: String,
        hideDesktopIcons: String,
        dockAutohide: String,
        dockAlreadyRestarted: Bool
    ) {
        if darkMode == "dark" || darkMode == "light" {
            let boolVal = (darkMode == "dark") ? "true" : "false"
            let script = NSAppleScript(
                source: "tell application \"System Events\" to tell appearance preferences to set dark mode to \(boolVal)"
            )
            var err: NSDictionary?
            script?.executeAndReturnError(&err)
        }

        if hideDesktopIcons == "hide" || hideDesktopIcons == "show" {
            let wantCreate = (hideDesktopIcons == "show")
            let finderDomain = "com.apple.finder" as CFString
            let current = (CFPreferencesCopyAppValue("CreateDesktop" as CFString, finderDomain) as? Bool) ?? true
            if current != wantCreate {
                CFPreferencesSetAppValue("CreateDesktop" as CFString, wantCreate as CFBoolean, finderDomain)
                CFPreferencesAppSynchronize(finderDomain)
                DockManager.restartProcess(named: "Finder")
            }
        }

        if dockAutohide == "on" || dockAutohide == "off" {
            let wantAutohide = (dockAutohide == "on")
            let dockDomain = DockManager.dockDomain as CFString
            let current = (CFPreferencesCopyAppValue("autohide" as CFString, dockDomain) as? Bool) ?? false
            CFPreferencesSetAppValue("autohide" as CFString, wantAutohide as CFBoolean, dockDomain)
            CFPreferencesAppSynchronize(dockDomain)
            if !dockAlreadyRestarted && current != wantAutohide {
                DockManager.restartProcess(named: "Dock")
            }
        }
    }

    @MainActor
    static func launchApps(_ apps: [String]) {
        for raw in apps {
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            if entry.hasPrefix("/") || entry.hasPrefix("~") {
                let expanded = NSString(string: entry).expandingTildeInPath
                NSWorkspace.shared.openApplication(
                    at: URL(fileURLWithPath: expanded),
                    configuration: NSWorkspace.OpenConfiguration()
                )
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry) {
                NSWorkspace.shared.openApplication(
                    at: url,
                    configuration: NSWorkspace.OpenConfiguration()
                )
            } else {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", entry]
                try? proc.run()
            }
        }
    }

    @MainActor
    static func quitAppsGently(_ apps: [String]) {
        let targets = Set(apps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        guard !targets.isEmpty else { return }
        for app in NSWorkspace.shared.runningApplications {
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            if (!bundle.isEmpty && targets.contains(bundle)) || (!name.isEmpty && targets.contains(name)) {
                _ = app.terminate()
            }
        }
    }

    @MainActor
    static func openURLs(_ urls: [String]) {
        for raw in urls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let url = URL(string: trimmed) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @MainActor
    static func openPaths(_ paths: [String]) {
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = NSString(string: trimmed).expandingTildeInPath
            NSWorkspace.shared.open(URL(fileURLWithPath: expanded))
        }
    }

    static func runShellHooks(_ commands: [String]) {
        let cleaned = commands.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for cmd in cleaned {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                proc.arguments = ["-lc", cmd]
                try? proc.run()
                proc.waitUntilExit()
            }
        }
    }
}

/// Host capability backing the pure-Rust `workspace-flow` plugin.
@MainActor
final class WorkspaceFlowCapability: HostPluginCapability {
    let id = "workspace-flow"

    private let runtime: RustRuntime
    let dockManager: DockManager
    let workspaceStore: WorkspaceStore
    private let overlayController = OverlayListController()
    private let dockToastController = DockToastController()
    private lazy var dockMenuTarget = WorkspaceFlowDockMenuTarget(capability: self)
    private let hotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4C57) // 'MTLW'
    private let subject = PassthroughSubject<Void, Never>()
    private var config: [String: Any] = [:]

    var switcherHotkey: HotkeyBindingDTO = .unassigned {
        didSet {
            guard oldValue != switcherHotkey else { return }
            persistHotkeys()
            syncHotkeys()
            subject.send()
        }
    }

    private var itemHotkeys: [String: HotkeyBindingDTO] = [:]
    private(set) var hotkeyErrorMessage: String?

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                dockToastController.hideImmediately()
            }
            persistConfig()
            syncHotkeys()
            subject.send()
        }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    private(set) var activeDockProfile: String = ""
    private(set) var previousDockProfile: String = ""
    private(set) var activeWorkspaceID: String = ""
    private var selectedDockProfile: String = ""
    private var newDockProfileName: String = ""
    private var selectedWorkspaceID: String = ""
    private var newWorkspaceName: String = ""
    private var lastActionNote: String = "Idle"
    private var statusIsWarning: Bool = false
    private var showSwitchHud: Bool = true

    init(runtime: RustRuntime) {
        self.runtime = runtime
        let configDir = runtime.getState()?.configDir ?? ""
        self.dockManager = DockManager(configDir: configDir)
        self.workspaceStore = WorkspaceStore(configDir: configDir)
        loadConfig()
        loadHotkeys()
        syncSelections()
        syncHotkeys()
        WorkspaceFlowRegistry.shared.active = self
    }

    func buildDockMenu() -> NSMenu? {
        guard isEnabled else { return nil }
        let isTH = AppLocale.effectiveLanguageCode() == "th"

        let root = NSMenu(title: "Workspace Flow")
        root.autoenablesItems = false

        let wsMenu = NSMenu(title: "Workspace")
        wsMenu.autoenablesItems = false
        let wsIDs = workspaceStore.listIDs()
        if wsIDs.isEmpty {
            let empty = NSMenuItem(
                title: isTH ? "ยังไม่มี Workspace" : "No Workspaces",
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            wsMenu.addItem(empty)
        } else {
            for id in wsIDs {
                let ws = workspaceStore.load(id: id)
                let item = NSMenuItem(
                    title: ws?.name ?? id,
                    action: #selector(WorkspaceFlowDockMenuTarget.selectWorkspace(_:)),
                    keyEquivalent: ""
                )
                item.target = dockMenuTarget
                item.representedObject = id
                item.state = (activeWorkspaceID == id) ? .on : .off
                item.isEnabled = true
                wsMenu.addItem(item)
            }
        }
        let wsRootItem = NSMenuItem(title: "Workspace", action: nil, keyEquivalent: "")
        wsRootItem.submenu = wsMenu
        root.addItem(wsRootItem)

        let dockMenu = NSMenu(title: "Dock Profile")
        dockMenu.autoenablesItems = false
        let dockIDs = dockManager.listProfiles()
        if dockIDs.isEmpty {
            let empty = NSMenuItem(
                title: isTH ? "ยังไม่มี Dock Profile" : "No Dock Profiles",
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            dockMenu.addItem(empty)
        } else {
            for id in dockIDs {
                let item = NSMenuItem(
                    title: id,
                    action: #selector(WorkspaceFlowDockMenuTarget.selectDockProfile(_:)),
                    keyEquivalent: ""
                )
                item.target = dockMenuTarget
                item.representedObject = id
                item.state = (activeDockProfile == id) ? .on : .off
                item.isEnabled = true
                dockMenu.addItem(item)
            }
        }
        if dockManager.hasOriginalBackup {
            dockMenu.addItem(.separator())
            let restoreItem = NSMenuItem(
                title: isTH ? "คืนค่า Dock เดิม" : "Restore Original Dock",
                action: #selector(WorkspaceFlowDockMenuTarget.restoreOriginalDock(_:)),
                keyEquivalent: ""
            )
            restoreItem.target = dockMenuTarget
            restoreItem.isEnabled = true
            dockMenu.addItem(restoreItem)
        }
        let dockRootItem = NSMenuItem(title: "Dock Profile", action: nil, keyEquivalent: "")
        dockRootItem.submenu = dockMenu
        root.addItem(dockRootItem)

        root.addItem(.separator())
        let switcherItem = NSMenuItem(
            title: isTH ? "เปิด Switcher…" : "Open Switcher…",
            action: #selector(WorkspaceFlowDockMenuTarget.openSwitcher(_:)),
            keyEquivalent: ""
        )
        switcherItem.target = dockMenuTarget
        switcherItem.isEnabled = true
        root.addItem(switcherItem)

        return root
    }

    func listWorkspaceIDs() -> [String] { workspaceStore.listIDs() }
    func listDockProfileIDs() -> [String] { dockManager.listProfiles() }

    func shortcutWorkspaceEntities() -> [WorkspaceFlowEntity] {
        workspaceStore.listIDs().compactMap { id in
            guard let ws = workspaceStore.load(id: id) else { return nil }
            return WorkspaceFlowEntity(id: ws.id, name: ws.name, dockProfile: ws.dockProfile)
        }
    }

    func shortcutDockEntities() -> [DockProfileEntity] {
        dockManager.listProfiles().map { DockProfileEntity(id: $0) }
    }

    func itemHotkey(for key: String) -> HotkeyBindingDTO {
        itemHotkeys[key] ?? .unassigned
    }

    func setItemHotkey(_ binding: HotkeyBindingDTO, for key: String) {
        if binding.enabled && binding.modifiers != 0 {
            itemHotkeys[key] = binding
        } else {
            itemHotkeys.removeValue(forKey: key)
        }
        persistHotkeys()
        syncHotkeys()
        subject.send()
    }

    func showSwitcher() {
        guard isEnabled else { return }
        var items: [PluginUiOverlayItemDTO] = []

        for id in workspaceStore.listIDs() {
            let ws = workspaceStore.load(id: id)
            let isActive = (activeWorkspaceID == id)
            let subtitle: String?
            if let dock = ws?.dockProfile, !dock.isEmpty {
                subtitle = "Dock: \(dock)"
            } else {
                subtitle = "Workspace"
            }
            items.append(
                PluginUiOverlayItemDTO(
                    id: "workspace:\(id)",
                    title: ws?.name ?? id,
                    subtitle: subtitle,
                    badge: isActive ? "Active" : "Workspace",
                    systemImage: "rectangle.3.group"
                )
            )
        }

        for id in dockManager.listProfiles() {
            let isActive = (activeDockProfile == id)
            items.append(
                PluginUiOverlayItemDTO(
                    id: "dock:\(id)",
                    title: id,
                    subtitle: "Dock Profile",
                    badge: isActive ? "Active" : "Dock",
                    systemImage: "dock.rectangle"
                )
            )
        }

        if dockManager.hasOriginalBackup {
            items.append(
                PluginUiOverlayItemDTO(
                    id: "dock:restore",
                    title: "Restore Original Dock",
                    subtitle: "Revert to automatic backup",
                    badge: "Restore",
                    systemImage: "arrow.uturn.backward"
                )
            )
        }

        if items.isEmpty {
            items.append(
                PluginUiOverlayItemDTO(
                    id: "noop",
                    title: "No workspaces or Dock profiles yet",
                    subtitle: "Open Maitils → Workspace Flow to create one",
                    badge: nil,
                    systemImage: "plus.circle"
                )
            )
        }

        let list = PluginUiOverlayListDTO(
            title: "Workspace Flow",
            placeholder: "Switch workspace or Dock profile…",
            items: items
        )
        overlayController.show(list: list) { [weak self] selectedID in
            guard let self else { return }
            if selectedID.hasPrefix("workspace:") {
                let wsID = String(selectedID.dropFirst("workspace:".count))
                self.activateWorkspace(id: wsID, toggleIfActive: true)
            } else if selectedID == "dock:restore" {
                self.restoreOriginalDock()
            } else if selectedID.hasPrefix("dock:") {
                let dockID = String(selectedID.dropFirst("dock:".count))
                self.applyDockProfile(id: dockID)
            }
        }
    }

    func contextJSON() -> String {
        let dockProfiles = dockManager.listProfiles()
        let workspaces = workspaceStore.listIDs()
        let selectedWS = workspaceStore.load(id: selectedWorkspaceID)

        let dict: [String: Any] = [
            "enabled": isEnabled,
            "active_dock_profile": activeDockProfile.isEmpty ? "Original / Unmanaged" : activeDockProfile,
            "active_workspace": activeWorkspaceID.isEmpty ? "None" : activeWorkspaceID,
            "last_action_note": lastActionNote,
            "status_is_warning": statusIsWarning,
            "has_original_backup": dockManager.hasOriginalBackup,
            "show_switch_hud": showSwitchHud,
            "dock_profiles": dockProfiles,
            "selected_dock_profile": selectedDockProfile,
            "new_dock_profile_name": newDockProfileName,
            "workspaces": workspaces,
            "selected_workspace": selectedWorkspaceID,
            "new_workspace_name": newWorkspaceName,
            "workspace_dock_profile": selectedWS?.dockProfile ?? "",
            "workspace_toggle_mode": selectedWS?.toggleMode ?? true,
            "workspace_dark_mode": selectedWS?.darkMode ?? "keep",
            "workspace_hide_desktop": selectedWS?.hideDesktopIcons ?? "keep",
            "workspace_dock_autohide": selectedWS?.dockAutohide ?? "keep",
            "locale": AppLocale.effectiveLanguageCode(),
        ]
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    func applyEffects(_ effects: [PluginHostEffectDTO]) {
        for effect in effects {
            switch effect {
            case .setField(let key, let value):
                switch (key, value) {
                case ("enabled", .bool(let v)):
                    isEnabled = v
                case ("show_switch_hud", .bool(let v)):
                    showSwitchHud = v
                    persistConfig()
                case ("new_dock_profile_name", .string(let v)):
                    newDockProfileName = v
                case ("selected_dock_profile", .string(let v)):
                    selectedDockProfile = v
                case ("new_workspace_name", .string(let v)):
                    newWorkspaceName = v
                case ("selected_workspace", .string(let v)):
                    selectedWorkspaceID = v
                case ("workspace_dock_profile", .string(let v)):
                    updateSelectedWorkspace { $0.dockProfile = v }
                case ("workspace_toggle_mode", .bool(let v)):
                    updateSelectedWorkspace { $0.toggleMode = v }
                case ("workspace_dark_mode", .string(let v)):
                    updateSelectedWorkspace { $0.darkMode = v }
                case ("workspace_hide_desktop", .string(let v)):
                    updateSelectedWorkspace { $0.hideDesktopIcons = v }
                case ("workspace_dock_autohide", .string(let v)):
                    updateSelectedWorkspace { $0.dockAutohide = v }
                default:
                    break
                }
            case .capabilityAction(let action):
                handleCapabilityAction(action)
            case .resetDefaults:
                newDockProfileName = ""
                newWorkspaceName = ""
                showSwitchHud = true
                persistConfig()
                statusIsWarning = false
                lastActionNote = "Reset UI fields"
            default:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(WorkspaceFlowShortcutsSection(capability: self))
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        loadConfig()
        loadHotkeys()
        syncSelections()
        syncHotkeys()
        subject.send()
    }

    func refreshPermissionStatus() {
        syncSelections()
        syncHotkeys()
        subject.send()
    }

    func shutdown() {
        hotkeyManager.unregisterAll()
        overlayController.hide()
        dockToastController.hideImmediately()
        if WorkspaceFlowRegistry.shared.active === self {
            WorkspaceFlowRegistry.shared.active = nil
        }
    }

    /// Handles `maitils://workspace/<id>[/toggle]` and `maitils://dock/<id|restore>`.
    func handleURL(_ url: URL) -> Bool {
        guard isEnabled else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "maitils" || scheme == "maitils-dev" else { return false }
        let host = url.host?.lowercased() ?? ""
        let parts = url.pathComponents.filter { $0 != "/" }

        switch host {
        case "workspace":
            guard let wsID = parts.first, !wsID.isEmpty else { return false }
            let isToggle = parts.dropFirst().first?.lowercased() == "toggle"
            activateWorkspace(id: wsID, toggleIfActive: isToggle)
            return true
        case "dock":
            guard let dockID = parts.first, !dockID.isEmpty else { return false }
            if dockID.lowercased() == "restore" {
                restoreOriginalDock()
            } else {
                applyDockProfile(id: dockID)
            }
            return true
        case "switcher":
            showSwitcher()
            return true
        default:
            return false
        }
    }

    private func syncHotkeys() {
        guard isEnabled else {
            hotkeyManager.unregisterAll()
            hotkeyErrorMessage = nil
            return
        }

        var registrations: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        if switcherHotkey.enabled && switcherHotkey.modifiers != 0 {
            registrations.append((
                id: 1,
                binding: switcherHotkey,
                handler: { [weak self] in
                    self?.showSwitcher()
                }
            ))
        }

        var nextID: UInt32 = 100
        let sortedKeys = itemHotkeys.keys.sorted()
        for key in sortedKeys {
            guard let binding = itemHotkeys[key], binding.enabled, binding.modifiers != 0 else { continue }
            if key.hasPrefix("workspace:") {
                let wsID = String(key.dropFirst("workspace:".count))
                registrations.append((
                    id: nextID,
                    binding: binding,
                    handler: { [weak self] in
                        self?.activateWorkspace(id: wsID, toggleIfActive: true)
                    }
                ))
            } else if key.hasPrefix("dock:") {
                let dockID = String(key.dropFirst("dock:".count))
                registrations.append((
                    id: nextID,
                    binding: binding,
                    handler: { [weak self] in
                        self?.applyDockProfile(id: dockID)
                    }
                ))
            }
            nextID += 1
        }

        let failed = hotkeyManager.replaceBindings(registrations)
        hotkeyErrorMessage = failed.isEmpty ? nil : "One or more shortcuts could not be registered (already in use)."
    }

    private func loadHotkeys() {
        if let raw = config["hotkeys_json"] as? String,
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: HotkeyBindingDTO].self, from: data) {
            switcherHotkey = decoded["switcher"] ?? .unassigned
            var items = decoded
            items.removeValue(forKey: "switcher")
            itemHotkeys = items
        } else {
            switcherHotkey = .unassigned
            itemHotkeys = [:]
        }
    }

    private func persistHotkeys() {
        var all = itemHotkeys
        if switcherHotkey.enabled && switcherHotkey.modifiers != 0 {
            all["switcher"] = switcherHotkey
        } else {
            all.removeValue(forKey: "switcher")
        }
        if let data = try? JSONEncoder().encode(all),
           let text = String(data: data, encoding: .utf8) {
            config["hotkeys_json"] = text
        }
        persistConfig()
    }

    private func presentSwitchToast(title: String, subtitle: String?, systemImage: String, tint: String) {
        guard showSwitchHud else { return }
        dockToastController.show(
            DockToastMessage(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage,
                tint: tint
            )
        )
    }

    func applyDockProfile(id rawID: String) {
        guard isEnabled else { return }
        guard let slug = DockManager.sanitizeID(rawID) else { return }
        do {
            try dockManager.applyProfile(id: slug)
            activeDockProfile = slug
            config["active_dock_profile"] = slug
            persistConfig()
            statusIsWarning = false
            lastActionNote = "Applied Dock profile '\(slug)'"
            presentSwitchToast(title: slug, subtitle: "Dock Profile", systemImage: "dock.rectangle", tint: "indigo")
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        subject.send()
    }

    func restoreOriginalDock() {
        guard isEnabled else { return }
        do {
            try dockManager.restoreOriginal()
            activeDockProfile = ""
            config["active_dock_profile"] = ""
            persistConfig()
            statusIsWarning = false
            lastActionNote = "Restored original Dock"
            let isTH = AppLocale.effectiveLanguageCode() == "th"
            presentSwitchToast(
                title: isTH ? "Dock เดิมของระบบ" : "Original Dock",
                subtitle: isTH ? "คืนค่าแล้ว" : "Restored",
                systemImage: "arrow.uturn.backward",
                tint: "blue"
            )
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        subject.send()
    }

    /// Switches to `rawID`, or closes it when `toggleIfActive` is true and it is already active with `toggleMode`.
    func activateWorkspace(id rawID: String, toggleIfActive: Bool) {
        guard isEnabled else { return }
        guard let slug = DockManager.sanitizeID(rawID),
              let target = workspaceStore.load(id: slug) else {
            statusIsWarning = true
            lastActionNote = "Workspace '\(rawID)' not found."
            subject.send()
            return
        }

        if toggleIfActive && activeWorkspaceID == target.id && target.toggleMode {
            closeWorkspace(target)
            return
        }

        // Run previous workspace exit hooks before switching.
        if !activeWorkspaceID.isEmpty && activeWorkspaceID != target.id,
           let prev = workspaceStore.load(id: activeWorkspaceID) {
            WorkspaceRunner.openURLs(prev.onExitURLs)
            WorkspaceRunner.runShellHooks(prev.onExitShell)
        }

        WorkspaceRunner.quitAppsGently(target.quitApps)

        var dockRestarted = false
        if !target.dockProfile.isEmpty {
            do {
                if activeWorkspaceID != target.id {
                    previousDockProfile = activeDockProfile
                }
                try dockManager.applyProfile(id: target.dockProfile, restartDock: true)
                activeDockProfile = target.dockProfile
                dockRestarted = true
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        }

        WorkspaceRunner.applyEnvironment(
            darkMode: target.darkMode,
            hideDesktopIcons: target.hideDesktopIcons,
            dockAutohide: target.dockAutohide,
            dockAlreadyRestarted: dockRestarted
        )
        WorkspaceRunner.launchApps(target.openApps)
        WorkspaceRunner.openURLs(target.openURLs)
        WorkspaceRunner.openPaths(target.openPaths)
        WorkspaceRunner.openURLs(target.onEnterURLs)
        WorkspaceRunner.runShellHooks(target.onEnterShell)

        activeWorkspaceID = target.id
        config["active_workspace"] = activeWorkspaceID
        config["active_dock_profile"] = activeDockProfile
        config["previous_dock_profile"] = previousDockProfile
        persistConfig()
        statusIsWarning = false
        lastActionNote = "Switched to workspace '\(target.name)'"
        let subtitle = target.dockProfile.isEmpty ? "Workspace" : "Workspace · Dock: \(target.dockProfile)"
        presentSwitchToast(title: target.name, subtitle: subtitle, systemImage: "rectangle.3.group", tint: "blue")
        subject.send()
    }

    private func closeWorkspace(_ ws: WorkspaceProfileData) {
        WorkspaceRunner.openURLs(ws.onExitURLs)
        WorkspaceRunner.runShellHooks(ws.onExitShell)
        WorkspaceRunner.quitAppsGently(ws.openApps)

        if !ws.dockProfile.isEmpty {
            do {
                if !previousDockProfile.isEmpty && previousDockProfile != ws.dockProfile {
                    try dockManager.applyProfile(id: previousDockProfile, restartDock: true)
                    activeDockProfile = previousDockProfile
                } else if dockManager.hasOriginalBackup {
                    try dockManager.restoreOriginal(restartDock: true)
                    activeDockProfile = ""
                }
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        }

        activeWorkspaceID = ""
        previousDockProfile = ""
        config["active_workspace"] = ""
        config["active_dock_profile"] = activeDockProfile
        config["previous_dock_profile"] = ""
        persistConfig()
        statusIsWarning = false
        lastActionNote = "Closed workspace '\(ws.name)'"
        let isTH = AppLocale.effectiveLanguageCode() == "th"
        presentSwitchToast(
            title: ws.name,
            subtitle: isTH ? "ปิด Workspace แล้ว" : "Workspace Closed",
            systemImage: "xmark.circle",
            tint: "orange"
        )
        subject.send()
    }

    private func updateSelectedWorkspace(_ mutate: (inout WorkspaceProfileData) -> Void) {
        guard !selectedWorkspaceID.isEmpty,
              var ws = workspaceStore.load(id: selectedWorkspaceID) else { return }
        mutate(&ws)
        do {
            try workspaceStore.save(ws)
            statusIsWarning = false
            lastActionNote = "Updated workspace '\(ws.id)'"
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
    }

    private func handleCapabilityAction(_ action: String) {
        switch action {
        case "capture_dock_profile":
            guard let slug = DockManager.sanitizeID(newDockProfileName) else {
                statusIsWarning = true
                lastActionNote = "Enter a valid profile name (letters, numbers, hyphens)."
                return
            }
            if slug == DockManager.originalProfileID {
                statusIsWarning = true
                lastActionNote = "'original' is reserved for the automatic backup."
                return
            }
            do {
                try dockManager.captureProfile(id: slug)
                selectedDockProfile = slug
                newDockProfileName = ""
                statusIsWarning = false
                lastActionNote = "Captured Dock profile '\(slug)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "apply_dock_profile":
            applyDockProfile(id: selectedDockProfile)
        case "update_dock_profile":
            guard !selectedDockProfile.isEmpty else { return }
            do {
                try dockManager.captureProfile(id: selectedDockProfile)
                statusIsWarning = false
                lastActionNote = "Updated Dock profile '\(selectedDockProfile)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "delete_dock_profile":
            guard !selectedDockProfile.isEmpty else { return }
            do {
                let removed = selectedDockProfile
                try dockManager.deleteProfile(id: removed)
                if activeDockProfile == removed {
                    activeDockProfile = ""
                    config["active_dock_profile"] = ""
                    persistConfig()
                }
                syncSelections()
                statusIsWarning = false
                lastActionNote = "Deleted Dock profile '\(removed)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "add_dock_spacer":
            do {
                try dockManager.addSpacer()
                statusIsWarning = false
                lastActionNote = "Added spacer tile to Dock"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "restore_original_dock":
            restoreOriginalDock()
        case "create_workspace":
            let displayName = newWorkspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let slug = DockManager.sanitizeID(displayName) else {
                statusIsWarning = true
                lastActionNote = "Enter a valid workspace name."
                return
            }
            let ws = WorkspaceProfileData(
                id: slug,
                name: displayName,
                dockProfile: selectedDockProfile
            )
            do {
                try workspaceStore.save(ws)
                selectedWorkspaceID = slug
                newWorkspaceName = ""
                statusIsWarning = false
                lastActionNote = "Created workspace '\(slug)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        case "trigger_workspace":
            activateWorkspace(id: selectedWorkspaceID, toggleIfActive: true)
        case "open_workspace_toml":
            guard !selectedWorkspaceID.isEmpty else { return }
            NSWorkspace.shared.open(workspaceStore.fileURL(for: selectedWorkspaceID))
        case "reveal_workspaces_dir":
            try? FileManager.default.createDirectory(at: workspaceStore.workspacesDir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(workspaceStore.workspacesDir)
        case "delete_workspace":
            guard !selectedWorkspaceID.isEmpty else { return }
            do {
                let removed = selectedWorkspaceID
                try workspaceStore.delete(id: removed)
                if activeWorkspaceID == removed {
                    activeWorkspaceID = ""
                    config["active_workspace"] = ""
                    persistConfig()
                }
                syncSelections()
                statusIsWarning = false
                lastActionNote = "Deleted workspace '\(removed)'"
            } catch {
                statusIsWarning = true
                lastActionNote = error.localizedDescription
            }
        default:
            break
        }
    }

    private func syncSelections() {
        let profiles = dockManager.listProfiles()
        if selectedDockProfile.isEmpty || !profiles.contains(selectedDockProfile) {
            selectedDockProfile = profiles.first ?? ""
        }
        let workspaces = workspaceStore.listIDs()
        if selectedWorkspaceID.isEmpty || !workspaces.contains(selectedWorkspaceID) {
            selectedWorkspaceID = workspaces.first ?? ""
        }
    }

    private func loadConfig() {
        if let loaded = runtime.readPluginConfig(id: id)?.config {
            config = loaded
        } else {
            config = ["enabled": true]
        }
        isEnabled = (config["enabled"] as? Bool) ?? true
        showSwitchHud = (config["show_switch_hud"] as? Bool) ?? true
        activeDockProfile = (config["active_dock_profile"] as? String) ?? ""
        previousDockProfile = (config["previous_dock_profile"] as? String) ?? ""
        activeWorkspaceID = (config["active_workspace"] as? String) ?? ""
    }

    private func persistConfig() {
        config["enabled"] = isEnabled
        config["show_switch_hud"] = showSwitchHud
        runtime.writePluginConfig(id: id, config: config)
    }
}

/// Shortcuts tab contribution: main floating switcher hotkey plus a single collapsible dropdown
/// grouping per-Workspace and per-Dock Profile hotkeys to keep the UI compact.
private struct WorkspaceFlowShortcutsSection: View {
    let capability: WorkspaceFlowCapability

    var body: some View {
        let loc = AppLocale.effectiveLanguageCode()
        let workspaces = capability.listWorkspaceIDs()
        let dockProfiles = capability.listDockProfileIDs()

        Section {
            ShortcutRecorderRow(
                title: loc == "th" ? "ตัวสลับ Workspace & Dock" : "Workspace & Dock Switcher",
                infoText: loc == "th"
                    ? "เปิดหน้าต่างค้นหาลอยเพื่อสลับ Workspace, Dock Profile หรือคืนค่า Dock เดิม"
                    : "Opens a searchable floating switcher for Workspaces, Dock Profiles, and Restore Original Dock.",
                binding: Binding(
                    get: { capability.switcherHotkey },
                    set: { capability.switcherHotkey = $0 }
                ),
                onClear: {
                    capability.switcherHotkey = .unassigned
                }
            )

            ShortcutDisclosureGroup(
                title: loc == "th" ? "คีย์ลัดแยกตาม Workspace และ Dock" : "Workspace & Dock Shortcuts"
            ) {
                if workspaces.isEmpty && dockProfiles.isEmpty {
                    Text(loc == "th" ? "ยังไม่มี Workspace หรือ Dock Profile" : "No workspaces or Dock profiles saved yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }

                ForEach(workspaces, id: \.self) { wsID in
                    let key = "workspace:\(wsID)"
                    ShortcutRecorderRow(
                        title: "Workspace · \(wsID)",
                        infoText: loc == "th"
                            ? "สลับหรือเปิดปิด Workspace '\(wsID)'"
                            : "Switches or toggles workspace '\(wsID)'.",
                        binding: Binding(
                            get: { capability.itemHotkey(for: key) },
                            set: { capability.setItemHotkey($0, for: key) }
                        ),
                        onClear: {
                            capability.setItemHotkey(.unassigned, for: key)
                        }
                    )
                }

                ForEach(dockProfiles, id: \.self) { dockID in
                    let key = "dock:\(dockID)"
                    ShortcutRecorderRow(
                        title: "Dock · \(dockID)",
                        infoText: loc == "th"
                            ? "เปลี่ยน Dock เป็นโปรไฟล์ '\(dockID)'"
                            : "Applies Dock profile '\(dockID)'.",
                        binding: Binding(
                            get: { capability.itemHotkey(for: key) },
                            set: { capability.setItemHotkey($0, for: key) }
                        ),
                        onClear: {
                            capability.setItemHotkey(.unassigned, for: key)
                        }
                    )
                }
            }

            if let error = capability.hotkeyErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
