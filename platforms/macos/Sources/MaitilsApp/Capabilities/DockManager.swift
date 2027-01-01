import AppKit
import ApplicationServices
import Foundation
import MaitilsBridge

/// Lightweight summary parsed from a saved Dock profile `.plist` for UI inspection.
struct DockProfileSummary: Equatable, Sendable {
    let id: String
    let appNames: [String]
    let spacerCount: Int
    let otherNames: [String]
    let autohide: Bool?
    let tileSize: Int?
    let orientation: String?
    let magnification: Bool?
}

/// Outcome returned when applying or restoring a macOS Dock profile.
struct DockApplyResult {
    let changed: Bool
    let warning: String?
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

    @MainActor private static var dockRestoreTask: Task<Void, Never>?

    let profilesDir: URL

    init(configDir: String) {
        self.profilesDir = URL(fileURLWithPath: configDir, isDirectory: true)
            .appendingPathComponent("dock-profiles", isDirectory: true)
    }

    var hasOriginalBackup: Bool {
        guard let url = profileURL(for: Self.originalProfileID) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Delegates slug sanitization to `maitils-core` so Rust and Swift stay identical.
    static func sanitizeID(_ raw: String) -> String? {
        RustRuntime.sanitizeWorkspaceID(raw)
    }

    func profileURL(for id: String) -> URL? {
        MaitilsSecurityValidators.safeChildFileURL(baseDir: profilesDir, id: id, ext: "plist")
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
        guard let url = profileURL(for: id) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Dock profile ID."]
            )
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func renameProfile(oldID: String, to newName: String) throws -> String {
        guard oldID != Self.originalProfileID else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Cannot rename original Dock backup."]
            )
        }
        guard let newID = Self.sanitizeID(newName) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Dock profile name."]
            )
        }
        if newID == oldID {
            return oldID
        }
        guard let sourceURL = profileURL(for: oldID),
              let targetURL = profileURL(for: newID) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Dock profile ID."]
            )
        }
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Dock profile '\(oldID)' not found."]
            )
        }
        if FileManager.default.fileExists(atPath: targetURL.path) {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Dock profile '\(newID)' already exists."]
            )
        }
        try FileManager.default.moveItem(at: sourceURL, to: targetURL)
        return newID
    }

    /// Reads a saved Dock profile `.plist` into a lightweight display summary.
    func summarizeProfile(id: String) -> DockProfileSummary? {
        guard let url = profileURL(for: id),
              let data = try? Data(contentsOf: url),
              let dict = (try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              )) as? [String: Any] else {
            return nil
        }

        let persistentApps = (dict["persistent-apps"] as? [[String: Any]]) ?? []
        var appNames: [String] = []
        var spacerCount = 0
        for item in persistentApps {
            let tileType = (item["tile-type"] as? String) ?? ""
            if tileType.lowercased().contains("spacer") {
                spacerCount += 1
                continue
            }
            if let tileData = item["tile-data"] as? [String: Any],
               let label = tileData["file-label"] as? String,
               !label.isEmpty {
                appNames.append(label)
            }
        }

        let persistentOthers = (dict["persistent-others"] as? [[String: Any]]) ?? []
        let otherNames: [String] = persistentOthers.compactMap { item in
            guard let tileData = item["tile-data"] as? [String: Any],
                  let label = tileData["file-label"] as? String,
                  !label.isEmpty else {
                return nil
            }
            return label
        }

        return DockProfileSummary(
            id: id,
            appNames: appNames,
            spacerCount: spacerCount,
            otherNames: otherNames,
            autohide: dict["autohide"] as? Bool,
            tileSize: dict["tilesize"] as? Int,
            orientation: dict["orientation"] as? String,
            magnification: dict["magnification"] as? Bool
        )
    }

    /// Applies the saved Dock profile, skipping `killall Dock` when all managed keys already match.
    @MainActor
    @discardableResult
    func applyProfile(id: String, restartDock: Bool = true) throws -> DockApplyResult {
        guard let url = profileURL(for: id) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Dock profile ID."]
            )
        }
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

        let current = currentDockSnapshot()
        let hasChanges = Self.managedKeys.contains {
            !Self.plistValuesEqual(
                Self.normalizedForComparison(dict[$0], key: $0),
                Self.normalizedForComparison(current[$0], key: $0)
            )
        }
        guard hasChanges else {
            return DockApplyResult(changed: false, warning: nil)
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
        let warn = restartDock ? Self.restartProcess(named: "Dock") : nil
        return DockApplyResult(changed: true, warning: warn)
    }

    @MainActor
    @discardableResult
    func restoreOriginal(restartDock: Bool = true) throws -> DockApplyResult {
        try applyProfile(id: Self.originalProfileID, restartDock: restartDock)
    }

    @MainActor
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

    /// Restarts a macOS process via `ProcessRunner`, preserving minimized windows and hidden apps across `Dock` restarts.
    @MainActor
    @discardableResult
    static func restartProcess(named name: String) -> String? {
        let shouldPreserveVisibility = (name == "Dock")
        let hiddenAppPIDs = shouldPreserveVisibility ? captureHiddenAppPIDs() : []
        let minimizedWindows = shouldPreserveVisibility ? captureMinimizedWindows() : []

        let result = ProcessRunner.run("/usr/bin/killall", arguments: [name])
        if result.exitCode < 0 {
            let detail = result.stderr.isEmpty ? "failed to launch killall" : result.stderr
            return "Could not restart \(name): \(detail)"
        }

        if shouldPreserveVisibility && (!hiddenAppPIDs.isEmpty || !minimizedWindows.isEmpty) {
            scheduleVisibilityRestore(hiddenAppPIDs: hiddenAppPIDs, minimizedWindows: minimizedWindows)
        }
        return nil
    }

    @MainActor
    private static func captureHiddenAppPIDs() -> [pid_t] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  app.processIdentifier != selfPID,
                  app.isHidden else {
                return nil
            }
            return app.processIdentifier
        }
    }

    @MainActor
    private static func captureMinimizedWindows() -> [AXUIElement] {
        guard AXIsProcessTrusted() else { return [] }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var minimized: [AXUIElement] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  app.processIdentifier != selfPID else {
                continue
            }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.15)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else {
                continue
            }
            for win in windows {
                var minRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
                   let isMinimized = minRef as? Bool,
                   isMinimized {
                    minimized.append(win)
                }
            }
        }
        return minimized
    }

    @MainActor
    private static func scheduleVisibilityRestore(
        hiddenAppPIDs: [pid_t],
        minimizedWindows: [AXUIElement]
    ) {
        dockRestoreTask?.cancel()
        dockRestoreTask = Task { @MainActor in
            for delayNs in [UInt64(450_000_000), UInt64(400_000_000)] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled else { return }
                restoreVisibility(hiddenAppPIDs: hiddenAppPIDs, minimizedWindows: minimizedWindows)
            }
            dockRestoreTask = nil
        }
    }

    @MainActor
    private static func restoreVisibility(
        hiddenAppPIDs: [pid_t],
        minimizedWindows: [AXUIElement]
    ) {
        if AXIsProcessTrusted() {
            for win in minimizedWindows {
                var minRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
                   let isMinimized = minRef as? Bool,
                   !isMinimized {
                    AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                }
            }
        }

        if !hiddenAppPIDs.isEmpty {
            let pidSet = Set(hiddenAppPIDs)
            for app in NSWorkspace.shared.runningApplications {
                if pidSet.contains(app.processIdentifier), !app.isTerminated, !app.isHidden {
                    _ = app.hide()
                }
            }
        }
    }

    private static let volatileTileDataKeys: Set<String> = [
        "book",
        "file-mod-date",
        "parent-mod-date",
        "dock-extra",
        "is-beta",
    ]

    /// Strips volatile macOS Dock metadata (GUIDs, bookmark blobs, timestamps) so identical layouts compare equal.
    private static func normalizedForComparison(_ value: Any?, key: String) -> Any? {
        guard (key == "persistent-apps" || key == "persistent-others"),
              let tiles = value as? [[String: Any]] else {
            return value
        }
        return tiles.map { tile in
            var cleaned = tile
            cleaned.removeValue(forKey: "GUID")
            if var tileData = cleaned["tile-data"] as? [String: Any] {
                for volatileKey in volatileTileDataKeys {
                    tileData.removeValue(forKey: volatileKey)
                }
                cleaned["tile-data"] = tileData
            }
            return cleaned
        }
    }

    private static func plistValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (nil, _), (_, nil):
            return false
        case (let l?, let r?):
            if let lObj = l as? NSObject, let rObj = r as? NSObject {
                return lObj.isEqual(rObj)
            }
            return false
        }
    }

    private func saveSnapshot(_ snapshot: [String: Any], id: String) throws {
        guard let url = profileURL(for: id) else {
            throw NSError(
                domain: "WorkspaceFlowDock",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Dock profile ID."]
            )
        }
        try FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }
}
