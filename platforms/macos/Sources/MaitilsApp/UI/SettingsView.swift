import AppKit
import ApplicationServices
import MaitilsBridge
import SwiftUI
import UniformTypeIdentifiers

/// Apple System Settings-style split `Settings` pane with 4 sidebar tabs and cross-section search.
struct SettingsView: View {
    let appModel: AppModel
    let plugins: PluginHostManager
    let router: SettingsRouter

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredSection: SettingsSidebarSection?
    @State private var copiedDiagnostics: Bool = false
    @State private var exportNotice: String?

    private var trimmedSearch: String {
        router.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedSearch.isEmpty
    }

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return isDevChannel ? "\(short)-dev (\(build))" : "\(short) (\(build))"
    }

    private var isDevChannel: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
    }

    private var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    private var architectureString: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private var macOSVersionString: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    private func t(_ key: String) -> String {
        L10n.tr(key)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailPane
        }
        .background(SettingsCanvasBackground().ignoresSafeArea())
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(SettingsSidebarSection.allCases) { section in
                    sidebarRow(for: section)
                }
            }
            .padding(10)
        }
        .frame(width: 204)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .background(
            colorScheme == .dark
                ? Color.white.opacity(0.03)
                : Color.black.opacity(0.025)
        )
    }

    private func sidebarRow(for section: SettingsSidebarSection) -> some View {
        let isSelected = !isSearching && router.selectedSettingsSection == section
        let isHovered = !isSelected && hoveredSection == section

        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                if isSearching {
                    router.searchText = ""
                }
                router.selectSettingsSection(section)
            }
        } label: {
            HStack(spacing: 9) {
                SettingsIconBadge(
                    systemImage: section.systemImage,
                    tint: settingsTintColor(for: section.tintColorKey),
                    size: 22,
                    isSelected: isSelected
                )
                Text(t(section.titleKey))
                    .font(.body.weight(isSelected ? .bold : .regular))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor
                            : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredSection = section
            } else if hoveredSection == section {
                hoveredSection = nil
            }
        }
    }

    // MARK: - Detail Pane

    private var detailPane: some View {
        Form {
            if isSearching {
                searchResultsContent
            } else {
                sectionHeader(for: router.selectedSettingsSection)
                switch router.selectedSettingsSection {
                case .general:
                    startupSection
                    languageAndChannelSection
                case .permissions:
                    permissionsSection
                case .pluginsAndConfig:
                    pluginsSection
                    configurationSection
                case .diagnosticsAndAbout:
                    updatesSection
                    diagnosticsSection
                    aboutSection
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background(SettingsCanvasBackground())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionHeader(for section: SettingsSidebarSection) -> some View {
        Section {
            HStack(spacing: 12) {
                SettingsIconBadge(
                    systemImage: section.systemImage,
                    tint: settingsTintColor(for: section.tintColorKey),
                    size: 28
                )
                Text(t(section.titleKey))
                    .font(.headline)
                Spacer()
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var searchResultsContent: some View {
        let matches = SettingsSearchRegistry.matchingItems(for: trimmedSearch)
        if matches.isEmpty {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text(t("No matching settings"))
                        .font(.headline)
                    Text(t("Try a different keyword or search for plugins in Store."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button(t("Search in Store")) {
                            router.navigateKeepingSearch(to: .store)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button(t("Clear Search")) {
                            router.clearSearch()
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            }
        } else {
            let matchingSections = SettingsSidebarSection.allCases.filter { section in
                matches.contains(where: { $0.section == section })
            }
            ForEach(matchingSections) { section in
                Section {
                    switch section {
                    case .general:
                        if matches.contains(where: { $0.id.hasPrefix("startup.") }) {
                            launchAtLoginRow
                            keepDockIconRow
                        }
                        if matches.contains(where: { $0.id == "general.language_channel" }) {
                            languageRow
                            channelRow
                        }
                    case .permissions:
                        if matches.contains(where: { $0.id == "permissions.accessibility" }) {
                            accessibilityRow
                        }
                        if matches.contains(where: { $0.id == "permissions.quicklook" }) {
                            quickLookPermissionRow
                        }
                        if matches.contains(where: { $0.id == "permissions.automation" }) {
                            automationPermissionRow
                        }
                    case .pluginsAndConfig:
                        if matches.contains(where: { $0.id == "plugins.directory" }) {
                            pluginsDirectoryRow
                        }
                        if matches.contains(where: { $0.id == "plugins.catalogs" }) {
                            pluginCatalogsRow
                        }
                        if matches.contains(where: { $0.id == "config.directory" }) {
                            configDirectoryRow
                        }
                    case .diagnosticsAndAbout:
                        if matches.contains(where: { $0.id == "about.updates" }) {
                            updatesRows
                        }
                        if matches.contains(where: { $0.id == "diagnostics.report" }) {
                            diagnosticsActionsRow
                        }
                        if matches.contains(where: { $0.id == "about.version" }) {
                            versionRow
                            platformRow
                            licenseRow
                        }
                        if matches.contains(where: { $0.id == "app.quit" }) {
                            quitRow
                        }
                    }
                } header: {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            router.searchText = ""
                            router.selectSettingsSection(section)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            SettingsIconBadge(
                                systemImage: section.systemImage,
                                tint: settingsTintColor(for: section.tintColorKey),
                                size: 16
                            )
                            Text(t(section.titleKey))
                                .textCase(nil)
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - General

    private var startupSection: some View {
        Section(t("Startup")) {
            launchAtLoginRow
            keepDockIconRow

            if let error = appModel.launchAtLoginError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var launchAtLoginRow: some View {
        Toggle(
            t("Launch at Login"),
            isOn: Binding(
                get: { appModel.launchAtLogin },
                set: { appModel.setLaunchAtLogin($0) }
            )
        )
    }

    private var keepDockIconRow: some View {
        Toggle(
            isOn: Binding(
                get: { appModel.keepDockIconWhenClosed },
                set: { appModel.setKeepDockIconWhenClosed($0) }
            )
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("Keep Dock Icon When Closed"))
                SettingsInlineDescription(
                    text: appModel.keepDockIconWhenClosed
                        ? t("Closing the window keeps the Maitils icon in the Dock so you can right-click it anytime for Workspace & Dock menus while still releasing window memory.")
                        : t("Closing the window hides Maitils from the Dock while keeping it running in the background. Reopen Maitils from Spotlight or Applications, or press ⌘Q to quit.")
                )
            }
        }
    }

    private var generalColumnLabels: [Text] {
        [Text(t("Language")), Text(t("Channel"))]
    }

    private var languageAndChannelSection: some View {
        Section(t("Language & Channel")) {
            languageRow
            channelRow
        }
    }

    private var languageRow: some View {
        HStack {
            SettingsColumnLabel(Text(t("Language")), column: generalColumnLabels)
            Spacer()
            Text(AppLocale.effectiveLanguageCode() == "th" ? "ไทย (th)" : "English (en)")
                .foregroundStyle(.secondary)
        }
    }

    private var channelRow: some View {
        HStack {
            SettingsColumnLabel(Text(t("Channel")), column: generalColumnLabels)
            Spacer()
            Text(isDevChannel ? t("Development") : t("Production"))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Permissions

    private var permissionsSection: some View {
        Section {
            accessibilityRow
            quickLookPermissionRow
            automationPermissionRow
            HStack {
                Spacer()
                Button(t("Refresh Status")) {
                    plugins.refreshPermissions()
                }
                .controlSize(.small)
            }
        } header: {
            Text(t("Permissions")).textCase(nil)
        } footer: {
            SettingsInlineDescription(
                text: t("Maitils requests zero permissions out of the box. You only grant permissions required by the plugins you enable.")
            )
        }
    }

    private var accessibilityRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("Accessibility"))
                SettingsInlineDescription(
                    text: t("Required for Super Key, Clipboard auto-paste (⌘V), Layout Typo Fixer, and Menu Action.")
                )
            }
            Spacer(minLength: 8)
            if hasAccessibility {
                SettingsStatusText(text: t("Granted"))
            } else {
                HStack(spacing: 6) {
                    SettingsStatusText(text: t("Required"), isWarning: true)
                    Button(t("Grant…")) {
                        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                        _ = AXIsProcessTrustedWithOptions(options)
                        plugins.refreshPermissions()
                    }
                    .controlSize(.small)
                    Button(t("Open Settings")) {
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var quickLookPermissionRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("Quick Look Extension"))
                SettingsInlineDescription(
                    text: t("Enable once in System Settings → Login Items & Extensions → Quick Look.")
                )
            }
            Spacer(minLength: 8)
            Button(t("Open Login Items & Extensions")) {
                openSystemSettings("x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
            }
            .controlSize(.small)
        }
    }

    private var automationPermissionRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("Automation (Apple Events)"))
                SettingsInlineDescription(
                    text: t("Required for Music Spotlight playback control and Automation App Commands.")
                )
            }
            Spacer(minLength: 8)
            Button(t("Open Automation Settings")) {
                openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
            }
            .controlSize(.small)
        }
    }

    // MARK: - Plugins & Config

    private var pluginsSection: some View {
        Section(t("Plugins")) {
            pluginsDirectoryRow
            pluginCatalogsRow
        }
    }

    private var pluginsDirectoryRow: some View {
        SettingsCompactDetailRows(
            title: t("Plugins directory"),
            value: plugins.pluginsDir,
            caption: String(
                format: t("%d installed. Uninstalling removes the bundle from disk while keeping its TOML settings."),
                plugins.installedInfo.count
            ),
            secondaryButtonTitle: t("Refresh"),
            onSecondaryAction: {
                Task { await plugins.refreshCatalog() }
            },
            primaryButtonTitle: t("Open…"),
            onPrimaryAction: { plugins.openPluginsDirectory() }
        )
    }

    private var pluginCatalogsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("Plugin Catalogs"))
                .font(.subheadline)
            SettingsEditableListBox(
                items: plugins.registryURLs,
                emptyPlaceholder: t("No catalogs configured"),
                iconName: "shippingbox",
                addPrompt: "https://example.com/catalog.json",
                asciiOnly: true,
                onAdd: { plugins.addRegistryURL($0) },
                onEdit: { old, new in plugins.updateRegistryURL(oldURL: old, newURL: new) },
                onMove: { from, to in plugins.moveRegistryURL(fromIndex: from, toIndex: to) },
                onRemove: { plugins.removeRegistryURL($0) }
            )
        }
        .padding(.top, 4)
    }

    private var configurationSection: some View {
        Section(t("Configuration")) {
            configDirectoryRow
            if let error = appModel.lastConfigError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var configDirectoryRow: some View {
        SettingsCompactDetailRows(
            title: t("Config directory"),
            value: appModel.configDir,
            caption: t("Each module stores its own TOML file and reloads automatically when edited."),
            secondaryButtonTitle: t("Reload"),
            onSecondaryAction: { appModel.reloadAllConfigs() },
            primaryButtonTitle: t("Open…"),
            onPrimaryAction: { appModel.openConfigDirectory() }
        )
    }

    // MARK: - Diagnostics & About

    private var aboutColumnLabels: [Text] {
        [Text(t("Version")), Text(t("macOS")), Text(t("Dual License"))]
    }

    private var updatesSection: some View {
        Section {
            updatesRows
        } header: {
            Text(t("Software Update")).textCase(nil)
        } footer: {
            SettingsInlineDescription(
                text: t("Installed via Homebrew? Run: brew upgrade --cask --no-quarantine maitils")
            )
        }
    }

    @ViewBuilder
    private var updatesRows: some View {
        let updater = appModel.updater
        let updatableCount = plugins.updatableEntries().count

        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(updaterStatusTitle(for: updater))
                    .font(.body)
                if case .failed(let message) = updater.state {
                    SettingsStatusText(text: message, isWarning: true)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(updaterStatusSubtitle(for: updater))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if updater.isBusy {
                ProgressView()
                    .controlSize(.small)
            } else if case .available(let release) = updater.state {
                Button(t("Open Release")) {
                    updater.openReleasePage(release)
                }
                .controlSize(.small)
                if updater.canSelfInstall {
                    Button(t("Download & Install")) {
                        Task {
                            await updater.downloadAndInstall(release) {
                                appModel.shutdown()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button(t("Download DMG")) {
                        updater.openDMGOrRelease(release)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else {
                Button(t("Check for Updates")) {
                    Task { await updater.checkForUpdates() }
                }
                .controlSize(.small)
            }
        }

        if case .available(let release) = updater.state, !release.releaseNotes.isEmpty {
            Text(release.releaseNotes)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(6)
                .textSelection(.enabled)
        }

        if updatableCount > 0 {
            HStack(spacing: 8) {
                Text(String(format: t("%d plugin update(s) available"), updatableCount))
                    .font(.callout)
                Spacer()
                if plugins.isUpdatingAll {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(t("Update All Plugins")) {
                        Task { await plugins.updateAllPlugins() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }

    private func updaterStatusTitle(for updater: AppUpdater) -> String {
        switch updater.state {
        case .idle:
            return "Maitils v\(updater.currentVersion)"
        case .checking:
            return t("Checking for updates…")
        case .upToDate:
            return t("Maitils is up to date")
        case .available(let release):
            return String(format: t("Maitils v%@ is available"), release.version)
        case .downloading(let release):
            return String(format: t("Downloading v%@…"), release.version)
        case .installing(let release):
            return String(format: t("Installing v%@…"), release.version)
        case .failed:
            return t("Update check failed")
        }
    }

    private func updaterStatusSubtitle(for updater: AppUpdater) -> String {
        switch updater.state {
        case .idle:
            return t("Check GitHub Releases on demand (SHA-256 verified).")
        case .checking:
            return t("Contacting GitHub Releases…")
        case .upToDate(let date):
            let formatted = date.formatted(date: .omitted, time: .shortened)
            return "v\(updater.currentVersion) · \(t("Last checked")) \(formatted)"
        case .available(let release):
            return updater.canSelfInstall
                ? "v\(updater.currentVersion) → v\(release.version)"
                : t("In-place updates apply to installed release builds only.")
        case .downloading:
            return t("Verifying SHA-256 checksum…")
        case .installing:
            return t("Replacing app bundle and relaunching…")
        case .failed:
            return ""
        }
    }

    private var diagnosticsSection: some View {
        Section(t("Diagnostics")) {
            HStack {
                Text(t("Installed Plugins"))
                Spacer()
                Text("\(plugins.installedInfo.count) · ABI v\(MaitilsPluginABI.currentVersion)")
                    .foregroundStyle(.secondary)
            }

            if !plugins.quarantinedPlugins.isEmpty {
                HStack {
                    Text(t("Quarantined Plugins"))
                    Spacer()
                    SettingsStatusText(
                        text: "\(plugins.quarantinedPlugins.count)",
                        isWarning: true
                    )
                }
            }

            diagnosticsActionsRow

            if let exportNotice {
                Text(exportNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var diagnosticsActionsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(copiedDiagnostics ? t("Copied") : t("Copy Redacted Report")) {
                    let report = buildDiagnosticsMarkdown()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                    copiedDiagnostics = true
                    exportNotice = nil
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedDiagnostics = false
                    }
                }
                .controlSize(.small)

                Button(t("Export Diagnostics…")) {
                    exportDiagnosticsReport()
                }
                .controlSize(.small)
                Spacer()
            }
            SettingsInlineDescription(
                text: t("Copy or export a redacted Markdown report with personal paths and secrets removed.")
            )
        }
        .padding(.vertical, 2)
    }

    private var aboutSection: some View {
        Section(t("About Maitils")) {
            versionRow
            platformRow
            licenseRow

            HStack(spacing: 12) {
                Link("GitHub", destination: URL(string: "https://github.com/kuranne/maitils")!)
                Link(t("Releases"), destination: URL(string: "https://github.com/kuranne/maitils/releases")!)
                Link(t("Report Issue"), destination: URL(string: "https://github.com/kuranne/maitils/issues/new/choose")!)
                Spacer()
            }
            .font(.callout)

            quitRow
        }
    }

    private var versionRow: some View {
        HStack {
            SettingsColumnLabel(Text(t("Version")), column: aboutColumnLabels)
            Spacer()
            Text(versionString)
                .foregroundStyle(.secondary)
        }
    }

    private var platformRow: some View {
        HStack {
            SettingsColumnLabel(Text(t("macOS")), column: aboutColumnLabels)
            Spacer()
            Text("\(macOSVersionString) (\(architectureString))")
                .foregroundStyle(.secondary)
        }
    }

    private var licenseRow: some View {
        HStack {
            SettingsColumnLabel(Text(t("Dual License")), column: aboutColumnLabels)
            Spacer()
            Text("MIT OR Apache-2.0")
                .foregroundStyle(.secondary)
        }
    }

    private var quitRow: some View {
        HStack {
            Spacer()
            Button(t("Quit Maitils")) {
                appModel.shutdown()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }

    // MARK: - Helpers

    private func openSystemSettings(_ rawURL: String) {
        if let url = URL(string: rawURL) {
            NSWorkspace.shared.open(url)
        }
    }

    private func buildDiagnosticsMarkdown() -> String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let entries = plugins.installedInfo.values.map { info in
            MaitilsDiagnosticsPluginEntry(
                id: info.id,
                version: info.version,
                enabled: plugins.loadedPlugins[info.id]?.isEnabled ?? false,
                abiVersion: UInt32(max(0, info.pluginAPIVersion))
            )
        }
        let input = MaitilsDiagnosticsInput(
            appVersion: short,
            buildNumber: build,
            channel: isDevChannel ? "dev" : "prod",
            macOSVersion: macOSVersionString,
            architecture: architectureString,
            accessibilityGranted: hasAccessibility,
            configDir: appModel.configDir,
            pluginsDir: plugins.pluginsDir,
            registryURLs: plugins.registryURLs,
            installedPlugins: entries,
            loadErrors: plugins.loadErrors,
            quarantinedIDs: Array(plugins.quarantinedPlugins.keys)
        )
        return MaitilsDiagnosticsReport.build(input)
    }

    private func exportDiagnosticsReport() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let stamp = formatter.string(from: Date())

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "maitils-diagnostics-\(stamp).md"
        panel.allowedContentTypes = [UTType.plainText]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let report = buildDiagnosticsMarkdown()
            Task { @MainActor in
                do {
                    try report.write(to: url, atomically: true, encoding: .utf8)
                    exportNotice = "\(t("Exported")): \(url.lastPathComponent)"
                } catch {
                    exportNotice = error.localizedDescription
                }
            }
        }
    }
}
