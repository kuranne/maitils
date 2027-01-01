import Foundation

/// Pure security validation helpers shared across `MaitilsApp` and `MaitilsBridgeTests`.
public enum MaitilsSecurityValidators {
    /// Strict allowlist for AppleScript identifiers extracted from `.sdef` XML (`MAC-06`).
    /// Accepts `^[A-Za-z][A-Za-z0-9 _-]{0,63}$` and rejects quotes, backslashes, newlines,
    /// semicolons, parens, braces, and control characters.
    public static func isSafeAppleScriptIdentifier(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 64 else { return false }
        let scalars = Array(raw.unicodeScalars)
        guard let first = scalars.first,
              (first.value >= 0x41 && first.value <= 0x5A)
                  || (first.value >= 0x61 && first.value <= 0x7A) else {
            return false
        }
        return scalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x20 // space
                || v == 0x5F // underscore
                || v == 0x2D // hyphen
        }
    }

    /// Rejects empty strings, traversal (`..`), path separators (`/`, `\`), leading `-`,
    /// and control characters for single-filename plugin library references (`MAC-03`).
    public static func isSafeSingleFilename(_ raw: String) -> Bool {
        guard !raw.isEmpty,
              !raw.hasPrefix("-"),
              !raw.contains(".."),
              !raw.contains("/"),
              !raw.contains("\\") else {
            return false
        }
        return !raw.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Resolves `libraryName` inside `<bundlePath>/Contents/MacOS/` or `<bundlePath>/`
    /// and verifies canonical symlink containment strictly within `bundlePath` (`MAC-03`).
    public static func resolveCanonicalBundleLibrary(
        bundlePath: String,
        libraryName: String
    ) -> String? {
        let trimmed = libraryName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeSingleFilename(trimmed) else { return nil }
        let baseURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        let candidates = [
            baseURL.appendingPathComponent("Contents/MacOS").appendingPathComponent(trimmed),
            baseURL.appendingPathComponent(trimmed),
        ]
        for candidate in candidates {
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            if resolved.path.hasPrefix(basePrefix) {
                return resolved.path
            }
        }
        return nil
    }

    /// Returns `true` only for `http://` and `https://` URLs allowed from external `maitils://` triggers (`MAC-04`).
    public static func isAllowedExternalWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Strict slug allowlist (`^[a-z0-9][a-z0-9_-]{0,63}$`) for workspace & Dock profile IDs (`MAC-05`).
    public static func isValidProfileSlug(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 64 else { return false }
        let scalars = Array(raw.unicodeScalars)
        guard let first = scalars.first,
              (first.value >= 0x30 && first.value <= 0x39)
                  || (first.value >= 0x61 && first.value <= 0x7A) else {
            return false
        }
        return scalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D // hyphen
                || v == 0x5F // underscore
        }
    }

    /// Builds `<baseDir>/<id>.<ext>` only when `id` passes `isValidProfileSlug` and stays strictly inside `baseDir` (`MAC-05`).
    public static func safeChildFileURL(baseDir: URL, id: String, ext: String) -> URL? {
        guard isValidProfileSlug(id), isSafeSingleFilename(ext) else { return nil }
        let base = baseDir.standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        let candidate = base.appendingPathComponent("\(id).\(ext)").standardizedFileURL
        guard candidate.path.hasPrefix(basePrefix) else { return nil }
        return candidate
    }

    /// Validates `bsdtar -tvzf` listing output before extracting an update archive (`MAC-01`).
    /// Accepts only regular files (`-`) and directories (`d`), caps entry count, and blocks traversal.
    public static func validateTarListing(_ listing: String, maxEntries: Int = 2048) -> Bool {
        let lines = listing.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        guard !lines.isEmpty, lines.count <= maxEntries else { return false }
        for line in lines {
            guard let modeChar = line.first, modeChar == "-" || modeChar == "d" else {
                return false
            }
            // macOS bsdtar -tvzf emits 8 metadata columns before the entry path:
            // perms links owner group size month day time_or_year path...
            var idx = line.startIndex
            var columns = 0
            while columns < 8 && idx < line.endIndex {
                while idx < line.endIndex && line[idx].isWhitespace {
                    idx = line.index(after: idx)
                }
                while idx < line.endIndex && !line[idx].isWhitespace {
                    idx = line.index(after: idx)
                }
                columns += 1
            }
            while idx < line.endIndex && line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            let entryPath = String(line[idx...])
            guard columns == 8, !entryPath.isEmpty, !entryPath.hasPrefix("/") else {
                return false
            }
            if entryPath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                return false
            }
            let parts = entryPath.split(separator: "/", omittingEmptySubsequences: true)
            if parts.contains("..") {
                return false
            }
        }
        return true
    }

    /// Parses a 10-character alphanumeric Apple Developer Team ID from `codesign -dvv` stderr (`MAC-01`).
    public static func extractTeamIdentifier(fromCodesignOutput output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("TeamIdentifier=") else { continue }
            let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespaces)
            guard value.count == 10,
                  value.unicodeScalars.allSatisfy({ s in
                      let v = s.value
                      return (v >= 0x30 && v <= 0x39)
                          || (v >= 0x41 && v <= 0x5A)
                          || (v >= 0x61 && v <= 0x7A)
                  }) else {
                return nil
            }
            return value
        }
        return nil
    }

    /// Walks an already-extracted update directory on disk without following symlinks (`MAC-01`).
    /// Rejects symlinks, hardlinked files (`linkCount > 1`), special files, excessive entry counts,
    /// and any entry whose canonical path escapes `extractDir`.
    public static func validateExtractedAppTree(at extractDir: URL, maxEntries: Int = 2048) -> Bool {
        let fm = FileManager.default
        let baseURL = extractDir.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .linkCountKey]
        guard let enumerator = fm.enumerator(
            at: baseURL,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in false }
        ) else {
            return false
        }
        var count = 0
        for case let itemURL as URL in enumerator {
            count += 1
            if count > maxEntries {
                return false
            }
            guard let values = try? itemURL.resourceValues(forKeys: Set(keys)) else {
                return false
            }
            if values.isSymbolicLink == true {
                return false
            }
            let isFile = values.isRegularFile == true
            let isDir = values.isDirectory == true
            guard isFile || isDir else {
                return false
            }
            if isFile, let links = values.linkCount, links > 1 {
                return false
            }
            let resolved = itemURL.resolvingSymlinksInPath().standardizedFileURL
            if !resolved.path.hasPrefix(basePrefix) {
                return false
            }
        }
        return count > 0
    }
}
