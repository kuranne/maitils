import Foundation
import MaitilsBridge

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

    /// Delegates slug sanitization to `maitils-core` so Rust and Swift stay identical.
    static func sanitizeID(_ raw: String) -> String? {
        RustRuntime.sanitizeWorkspaceID(raw)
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

    /// Applies the saved Dock profile and clears any managed key absent from the snapshot.
    @discardableResult
    func applyProfile(id: String, restartDock: Bool = true) throws -> String? {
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
            } else {
                // Clear keys absent from the saved snapshot so Restore Original truly reverts.
                CFPreferencesSetAppValue(key as CFString, nil, Self.dockDomain as CFString)
            }
        }
        CFPreferencesAppSynchronize(Self.dockDomain as CFString)
        if restartDock {
            return Self.restartProcess(named: "Dock")
        }
        return nil
    }

    @discardableResult
    func restoreOriginal(restartDock: Bool = true) throws -> String? {
        try applyProfile(id: Self.originalProfileID, restartDock: restartDock)
    }

    @discardableResult
    func addSpacer() throws -> String? {
        var apps = (CFPreferencesCopyAppValue("persistent-apps" as CFString, Self.dockDomain as CFString) as? [[String: Any]]) ?? []
        let spacer: [String: Any] = [
            "tile-data": [String: Any](),
            "tile-type": "small-spacer-tile",
        ]
        apps.append(spacer)
        CFPreferencesSetAppValue("persistent-apps" as CFString, apps as CFPropertyList, Self.dockDomain as CFString)
        CFPreferencesAppSynchronize(Self.dockDomain as CFString)
        return Self.restartProcess(named: "Dock")
    }

    /// Restarts a macOS process via `ProcessRunner`, returning a warning on launch failure.
    @discardableResult
    static func restartProcess(named name: String) -> String? {
        let result = ProcessRunner.run("/usr/bin/killall", arguments: [name])
        if result.exitCode < 0 {
            let detail = result.stderr.isEmpty ? "failed to launch killall" : result.stderr
            return "Could not restart \(name): \(detail)"
        }
        return nil
    }

    private func saveSnapshot(_ snapshot: [String: Any], id: String) throws {
        try FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .xml, options: 0)
        try data.write(to: profileURL(for: id), options: .atomic)
    }
}
