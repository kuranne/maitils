import AppKit
import Foundation
import MaitilsBridge

/// Registration and approval state reported by `pluginkit` for a companion `.appex` bundle.
enum AppExtensionStatus: Equatable, Sendable {
    case active
    case disabledByUser
    case needsApproval
    case notRegistered
    case error(String)

    /// Stable lowercase token passed into plugin `contextJSON()["appex_status"]`.
    var statusToken: String {
        switch self {
        case .active: return "active"
        case .disabledByUser: return "disabled_by_user"
        case .needsApproval: return "needs_approval"
        case .notRegistered: return "not_registered"
        case .error: return "error"
        }
    }
}

/// Manages macOS companion mini-app `.appex` bundles via `lsregister`, `pluginkit`, and sandbox config mirroring.
enum AppExtensionManager {
    private static let pluginkitPath = "/usr/bin/pluginkit"
    private static let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
    private static let qlmanagePath = "/usr/bin/qlmanage"

    /// Registers a plugin's companion `.app` with Launch Services and all nested `.appex` bundles with `pluginkit`.
    static func register(bundlePath: String, manifest: AppExtensionManifestDTO) {
        let companionURL = URL(fileURLWithPath: bundlePath).appendingPathComponent(manifest.companionApp)
        if FileManager.default.fileExists(atPath: companionURL.path),
           FileManager.default.fileExists(atPath: lsregisterPath) {
            _ = runTool(lsregisterPath, arguments: ["-f", companionURL.path])
        }
        for ext in manifest.allExtensions {
            let appexURL = URL(fileURLWithPath: bundlePath).appendingPathComponent(ext.appexPath)
            if FileManager.default.fileExists(atPath: appexURL.path) {
                _ = runTool(pluginkitPath, arguments: ["-a", appexURL.path])
            }
        }
        resetQuickLookCacheAsync()
    }

    /// Enables or disables all registered `.appex` extensions and resets Quick Look caches best-effort.
    static func setEnabled(_ enabled: Bool, manifest: AppExtensionManifestDTO) {
        let election = enabled ? "use" : "ignore"
        for ext in manifest.allExtensions {
            _ = runTool(pluginkitPath, arguments: ["-e", election, "-i", ext.bundleID])
        }
        resetQuickLookCacheAsync()
    }

    /// Unregisters all `.appex` bundles cleanly before their `.maitilsplugin` bundle is deleted from disk.
    static func unregister(bundlePath: String, manifest: AppExtensionManifestDTO) {
        let companionURL = URL(fileURLWithPath: bundlePath).appendingPathComponent(manifest.companionApp)
        for ext in manifest.allExtensions {
            let appexURL = URL(fileURLWithPath: bundlePath).appendingPathComponent(ext.appexPath)
            _ = runTool(pluginkitPath, arguments: ["-e", "ignore", "-i", ext.bundleID])
            if FileManager.default.fileExists(atPath: appexURL.path) {
                _ = runTool(pluginkitPath, arguments: ["-r", appexURL.path])
            }
        }
        if FileManager.default.fileExists(atPath: lsregisterPath),
           FileManager.default.fileExists(atPath: companionURL.path) {
            _ = runTool(lsregisterPath, arguments: ["-u", companionURL.path])
        }
        resetQuickLookCacheAsync()
    }

    /// Queries `pluginkit -m -v -i <bundleID>` for the primary extension's live approval/active state.
    static func queryStatus(manifest: AppExtensionManifestDTO) -> AppExtensionStatus {
        queryStatus(bundleID: manifest.bundleID)
    }

    /// Queries `pluginkit -m -v -i <bundleID>` for any specific `.appex` identifier.
    static func queryStatus(bundleID: String) -> AppExtensionStatus {
        let result = runTool(pluginkitPath, arguments: ["-m", "-v", "-i", bundleID])
        if result.exitCode != 0 && !result.stderr.isEmpty {
            return .error(result.stderr)
        }
        return parsePluginkitStatus(stdout: result.stdout, bundleID: bundleID)
    }

    /// Parses `pluginkit -m -v -i` output for the matching bundle ID entry.
    static func parsePluginkitStatus(stdout: String, bundleID: String) -> AppExtensionStatus {
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains(bundleID) else { continue }
            if line.hasPrefix("+") {
                return .active
            }
            if line.hasPrefix("-") {
                return .disabledByUser
            }
            if line.hasPrefix("!") {
                return .needsApproval
            }
            return .needsApproval
        }
        return .notRegistered
    }

    /// Atomically mirrors a plugin's canonical XDG TOML file into every sandboxed `.appex` container.
    static func mirrorConfig(tomlPath: String, manifest: AppExtensionManifestDTO) {
        guard !tomlPath.isEmpty else { return }
        let sourceURL = URL(fileURLWithPath: tomlPath)
        guard let data = try? Data(contentsOf: sourceURL) else { return }

        let subdir = manifest.configMirrorSubdir.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = subdir.isEmpty ? "MaitilsExtension" : subdir
        let home = FileManager.default.homeDirectoryForCurrentUser

        for ext in manifest.allExtensions {
            let destDir = home
                .appendingPathComponent("Library/Containers/\(ext.bundleID)/Data/Library/Application Support/\(folderName)", isDirectory: true)
            let destURL = destDir.appendingPathComponent("config.toml")
            do {
                try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                try data.write(to: destURL, options: .atomic)
            } catch {
                // Container directory may not be writable until the OS initializes it on first extension launch.
            }
        }
    }

    /// Opens macOS System Settings directly to the Extensions / Login Items & Extensions pane.
    @MainActor
    static func openExtensionsSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.ExtensionsPreferences",
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private static func resetQuickLookCacheAsync() {
        guard FileManager.default.fileExists(atPath: qlmanagePath) else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = runTool(qlmanagePath, arguments: ["-r"])
            _ = runTool(qlmanagePath, arguments: ["-r", "cache"])
        }
    }

    private struct ToolOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runTool(_ executablePath: String, arguments: [String]) -> ToolOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return ToolOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return ToolOutput(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
