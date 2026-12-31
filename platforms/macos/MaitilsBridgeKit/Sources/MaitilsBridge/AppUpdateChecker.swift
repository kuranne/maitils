import Foundation

/// Parsed metadata describing the latest published Maitils GitHub release.
public struct AppUpdateRelease: Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let releaseNotes: String
    public let htmlURL: URL
    public let archiveAssetName: String
    public let archiveDownloadURL: URL
    public let dmgDownloadURL: URL?
    public let checksumsURL: URL?

    public init(
        version: String,
        tagName: String,
        releaseNotes: String,
        htmlURL: URL,
        archiveAssetName: String,
        archiveDownloadURL: URL,
        dmgDownloadURL: URL? = nil,
        checksumsURL: URL? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.archiveAssetName = archiveAssetName
        self.archiveDownloadURL = archiveDownloadURL
        self.dmgDownloadURL = dmgDownloadURL
        self.checksumsURL = checksumsURL
    }
}

/// Pure, testable helpers for checking GitHub Releases, comparing SemVer, and verifying checksums.
public enum AppUpdateChecker {
    public static let defaultLatestReleaseAPI = URL(string: "https://api.github.com/repos/kuranne/maitils/releases/latest")!

    private static let allowedHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    /// Strips a leading `v`/`V` and any `-prerelease` or `+build` suffix for core numeric SemVer comparison.
    public static func normalizeVersion(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        if let plus = value.firstIndex(of: "+") {
            value = String(value[..<plus])
        }
        if let dash = value.firstIndex(of: "-") {
            value = String(value[..<dash])
        }
        return value
    }

    /// Numerically compares `major.minor.patch` versions (missing segments default to `0`).
    public static func compareSemver(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lParts = normalizeVersion(lhs).split(separator: ".").map { Int($0) ?? 0 }
        let rParts = normalizeVersion(rhs).split(separator: ".").map { Int($0) ?? 0 }
        let count = max(3, max(lParts.count, rParts.count))
        for idx in 0..<count {
            let l = idx < lParts.count ? lParts[idx] : 0
            let r = idx < rParts.count ? rParts[idx] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    /// Returns `true` when `candidate` is strictly newer than `current`.
    public static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        compareSemver(candidate, current) == .orderedDescending
    }

    /// Accepts only HTTPS URLs hosted on official GitHub release domains.
    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedHosts.contains(host) else {
            return false
        }
        return true
    }

    /// Decodes a GitHub `/releases/latest` JSON payload into an `AppUpdateRelease`.
    public static func parseGitHubReleaseJSON(_ data: Data, arch: String = "arm64") -> AppUpdateRelease? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = json["tag_name"] as? String,
              !tagName.isEmpty,
              let htmlStr = json["html_url"] as? String,
              let htmlURL = URL(string: htmlStr),
              isAllowedDownloadURL(htmlURL),
              let assets = json["assets"] as? [[String: Any]] else {
            return nil
        }

        let targetArchive = "Maitils-\(tagName)-macos-\(arch).tar.gz"
        let targetDMG = "Maitils-\(tagName)-macos-\(arch).dmg"

        var archiveURL: URL?
        var dmgURL: URL?
        var checksumsURL: URL?

        for asset in assets {
            guard let name = asset["name"] as? String,
                  let dlStr = asset["browser_download_url"] as? String,
                  let dlURL = URL(string: dlStr) else {
                continue
            }
            if name == targetArchive {
                guard isAllowedDownloadURL(dlURL) else { return nil }
                archiveURL = dlURL
            } else if name == targetDMG, isAllowedDownloadURL(dlURL) {
                dmgURL = dlURL
            } else if name == "SHA256SUMS.txt", isAllowedDownloadURL(dlURL) {
                checksumsURL = dlURL
            }
        }

        guard let archiveDownloadURL = archiveURL else {
            return nil
        }

        let notes = (json["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return AppUpdateRelease(
            version: normalizeVersion(tagName),
            tagName: tagName,
            releaseNotes: notes,
            htmlURL: htmlURL,
            archiveAssetName: targetArchive,
            archiveDownloadURL: archiveDownloadURL,
            dmgDownloadURL: dmgURL,
            checksumsURL: checksumsURL
        )
    }

    /// Extracts and validates the 64-character lowercase SHA-256 hex digest for `filename` from `SHA256SUMS.txt`.
    public static func parseChecksum(forFilename filename: String, from content: String) -> String? {
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let candidateHash = String(parts[0]).lowercased()
            var candidateName = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if candidateName.hasPrefix("*") {
                candidateName.removeFirst()
            }
            guard candidateName == filename,
                  candidateHash.count == 64,
                  candidateHash.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                continue
            }
            return candidateHash
        }
        return nil
    }
}
