import Foundation

/// Metadata descriptor for a searchable item inside the `Settings` sidebar pane.
struct SettingsSearchItem: Identifiable, Sendable {
    let id: String
    let section: SettingsSidebarSection
    let titleKey: String
    let summaryKey: String
    let keywords: [String]
}

/// Centralized catalog of `Settings` items powering cross-section toolbar search.
@MainActor
enum SettingsSearchRegistry {
    static let allItems: [SettingsSearchItem] = [
        // General
        SettingsSearchItem(
            id: "startup.launch_at_login",
            section: .general,
            titleKey: "Launch at Login",
            summaryKey: "Start Maitils automatically when you log in.",
            keywords: ["startup", "boot", "login", "autostart", "general"]
        ),
        SettingsSearchItem(
            id: "startup.keep_dock_icon",
            section: .general,
            titleKey: "Keep Dock Icon When Closed",
            summaryKey: "Closing the window keeps the Maitils icon in the Dock for quick access to Workspace & Dock menus.",
            keywords: ["dock", "close", "background", "icon", "window", "startup"]
        ),
        SettingsSearchItem(
            id: "general.language_channel",
            section: .general,
            titleKey: "Language & Channel",
            summaryKey: "Maitils follows macOS Language & Region and isolates Dev channel configs.",
            keywords: ["language", "locale", "thai", "english", "channel", "dev", "prod"]
        ),

        // Permissions
        SettingsSearchItem(
            id: "permissions.accessibility",
            section: .permissions,
            titleKey: "Accessibility",
            summaryKey: "Required for Super Key, Clipboard auto-paste (⌘V), Layout Typo Fixer, and Menu Action.",
            keywords: ["accessibility", "tcc", "privacy", "permission", "ax", "cgeventtap", "paste"]
        ),
        SettingsSearchItem(
            id: "permissions.quicklook",
            section: .permissions,
            titleKey: "Quick Look Extension",
            summaryKey: "Enable once in System Settings → Login Items & Extensions → Quick Look.",
            keywords: ["quick look", "finder", "preview", "thumbnail", "extension", "permission"]
        ),
        SettingsSearchItem(
            id: "permissions.automation",
            section: .permissions,
            titleKey: "Automation (Apple Events)",
            summaryKey: "Required for Music Spotlight playback control and Automation App Commands.",
            keywords: ["automation", "apple events", "spotify", "sdef", "browser", "permission"]
        ),

        // Plugins & Config
        SettingsSearchItem(
            id: "plugins.directory",
            section: .pluginsAndConfig,
            titleKey: "Plugins directory",
            summaryKey: "Uninstalling removes the bundle from disk while keeping its TOML settings.",
            keywords: ["plugin", "directory", "folder", "bundle", "maitilsplugin"]
        ),
        SettingsSearchItem(
            id: "plugins.catalogs",
            section: .pluginsAndConfig,
            titleKey: "Plugin Catalogs",
            summaryKey: "Manage local or remote SHA-256-verified catalog JSON URLs.",
            keywords: ["catalog", "registry", "store", "url", "update", "plugin"]
        ),
        SettingsSearchItem(
            id: "config.directory",
            section: .pluginsAndConfig,
            titleKey: "Config directory",
            summaryKey: "Each module stores its own TOML file and reloads automatically when edited.",
            keywords: ["config", "toml", "xdg", "reload", "directory", "folder"]
        ),

        // Diagnostics & About
        SettingsSearchItem(
            id: "about.updates",
            section: .diagnosticsAndAbout,
            titleKey: "Software Update",
            summaryKey: "Check GitHub Releases for app updates (SHA-256 verified) or update all installed plugins.",
            keywords: ["update", "upgrade", "release", "homebrew", "brew", "version", "check", "download"]
        ),
        SettingsSearchItem(
            id: "diagnostics.report",
            section: .diagnosticsAndAbout,
            titleKey: "Diagnostics",
            summaryKey: "Copy or export a redacted Markdown report with personal paths and secrets removed.",
            keywords: ["diagnostics", "debug", "report", "export", "copy", "redact", "bug", "crash", "quarantine", "log"]
        ),
        SettingsSearchItem(
            id: "about.version",
            section: .diagnosticsAndAbout,
            titleKey: "About Maitils",
            summaryKey: "Version, platform info, dual MIT OR Apache-2.0 license, and GitHub links.",
            keywords: ["about", "version", "license", "mit", "apache", "github", "release", "macos"]
        ),
        SettingsSearchItem(
            id: "app.quit",
            section: .diagnosticsAndAbout,
            titleKey: "Quit Maitils",
            summaryKey: "Stops all background plugins and exits Maitils.",
            keywords: ["quit", "exit", "terminate", "close"]
        ),
    ]

    /// Returns items matching `query` across localized EN/TH titles, summaries, section labels, and keywords.
    static func matchingItems(for query: String) -> [SettingsSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return allItems }
        return allItems.filter { item in
            let sectionTitle = SettingsSidebarSection.displayTitle(for: item.section).lowercased()
            let title = L10n.tr(item.titleKey).lowercased()
            let summary = L10n.tr(item.summaryKey).lowercased()
            return title.contains(trimmed)
                || item.titleKey.lowercased().contains(trimmed)
                || summary.contains(trimmed)
                || item.summaryKey.lowercased().contains(trimmed)
                || sectionTitle.contains(trimmed)
                || item.keywords.contains(where: { $0.contains(trimmed) })
        }
    }
}

extension SettingsSidebarSection {
    var systemImage: String {
        switch self {
        case .general: return "gearshape.fill"
        case .permissions: return "hand.raised.fill"
        case .pluginsAndConfig: return "shippingbox.fill"
        case .diagnosticsAndAbout: return "stethoscope"
        }
    }

    var tintColorKey: String {
        switch self {
        case .general: return "gray"
        case .permissions: return "blue"
        case .pluginsAndConfig: return "orange"
        case .diagnosticsAndAbout: return "teal"
        }
    }

    var titleKey: String {
        switch self {
        case .general: return "General"
        case .permissions: return "Permissions"
        case .pluginsAndConfig: return "Plugins & Config"
        case .diagnosticsAndAbout: return "Diagnostics & About"
        }
    }

    @MainActor
    static func displayTitle(for section: SettingsSidebarSection) -> String {
        L10n.tr(section.titleKey)
    }
}
