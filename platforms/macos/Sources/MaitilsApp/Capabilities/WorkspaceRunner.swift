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

    func fileURL(for id: String) -> URL? {
        MaitilsSecurityValidators.safeChildFileURL(baseDir: workspacesDir, id: id, ext: "toml")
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
            .filter { MaitilsSecurityValidators.isValidProfileSlug($0) }
            .sorted()
    }

    func load(id: String) -> WorkspaceProfileDTO? {
        guard let url = fileURL(for: id),
              let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        switch RustRuntime.parseWorkspaceTOML(raw, fallbackID: id) {
        case .success(let profile):
            return profile
        case .failure:
            return nil
        }
    }

    func save(_ ws: WorkspaceProfileDTO) throws {
        guard let url = fileURL(for: ws.id) else {
            throw NSError(
                domain: "WorkspaceFlow",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Invalid workspace ID."]
            )
        }
        try FileManager.default.createDirectory(at: workspacesDir, withIntermediateDirectories: true)
        let text = try RustRuntime.serializeWorkspaceTOML(ws).get()
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func delete(id: String) throws {
        guard let url = fileURL(for: id) else {
            throw NSError(
                domain: "WorkspaceFlow",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Invalid workspace ID."]
            )
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func rename(oldID: String, to newName: String) throws -> WorkspaceProfileDTO {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let newID = DockManager.sanitizeID(trimmed) else {
            throw NSError(
                domain: "WorkspaceFlow",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid workspace name."]
            )
        }
        guard var ws = load(id: oldID) else {
            throw NSError(
                domain: "WorkspaceFlow",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Workspace '\(oldID)' not found."]
            )
        }
        if newID == oldID {
            ws.name = trimmed
            try save(ws)
            return ws
        }
        guard let targetURL = fileURL(for: newID) else {
            throw NSError(
                domain: "WorkspaceFlow",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Invalid workspace ID."]
            )
        }
        if FileManager.default.fileExists(atPath: targetURL.path) {
            throw NSError(
                domain: "WorkspaceFlow",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Workspace '\(newID)' already exists."]
            )
        }
        ws.id = newID
        ws.name = trimmed
        try save(ws)
        try delete(id: oldID)
        return ws
    }
}

/// Applies environment settings, launches/quits apps, opens links/paths, and runs opted-in shell hooks.
enum WorkspaceRunner {
    static let controlCenterDomain = "com.apple.controlcenter"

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

    /// Captures the live macOS Appearance, Desktop icons, Dock auto-hide, and Menu Bar auto-hide settings.
    @MainActor
    static func captureCurrentEnvironment() -> WorkspaceEnvironmentDTO {
        let style = CFPreferencesCopyValue(
            "AppleInterfaceStyle" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String
        let darkMode = (style?.caseInsensitiveCompare("Dark") == .orderedSame) ? "dark" : "light"

        let createDesktop = (CFPreferencesCopyAppValue(
            "CreateDesktop" as CFString,
            "com.apple.finder" as CFString
        ) as? Bool) ?? true
        let hideDesktopIcons = createDesktop ? "show" : "hide"

        let dockHide = (CFPreferencesCopyAppValue(
            "autohide" as CFString,
            DockManager.dockDomain as CFString
        ) as? Bool) ?? false
        let dockAutohide = dockHide ? "on" : "off"

        return WorkspaceEnvironmentDTO(
            darkMode: darkMode,
            hideDesktopIcons: hideDesktopIcons,
            dockAutohide: dockAutohide,
            menubarAutohide: currentMenuBarAutohide()
        )
    }

    /// Reads the current macOS menu bar auto-hide mode (`never`, `always`, `fullscreen_only`, `desktop_only`).
    @MainActor
    static func currentMenuBarAutohide() -> String {
        if let option = (CFPreferencesCopyAppValue(
            "AutoHideMenuBarOption" as CFString,
            controlCenterDomain as CFString
        ) as? NSNumber)?.intValue {
            switch option {
            case 0: return "always"
            case 1: return "desktop_only"
            case 2: return "fullscreen_only"
            case 3: return "never"
            default: break
            }
        }

        let hideDesktop = (CFPreferencesCopyValue(
            "_HIHideMenuBar" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? Bool) ?? false
        let visibleInFullscreen = (CFPreferencesCopyValue(
            "AppleMenuBarVisibleInFullscreen" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? Bool) ?? false

        switch (hideDesktop, visibleInFullscreen) {
        case (false, true): return "never"
        case (true, false): return "always"
        case (false, false): return "fullscreen_only"
        case (true, true): return "desktop_only"
        }
    }

    /// Applies macOS menu bar auto-hide behavior (`never`, `always`, `fullscreen_only`, `desktop_only`).
    @MainActor
    static func applyMenuBarAutohide(_ mode: String) -> String? {
        let target: (hideDesktop: Bool, visibleInFullscreen: Bool, option: Int)
        switch mode {
        case "never": target = (false, true, 3)
        case "always": target = (true, false, 0)
        case "fullscreen_only": target = (false, false, 2)
        case "desktop_only": target = (true, true, 1)
        default: return nil
        }

        if currentMenuBarAutohide() == mode {
            return nil
        }

        var warnings: [String] = []
        let currentHideDesktop = (CFPreferencesCopyValue(
            "_HIHideMenuBar" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? Bool) ?? false

        if currentHideDesktop != target.hideDesktop {
            let script = NSAppleScript(
                source: "tell application \"System Events\" to set autohide menu bar of dock preferences to \(target.hideDesktop ? "true" : "false")"
            )
            var err: NSDictionary?
            script?.executeAndReturnError(&err)
            if let err {
                let message = (err[NSAppleScript.errorMessage] as? String) ?? "Unknown AppleScript error"
                warnings.append("Menu bar toggle warning: \(message)")
            }
        }

        CFPreferencesSetValue(
            "_HIHideMenuBar" as CFString,
            target.hideDesktop as CFBoolean,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSetValue(
            "AppleMenuBarVisibleInFullscreen" as CFString,
            target.visibleInFullscreen as CFBoolean,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)

        CFPreferencesSetAppValue(
            "AutoHideMenuBarOption" as CFString,
            NSNumber(value: target.option),
            controlCenterDomain as CFString
        )
        CFPreferencesAppSynchronize(controlCenterDomain as CFString)

        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("AppleInterfaceMenuBarHidingChanged"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        if let warn = DockManager.restartProcess(named: "ControlCenter") {
            warnings.append(warn)
        }
        if let warn = DockManager.restartProcess(named: "SystemUIServer") {
            warnings.append(warn)
        }

        return warnings.isEmpty ? nil : warnings.joined(separator: " · ")
    }

    @MainActor
    static func applyEnvironment(
        darkMode: String,
        hideDesktopIcons: String,
        dockAutohide: String,
        menubarAutohide: String = "keep",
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
            if current != wantAutohide {
                // Prefer System Events so toggling Dock autohide slides smoothly without `killall Dock`.
                let script = NSAppleScript(
                    source: "tell application \"System Events\" to set autohide of dock preferences to \(wantAutohide ? "true" : "false")"
                )
                var err: NSDictionary?
                script?.executeAndReturnError(&err)
                if let err {
                    let message = (err[NSAppleScript.errorMessage] as? String) ?? "Unknown AppleScript error"
                    warnings.append("Dock autohide AppleScript failed (fell back to reload): \(message)")
                    CFPreferencesSetAppValue("autohide" as CFString, wantAutohide as CFBoolean, dockDomain)
                    CFPreferencesAppSynchronize(dockDomain)
                    if !dockAlreadyRestarted {
                        if let warn = DockManager.restartProcess(named: "Dock") {
                            warnings.append(warn)
                        }
                    }
                }
            }
        }

        if let warn = applyMenuBarAutohide(menubarAutohide) {
            warnings.append(warn)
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
    static func openURLs(_ urls: [String], bypassExternalGate: Bool = true) {
        for raw in urls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else { continue }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "maitils" || scheme == "maitils-dev" {
                // Skip self-recursive workspace enter/toggle loops while propagating external URL taint.
                // Never fall through to NSWorkspace.shared.open, which would bounce back via LaunchServices.
                let host = url.host?.lowercased() ?? ""
                let parts = url.pathComponents.filter { $0 != "/" }
                let targetPlugin = parts.first?.lowercased() ?? ""
                let action = parts.dropFirst().first?.lowercased() ?? ""
                let isSelfLoop = (host == "kuranne" && targetPlugin == "workspace-flow" && (action == "enter" || action == "toggle"))
                if !isSelfLoop {
                    _ = PluginBus.shared.dispatchURL(url, bypassExternalGate: bypassExternalGate)
                }
                continue
            }
            if !bypassExternalGate && !MaitilsSecurityValidators.isAllowedExternalWebURL(url) {
                continue
            }
            NSWorkspace.shared.open(url)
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
