import Foundation
import MaitilsBridge

/// Async OS I/O scanner for installed apps, Homebrew Casks, `pkgutil` receipts, and `Library` entries.
///
/// All blocking filesystem walks and subprocess calls run off the main actor; pure matching and
/// safety filtering execute inside the Rust `kuranne/app-uninstaller` plugin in milliseconds.
enum AppUninstallerScanner {
    typealias RustEnvelopeCaller = @Sendable (_ kind: String, _ payloadJSON: String) async -> Data?

    /// Environment suppressing Homebrew auto-update network calls and terminal hints.
    static let brewEnvironment: [String: String] = [
        "HOMEBREW_NO_AUTO_UPDATE": "1",
        "HOMEBREW_NO_ENV_HINTS": "1",
    ]

    /// Per-item entry cap when computing disk sizes asynchronously so giant cache trees stay snappy.
    private static let maxSizeWalkEntries = 25_000

    /// Resolves the `brew` binary path from optional user override, standard prefixes, or `PATH`.
    static func discoverBrewExecutable(overridePath: String) -> String? {
        let fm = FileManager.default
        let trimmed = overridePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }
        for candidate in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        let which = ProcessRunner.run("/usr/bin/which", arguments: ["brew"])
        if which.succeeded, !which.stdout.isEmpty, fm.isExecutableFile(atPath: which.stdout) {
            return which.stdout
        }
        return nil
    }

    /// Reads an `.app` bundle's `Info.plist` metadata directly without launching the app.
    static func inspectAppBundle(
        at path: String,
        cask: BrewCaskDTO? = nil,
        protection: AppProtectionStatusDTO = .allowed
    ) -> InstalledAppDTO? {
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "app" else { return nil }
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        let plist = (try? Data(contentsOf: plistURL)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }

        let fileNameStem = url.deletingPathExtension().lastPathComponent
        let displayName = (plist?["CFBundleDisplayName"] as? String)
            ?? (plist?["CFBundleName"] as? String)
            ?? fileNameStem
        let bundleID = (plist?["CFBundleIdentifier"] as? String) ?? ""
        let version = (plist?["CFBundleShortVersionString"] as? String)
            ?? (plist?["CFBundleVersion"] as? String)
            ?? ""
        let executableName = (plist?["CFBundleExecutable"] as? String) ?? fileNameStem

        return InstalledAppDTO(
            path: url.path,
            name: displayName,
            bundleID: bundleID,
            version: version,
            executableName: executableName,
            sizeBytes: nil,
            cask: cask,
            protection: protection
        )
    }

    /// Loads installed Homebrew casks via `brew info --cask --json=v2 --installed` and parses in Rust.
    static func loadHomebrewCasks(
        brewPath: String?,
        callRust: RustEnvelopeCaller
    ) async -> [BrewCaskDTO] {
        guard let brewPath else { return [] }
        let res = await ProcessRunner.runAsync(
            brewPath,
            arguments: ["info", "--cask", "--json=v2", "--installed"],
            environment: brewEnvironment
        )
        guard res.succeeded, !res.stdout.isEmpty else { return [] }

        guard let payloadData = try? JSONEncoder().encode(["raw_json": res.stdout]),
              let payloadJSON = String(data: payloadData, encoding: .utf8),
              let respData = await callRust("kuranne.uninstaller.parse_brew_casks/1", payloadJSON) else {
            return []
        }

        struct Response: Decodable {
            let ok: Bool
            let casks: [BrewCaskDTO]
        }
        return (try? JSONDecoder().decode(Response.self, from: respData))?.casks ?? []
    }

    /// Fast local enumeration of `/Applications` and `~/Applications` without waiting for Homebrew.
    static func loadInstalledAppsFast(protectedApps: [String]) async -> [InstalledAppDTO] {
        await Task.detached(priority: .userInitiated) { () -> [InstalledAppDTO] in
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser.path
            let roots = ["/Applications", "\(home)/Applications"]
            var seenPaths = Set<String>()
            var collected: [InstalledAppDTO] = []

            for root in roots {
                guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
                for entry in entries where entry.hasSuffix(".app") {
                    let fullPath = (root as NSString).appendingPathComponent(entry)
                    guard seenPaths.insert(fullPath).inserted else { continue }
                    if let item = inspectAppBundle(at: fullPath) {
                        let protection = classifyAppLocal(
                            appPath: item.path,
                            bundleID: item.bundleID,
                            protectedApps: protectedApps
                        )
                        collected.append(
                            InstalledAppDTO(
                                path: item.path,
                                name: item.name,
                                bundleID: item.bundleID,
                                version: item.version,
                                executableName: item.executableName,
                                sizeBytes: nil,
                                cask: nil,
                                protection: protection
                            )
                        )
                    }
                }
            }
            return collected.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }.value
    }

    /// Enriches a list of installed apps with matched Homebrew Cask metadata asynchronously.
    static func attachHomebrewCasks(
        to apps: [InstalledAppDTO],
        brewPath: String?,
        callRust: RustEnvelopeCaller
    ) async -> [InstalledAppDTO] {
        let casks = await loadHomebrewCasks(brewPath: brewPath, callRust: callRust)
        guard !casks.isEmpty else { return apps }
        return apps.map { app in
            let matched = matchCaskLocal(app: app, casks: casks)
            return InstalledAppDTO(
                path: app.path,
                name: app.name,
                bundleID: app.bundleID,
                version: app.version,
                executableName: app.executableName,
                sizeBytes: app.sizeBytes,
                cask: matched,
                protection: app.protection
            )
        }
    }

    /// Discovers installed apps under `/Applications` and `~/Applications` matched with Homebrew Casks concurrently.
    static func loadInstalledApps(
        brewPath: String?,
        protectedApps: [String],
        callRust: RustEnvelopeCaller
    ) async -> [InstalledAppDTO] {
        async let localApps = loadInstalledAppsFast(protectedApps: protectedApps)
        async let casks = loadHomebrewCasks(brewPath: brewPath, callRust: callRust)
        let (apps, parsedCasks) = await (localApps, casks)
        guard !parsedCasks.isEmpty else { return apps }
        return apps.map { app in
            let matched = matchCaskLocal(app: app, casks: parsedCasks)
            return InstalledAppDTO(
                path: app.path,
                name: app.name,
                bundleID: app.bundleID,
                version: app.version,
                executableName: app.executableName,
                sizeBytes: app.sizeBytes,
                cask: matched,
                protection: app.protection
            )
        }
    }

    /// Classifies an app's protection status via Rust `classify_app`.
    static func classifyApp(
        appPath: String,
        bundleID: String,
        protectedApps: [String],
        callRust: RustEnvelopeCaller
    ) async -> AppProtectionStatusDTO {
        struct Payload: Encodable {
            let app_path: String
            let bundle_id: String
            let protected_apps: [String]
        }
        struct Response: Decodable {
            let ok: Bool
            let status: AppProtectionStatusDTO
        }
        guard let payloadData = try? JSONEncoder().encode(
            Payload(app_path: appPath, bundle_id: bundleID, protected_apps: protectedApps)
        ),
              let payloadJSON = String(data: payloadData, encoding: .utf8),
              let respData = await callRust("kuranne.uninstaller.classify_app/1", payloadJSON),
              let parsed = try? JSONDecoder().decode(Response.self, from: respData) else {
            return classifyAppLocal(appPath: appPath, bundleID: bundleID, protectedApps: protectedApps)
        }
        return parsed.status
    }

    /// Fast bounded allocated-bytes computation so large cache trees never stall the UI.
    static func allocatedSize(at path: String, maxEntries: Int = maxSizeWalkEntries) -> UInt64 {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }

        if !isDir.boolValue {
            let vals = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            return UInt64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0)
        }

        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return 0
        }

        var total: UInt64 = 0
        var seen = 0
        for case let fileURL as URL in enumerator {
            seen += 1
            if seen > maxEntries || Task.isCancelled {
                break
            }
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total &+= UInt64(vals.totalFileAllocatedSize ?? vals.fileAllocatedSize ?? vals.fileSize ?? 0)
        }
        return total
    }

    /// Computes allocated disk sizes for a batch of paths off the main actor (cancellable).
    static func computeSizes(forPaths paths: [String]) async -> [String: UInt64] {
        await Task.detached(priority: .utility) {
            var sizes: [String: UInt64] = [:]
            sizes.reserveCapacity(paths.count)
            for path in paths {
                if Task.isCancelled { break }
                sizes[path] = allocatedSize(at: path)
            }
            return sizes
        }.value
    }

    /// Phase 1: Matches residuals immediately without blocking on recursive disk-size walks.
    static func scanResiduals(
        for app: InstalledAppDTO,
        depth: UninstallerScanDepth,
        includeAppBundle: Bool,
        protectedApps: [String],
        callRust: RustEnvelopeCaller
    ) async -> ResidualScanResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        async let collectedTask = Task.detached(priority: .userInitiated) {
            let (libraryEntries, limitedLibrary) = collectLibraryEntries(home: home, includeSystem: depth != .safe)
            let (dotfileEntries, limitedDots) = collectDotfileEntries(home: home, includeTopLevelHidden: depth == .advanced)
            let zapPaths = expandCaskZapPaths(cask: app.cask, home: home)
            return (libraryEntries, dotfileEntries, zapPaths, limitedLibrary + limitedDots)
        }.value
        async let pkgFilesTask = collectPkgutilFiles(for: app)

        let (collected, pkgFiles) = await (collectedTask, pkgFilesTask)

        struct Payload: Encodable {
            let app_path: String
            let app_name: String
            let bundle_id: String
            let executable_name: String
            let depth: String
            let home_dir: String
            let protected_apps: [String]
            let cask: BrewCaskDTO?
            let zap_expanded_paths: [ExpandedZapPathDTO]
            let pkgutil_files: [String]
            let library_entries: [FsEntryDTO]
            let dotfile_entries: [FsEntryDTO]
            let include_app_bundle: Bool
        }
        struct Response: Decodable {
            let ok: Bool
            let items: [ResidualItemDTO]
        }

        let payload = Payload(
            app_path: app.path,
            app_name: app.name,
            bundle_id: app.bundleID,
            executable_name: app.executableName,
            depth: depth.rawValue,
            home_dir: home,
            protected_apps: protectedApps,
            cask: app.cask,
            zap_expanded_paths: collected.2,
            pkgutil_files: pkgFiles,
            library_entries: collected.0,
            dotfile_entries: collected.1,
            include_app_bundle: includeAppBundle
        )

        guard let payloadData = try? JSONEncoder().encode(payload),
              let payloadJSON = String(data: payloadData, encoding: .utf8),
              let respData = await callRust("kuranne.uninstaller.match_residuals/1", payloadJSON),
              let decoded = try? JSONDecoder().decode(Response.self, from: respData) else {
            return ResidualScanResult(items: [], permissionLimitedPaths: collected.3)
        }

        let checkedItems = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            return decoded.items.map { item -> ResidualItemDTO in
                var copy = item
                if fm.fileExists(atPath: item.path) && !fm.isDeletableFile(atPath: item.path) {
                    copy.requiresAdmin = true
                }
                return copy
            }
        }.value

        return ResidualScanResult(items: checkedItems, permissionLimitedPaths: collected.3)
    }

    /// Phase 1: Scans `~/Library` and `/Library` for orphaned reverse-DNS leftovers immediately (no `brew` wait).
    static func scanOrphans(
        installedApps: [InstalledAppDTO],
        protectedApps: [String],
        callRust: RustEnvelopeCaller
    ) async -> OrphanScanResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        let collected = await Task.detached(priority: .userInitiated) {
            let (libraryEntries, limited) = collectLibraryEntries(home: home, includeSystem: true)
            let systemApps = collectSystemAppIdentities()
            return (libraryEntries, limited, systemApps)
        }.value

        let allBundleIDs = Set(installedApps.map(\.bundleID) + collected.2.bundleIDs).filter { !$0.isEmpty }
        let allNames = Set(installedApps.map(\.name) + collected.2.names).filter { !$0.isEmpty }

        struct Payload: Encodable {
            let home_dir: String
            let installed_bundle_ids: [String]
            let installed_app_names: [String]
            let protected_apps: [String]
            let library_entries: [FsEntryDTO]
        }
        struct Response: Decodable {
            let ok: Bool
            let groups: [OrphanGroupDTO]
        }

        let payload = Payload(
            home_dir: home,
            installed_bundle_ids: Array(allBundleIDs),
            installed_app_names: Array(allNames),
            protected_apps: protectedApps,
            library_entries: collected.0
        )

        guard let payloadData = try? JSONEncoder().encode(payload),
              let payloadJSON = String(data: payloadData, encoding: .utf8),
              let respData = await callRust("kuranne.uninstaller.match_orphans/1", payloadJSON),
              let decoded = try? JSONDecoder().decode(Response.self, from: respData) else {
            return OrphanScanResult(groups: [], permissionLimitedPaths: collected.1)
        }

        let checkedGroups = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            return decoded.groups.map { group -> OrphanGroupDTO in
                var g = group
                g.items = group.items.map { item -> ResidualItemDTO in
                    var copy = item
                    if fm.fileExists(atPath: item.path) && !fm.isDeletableFile(atPath: item.path) {
                        copy.requiresAdmin = true
                    }
                    return copy
                }
                return g
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        }.value

        return OrphanScanResult(groups: checkedGroups, permissionLimitedPaths: collected.1)
    }

    // MARK: - Helpers

    /// Mirrors Rust `guardrails::classify_app_protection` for instant Step 1 rendering;
    /// Rust re-validates every target authoritatively before any deletion executes.
    private static func classifyAppLocal(
        appPath: String,
        bundleID: String,
        protectedApps: [String]
    ) -> AppProtectionStatusDTO {
        let normPath = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        let lowerPath = normPath.lowercased()
        let lowerID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fileName = URL(fileURLWithPath: lowerPath).lastPathComponent

        if lowerID == "local.kuranne.maitils"
            || lowerID.hasPrefix("local.kuranne.maitils.")
            || fileName == "maitils.app"
            || fileName == "maitils dev.app" {
            return .maitilsSelf
        }

        if lowerPath.hasPrefix("/system/")
            || lowerPath == "/applications/safari.app"
            || lowerPath.hasPrefix("/applications/utilities/")
            || lowerID.hasPrefix("com.apple.") {
            return .systemApp
        }

        for entry in protectedApps {
            let e = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !e.isEmpty else { continue }
            let trimmed = e.hasSuffix("/") ? String(e.dropLast()) : e
            if trimmed.hasPrefix("/") {
                if normPath.caseInsensitiveCompare(trimmed) == .orderedSame {
                    return .userProtected
                }
            } else if !lowerID.isEmpty && lowerID == trimmed.lowercased() {
                return .userProtected
            } else if fileName == trimmed.lowercased() {
                return .userProtected
            }
        }
        return .allowed
    }

    private static func matchCaskLocal(app: InstalledAppDTO, casks: [BrewCaskDTO]) -> BrewCaskDTO? {
        let normPath = app.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let baseName = URL(fileURLWithPath: app.path).lastPathComponent.lowercased()
        let bundleLower = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Priority 1: exact target path or `.app` basename
        if let exact = casks.first(where: { cask in
            cask.appTargets.contains { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() == normPath }
        }) {
            return exact
        }
        if let base = casks.first(where: { cask in
            cask.appTargets.contains { URL(fileURLWithPath: $0).lastPathComponent.lowercased() == baseName }
        }) {
            return base
        }
        // Priority 2: bundle ID in quit_ids / pkgutil_ids
        if !bundleLower.isEmpty {
            if let byID = casks.first(where: { cask in
                (cask.quitIds + cask.pkgutilIds).contains { pat in
                    let p = pat.lowercased()
                    return p.hasSuffix("*") ? bundleLower.hasPrefix(String(p.dropLast())) : p == bundleLower
                }
            }) {
                return byID
            }
        }
        // Priority 3: normalized name fallback for `.pkg` casks with no `.app` artifact
        let normApp = app.name.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        if normApp.count >= 3 {
            return casks.first { cask in
                cask.appTargets.isEmpty && (
                    cask.token.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) } == normApp ||
                    cask.names.contains { $0.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) } == normApp }
                )
            }
        }
        return nil
    }

    private static func collectSystemAppIdentities() -> (bundleIDs: [String], names: [String]) {
        let fm = FileManager.default
        var ids: [String] = []
        var names: [String] = []
        for root in ["/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"] {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for name in items where name.hasSuffix(".app") {
                if let info = inspectAppBundle(at: (root as NSString).appendingPathComponent(name)) {
                    if !info.bundleID.isEmpty { ids.append(info.bundleID) }
                    names.append(info.name)
                }
            }
        }
        return (ids, names)
    }

    private static func collectLibraryEntries(home: String, includeSystem: Bool) -> ([FsEntryDTO], [String]) {
        let fm = FileManager.default
        var dirs: [(path: String, group: String)] = [
            ("\(home)/Library/Application Support", "Application Support"),
            ("\(home)/Library/Preferences", "Preferences"),
            ("\(home)/Library/Caches", "Caches"),
            ("\(home)/Library/Logs", "Logs"),
            ("\(home)/Library/Containers", "Containers"),
            ("\(home)/Library/Group Containers", "Group Containers"),
            ("\(home)/Library/Application Scripts", "Application Scripts"),
            ("\(home)/Library/Saved Application State", "Saved Application State"),
            ("\(home)/Library/WebKit", "WebKit"),
            ("\(home)/Library/HTTPStorages", "HTTPStorages"),
            ("\(home)/Library/Cookies", "Cookies"),
            ("\(home)/Library/LaunchAgents", "LaunchAgents"),
            ("\(home)/Library/PreferencePanes", "PreferencePanes"),
            ("\(home)/Library/Services", "Services"),
            ("\(home)/Library/QuickLook", "QuickLook"),
        ]
        if includeSystem {
            dirs.append(contentsOf: [
                (path: "/Library/Application Support", group: "Application Support"),
                (path: "/Library/Preferences", group: "Preferences"),
                (path: "/Library/Caches", group: "Caches"),
                (path: "/Library/Logs", group: "Logs"),
                (path: "/Library/LaunchAgents", group: "LaunchAgents"),
                (path: "/Library/LaunchDaemons", group: "LaunchDaemons"),
                (path: "/Library/PrivilegedHelperTools", group: "PrivilegedHelperTools"),
                (path: "/Library/PreferencePanes", group: "PreferencePanes"),
                (path: "/Library/Internet Plug-Ins", group: "Internet Plug-Ins"),
                (path: "/Library/QuickLook", group: "QuickLook"),
                (path: "/private/var/db/receipts", group: "Receipts"),
            ])
        }

        var entries: [FsEntryDTO] = []
        var limited: [String] = []

        for (dir, group) in dirs {
            do {
                let names = try fm.contentsOfDirectory(atPath: dir)
                for name in names {
                    let full = (dir as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: full, isDirectory: &isDir)
                    entries.append(FsEntryDTO(path: full, name: name, parentGroup: group, isDir: isDir.boolValue))
                }
            } catch let err as NSError {
                if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError {
                    limited.append(dir)
                }
            }
        }
        return (entries, limited)
    }

    private static func collectDotfileEntries(home: String, includeTopLevelHidden: Bool) -> ([FsEntryDTO], [String]) {
        let fm = FileManager.default
        var entries: [FsEntryDTO] = []
        var limited: [String] = []

        for xdg in ["\(home)/.config", "\(home)/.local/share", "\(home)/.cache", "\(home)/.local/state"] {
            if let names = try? fm.contentsOfDirectory(atPath: xdg) {
                for name in names {
                    let full = (xdg as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: full, isDirectory: &isDir)
                    entries.append(FsEntryDTO(path: full, name: name, parentGroup: "Dotfiles", isDir: isDir.boolValue))
                }
            }
        }
        if includeTopLevelHidden {
            do {
                let names = try fm.contentsOfDirectory(atPath: home)
                for name in names where name.hasPrefix(".") && name != "." && name != ".." {
                    let full = (home as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    fm.fileExists(atPath: full, isDirectory: &isDir)
                    entries.append(FsEntryDTO(path: full, name: name, parentGroup: "Dotfiles", isDir: isDir.boolValue))
                }
            } catch let err as NSError {
                if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError {
                    limited.append(home)
                }
            }
        }
        return (entries, limited)
    }

    private static func expandCaskZapPaths(cask: BrewCaskDTO?, home: String) -> [ExpandedZapPathDTO] {
        guard let cask else { return [] }
        let fm = FileManager.default
        var result: [ExpandedZapPathDTO] = []

        func expand(_ raw: String, rmdirOnly: Bool) {
            let expanded = raw.hasPrefix("~/") ? home + raw.dropFirst(1) : raw
            if expanded.contains("*") {
                let url = URL(fileURLWithPath: expanded)
                let parent = url.deletingLastPathComponent().path
                let pattern = url.lastPathComponent
                guard !parent.contains("*"), let children = try? fm.contentsOfDirectory(atPath: parent) else {
                    return
                }
                for child in children where matchesSimpleGlob(child, pattern: pattern) {
                    let full = (parent as NSString).appendingPathComponent(child)
                    result.append(ExpandedZapPathDTO(path: full, rmdirOnly: rmdirOnly))
                }
            } else if fm.fileExists(atPath: expanded) {
                result.append(ExpandedZapPathDTO(path: expanded, rmdirOnly: rmdirOnly))
            }
        }

        for p in cask.zapTrash { expand(p, rmdirOnly: false) }
        for p in cask.zapDelete { expand(p, rmdirOnly: false) }
        for p in cask.zapRmdir { expand(p, rmdirOnly: true) }
        return result
    }

    private static func matchesSimpleGlob(_ candidate: String, pattern: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*")
        guard let regex = try? NSRegularExpression(pattern: "^\(escaped)$", options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(candidate.startIndex..., in: candidate)
        return regex.firstMatch(in: candidate, range: range) != nil
    }

    private static func collectPkgutilFiles(for app: InstalledAppDTO) async -> [String] {
        guard let cask = app.cask, !cask.pkgutilIds.isEmpty else { return [] }
        let pkgsRes = await ProcessRunner.runAsync("/usr/sbin/pkgutil", arguments: ["--pkgs"])
        guard pkgsRes.succeeded else { return [] }

        let installedPkgs = pkgsRes.stdout.split(separator: "\n").map(String.init)
        var matched: [String] = []
        for pattern in cask.pkgutilIds {
            let p = pattern.lowercased()
            for pkg in installedPkgs {
                let candidate = pkg.lowercased()
                let isMatch = p.hasSuffix("*") ? candidate.hasPrefix(String(p.dropLast())) : candidate == p
                if isMatch {
                    let bomPath = "/private/var/db/receipts/\(pkg).bom"
                    let plistPath = "/private/var/db/receipts/\(pkg).plist"
                    if FileManager.default.fileExists(atPath: bomPath) { matched.append(bomPath) }
                    if FileManager.default.fileExists(atPath: plistPath) { matched.append(plistPath) }
                }
            }
        }
        return matched
    }
}
