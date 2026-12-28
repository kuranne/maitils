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
        guard let companionURL = resolveContainedURL(relativePath: manifest.companionApp, inside: bundlePath) else {
            return
        }
        if FileManager.default.fileExists(atPath: companionURL.path),
           FileManager.default.fileExists(atPath: lsregisterPath) {
            _ = ProcessRunner.run(lsregisterPath, arguments: ["-f", companionURL.path])
        }
        for ext in manifest.allExtensions {
            guard isValidBundleID(ext.bundleID),
                  let appexURL = resolveContainedURL(relativePath: ext.appexPath, inside: bundlePath) else {
                continue
            }
            if FileManager.default.fileExists(atPath: appexURL.path) {
                _ = ProcessRunner.run(pluginkitPath, arguments: ["-a", appexURL.path])
            }
        }
        resetQuickLookCacheAsync()
    }

    /// Enables or disables all registered `.appex` extensions and resets Quick Look caches best-effort.
    static func setEnabled(_ enabled: Bool, manifest: AppExtensionManifestDTO) {
        let election = enabled ? "use" : "ignore"
        for ext in manifest.allExtensions {
            guard isValidBundleID(ext.bundleID) else { continue }
            _ = ProcessRunner.run(pluginkitPath, arguments: ["-e", election, "-i", ext.bundleID])
        }
        resetQuickLookCacheAsync()
    }

    /// Unregisters all `.appex` bundles cleanly before their `.maitilsplugin` bundle is deleted from disk.
    static func unregister(bundlePath: String, manifest: AppExtensionManifestDTO) {
        for ext in manifest.allExtensions {
            guard isValidBundleID(ext.bundleID) else { continue }
            _ = ProcessRunner.run(pluginkitPath, arguments: ["-e", "ignore", "-i", ext.bundleID])
            if let appexURL = resolveContainedURL(relativePath: ext.appexPath, inside: bundlePath),
               FileManager.default.fileExists(atPath: appexURL.path) {
                _ = ProcessRunner.run(pluginkitPath, arguments: ["-r", appexURL.path])
            }
        }
        if FileManager.default.fileExists(atPath: lsregisterPath),
           let companionURL = resolveContainedURL(relativePath: manifest.companionApp, inside: bundlePath),
           FileManager.default.fileExists(atPath: companionURL.path) {
            _ = ProcessRunner.run(lsregisterPath, arguments: ["-u", companionURL.path])
        }
        resetQuickLookCacheAsync()
    }

    /// Queries `pluginkit -m -v -i <bundleID>` for the primary extension's live approval/active state.
    static func queryStatus(manifest: AppExtensionManifestDTO) -> AppExtensionStatus {
        queryStatus(bundleID: manifest.bundleID)
    }

    /// Queries `pluginkit -m -v -i <bundleID>` for any specific `.appex` identifier.
    static func queryStatus(bundleID: String) -> AppExtensionStatus {
        guard isValidBundleID(bundleID) else {
            return .error("Invalid extension bundle identifier.")
        }
        let result = ProcessRunner.run(pluginkitPath, arguments: ["-m", "-v", "-i", bundleID])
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
        guard isSafeSubdirName(folderName) else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser

        for ext in manifest.allExtensions {
            guard isValidBundleID(ext.bundleID) else { continue }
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

    /// Validates a reverse-DNS bundle ID with no slashes, traversal, or leading dashes.
    static func isValidBundleID(_ id: String) -> Bool {
        guard !id.isEmpty, id.contains("."), !id.hasPrefix("-"), !id.hasPrefix("."), !id.hasSuffix(".") else {
            return false
        }
        return id.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { segment in
            guard !segment.isEmpty, !segment.hasPrefix("-") else { return false }
            return segment.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 48 && scalar.value <= 57)   // 0-9
                    || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                    || (scalar.value >= 97 && scalar.value <= 122) // a-z
                    || scalar.value == 45 // -
            }
        }
    }

    /// Validates a single safe directory name without separators, traversal, or leading dashes.
    static func isSafeSubdirName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("-") else {
            return false
        }
        return name.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 45 // -
                || scalar.value == 46 // .
                || scalar.value == 95 // _
        }
    }

    /// Resolves `relativePath` strictly inside `bundlePath`, blocking absolute paths, `..`, and symlink escapes.
    static func resolveContainedURL(relativePath: String, inside bundlePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("-"),
              !trimmed.contains("\\") else {
            return nil
        }
        let parts = trimmed.split(separator: "/")
        guard !parts.isEmpty, parts.allSatisfy({ $0 != ".." && $0 != "." }) else {
            return nil
        }
        let canonicalRoot = URL(fileURLWithPath: bundlePath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let resolved = canonicalRoot
            .appendingPathComponent(trimmed)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard resolved.path.hasPrefix(prefix) else {
            return nil
        }
        return resolved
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
            _ = ProcessRunner.run(qlmanagePath, arguments: ["-r"])
            _ = ProcessRunner.run(qlmanagePath, arguments: ["-r", "cache"])
        }
    }
}
