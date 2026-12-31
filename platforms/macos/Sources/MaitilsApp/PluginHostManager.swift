import AppKit
import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Observable revision token shared between `NativeHostedPlugin` and `DeclarativePluginView`.
@Observable
@MainActor
final class PluginStateProxy {
    var revision: UInt64 = 0
}

/// Live pure-Rust `.maitilsplugin` loaded by Rust `libloading` and rendered natively via `DeclarativePluginView`.
@MainActor
final class NativeHostedPlugin: MaitilsLoadedPlugin {
    let id: String
    let bundlePath: String
    let manifest: PluginManifestDTO
    let runtime: RustRuntime
    let capability: any HostPluginCapability
    let stateProxy = PluginStateProxy()
    private let openShortcutsAction: @MainActor () -> Void
    private let toggleBindingProvider: @MainActor () -> HotkeyBindingDTO
    private let localeProvider: @MainActor () -> String
    private var loadedNativeUI: LoadedNativePluginUI?
    private var nativeUIAttempted = false

    private let changeSubject = PassthroughSubject<Void, Never>()
    private var cancellable: AnyCancellable?

    var isEnabled: Bool {
        get { capability.isEnabled }
        set {
            capability.isEnabled = newValue
            bumpRevision()
        }
    }

    var needsAttention: Bool {
        capability.needsAttention
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        changeSubject.eraseToAnyPublisher()
    }

    init(
        id: String,
        bundlePath: String,
        manifest: PluginManifestDTO,
        runtime: RustRuntime,
        capability: any HostPluginCapability,
        openShortcutsAction: @escaping @MainActor () -> Void,
        toggleBindingProvider: @escaping @MainActor () -> HotkeyBindingDTO,
        localeProvider: @escaping @MainActor () -> String = { "en" }
    ) {
        self.id = id
        self.bundlePath = bundlePath
        self.manifest = manifest
        self.runtime = runtime
        self.capability = capability
        self.openShortcutsAction = openShortcutsAction
        self.toggleBindingProvider = toggleBindingProvider
        self.localeProvider = localeProvider
        self.cancellable = capability.stateChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.bumpRevision()
            }
    }

    func openShortcuts() {
        openShortcutsAction()
    }

    func toggleBindingSummary() -> String? {
        let binding = toggleBindingProvider()
        guard binding.enabled, binding.modifiers != 0, !binding.display.isEmpty else {
            return nil
        }
        return binding.display
    }

    func enrichedContextJSON() -> String {
        Self.injectLocale(localeProvider(), intoContextJSON: capability.contextJSON())
    }

    private static func injectLocale(_ locale: String, intoContextJSON raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return raw
        }
        dict["locale"] = locale
        guard let merged = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: merged, encoding: .utf8) else {
            return raw
        }
        return text
    }

    func renderPage() -> Result<PluginUiPageDTO, PluginBridgeError> {
        runtime.renderPluginUI(id: id, contextJSON: enrichedContextJSON())
    }

    func dispatch(_ event: PluginUiEventDTO) {
        let contextJSON = enrichedContextJSON()
        switch runtime.handlePluginEvent(id: id, contextJSON: contextJSON, event: event) {
        case .success(let effects):
            capability.applyEffects(effects)
            bumpRevision()
        case .failure:
            bumpRevision()
        }
    }

    /// Runs a text-transform plugin event without synthesizing paste or switching input sources.
    func transformTextInline(actionID: String, text: String) -> String? {
        let contextJSON = enrichedContextJSON()
        guard case .success(let effects) = runtime.handlePluginEvent(
            id: id,
            contextJSON: contextJSON,
            event: .transformText(id: actionID, text: text)
        ) else {
            return nil
        }
        var replaced: String?
        var sideEffects: [PluginHostEffectDTO] = []
        for effect in effects {
            if case .replaceSelectedText(let converted, _) = effect {
                replaced = converted
            } else {
                sideEffects.append(effect)
            }
        }
        if !sideEffects.isEmpty {
            capability.applyEffects(sideEffects)
        }
        bumpRevision()
        return replaced
    }

    func dispatchEventJSON(_ eventJSON: String) {
        let contextJSON = enrichedContextJSON()
        switch runtime.handlePluginEventJSON(id: id, contextJSON: contextJSON, eventJSON: eventJSON) {
        case .success(let effects):
            capability.applyEffects(effects)
            bumpRevision()
        case .failure:
            bumpRevision()
        }
    }

    func makeSettingsSheetView(onUninstall: @escaping @MainActor () -> Void) -> AnyView {
        if let customView = capability.makeCustomSettingsView(
            openShortcuts: openShortcuts,
            toggleSummary: toggleBindingSummary,
            onUninstall: onUninstall
        ) {
            return customView
        }
        if let nativeUILib = manifest.nativeUILibraryForCurrentOS {
            if !nativeUIAttempted {
                nativeUIAttempted = true
                loadedNativeUI = NativePluginUILoader.tryLoad(
                    pluginID: id,
                    bundlePath: bundlePath,
                    libraryName: nativeUILib,
                    contextJSON: enrichedContextJSON(),
                    runtime: runtime,
                    onEventJSON: { [weak self] json in
                        self?.dispatchEventJSON(json)
                    }
                )
            }
            if let loadedNativeUI {
                return AnyView(HybridNativePluginHostView(
                    plugin: self,
                    loadedUI: loadedNativeUI,
                    onUninstall: onUninstall
                ))
            }
        }
        return AnyView(DeclarativePluginView(plugin: self, onUninstall: onUninstall))
    }

    func makeShortcutsSectionView() -> AnyView? {
        capability.makeShortcutsSectionView()
    }

    func makeToolbarActionView() -> AnyView? {
        capability.makeToolbarActionView()
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        capability.applyExternalReload(result)
        bumpRevision()
    }

    func refreshPermissionStatus() {
        capability.refreshPermissionStatus()
        bumpRevision()
    }

    func notifyLocaleChanged() {
        bumpRevision()
    }

    func shutdown() {
        loadedNativeUI?.destroy()
        loadedNativeUI = nil
        capability.shutdown()
    }

    private func bumpRevision() {
        stateProxy.revision &+= 1
        changeSubject.send()
    }
}

/// Loads, installs (SHA-256 verified), updates, and uninstalls pure-Rust `.maitilsplugin` bundles at runtime.
@Observable
@MainActor
public final class PluginHostManager {
    /// Shared Rust core runtime handle.
    public let runtime: RustRuntime

    /// Available plugins discovered from local `dist/plugins/catalog.json` or `plugin_registry_url`.
    public private(set) var catalog: [PluginCatalogEntryDTO] = []

    /// Currently loaded live pure-Rust plugin instances keyed by plugin ID.
    public private(set) var loadedPlugins: [String: any MaitilsLoadedPlugin] = [:]

    /// Installed plugin metadata discovered on disk keyed by plugin ID.
    public private(set) var installedInfo: [String: InstalledPluginDTO] = [:]

    /// Plugin IDs currently being downloaded or installed.
    public private(set) var busyPluginIDs: Set<String> = []
    public private(set) var isUpdatingAll: Bool = false

    /// Most recent catalog or plugin install/uninstall error message, if any.
    public private(set) var lastError: String?

    /// Per-plugin load error messages (e.g. ABI mismatch or crash quarantine) keyed by plugin ID.
    public private(set) var loadErrors: [String: String] = [:]

    /// Plugins quarantined after a previous Maitils crash during load or native UI init.
    public private(set) var quarantinedPlugins: [String: QuarantinedPluginDTO] = [:]

    /// Directory where `.maitilsplugin` bundles are installed on disk.
    public private(set) var pluginsDir: String = ""

    /// Resolved primary language code reported by macOS Language & Region (`Bundle.main.preferredLocalizations`).
    public var effectiveLocale: String {
        AppLocale.effectiveLanguageCode()
    }

    /// Configured remote registry JSON URLs loaded from `general.toml`.
    public private(set) var registryURL: String = ""

    /// Effective deduplicated catalog URLs (primary + custom/community registries).
    public private(set) var registryURLs: [String] = []

    /// Configured global shortcuts toggling installed plugins on/off (`plugin_id -> HotkeyBindingDTO`).
    public private(set) var pluginToggleHotkeys: [String: HotkeyBindingDTO] = [:]

    /// Most recent Carbon hotkey registration error for plugin toggle shortcuts, if any.
    public private(set) var toggleHotkeyError: String?

    /// Incrementing revision bumped whenever any plugin's visible host state changes.
    public private(set) var stateRevision: UInt64 = 0

    @ObservationIgnored private var pluginCancellables: [String: AnyCancellable] = [:]
    @ObservationIgnored private var catalogBaseURLByPluginID: [String: URL] = [:]
    @ObservationIgnored private var hasLoadedCatalogOnce = false
    @ObservationIgnored private let toggleHotkeyManager = GlobalHotkeyManager(signature: 0x4D54_4C50) // 'MTLP'
    @ObservationIgnored private let openFeatureSheet: @MainActor (String) -> Void
    @ObservationIgnored private let openPluginShortcuts: @MainActor (String) -> Void
    @ObservationIgnored private let openMainTab: @MainActor (SidebarDestination) -> Void
    @ObservationIgnored private let reloadAllConfigsAction: @MainActor () -> Void
    @ObservationIgnored private let checkForUpdatesAction: @MainActor () -> Void

    /// Creates a plugin host manager and loads every compatible installed pure-Rust `.maitilsplugin`.
    public init(
        runtime: RustRuntime,
        openFeatureSheet: @escaping @MainActor (String) -> Void,
        openPluginShortcuts: @escaping @MainActor (String) -> Void = { _ in },
        openMainTab: @escaping @MainActor (SidebarDestination) -> Void = { _ in },
        reloadAllConfigsAction: @escaping @MainActor () -> Void = {},
        checkForUpdatesAction: @escaping @MainActor () -> Void = {}
    ) {
        self.runtime = runtime
        self.openFeatureSheet = openFeatureSheet
        self.openPluginShortcuts = openPluginShortcuts
        self.openMainTab = openMainTab
        self.reloadAllConfigsAction = reloadAllConfigsAction
        self.checkForUpdatesAction = checkForUpdatesAction
        PluginBus.shared.bind(runtime: runtime)

        if let state = runtime.getState() {
            self.pluginsDir = state.pluginsDir
            self.registryURL = state.pluginRegistryURL
            self.registryURLs = state.pluginRegistryURLs
            self.pluginToggleHotkeys = state.pluginToggleHotkeys
        }

        loadAllInstalled()
    }

    /// Scans `pluginsDir` and loads every valid ABI-compatible pure-Rust `.maitilsplugin` bundle.
    public func loadAllInstalled() {
        let quarantined = runtime.listQuarantinedPlugins()
        quarantinedPlugins = Dictionary(uniqueKeysWithValues: quarantined.map { ($0.pluginID, $0) })

        let installed = runtime.listInstalledPlugins()
        installedInfo = Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0) })
        for info in installed where loadedPlugins[info.id] == nil {
            if let q = quarantinedPlugins[info.id] {
                disableModuleAfterCrash(info.id)
                loadErrors[info.id] = "Disabled after crash: \(q.reason)"
                continue
            }
            do {
                try loadPluginBundle(info)
                loadErrors.removeValue(forKey: info.id)
                if let appex = info.manifest.appExtension {
                    if AppExtensionManager.queryStatus(manifest: appex) == .notRegistered {
                        AppExtensionManager.register(bundlePath: info.bundlePath, manifest: appex)
                    }
                    if let configPath = runtime.readPluginConfig(id: info.id)?.path {
                        AppExtensionManager.mirrorConfig(tomlPath: configPath, manifest: appex)
                    }
                    loadedPlugins[info.id]?.refreshPermissionStatus()
                }
            } catch {
                loadErrors[info.id] = error.localizedDescription
            }
        }
        syncToggleHotkeys()
        stateRevision &+= 1
    }

    /// Clears crash quarantine for `pluginID` and attempts to load the plugin again.
    public func reenableQuarantinedPlugin(_ pluginID: String) {
        _ = runtime.clearPluginQuarantine(id: pluginID)
        quarantinedPlugins.removeValue(forKey: pluginID)
        loadErrors.removeValue(forKey: pluginID)
        loadAllInstalled()
    }

    private func disableModuleAfterCrash(_ pluginID: String) {
        if let state = runtime.getState() {
            switch pluginID {
            case "kuranne/superkey":
                if state.superKeyConfig.enabled {
                    var cfg = state.superKeyConfig
                    cfg.enabled = false
                    _ = runtime.saveSuperKeyConfig(cfg)
                }
                return
            case "kuranne/clipboard":
                if state.clipboardConfig.enabled {
                    var cfg = state.clipboardConfig
                    cfg.enabled = false
                    _ = runtime.saveClipboardConfig(cfg)
                }
                return
            default:
                break
            }
        }
        if var existing = runtime.readPluginConfig(id: pluginID)?.config {
            existing["enabled"] = false
            runtime.writePluginConfig(id: pluginID, config: existing)
        }
    }

    /// Looks up a catalog entry by plugin identifier, if present in the loaded catalog.
    public func catalogEntry(for id: String) -> PluginCatalogEntryDTO? {
        catalog.first { $0.id == id }
    }

    /// Returns true when the installed plugin has an incompatible ABI or a newer catalog version.
    public func isUpdateAvailable(for id: String) -> Bool {
        guard let installed = installedInfo[id] else { return false }
        if installed.pluginAPIVersion != MaitilsPluginABI.currentVersion {
            return true
        }
        guard let latest = catalogEntry(for: id),
              latest.pluginAPIVersion == MaitilsPluginABI.currentVersion else {
            return false
        }
        return Self.compareSemver(latest.version, installed.version) == .orderedDescending
    }

    /// Returns installed plugins with a compatible update available in the loaded catalog.
    public func updatableEntries() -> [PluginCatalogEntryDTO] {
        installedInfo.keys.sorted().compactMap { id in
            guard isUpdateAvailable(for: id),
                  let entry = catalogEntry(for: id),
                  entry.pluginAPIVersion == MaitilsPluginABI.currentVersion,
                  entry.isSupportedOnCurrentPlatform else {
                return nil
            }
            return entry
        }
    }

    /// Sequentially downloads, verifies, and updates every installed plugin with an available update.
    public func updateAllPlugins() async {
        guard !isUpdatingAll else { return }
        let targets = updatableEntries()
        guard !targets.isEmpty else { return }
        isUpdatingAll = true
        defer { isUpdatingAll = false }
        for entry in targets where !busyPluginIDs.contains(entry.id) {
            await install(entry: entry)
        }
    }

    /// Adds a custom/community `https://` `catalog.json` URL to `general.toml` and refreshes all catalogs.
    public func addRegistryURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed), Self.isSecureRemoteURL(parsed) else {
            lastError = "Only https:// plugin catalog URLs are supported."
            return
        }
        guard let state = runtime.getState() else { return }
        let primary = state.pluginRegistryURL
        var extras = state.pluginRegistryURLs.filter { $0 != primary }
        guard trimmed != primary, !extras.contains(trimmed) else { return }
        extras.append(trimmed)
        if let res = runtime.saveGeneralConfig(
            GeneralConfigDTO(
                pluginRegistryURL: primary,
                pluginRegistryURLs: extras,
                pluginToggleHotkeys: state.pluginToggleHotkeys,
                keepDockIconWhenClosed: state.keepDockIconWhenClosed
            )
        ) {
            registryURL = res.state.pluginRegistryURL
            registryURLs = res.state.pluginRegistryURLs
            Task { await refreshCatalog() }
        }
    }

    /// Removes a custom/community catalog URL from `general.toml` and refreshes catalogs.
    public func removeRegistryURL(_ url: String) {
        guard let state = runtime.getState() else { return }
        let primary = state.pluginRegistryURL
        guard url != primary else { return }
        let extras = state.pluginRegistryURLs.filter { $0 != primary && $0 != url }
        if let res = runtime.saveGeneralConfig(
            GeneralConfigDTO(
                pluginRegistryURL: primary,
                pluginRegistryURLs: extras,
                pluginToggleHotkeys: state.pluginToggleHotkeys,
                keepDockIconWhenClosed: state.keepDockIconWhenClosed
            )
        ) {
            registryURL = res.state.pluginRegistryURL
            registryURLs = res.state.pluginRegistryURLs
            Task { await refreshCatalog() }
        }
    }

    /// Replaces a primary or custom `https://` `catalog.json` URL in place and refreshes catalogs.
    public func updateRegistryURL(oldURL: String, newURL raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed), Self.isSecureRemoteURL(parsed) else {
            lastError = "Only https:// plugin catalog URLs are supported."
            return
        }
        guard let state = runtime.getState() else { return }
        var all = state.pluginRegistryURLs
        guard let idx = all.firstIndex(of: oldURL) else { return }
        if all.enumerated().contains(where: { $0.offset != idx && $0.element == trimmed }) {
            return
        }
        all[idx] = trimmed
        let primary = all.first ?? state.pluginRegistryURL
        let extras = Array(all.dropFirst())
        if let res = runtime.saveGeneralConfig(
            GeneralConfigDTO(
                pluginRegistryURL: primary,
                pluginRegistryURLs: extras,
                pluginToggleHotkeys: state.pluginToggleHotkeys,
                keepDockIconWhenClosed: state.keepDockIconWhenClosed
            )
        ) {
            registryURL = res.state.pluginRegistryURL
            registryURLs = res.state.pluginRegistryURLs
            Task { await refreshCatalog() }
        }
    }

    /// Reorders catalog URLs (updating primary if index 0 changes) and persists immediately.
    public func moveRegistryURL(fromIndex: Int, toIndex: Int) {
        guard let state = runtime.getState() else { return }
        var all = state.pluginRegistryURLs
        guard all.indices.contains(fromIndex),
              all.indices.contains(toIndex),
              fromIndex != toIndex else {
            return
        }
        let item = all.remove(at: fromIndex)
        all.insert(item, at: toIndex)
        let primary = all.first ?? state.pluginRegistryURL
        let extras = Array(all.dropFirst())
        if let res = runtime.saveGeneralConfig(
            GeneralConfigDTO(
                pluginRegistryURL: primary,
                pluginRegistryURLs: extras,
                pluginToggleHotkeys: state.pluginToggleHotkeys,
                keepDockIconWhenClosed: state.keepDockIconWhenClosed
            )
        ) {
            registryURL = res.state.pluginRegistryURL
            registryURLs = res.state.pluginRegistryURLs
        }
    }

    /// Returns the assigned global toggle shortcut for `pluginID`, or `.unassigned`.
    public func bindingForPluginToggle(_ pluginID: String) -> HotkeyBindingDTO {
        pluginToggleHotkeys[pluginID] ?? .unassigned
    }

    /// Persists and immediately registers a global toggle shortcut for `pluginID`.
    public func setPluginToggleHotkey(pluginID: String, binding: HotkeyBindingDTO) {
        guard let state = runtime.getState() else { return }
        var updated = pluginToggleHotkeys
        if binding.modifiers == 0 {
            updated.removeValue(forKey: pluginID)
        } else {
            updated[pluginID] = binding
        }
        pluginToggleHotkeys = updated
        let primary = state.pluginRegistryURL
        let extras = state.pluginRegistryURLs.filter { $0 != primary }
        if let res = runtime.saveGeneralConfig(
            GeneralConfigDTO(
                pluginRegistryURL: primary,
                pluginRegistryURLs: extras,
                pluginToggleHotkeys: updated,
                keepDockIconWhenClosed: state.keepDockIconWhenClosed
            )
        ) {
            pluginToggleHotkeys = res.state.pluginToggleHotkeys
        }
        syncToggleHotkeys()
    }

    /// Clears and unregisters the global toggle shortcut for `pluginID`.
    public func clearPluginToggleHotkey(pluginID: String) {
        setPluginToggleHotkey(pluginID: pluginID, binding: .unassigned)
    }

    /// Re-registers Carbon global hotkeys for all loaded plugins with enabled toggle bindings.
    private func syncToggleHotkeys() {
        var registrations: [(id: UInt32, binding: HotkeyBindingDTO, handler: GlobalHotkeyManager.Handler)] = []
        var idToPlugin: [UInt32: String] = [:]
        var nextID: UInt32 = 1

        for pluginID in loadedPlugins.keys.sorted() {
            guard let binding = pluginToggleHotkeys[pluginID],
                  binding.enabled,
                  binding.modifiers != 0 else {
                continue
            }
            let currentID = nextID
            nextID &+= 1
            idToPlugin[currentID] = pluginID
            registrations.append((
                id: currentID,
                binding: binding,
                handler: { [weak self] in
                    self?.loadedPlugins[pluginID]?.isEnabled.toggle()
                }
            ))
        }

        let failed = toggleHotkeyManager.replaceBindings(registrations)
        if failed.isEmpty {
            toggleHotkeyError = nil
        } else {
            let names = failed.keys.sorted().compactMap { key -> String? in
                guard let id = idToPlugin[key] else { return nil }
                return installedInfo[id]?.manifest.name ?? id
            }
            toggleHotkeyError = "Could not register toggle shortcut for: \(names.joined(separator: ", ")) (already in use by another app)."
        }
    }

    private static func compareSemver(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lParts = lhs.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let rParts = rhs.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let count = max(lParts.count, rParts.count)
        for i in 0..<count {
            let l = i < lParts.count ? lParts[i] : 0
            let r = i < rParts.count ? rParts[i] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    /// Returns merged catalog + installed entries ordered cleanly by category and name.
    public func displayEntries() -> [PluginCatalogEntryDTO] {
        var byID: [String: PluginCatalogEntryDTO] = [:]
        for entry in catalog {
            byID[entry.id] = entry
        }
        for info in installedInfo.values where byID[info.id] == nil {
            byID[info.id] = makeEntry(from: info)
        }
        return byID.values.sorted(by: Self.sortEntries)
    }

    /// Returns only currently installed plugins, enriched with catalog metadata when available.
    public func installedEntries() -> [PluginCatalogEntryDTO] {
        let catalogByID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        return installedInfo.values.map { info in
            catalogByID[info.id] ?? makeEntry(from: info)
        }
        .sorted(by: Self.sortEntries)
    }

    /// Returns category counts across all catalog plugins ordered by popularity descending, then name ascending.
    public func categoryCounts() -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in catalog {
            for category in entry.categories {
                let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    counts[trimmed, default: 0] += 1
                }
            }
        }
        return counts
            .map { (name: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count == rhs.count {
                    return lhs.name < rhs.name
                }
                return lhs.count > rhs.count
            }
    }

    /// Returns unique categories declared by available plugins ordered by popularity (no hardcoded categories).
    public func dynamicCategories() -> [String] {
        categoryCounts().map(\.name)
    }

    /// Returns catalog entries matching an optional search query, dynamic multi-category filter, and OS compatibility toggle.
    public func storeEntries(
        search: String,
        category: String?,
        hideIncompatible: Bool = false
    ) -> [PluginCatalogEntryDTO] {
        let trimmedQuery = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selectedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog
            .filter { entry in
                if hideIncompatible && !entry.isSupportedOnCurrentPlatform {
                    return false
                }
                if let selectedCategory, !selectedCategory.isEmpty,
                   !entry.categories.contains(selectedCategory) {
                    return false
                }
                guard !trimmedQuery.isEmpty else { return true }
                return entry.name.lowercased().contains(trimmedQuery)
                    || entry.summary.lowercased().contains(trimmedQuery)
                    || entry.categories.contains(where: { $0.lowercased().contains(trimmedQuery) })
                    || entry.id.lowercased().contains(trimmedQuery)
            }
            .sorted(by: Self.sortEntries)
    }

    private func makeEntry(from info: InstalledPluginDTO) -> PluginCatalogEntryDTO {
        PluginCatalogEntryDTO(
            id: info.id,
            name: info.manifest.name,
            category: info.manifest.category,
            categories: info.manifest.categories,
            version: info.version,
            pluginAPIVersion: info.pluginAPIVersion,
            summary: info.manifest.summary,
            systemImage: info.manifest.systemImage,
            tint: info.manifest.tint,
            downloadURL: "",
            sha256: "",
            platforms: info.manifest.platforms,
            permissions: info.manifest.permissions
        )
    }

    private static func sortEntries(_ lhs: PluginCatalogEntryDTO, _ rhs: PluginCatalogEntryDTO) -> Bool {
        if lhs.category == rhs.category {
            return lhs.name < rhs.name
        }
        return lhs.category < rhs.category
    }

    /// Loads the plugin catalog lazily on first visit to `Store` to avoid initializing networking at launch.
    public func ensureCatalogLoaded() async {
        guard !hasLoadedCatalogOnce && catalog.isEmpty else { return }
        await refreshCatalog()
    }

    /// Refreshes and merges catalogs from sibling `dist/plugins/catalog.json` (dev) and all `registryURLs`.
    public func refreshCatalog() async {
        hasLoadedCatalogOnce = true
        lastError = nil
        if let state = runtime.getState() {
            registryURL = state.pluginRegistryURL
            registryURLs = state.pluginRegistryURLs
            pluginsDir = state.pluginsDir
        }

        var merged: [String: PluginCatalogEntryDTO] = [:]
        var sources: [String: URL] = [:]
        var localIDs: Set<String> = []
        var errors: [String] = []

        // Prefer sibling dist/plugins/catalog.json entries during local dev builds.
        if let localURL = localCatalogURL(),
           let data = try? Data(contentsOf: localURL),
           let decoded = try? JSONDecoder().decode(PluginCatalogDTO.self, from: data) {
            for entry in decoded.plugins {
                merged[entry.id] = entry
                sources[entry.id] = localURL
                localIDs.insert(entry.id)
            }
        }

        // Fetch only HTTPS remote catalogs concurrently.
        let urlsToFetch = registryURLs.compactMap { raw -> URL? in
            guard !raw.isEmpty, let url = URL(string: raw) else { return nil }
            // In dev builds with a sibling catalog, only fetch extra custom registries to stay fast offline.
            if !localIDs.isEmpty && raw == registryURL {
                return nil
            }
            guard Self.isSecureRemoteURL(url) else {
                errors.append("\(raw): rejected non-HTTPS catalog URL")
                return nil
            }
            return url
        }

        if !urlsToFetch.isEmpty {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.urlCache = nil
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }

            await withTaskGroup(of: (URL, Result<[PluginCatalogEntryDTO], Error>).self) { group in
                for url in urlsToFetch {
                    group.addTask {
                        do {
                            let (data, response) = try await session.data(from: url)
                            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                                throw NSError(
                                    domain: "MaitilsCatalog",
                                    code: http.statusCode,
                                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                                )
                            }
                            let decoded = try JSONDecoder().decode(PluginCatalogDTO.self, from: data)
                            return (url, .success(decoded.plugins))
                        } catch {
                            return (url, .failure(error))
                        }
                    }
                }

                for await (url, result) in group {
                    switch result {
                    case .success(let entries):
                        for entry in entries {
                            if localIDs.contains(entry.id) { continue }
                            if let existing = merged[entry.id] {
                                let existingCompat = existing.pluginAPIVersion == MaitilsPluginABI.currentVersion
                                let nextCompat = entry.pluginAPIVersion == MaitilsPluginABI.currentVersion
                                if (nextCompat && !existingCompat)
                                    || (nextCompat == existingCompat
                                        && Self.compareSemver(entry.version, existing.version) == .orderedDescending) {
                                    merged[entry.id] = entry
                                    sources[entry.id] = url
                                }
                            } else {
                                merged[entry.id] = entry
                                sources[entry.id] = url
                            }
                        }
                    case .failure(let error):
                        errors.append("\(url.host ?? url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        }

        catalogBaseURLByPluginID = sources
        catalog = merged.values.sorted(by: Self.sortEntries)
        if !errors.isEmpty && catalog.isEmpty {
            lastError = "Catalog request failed (\(errors.joined(separator: "; ")))"
        }
    }

    /// Downloads, verifies SHA-256, installs, and live-loads a pure-Rust plugin without restarting Maitils.
    public func install(entry: PluginCatalogEntryDTO) async {
        guard !busyPluginIDs.contains(entry.id) else { return }
        busyPluginIDs.insert(entry.id)
        lastError = nil
        defer { busyPluginIDs.remove(entry.id) }

        guard entry.isSupportedOnCurrentPlatform, let artifact = entry.resolvedArtifact() else {
            lastError = "\(entry.name) is not available for \(PluginCatalogEntryDTO.currentPlatformTarget)."
            return
        }

        guard Self.isValidSHA256Hex(artifact.sha256) else {
            lastError = "Missing or invalid SHA-256 checksum for \(entry.name)."
            return
        }

        guard let url = resolveDownloadURL(for: artifact.downloadURL, pluginID: entry.id) else {
            lastError = "Invalid or insecure download URL for \(entry.name)"
            return
        }

        do {
            let archivePath: String
            var tempArchiveToDelete: URL?

            if url.isFileURL {
                archivePath = url.path
            } else {
                let (downloadedURL, response) = try await URLSession.shared.download(from: url)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    lastError = "Failed to download \(entry.name) (HTTP \(http.statusCode))"
                    return
                }
                let safeID = entry.id.replacingOccurrences(of: "/", with: "--")
                let stagingURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("maitils-\(safeID)-\(UUID().uuidString).tar.gz")
                try FileManager.default.moveItem(at: downloadedURL, to: stagingURL)
                archivePath = stagingURL.path
                tempArchiveToDelete = stagingURL
            }

            defer {
                if let tempArchiveToDelete {
                    try? FileManager.default.removeItem(at: tempArchiveToDelete)
                }
            }

            if let existing = loadedPlugins.removeValue(forKey: entry.id) {
                PluginBus.shared.unregister(id: entry.id)
                existing.shutdown()
            }
            pluginCancellables.removeValue(forKey: entry.id)
            _ = runtime.unloadNativePlugin(id: entry.id)

            guard let result = runtime.installPluginArchive(
                id: entry.id,
                archivePath: archivePath,
                expectedSHA256: artifact.sha256
            ) else {
                lastError = "Failed to invoke Rust plugin installer"
                return
            }

            guard result.ok, let info = result.installed else {
                lastError = result.error ?? "Failed to install \(entry.name)"
                return
            }

            quarantinedPlugins.removeValue(forKey: info.id)
            installedInfo[info.id] = info
            do {
                try loadPluginBundle(info)
                loadErrors.removeValue(forKey: info.id)
                if let appex = info.manifest.appExtension {
                    AppExtensionManager.register(bundlePath: info.bundlePath, manifest: appex)
                    if let configPath = runtime.readPluginConfig(id: info.id)?.path {
                        AppExtensionManager.mirrorConfig(tomlPath: configPath, manifest: appex)
                    }
                    loadedPlugins[info.id]?.refreshPermissionStatus()
                }
            } catch {
                loadErrors[info.id] = error.localizedDescription
                lastError = error.localizedDescription
            }
            syncToggleHotkeys()
            stateRevision &+= 1
        } catch {
            lastError = "Failed to install \(entry.name): \(error.localizedDescription)"
        }
    }

    /// Stops all hooks/timers, unloads the `libloading` handle, and removes `<pluginID>.maitilsplugin` from disk.
    public func uninstall(pluginID: String) {
        lastError = nil
        if let info = installedInfo[pluginID], let appex = info.manifest.appExtension {
            AppExtensionManager.unregister(bundlePath: info.bundlePath, manifest: appex)
        }
        if let plugin = loadedPlugins.removeValue(forKey: pluginID) {
            PluginBus.shared.unregister(id: pluginID)
            plugin.shutdown()
        }
        pluginCancellables.removeValue(forKey: pluginID)
        _ = runtime.unloadNativePlugin(id: pluginID)

        guard let result = runtime.uninstallPlugin(id: pluginID) else {
            lastError = "Failed to invoke Rust plugin uninstaller"
            return
        }
        if result.ok {
            installedInfo.removeValue(forKey: pluginID)
            loadErrors.removeValue(forKey: pluginID)
            quarantinedPlugins.removeValue(forKey: pluginID)
        } else {
            lastError = result.error ?? "Failed to uninstall \(pluginID)"
        }
        syncToggleHotkeys()
        stateRevision &+= 1
    }

    /// Fans out an external TOML reload to every loaded plugin.
    public func reloadAllConfigs(_ result: OperationResultDTO) {
        registryURL = result.state.pluginRegistryURL
        registryURLs = result.state.pluginRegistryURLs
        pluginToggleHotkeys = result.state.pluginToggleHotkeys
        pluginsDir = result.state.pluginsDir
        for plugin in loadedPlugins.values {
            plugin.applyExternalReload(result)
        }
        syncToggleHotkeys()
        stateRevision &+= 1
    }

    /// Refreshes permission state across all loaded plugins.
    public func refreshPermissions() {
        for plugin in loadedPlugins.values {
            plugin.refreshPermissionStatus()
        }
        stateRevision &+= 1
    }

    /// Opens the installed plugins folder in Finder.
    public func openPluginsDirectory() {
        guard !pluginsDir.isEmpty else { return }
        let url = URL(fileURLWithPath: pluginsDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    /// Shuts down every loaded plugin and unloads all dynamic libraries cleanly before app exit.
    public func shutdownAll() {
        toggleHotkeyManager.unregisterAll()
        for (id, plugin) in loadedPlugins {
            PluginBus.shared.unregister(id: id)
            plugin.shutdown()
            _ = runtime.unloadNativePlugin(id: id)
        }
        loadedPlugins.removeAll()
        pluginCancellables.removeAll()
    }

    private static func isSecureRemoteURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private static func isValidSHA256Hex(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 64 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)     // 0-9
                || (scalar.value >= 65 && scalar.value <= 70)  // A-F
                || (scalar.value >= 97 && scalar.value <= 102) // a-f
        }
    }

    private func resolveDownloadURL(for raw: String, pluginID: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let localCatalog = localCatalogURL()
        let sourceURL = catalogBaseURLByPluginID[pluginID]
        let isFromLocalCatalog = (localCatalog != nil && sourceURL == localCatalog)

        if isFromLocalCatalog, let catalogDir = localCatalog?.deletingLastPathComponent() {
            // Allow only HTTPS remote URLs or contained relative archive paths next to the dev catalog.
            if let direct = URL(string: trimmed), direct.scheme != nil {
                return Self.isSecureRemoteURL(direct) ? direct : nil
            }
            guard !trimmed.hasPrefix("/"),
                  !trimmed.hasPrefix("-"),
                  !trimmed.contains("\\"),
                  trimmed.split(separator: "/").allSatisfy({ $0 != ".." && $0 != "." }) else {
                return nil
            }
            let canonicalDir = catalogDir.resolvingSymlinksInPath().standardizedFileURL
            let resolved = canonicalDir
                .appendingPathComponent(trimmed)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let prefix = canonicalDir.path.hasSuffix("/") ? canonicalDir.path : canonicalDir.path + "/"
            return resolved.path.hasPrefix(prefix) ? resolved : nil
        }

        if let direct = URL(string: trimmed), direct.scheme != nil {
            return Self.isSecureRemoteURL(direct) ? direct : nil
        }
        if let sourceURL,
           Self.isSecureRemoteURL(sourceURL),
           let resolved = URL(string: trimmed, relativeTo: sourceURL)?.absoluteURL,
           Self.isSecureRemoteURL(resolved) {
            return resolved
        }
        return nil
    }

    private func localCatalogURL() -> URL? {
        let appParent = Bundle.main.bundleURL.deletingLastPathComponent()
        let candidate = appParent.appendingPathComponent("plugins/catalog.json")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Loads a pure-Rust `cdylib` plugin via Rust `libloading` and attaches its matching host capability.
    private func loadPluginBundle(_ info: InstalledPluginDTO) throws {
        guard info.pluginAPIVersion == MaitilsPluginABI.currentVersion else {
            throw NSError(
                domain: "MaitilsPluginHost",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Plugin \(info.id) requires ABI v\(info.pluginAPIVersion), host supports v\(MaitilsPluginABI.currentVersion). Reinstall from Store."
                ]
            )
        }

        let loadResult = runtime.loadNativePlugin(id: info.id)
        guard let loadResult, loadResult.ok else {
            let reason = loadResult?.error ?? "Failed to load native plugin \(info.id)"
            throw NSError(
                domain: "MaitilsPluginHost",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: reason]
            )
        }

        let liveManifest: PluginManifestDTO
        if let payload = loadResult.payload,
           let data = payload.data(using: .utf8) {
            do {
                liveManifest = try JSONDecoder().decode(PluginManifestDTO.self, from: data)
            } catch {
                NSLog("MaitilsPluginHost: failed to decode live manifest for %@: %@", info.id, error.localizedDescription)
                liveManifest = info.manifest
            }
        } else {
            liveManifest = info.manifest
        }

        let capability: any HostPluginCapability
        switch info.id {
        case "kuranne/app-uninstaller":
            capability = AppUninstallerCapability(runtime: runtime)
        case "kuranne/automation":
            capability = AutomationCapability(runtime: runtime)
        case "kuranne/audio-router":
            capability = AudioRouterCapability(
                runtime: runtime,
                onDispatchEvent: { [weak self] event in
                    guard let hosted = self?.loadedPlugins[info.id] as? NativeHostedPlugin else { return }
                    hosted.dispatch(event)
                }
            )
        case "kuranne/menu-action":
            capability = MenuActionCapability(runtime: runtime)
        case "kuranne/menu-bar":
            capability = MenuBarCapability(runtime: runtime)
        case "kuranne/superkey":
            capability = SuperKeyCapability(runtime: runtime, openPluginPage: openFeatureSheet)
        case "kuranne/clipboard":
            capability = ClipboardCapability(runtime: runtime)
        case "kuranne/command-palette":
            capability = CommandPaletteCapability(
                runtime: runtime,
                hostCallbacks: HostCommandCallbacks(
                    openMainTab: openMainTab,
                    openFeatureSheet: openFeatureSheet,
                    reloadAllConfigs: reloadAllConfigsAction,
                    checkForUpdates: checkForUpdatesAction,
                    listLoadedPlugins: { [weak self] in
                        guard let self else { return [] }
                        return self.loadedPlugins
                            .compactMap { id, plugin -> HostCommandCallbacks.LoadedPluginSummary? in
                                guard let manifest = self.installedInfo[id]?.manifest else { return nil }
                                return HostCommandCallbacks.LoadedPluginSummary(
                                    id: id,
                                    name: manifest.name,
                                    systemImage: manifest.systemImage,
                                    isEnabled: plugin.isEnabled
                                )
                            }
                            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    },
                    setPluginEnabled: { [weak self] id, enabled in
                        self?.loadedPlugins[id]?.isEnabled = enabled
                    }
                )
            )
        case "kuranne/drop-shelf":
            capability = DropShelfCapability(runtime: runtime)
        case "kuranne/screen-ocr":
            capability = ScreenOCRCapability(runtime: runtime)
        case "kuranne/window-layout":
            capability = WindowLayoutCapability(
                runtime: runtime,
                onDispatchEvent: { [weak self] event in
                    guard let hosted = self?.loadedPlugins[info.id] as? NativeHostedPlugin else { return }
                    hosted.dispatch(event)
                }
            )
        case "kuranne/workspace-flow":
            capability = WorkspaceFlowCapability(runtime: runtime)
        default:
            capability = GenericPureRustCapability(
                id: info.id,
                bundlePath: info.bundlePath,
                // Preserve channel-specific app_extension bundle IDs written to manifest.toml by build-app.sh.
                appExtension: info.manifest.appExtension ?? liveManifest.appExtension,
                runtime: runtime,
                onDispatchEvent: { [weak self] event in
                    guard let hosted = self?.loadedPlugins[info.id] as? NativeHostedPlugin else { return }
                    hosted.dispatch(event)
                }
            )
        }

        let instance = NativeHostedPlugin(
            id: info.id,
            bundlePath: info.bundlePath,
            manifest: liveManifest,
            runtime: runtime,
            capability: capability,
            openShortcutsAction: { [weak self] in
                self?.openPluginShortcuts(info.id)
            },
            toggleBindingProvider: { [weak self] in
                self?.bindingForPluginToggle(info.id) ?? .unassigned
            },
            localeProvider: { [weak self] in
                self?.effectiveLocale ?? "en"
            }
        )
        loadedPlugins[info.id] = instance
        pluginCancellables[info.id] = instance.stateChangedPublisher
            .sink { [weak self] in
                self?.stateRevision &+= 1
            }
        PluginBus.shared.register(
            id: info.id,
            manifest: liveManifest,
            capability: capability,
            onRefresh: { [weak instance] in
                instance?.notifyLocaleChanged()
            }
        )
    }
}
