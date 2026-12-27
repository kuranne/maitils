import AppKit
import Foundation
import MaitilsBridge

/// TOML store delegating parsing, sanitization, and serialization to `maitils-core` over C ABI.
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

    func load(id: String) -> WorkspaceProfileDTO? {
        let url = fileURL(for: id)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        switch RustRuntime.parseWorkspaceTOML(raw, fallbackID: id) {
        case .success(let profile):
            return profile
        case .failure:
            return nil
        }
    }

    func save(_ ws: WorkspaceProfileDTO) throws {
        try FileManager.default.createDirectory(at: workspacesDir, withIntermediateDirectories: true)
        let text = try RustRuntime.serializeWorkspaceTOML(ws).get()
        try text.write(to: fileURL(for: ws.id), atomically: true, encoding: .utf8)
    }

    func delete(id: String) throws {
        let url = fileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// Applies environment settings, launches/quits apps, opens links/paths, and runs opted-in shell hooks.
enum WorkspaceRunner {
    /// Returns lowercased bundle identifiers and localized names of currently running apps.
    @MainActor
    static func runningAppKeys() -> Set<String> {
        var keys = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            if let bundle = app.bundleIdentifier?.lowercased(), !bundle.isEmpty {
                keys.insert(bundle)
            }
            if let name = app.localizedName?.lowercased(), !name.isEmpty {
                keys.insert(name)
            }
        }
        return keys
    }

    @MainActor
    static func applyEnvironment(
        darkMode: String,
        hideDesktopIcons: String,
        dockAutohide: String,
        dockAlreadyRestarted: Bool
    ) -> [String] {
        var warnings: [String] = []

        if darkMode == "dark" || darkMode == "light" {
            let boolVal = (darkMode == "dark") ? "true" : "false"
            let script = NSAppleScript(
                source: "tell application \"System Events\" to tell appearance preferences to set dark mode to \(boolVal)"
            )
            var err: NSDictionary?
            script?.executeAndReturnError(&err)
            if let err {
                let message = (err[NSAppleScript.errorMessage] as? String) ?? "Unknown AppleScript error"
                warnings.append("Appearance switch failed: \(message)")
            }
        }

        if hideDesktopIcons == "hide" || hideDesktopIcons == "show" {
            let wantCreate = (hideDesktopIcons == "show")
            let finderDomain = "com.apple.finder" as CFString
            let current = (CFPreferencesCopyAppValue("CreateDesktop" as CFString, finderDomain) as? Bool) ?? true
            if current != wantCreate {
                CFPreferencesSetAppValue("CreateDesktop" as CFString, wantCreate as CFBoolean, finderDomain)
                CFPreferencesAppSynchronize(finderDomain)
                if let warn = DockManager.restartProcess(named: "Finder") {
                    warnings.append(warn)
                }
            }
        }

        if dockAutohide == "on" || dockAutohide == "off" {
            let wantAutohide = (dockAutohide == "on")
            let dockDomain = DockManager.dockDomain as CFString
            let current = (CFPreferencesCopyAppValue("autohide" as CFString, dockDomain) as? Bool) ?? false
            CFPreferencesSetAppValue("autohide" as CFString, wantAutohide as CFBoolean, dockDomain)
            CFPreferencesAppSynchronize(dockDomain)
            if !dockAlreadyRestarted && current != wantAutohide {
                if let warn = DockManager.restartProcess(named: "Dock") {
                    warnings.append(warn)
                }
            }
        }

        return warnings
    }

    /// Launches apps in `apps`, returning only the newly launched entries (absent from `preExistingApps`) plus any warnings.
    @MainActor
    static func launchApps(_ apps: [String], preExistingApps: Set<String>) -> (launched: [String], warnings: [String]) {
        var launched: [String] = []
        var warnings: [String] = []

        for raw in apps {
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            let normalized = entry.lowercased()
            let wasRunning = preExistingApps.contains(normalized)

            if entry.hasPrefix("/") || entry.hasPrefix("~") {
                let expanded = NSString(string: entry).expandingTildeInPath
                let appURL = URL(fileURLWithPath: expanded)
                let appBundleID = Bundle(url: appURL)?.bundleIdentifier?.lowercased()
                let appBaseName = appURL.deletingPathExtension().lastPathComponent.lowercased()
                let alreadyRunning = wasRunning
                    || (appBundleID.map { preExistingApps.contains($0) } ?? false)
                    || preExistingApps.contains(appBaseName)
                NSWorkspace.shared.openApplication(
                    at: appURL,
                    configuration: NSWorkspace.OpenConfiguration()
                )
                if !alreadyRunning {
                    launched.append(appBundleID ?? appBaseName)
                }
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry) {
                NSWorkspace.shared.openApplication(
                    at: url,
                    configuration: NSWorkspace.OpenConfiguration()
                )
                if !wasRunning {
                    launched.append(normalized)
                }
            } else {
                if case .failure(let error) = ProcessRunner.launch("/usr/bin/open", arguments: ["-a", entry]) {
                    warnings.append("Failed to launch '\(entry)': \(error.localizedDescription)")
                } else if !wasRunning {
                    launched.append(normalized)
                }
            }
        }

        return (launched, warnings)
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

    /// Runs shell hooks only when explicitly opted in via `allowed`, reporting skips or non-zero exits via `onWarning`.
    static func runShellHooks(
        _ commands: [String],
        allowed: Bool,
        onWarning: @escaping @Sendable (String) -> Void
    ) {
        let cleaned = commands.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        guard allowed else {
            onWarning("Shell hooks skipped (enable Allow Shell Hooks in Workspace Flow settings)")
            return
        }
        DispatchQueue.global(qos: .utility).async {
            for cmd in cleaned {
                let result = ProcessRunner.run("/bin/zsh", arguments: ["-lc", cmd])
                if !result.succeeded {
                    let detail = result.stderr.isEmpty ? "exit \(result.exitCode)" : "exit \(result.exitCode): \(result.stderr)"
                    onWarning("Shell hook failed (\(detail))")
                }
            }
        }
    }
}
