import MaitilsBridge
import SwiftUI

/// Raycast Store-style plugin browser with dynamic manifest categories, modal detail preview, and permission consent.
struct PluginStoreView: View {
    @ObservedObject var plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter

    @State private var searchText: String = ""
    @State private var selectedCategory: String? = nil
    @State private var inspectedEntry: PluginCatalogEntryDTO? = nil
    @State private var pendingConsentEntry: PluginCatalogEntryDTO? = nil

    private var categories: [String] {
        plugins.dynamicCategories()
    }

    private var entries: [PluginCatalogEntryDTO] {
        plugins.storeEntries(search: searchText, category: selectedCategory)
    }

    var body: some View {
        VStack(spacing: 0) {
            filterHeader
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 6)

            Form {
                if let error = plugins.lastError {
                    Section {
                        HStack(spacing: 8) {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(L10n.tr("Retry", locale: plugins.effectiveLocale)) {
                                Task { await plugins.refreshCatalog() }
                            }
                            .controlSize(.small)
                        }
                    }
                }

                if entries.isEmpty {
                    Section {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                            Text(plugins.catalog.isEmpty ? L10n.tr("No plugins found", locale: plugins.effectiveLocale) : L10n.tr("No matching plugins", locale: plugins.effectiveLocale))
                                .foregroundStyle(.secondary)
                            if plugins.catalog.isEmpty {
                                Button(L10n.tr("Refresh Catalog", locale: plugins.effectiveLocale)) {
                                    Task { await plugins.refreshCatalog() }
                                }
                                .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    }
                } else {
                    Section {
                        ForEach(entries) { entry in
                            storeRow(for: entry)
                        }
                    } footer: {
                        Text(L10n.tr("Click the magnifying glass to inspect details, or Install to review permissions and add a plugin.", locale: plugins.effectiveLocale))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .background(SettingsCanvasBackground().ignoresSafeArea())
        .sheet(item: $inspectedEntry) { entry in
            let installed = plugins.installedInfo[entry.id]
            let hasUpdate = plugins.isUpdateAvailable(for: entry.id)
            StorePluginDetailSheet(
                entry: entry,
                isInstalled: installed != nil,
                isIncompatible: hasUpdate,
                isInstalling: plugins.busyPluginIDs.contains(entry.id),
                onInstall: {
                    inspectedEntry = nil
                    requestInstall(for: entry)
                },
                onConfigure: {
                    inspectedEntry = nil
                    router.openFeatureSheet(entry.id)
                },
                onUninstall: {
                    inspectedEntry = nil
                    plugins.uninstall(pluginID: entry.id)
                    router.popInstalledPlugin(entry.id)
                }
            )
        }
        .sheet(item: $pendingConsentEntry) { entry in
            PluginPermissionConsentSheet(
                entry: entry,
                onAllowAndInstall: {
                    pendingConsentEntry = nil
                    Task { await plugins.install(entry: entry) }
                }
            )
        }
    }

    private var filterHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L10n.tr("Search plugins…", locale: plugins.effectiveLocale), text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.7)
            )

            if !categories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        categoryButton(title: L10n.tr("All", locale: plugins.effectiveLocale), value: nil)
                        ForEach(categories, id: \.self) { category in
                            categoryButton(title: category, value: category)
                        }
                    }
                }
            }
        }
    }

    private func categoryButton(title: String, value: String?) -> some View {
        let isSelected = (selectedCategory == value)
        return Button {
            selectedCategory = value
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
    }

    private func storeRow(for entry: PluginCatalogEntryDTO) -> some View {
        let installed = plugins.installedInfo[entry.id]
        let isInstalled = installed != nil
        let isIncompatible = plugins.isUpdateAvailable(for: entry.id)
        let isInstalling = plugins.busyPluginIDs.contains(entry.id)

        return HStack(alignment: .center, spacing: 12) {
            SettingsIconBadge(
                systemImage: entry.systemImage,
                tint: settingsTintColor(for: entry.tint),
                size: 32
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .font(.body.weight(.medium))
                    Text("v\(entry.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(entry.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    Text(entry.category)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if !entry.permissions.isEmpty {
                        Text("• \(entry.permissions.count) permission\(entry.permissions.count == 1 ? "" : "s")")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 10)

            Button {
                inspectedEntry = entry
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Inspect \(entry.name)")
            .accessibilityLabel("Inspect \(entry.name)")

            if isInstalling {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 60)
            } else if !entry.isSupportedOnCurrentPlatform && !isInstalled {
                Text(L10n.tr("Not on macOS", locale: plugins.effectiveLocale))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isInstalled && isIncompatible && entry.isSupportedOnCurrentPlatform {
                Button(L10n.tr("Update", locale: plugins.effectiveLocale)) {
                    requestInstall(for: entry)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else if isInstalled {
                Button(L10n.tr("Open", locale: plugins.effectiveLocale)) {
                    router.openFeatureSheet(entry.id)
                }
                .controlSize(.small)
            } else {
                Button(L10n.tr("Install", locale: plugins.effectiveLocale)) {
                    requestInstall(for: entry)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 3)
    }

    private func requestInstall(for entry: PluginCatalogEntryDTO) {
        if entry.permissions.isEmpty {
            Task { await plugins.install(entry: entry) }
        } else {
            pendingConsentEntry = entry
        }
    }
}

/// Modal Apple-style preview sheet opened via the Store row's magnifying glass button.
private struct StorePluginDetailSheet: View {
    let entry: PluginCatalogEntryDTO
    let isInstalled: Bool
    let isIncompatible: Bool
    let isInstalling: Bool
    let onInstall: () -> Void
    let onConfigure: () -> Void
    let onUninstall: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        SettingsIconBadge(
                            systemImage: entry.systemImage,
                            tint: settingsTintColor(for: entry.tint),
                            size: 40
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.name)
                                .font(.headline)
                            Text("\(entry.category) • v\(entry.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(entry.summary)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4)
                }

                Section("Permissions") {
                    if entry.permissions.isEmpty {
                        Text("No special permissions required.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(entry.permissions) { permission in
                            PermissionDetailRow(permission: permission)
                        }
                    }
                }

                Section("Package") {
                    LabeledContent("Identifier") {
                        Text(entry.id)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Plugin API") {
                        Text("v\(entry.pluginAPIVersion)")
                            .foregroundStyle(.secondary)
                    }
                    if !entry.platforms.isEmpty {
                        LabeledContent("Platforms") {
                            Text(entry.platforms.joined(separator: ", "))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let artifact = entry.resolvedArtifact(), !artifact.sha256.isEmpty {
                        LabeledContent("SHA-256") {
                            Text(artifact.sha256.prefix(16) + "…")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack(spacing: 10) {
                if isInstalled {
                    Button("Uninstall", role: .destructive) {
                        dismiss()
                        onUninstall()
                    }
                    .controlSize(.small)
                    .foregroundStyle(.red)
                }

                Spacer()

                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                if isInstalled && isIncompatible && entry.isSupportedOnCurrentPlatform {
                    Button(isInstalling ? "Updating…" : "Update") {
                        dismiss()
                        onInstall()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isInstalling)
                    .keyboardShortcut(.defaultAction)
                } else if isInstalled {
                    Button("Configure") {
                        dismiss()
                        onConfigure()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else if !entry.isSupportedOnCurrentPlatform {
                    Text("Not available on macOS")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Button(isInstalling ? "Installing…" : "Install") {
                        dismiss()
                        onInstall()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isInstalling)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 480, height: 460)
        .background(SettingsCanvasBackground())
    }
}

/// Modal permission consent sheet shown before installing a plugin that declares permissions.
private struct PluginPermissionConsentSheet: View {
    let entry: PluginCatalogEntryDTO
    let onAllowAndInstall: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        SettingsIconBadge(
                            systemImage: entry.systemImage,
                            tint: settingsTintColor(for: entry.tint),
                            size: 36
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Allow \(entry.name) to access the following?")
                                .font(.headline)
                            Text("Review the permissions requested by this plugin before installing.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section("Requested Permissions") {
                    ForEach(entry.permissions) { permission in
                        PermissionDetailRow(permission: permission)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack(spacing: 10) {
                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Allow & Install") {
                    dismiss()
                    onAllowAndInstall()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 460, height: 390)
        .background(SettingsCanvasBackground())
    }
}

/// Shared row rendering one declared `PluginPermissionDTO` with an icon, title, and rationale.
private struct PermissionDetailRow: View {
    let permission: PluginPermissionDTO

    private var iconName: String {
        switch permission.id.lowercased() {
        case "accessibility": return "hand.raised"
        case "media_remote": return "waveform"
        case "automation": return "gearshape"
        case "clipboard": return "doc.on.clipboard"
        default: return "lock.shield"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, alignment: .center)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                    .font(.body.weight(.medium))
                Text(permission.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}
