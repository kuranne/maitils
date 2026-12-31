import Foundation

/// Top-level mode tab rendered in the dedicated Uninstaller window toolbar.
enum UninstallerTab: String, CaseIterable, Identifiable, Sendable {
    case uninstall
    case orphans

    var id: String { rawValue }
}

/// Wizard step inside the `Uninstall` tab.
enum UninstallerWizardStep: Int, CaseIterable, Identifiable, Sendable {
    case selectApp = 1
    case scanAndReview = 2
    case summary = 3

    var id: Int { rawValue }
}

/// Filter applied to the installed applications list in Step 1.
enum UninstallerAppFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case homebrew
    case manual

    var id: String { rawValue }
}

/// Operation mode executed in Steps 2–3.
enum UninstallerOperationMode: String, Sendable {
    case uninstall
    case resetData
    case orphanCleanup
}

/// Scan depth mirroring Revo Uninstaller tiers.
enum UninstallerScanDepth: String, CaseIterable, Identifiable, Codable, Sendable {
    case safe
    case moderate
    case advanced

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .safe: return L10n.tr("Safe")
        case .moderate: return L10n.tr("Moderate")
        case .advanced: return L10n.tr("Advanced")
        }
    }
}

/// File removal strategy.
enum UninstallerDeleteMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case trash
    case permanent

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .trash: return L10n.tr("Move to Trash")
        case .permanent: return L10n.tr("Permanent Delete")
        }
    }
}

/// Protection status returned by Rust `classify_app`.
enum AppProtectionStatusDTO: String, Codable, Equatable, Sendable {
    case allowed
    case systemApp = "system_app"
    case maitilsSelf = "maitils_self"
    case userProtected = "user_protected"

    var isProtected: Bool { self != .allowed }

    var label: String? {
        switch self {
        case .allowed: return nil
        case .systemApp: return L10n.tr("macOS System App")
        case .maitilsSelf: return L10n.tr("Protected (Maitils)")
        case .userProtected: return L10n.tr("Protected")
        }
    }
}

/// Parsed Homebrew Cask metadata returned by Rust `parse_brew_casks`.
struct BrewCaskDTO: Codable, Equatable, Sendable {
    let token: String
    let tap: String
    let installedVersion: String
    let names: [String]
    let appTargets: [String]
    let quitIds: [String]
    let pkgutilIds: [String]
    let launchctlIds: [String]
    let zapTrash: [String]
    let zapRmdir: [String]
    let zapDelete: [String]
    let hasZapScript: Bool

    enum CodingKeys: String, CodingKey {
        case token, tap, names
        case installedVersion = "installed_version"
        case appTargets = "app_targets"
        case quitIds = "quit_ids"
        case pkgutilIds = "pkgutil_ids"
        case launchctlIds = "launchctl_ids"
        case zapTrash = "zap_trash"
        case zapRmdir = "zap_rmdir"
        case zapDelete = "zap_delete"
        case hasZapScript = "has_zap_script"
    }
}

/// Installed `.app` bundle displayed in Step 1.
struct InstalledAppDTO: Identifiable, Equatable, Sendable {
    let path: String
    let name: String
    let bundleID: String
    let version: String
    let executableName: String
    var sizeBytes: UInt64?
    let cask: BrewCaskDTO?
    let protection: AppProtectionStatusDTO

    var id: String { path }
    var isHomebrewManaged: Bool { cask != nil }
    var isProtected: Bool { protection.isProtected }
}

/// Confidence score returned by Rust residual matcher.
enum ResidualConfidenceDTO: String, Codable, Equatable, Sendable {
    case high
    case medium
    case fuzzy

    var displayLabel: String {
        switch self {
        case .high: return L10n.tr("High")
        case .medium: return L10n.tr("Medium")
        case .fuzzy: return L10n.tr("Fuzzy")
        }
    }
}

/// Display category matching Rust `ResidualCategory`.
enum ResidualCategoryDTO: String, Codable, Equatable, CaseIterable, Sendable {
    case appBundle = "app_bundle"
    case brewZap = "brew_zap"
    case preferences
    case appSupport = "app_support"
    case caches
    case containers
    case launchServices = "launch_services"
    case pkgReceipts = "pkg_receipts"
    case dotfiles
    case other

    var displayName: String {
        switch self {
        case .appBundle: return L10n.tr("Application Bundle")
        case .brewZap: return L10n.tr("Homebrew Cask zap")
        case .preferences: return L10n.tr("Preferences")
        case .appSupport: return L10n.tr("Application Support")
        case .caches: return L10n.tr("Caches & State")
        case .containers: return L10n.tr("Containers & Scripts")
        case .launchServices: return L10n.tr("LaunchAgents & Daemons")
        case .pkgReceipts: return L10n.tr("Installer Receipts")
        case .dotfiles: return L10n.tr("Dotfiles & Config")
        case .other: return L10n.tr("Other")
        }
    }
}

/// Shallow filesystem entry forwarded to Rust matchers.
struct FsEntryDTO: Codable, Equatable, Sendable {
    let path: String
    let name: String
    let parentGroup: String
    let isDir: Bool

    enum CodingKeys: String, CodingKey {
        case path, name
        case parentGroup = "parent_group"
        case isDir = "is_dir"
    }
}

/// Expanded Homebrew Cask `zap` target path forwarded to Rust.
struct ExpandedZapPathDTO: Codable, Equatable, Sendable {
    let path: String
    let rmdirOnly: Bool

    enum CodingKeys: String, CodingKey {
        case path
        case rmdirOnly = "rmdir_only"
    }
}

/// Matched residual returned by Rust `match_residuals` and enriched with disk sizes by Swift.
struct ResidualItemDTO: Identifiable, Codable, Equatable, Sendable {
    let path: String
    let category: ResidualCategoryDTO
    let confidence: ResidualConfidenceDTO
    let preselected: Bool
    var requiresAdmin: Bool
    let rmdirOnly: Bool
    let source: String
    var sizeBytes: UInt64 = 0
    var isSelected: Bool = false

    var id: String { path }

    enum CodingKeys: String, CodingKey {
        case path, category, confidence, preselected, source
        case requiresAdmin = "requires_admin"
        case rmdirOnly = "rmdir_only"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decode(String.self, forKey: .path)
        self.category = try c.decode(ResidualCategoryDTO.self, forKey: .category)
        self.confidence = try c.decode(ResidualConfidenceDTO.self, forKey: .confidence)
        self.preselected = try c.decode(Bool.self, forKey: .preselected)
        self.requiresAdmin = try c.decode(Bool.self, forKey: .requiresAdmin)
        self.rmdirOnly = try c.decode(Bool.self, forKey: .rmdirOnly)
        self.source = try c.decode(String.self, forKey: .source)
        self.sizeBytes = 0
        self.isSelected = self.preselected
    }
}

/// Grouped orphan leftovers belonging to one likely-removed app.
struct OrphanGroupDTO: Identifiable, Codable, Equatable, Sendable {
    let key: String
    let displayName: String
    let confidence: ResidualConfidenceDTO
    var items: [ResidualItemDTO]

    var id: String { key }

    var totalBytes: UInt64 {
        items.reduce(0) { $0 &+ $1.sizeBytes }
    }

    enum CodingKeys: String, CodingKey {
        case key, confidence, items
        case displayName = "display_name"
    }
}

/// Validation request item sent to Rust `validate_targets`.
struct DeletionTargetRequestDTO: Codable, Sendable {
    let path: String
    let rmdirOnly: Bool

    enum CodingKeys: String, CodingKey {
        case path
        case rmdirOnly = "rmdir_only"
    }
}

/// Validation response returned by Rust `validate_targets`.
struct ValidatedTargetDTO: Codable, Equatable, Sendable {
    let path: String
    let allowed: Bool
    let requiresAdmin: Bool
    let rmdirOnly: Bool
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case path, allowed, reason
        case requiresAdmin = "requires_admin"
        case rmdirOnly = "rmdir_only"
    }
}

/// Status of an individual executed removal action.
enum ExecutionStatusDTO: String, Codable, Equatable, Sendable {
    case removed
    case skipped
    case failed
}

/// Individual execution record sent to Rust `format_report`.
struct ExecutionItemOutcomeDTO: Identifiable, Codable, Equatable, Sendable {
    let path: String
    let status: ExecutionStatusDTO
    let sizeBytes: UInt64
    let note: String?

    var id: String { "\(path):\(status.rawValue)" }

    enum CodingKeys: String, CodingKey {
        case path, status, note
        case sizeBytes = "size_bytes"
    }
}

/// Generated Markdown + JSON report returned by Rust `format_report`.
struct ReportOutputDTO: Codable, Equatable, Sendable {
    let markdown: String
    let json: String
    let totalReclaimedBytes: UInt64
    let formattedReclaimed: String
    let removedCount: Int
    let skippedCount: Int
    let failedCount: Int

    enum CodingKeys: String, CodingKey {
        case markdown, json
        case totalReclaimedBytes = "total_reclaimed_bytes"
        case formattedReclaimed = "formatted_reclaimed"
        case removedCount = "removed_count"
        case skippedCount = "skipped_count"
        case failedCount = "failed_count"
    }
}

/// Result of a completed residual scan (with optional TCC permission notice).
struct ResidualScanResult: Sendable {
    let items: [ResidualItemDTO]
    let permissionLimitedPaths: [String]
}

/// Result of a completed orphan scan.
struct OrphanScanResult: Sendable {
    let groups: [OrphanGroupDTO]
    let permissionLimitedPaths: [String]
}

/// Formats bytes concisely using macOS `ByteCountFormatter`.
func formatUninstallerBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
    return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
}
