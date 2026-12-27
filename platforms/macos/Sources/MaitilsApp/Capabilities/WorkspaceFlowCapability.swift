import AppKit
import Combine
import Foundation
import MaitilsBridge
import SwiftUI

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
            Self.restartDock()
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
        Self.restartDock()
    }

    static func restartDock() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["Dock"]
        try? task.run()
        task.waitUntilExit()
    }

    private func saveSnapshot(_ snapshot: [String: Any], id: String) throws {
        try FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .xml, options: 0)
        try data.write(to: profileURL(for: id), options: .atomic)
    }
}

/// Host capability backing the pure-Rust `workspace-flow` plugin.
@MainActor
final class WorkspaceFlowCapability: HostPluginCapability {
    let id = "workspace-flow"

    private let runtime: RustRuntime
    private let dockManager: DockManager
    private let subject = PassthroughSubject<Void, Never>()
    private var config: [String: Any] = [:]

    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            persistConfig()
            subject.send()
        }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        subject.eraseToAnyPublisher()
    }

    private var activeDockProfile: String = ""
    private var selectedDockProfile: String = ""
    private var newDockProfileName: String = ""
    private var activeWorkspaceID: String = ""
    private var lastActionNote: String = "Idle"
    private var statusIsWarning: Bool = false

    init(runtime: RustRuntime) {
        self.runtime = runtime
        let configDir = runtime.getState()?.configDir ?? ""
        self.dockManager = DockManager(configDir: configDir)
        loadConfig()
        syncSelections()
        WorkspaceFlowRegistry.shared.active = self
    }

    func contextJSON() -> String {
        let dockProfiles = dockManager.listProfiles()
        let dict: [String: Any] = [
            "enabled": isEnabled,
            "active_dock_profile": activeDockProfile.isEmpty ? "Original / Unmanaged" : activeDockProfile,
            "active_workspace": activeWorkspaceID.isEmpty ? "None" : activeWorkspaceID,
            "last_action_note": lastActionNote,
            "status_is_warning": statusIsWarning,
            "has_original_backup": dockManager.hasOriginalBackup,
            "dock_profiles": dockProfiles,
            "selected_dock_profile": selectedDockProfile,
            "new_dock_profile_name": newDockProfileName,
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
                case ("new_dock_profile_name", .string(let v)):
                    newDockProfileName = v
                case ("selected_dock_profile", .string(let v)):
                    selectedDockProfile = v
                default:
                    break
                }
            case .capabilityAction(let action):
                handleCapabilityAction(action)
            case .resetDefaults:
                newDockProfileName = ""
                statusIsWarning = false
                lastActionNote = "Reset UI fields"
            default:
                break
            }
        }
        subject.send()
    }

    func makeShortcutsSectionView() -> AnyView? { nil }
    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        loadConfig()
        syncSelections()
        subject.send()
    }

    func refreshPermissionStatus() {
        syncSelections()
        subject.send()
    }

    func shutdown() {
        if WorkspaceFlowRegistry.shared.active === self {
            WorkspaceFlowRegistry.shared.active = nil
        }
    }

    func handleURL(_ url: URL) -> Bool {
        false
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
        } catch {
            statusIsWarning = true
            lastActionNote = error.localizedDescription
        }
        subject.send()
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
        default:
            break
        }
    }

    private func syncSelections() {
        let profiles = dockManager.listProfiles()
        if selectedDockProfile.isEmpty || !profiles.contains(selectedDockProfile) {
            selectedDockProfile = profiles.first ?? ""
        }
    }

    private func loadConfig() {
        if let loaded = runtime.readPluginConfig(id: id)?.config {
            config = loaded
        } else {
            config = ["enabled": true]
        }
        isEnabled = (config["enabled"] as? Bool) ?? true
        activeDockProfile = (config["active_dock_profile"] as? String) ?? ""
        activeWorkspaceID = (config["active_workspace"] as? String) ?? ""
    }

    private func persistConfig() {
        config["enabled"] = isEnabled
        runtime.writePluginConfig(id: id, config: config)
    }
}
