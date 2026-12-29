import MaitilsBridge
import SwiftUI

/// Raycast Store-style plugin browser with dynamic manifest categories, modal detail preview, and permission consent.
struct PluginStoreView: View {
    @ObservedObject var plugins: PluginHostManager
    @ObservedObject var router: SettingsRouter

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var isSearchFocused: Bool
    @State private var searchText: String = ""
    @State private var selectedCategory: String? = nil
    @State private var hideIncompatible: Bool = false
    @State private var inspectedEntry: PluginCatalogEntryDTO? = nil
    @State private var pendingConsentEntry: PluginCatalogEntryDTO? = nil

    private var hasActiveFilter: Bool {
        selectedCategory != nil || hideIncompatible
    }

    private var categoryCounts: [(name: String, count: Int)] {
        plugins.categoryCounts()
    }

    private var popularCategories: [String] {
        var top = Array(categoryCounts.prefix(4).map(\.name))
        if let selected = selectedCategory, !top.contains(selected) {
            top.append(selected)
        }
        return top
    }

    private var entries: [PluginCatalogEntryDTO] {
        plugins.storeEntries(
            search: searchText,
            category: selectedCategory,
            hideIncompatible: hideIncompatible
        )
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
                            Button(L10n.tr("Retry")) {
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
                            Text(plugins.catalog.isEmpty ? L10n.tr("No plugins found") : L10n.tr("No matching plugins"))
                                .foregroundStyle(.secondary)
                            if plugins.catalog.isEmpty {
                                Button(L10n.tr("Refresh Catalog")) {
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
                        Text(L10n.tr("Click ⓘ to inspect details, or Install to review permissions and add a plugin."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .animation(.snappy(duration: 0.18), value: selectedCategory)
        }
        .background(SettingsCanvasBackground().ignoresSafeArea())
        .task {
            await plugins.ensureCatalogLoaded()
        }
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
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField(L10n.tr("Search plugins…"), text: $searchText)
                        .textFieldStyle(.plain)
                        .focused($isSearchFocused)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(
                            colorScheme == .dark
                                ? Color.white.opacity(0.07)
                                : Color(nsColor: .controlBackgroundColor)
                        )
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(
                            isSearchFocused ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.12),
                            lineWidth: isSearchFocused ? 1.5 : 0.7
                        )
                )

                if !categoryCounts.isEmpty {
                    Menu {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                hideIncompatible.toggle()
                            }
                        } label: {
                            if hideIncompatible {
                                Label(L10n.tr("Hide Incompatible"), systemImage: "checkmark")
                            } else {
                                Text(L10n.tr("Hide Incompatible"))
                            }
                        }
                        Divider()
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                selectedCategory = nil
                            }
                        } label: {
                            if selectedCategory == nil {
                                Label(L10n.tr("All"), systemImage: "checkmark")
                            } else {
                                Text(L10n.tr("All"))
                            }
                        }
                        Divider()
                        ForEach(categoryCounts, id: \.name) { item in
                            Button {
                                withAnimation(.snappy(duration: 0.18)) {
                                    selectedCategory = item.name
                                }
                            } label: {
                                let label = "\(item.name) (\(item.count))"
                                if selectedCategory == item.name {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    } label: {
                        Image(
                            systemName: hasActiveFilter
                                ? "line.3.horizontal.decrease.circle.fill"
                                : "line.3.horizontal.decrease.circle"
                        )
                        .font(.system(size: 16))
                        .foregroundStyle(hasActiveFilter ? Color.accentColor : Color.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L10n.tr("Filter by category"))
                    .accessibilityLabel(L10n.tr("Filter by category"))
                }
            }

            if !popularCategories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        categoryButton(title: L10n.tr("All"), value: nil)
                        ForEach(popularCategories, id: \.self) { category in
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
            withAnimation(.snappy(duration: 0.18)) {
                selectedCategory = value
            }
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .bold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(reduceTransparency ? 0.14 : 0.06))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(
                            !isSelected && reduceTransparency ? Color.primary.opacity(0.24) : Color.clear,
                            lineWidth: 0.7
                        )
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
                    Text(entry.categories.joined(separator: " · "))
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

            SettingsInspectButton(helpText: "Inspect \(entry.name)") {
                inspectedEntry = entry
            }

            if isInstalling {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 60)
            } else if !entry.isSupportedOnCurrentPlatform && !isInstalled {
                Text(L10n.tr("Not on macOS"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isInstalled && isIncompatible && entry.isSupportedOnCurrentPlatform {
                Button(L10n.tr("Update")) {
                    requestInstall(for: entry)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else if isInstalled {
                Button(L10n.tr("Open")) {
                    router.openFeatureSheet(entry.id)
                }
                .controlSize(.small)
            } else {
                Button(L10n.tr("Install")) {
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

/// Modal Apple-style preview sheet opened via the Store row's `ⓘ` button.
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
                            Text("\(entry.categories.joined(separator: " · ")) • v\(entry.version)")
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

                Section(L10n.tr("Permissions")) {
                    if entry.permissions.isEmpty {
                        Text(L10n.tr("No special permissions required."))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(entry.permissions) { permission in
                            PermissionDetailRow(permission: permission)
                        }
                    }
                }

                Section(L10n.tr("Package")) {
                    LabeledContent(L10n.tr("Identifier")) {
                        Text(entry.id)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent(L10n.tr("Plugin API")) {
                        Text("v\(entry.pluginAPIVersion)")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent(L10n.tr("Compatibility")) {
                        Text(entry.platformCompatibilityLabel)
                            .foregroundStyle(.secondary)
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
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])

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

                Button(L10n.tr("Close")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                if isInstalled && isIncompatible && entry.isSupportedOnCurrentPlatform {
                    Button(isInstalling ? "Updating…" : L10n.tr("Update")) {
                        dismiss()
                        onInstall()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isInstalling)
                    .keyboardShortcut(.defaultAction)
                } else if isInstalled {
                    Button(L10n.tr("Configure")) {
                        dismiss()
                        onConfigure()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else if !entry.isSupportedOnCurrentPlatform {
                    Text(L10n.tr("Not available on macOS"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Button(isInstalling ? "Installing…" : L10n.tr("Install")) {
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
                            Text(L10n.tr("Review the permissions requested by this plugin before installing."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section(L10n.tr("Requested Permissions")) {
                    ForEach(entry.permissions) { permission in
                        PermissionDetailRow(permission: permission)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])

            Divider()

            HStack(spacing: 10) {
                Spacer()

                Button(L10n.tr("Cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.tr("Allow & Install")) {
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
