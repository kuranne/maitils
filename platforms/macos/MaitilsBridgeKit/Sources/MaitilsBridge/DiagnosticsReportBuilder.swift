import Foundation

/// Privacy redactor scrubbing personal paths, usernames, query tokens, and common secret formats.
public enum MaitilsDiagnosticsRedactor {
    private static let officialRepoPrefix = "https://github.com/kuranne/maitils"

    /// Redacts personal filesystem paths, usernames, query strings on non-official URLs, and bearer/API tokens.
    public static func redact(
        _ input: String,
        homeDirectory: String = NSHomeDirectory(),
        username: String = NSUserName()
    ) -> String {
        guard !input.isEmpty else { return input }
        var output = input

        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        if !normalizedHome.isEmpty {
            output = output.replacingOccurrences(of: normalizedHome, with: "~")
        }

        if !username.isEmpty {
            let userPath = "/Users/\(username)"
            output = output.replacingOccurrences(of: userPath, with: "~")
        }

        // Scrub query/fragment components on non-official URLs while keeping official repo links intact.
        output = redactURLs(in: output)

        // Mask bearer tokens and common secret patterns.
        let patterns: [(String, String)] = [
            (#"(?i)\bBearer\s+[A-Za-z0-9\-._~+/]+=*"#, "Bearer <redacted>"),
            (#"\b(?:sk|ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{8,}\b"#, "<redacted>"),
            (#"\bsk-[A-Za-z0-9\-]{12,}\b"#, "<redacted>"),
            (#"(?i)\b(token|api[_-]?key|secret|password|auth)=[^\s&;\"']+"#, "$1=<redacted>"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: replacement)
            }
        }

        return output
    }

    private static func redactURLs(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s)\]>\"']+"#) else {
            return text
        }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let urlString = String(result[range])
            if urlString.hasPrefix(officialRepoPrefix) {
                continue
            }
            guard let qIdx = urlString.firstIndex(where: { $0 == "?" || $0 == "#" }) else {
                continue
            }
            let marker = urlString[qIdx] == "?" ? "?<redacted>" : "#<redacted>"
            result.replaceSubrange(range, with: String(urlString[..<qIdx]) + marker)
        }
        return result
    }
}

/// Plugin summary line included in a redacted diagnostics report.
public struct MaitilsDiagnosticsPluginEntry: Sendable, Equatable {
    public let id: String
    public let version: String
    public let enabled: Bool
    public let abiVersion: UInt32

    public init(id: String, version: String, enabled: Bool, abiVersion: UInt32) {
        self.id = id
        self.version = version
        self.enabled = enabled
        self.abiVersion = abiVersion
    }
}

/// Snapshot input fed into `MaitilsDiagnosticsReport.build(_:)`.
public struct MaitilsDiagnosticsInput: Sendable {
    public let appVersion: String
    public let buildNumber: String
    public let channel: String
    public let macOSVersion: String
    public let architecture: String
    public let accessibilityGranted: Bool
    public let configDir: String
    public let pluginsDir: String
    public let registryURLs: [String]
    public let installedPlugins: [MaitilsDiagnosticsPluginEntry]
    public let loadErrors: [String: String]
    public let quarantinedIDs: [String]

    public init(
        appVersion: String,
        buildNumber: String,
        channel: String,
        macOSVersion: String,
        architecture: String,
        accessibilityGranted: Bool,
        configDir: String,
        pluginsDir: String,
        registryURLs: [String],
        installedPlugins: [MaitilsDiagnosticsPluginEntry],
        loadErrors: [String: String],
        quarantinedIDs: [String]
    ) {
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.channel = channel
        self.macOSVersion = macOSVersion
        self.architecture = architecture
        self.accessibilityGranted = accessibilityGranted
        self.configDir = configDir
        self.pluginsDir = pluginsDir
        self.registryURLs = registryURLs
        self.installedPlugins = installedPlugins
        self.loadErrors = loadErrors
        self.quarantinedIDs = quarantinedIDs
    }
}

/// Generates a GitHub-ready Markdown diagnostics report with personal data scrubbed automatically.
public enum MaitilsDiagnosticsReport {
    /// Builds a redacted Markdown diagnostics report ready to copy or export for bug reports.
    public static func build(
        _ input: MaitilsDiagnosticsInput,
        homeDirectory: String = NSHomeDirectory(),
        username: String = NSUserName()
    ) -> String {
        func r(_ value: String) -> String {
            MaitilsDiagnosticsRedactor.redact(value, homeDirectory: homeDirectory, username: username)
        }

        var lines: [String] = []
        lines.append("## Maitils Diagnostics Report")
        lines.append("")
        lines.append("- **Maitils**: `\(input.appVersion)` (build `\(input.buildNumber)`, channel `\(input.channel)`)")
        lines.append("- **macOS**: `\(input.macOSVersion)` (`\(input.architecture)`)")
        lines.append("- **Accessibility**: \(input.accessibilityGranted ? "Granted" : "Not Granted")")
        lines.append("- **Config Directory**: `\(r(input.configDir))`")
        lines.append("- **Plugins Directory**: `\(r(input.pluginsDir))`")
        lines.append("")

        lines.append("### Plugin Catalogs (\(input.registryURLs.count))")
        if input.registryURLs.isEmpty {
            lines.append("- _None configured_")
        } else {
            for url in input.registryURLs {
                lines.append("- `\(r(url))`")
            }
        }
        lines.append("")

        lines.append("### Installed Plugins (\(input.installedPlugins.count))")
        if input.installedPlugins.isEmpty {
            lines.append("- _No plugins installed_")
        } else {
            lines.append("| Plugin | Version | ABI | State |")
            lines.append("| --- | :---: | :---: | :---: |")
            for plugin in input.installedPlugins.sorted(by: { $0.id < $1.id }) {
                let state = plugin.enabled ? "Enabled" : "Disabled"
                lines.append("| `\(plugin.id)` | `\(plugin.version)` | `v\(plugin.abiVersion)` | \(state) |")
            }
        }
        lines.append("")

        if !input.quarantinedIDs.isEmpty {
            lines.append("### Quarantined Plugins")
            for id in input.quarantinedIDs.sorted() {
                lines.append("- `\(id)`")
            }
            lines.append("")
        }

        if !input.loadErrors.isEmpty {
            lines.append("### Load Errors")
            for id in input.loadErrors.keys.sorted() {
                let err = r(input.loadErrors[id] ?? "")
                lines.append("- `\(id)`: \(err)")
            }
            lines.append("")
        }

        lines.append("_Generated locally by Maitils with personal paths and secrets redacted._")
        return lines.joined(separator: "\n")
    }
}
