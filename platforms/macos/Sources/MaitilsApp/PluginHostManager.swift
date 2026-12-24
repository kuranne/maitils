import AppKit
import Combine
import Foundation
import MaitilsBridge
import SwiftUI

/// Observable revision token shared between `NativeHostedPlugin` and `DeclarativePluginView`.
@MainActor
final class PluginStateProxy: ObservableObject {
    @Published var revision: UInt64 = 0
}

/// Live pure-Rust `.maitilsplugin` loaded by Rust `libloading` and rendered natively via `DeclarativePluginView`.
@MainActor
final class NativeHostedPlugin: MaitilsLoadedPlugin {
    let id: String
    let runtime: RustRuntime
    let capability: any HostPluginCapability
    let stateProxy = PluginStateProxy()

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

    init(id: String, runtime: RustRuntime, capability: any HostPluginCapability) {
        self.id = id
        self.runtime = runtime
        self.capability = capability
        self.cancellable = capability.stateChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.bumpRevision()
            }
    }

    func renderPage() -> Result<PluginUiPageDTO, PluginBridgeError> {
        runtime.renderPluginUI(id: id, contextJSON: capability.contextJSON())
    }

    func dispatch(_ event: PluginUiEventDTO) {
        let contextJSON = capability.contextJSON()
        switch runtime.handlePluginEvent(id: id, contextJSON: contextJSON, event: event) {
        case .success(let effects):
            capability.applyEffects(effects)
            bumpRevision()
        case .failure:
            bumpRevision()
        }
    }

    func makeSettingsSheetView(onUninstall: @escaping @MainActor () -> Void) -> AnyView {
        AnyView(DeclarativePluginView(plugin: self, onUninstall: onUninstall))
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

    func shutdown() {
        capability.shutdown()
    }

    private func bumpRevision() {
        stateProxy.revision &+= 1
        changeSubject.send()
    }
}

/// Loads, installs (SHA-256 verified), updates, and uninstalls pure-Rust `.maitilsplugin` bundles at runtime.
@MainActor
public final class PluginHostManager: ObservableObject {
    /// Shared Rust core runtime handle.
    public let runtime: RustRuntime

    /// Available plugins discovered from local `dist/plugins/catalog.json` or `plugin_registry_url`.
    @Published public private(set) var catalog: [PluginCatalogEntryDTO] = []

    /// Currently loaded live pure-Rust plugin instances keyed by plugin ID.
    @Published public private(set) var loadedPlugins: [String: any MaitilsLoadedPlugin] = [:]

    /// Installed plugin metadata discovered on disk keyed by plugin ID.
    @Published public private(set) var installedInfo: [String: InstalledPluginDTO] = [:]

    /// Plugin IDs currently being downloaded or installed.
    @Published public private(set) var busyPluginIDs: Set<String> = []

    /// Most recent catalog or plugin install/uninstall error message, if any.
    @Published public private(set) var lastError: String?

    /// Per-plugin load error messages (e.g. ABI mismatch) keyed by plugin ID.
    @Published public private(set) var loadErrors: [String: String] = [:]

    /// Directory where `.maitilsplugin` bundles are installed on disk.
    @Published public private(set) var pluginsDir: String = ""

    /// Configured remote registry JSON URL loaded from `general.toml`.
    @Published public private(set) var registryURL: String = ""

    /// Incrementing revision bumped whenever any plugin's visible host state changes.
    @Published public private(set) var stateRevision: UInt64 = 0

    private var pluginCancellables: [String: AnyCancellable] = [:]
    private var activeCatalogURL: URL?
    private let openFeatureSheet: @MainActor (String) -> Void

    /// Creates a plugin host manager and loads every compatible installed pure-Rust `.maitilsplugin`.
    public init(
        runtime: RustRuntime,
        openFeatureSheet: @escaping @MainActor (String) -> Void
    ) {
        self.runtime = runtime
        self.openFeatureSheet = openFeatureSheet

        if let state = runtime.getState() {
            self.pluginsDir = state.pluginsDir
            self.registryURL = state.pluginRegistryURL
        }

        loadAllInstalled()

        Task { @MainActor [weak self] in
            await self?.refreshCatalog()
        }
    }

    /// Scans `pluginsDir` and loads every valid ABI-compatible pure-Rust `.maitilsplugin` bundle.
    public func loadAllInstalled() {
        let installed = runtime.listInstalledPlugins()
        installedInfo = Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0) })
        for info in installed where loadedPlugins[info.id] == nil {
            do {
                try loadPluginBundle(info)
                loadErrors.removeValue(forKey: info.id)
            } catch {
                loadErrors[info.id] = error.localizedDescription
            }
        }
        stateRevision &+= 1
    }

    /// Looks up a catalog entry by plugin identifier, if present in the loaded catalog.
    public func catalogEntry(for id: String) -> PluginCatalogEntryDTO? {
        catalog.first { $0.id == id }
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

    /// Returns unique sorted categories declared by available plugins (no hardcoded categories).
    public func dynamicCategories() -> [String] {
        let categories = Set(
            catalog
                .map { $0.category.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        return categories.sorted()
    }

    /// Returns catalog entries matching an optional search query and dynamic category filter.
    public func storeEntries(search: String, category: String?) -> [PluginCatalogEntryDTO] {
        let trimmedQuery = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selectedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog
            .filter { entry in
                if let selectedCategory, !selectedCategory.isEmpty, entry.category != selectedCategory {
                    return false
                }
                guard !trimmedQuery.isEmpty else { return true }
                return entry.name.lowercased().contains(trimmedQuery)
                    || entry.summary.lowercased().contains(trimmedQuery)
                    || entry.category.lowercased().contains(trimmedQuery)
                    || entry.id.lowercased().contains(trimmedQuery)
            }
            .sorted(by: Self.sortEntries)
    }

    private func makeEntry(from info: InstalledPluginDTO) -> PluginCatalogEntryDTO {
        PluginCatalogEntryDTO(
            id: info.id,
            name: info.manifest.name,
            category: info.manifest.category,
            version: info.version,
            pluginAPIVersion: info.pluginAPIVersion,
            summary: info.manifest.summary,
            systemImage: info.manifest.systemImage,
            tint: info.manifest.tint,
            downloadURL: "",
            sha256: "",
            permissions: info.manifest.permissions
        )
    }

    private static func sortEntries(_ lhs: PluginCatalogEntryDTO, _ rhs: PluginCatalogEntryDTO) -> Bool {
        if lhs.category == rhs.category {
            return lhs.name < rhs.name
        }
        return lhs.category < rhs.category
    }

    /// Refreshes the plugin catalog from a sibling `dist/plugins/catalog.json` (dev) or `registryURL`.
    public func refreshCatalog() async {
        lastError = nil
        if let state = runtime.getState() {
            registryURL = state.pluginRegistryURL
            pluginsDir = state.pluginsDir
        }

        if let localURL = localCatalogURL(),
           let data = try? Data(contentsOf: localURL),
           let decoded = try? JSONDecoder().decode(PluginCatalogDTO.self, from: data) {
            activeCatalogURL = localURL
            catalog = decoded.plugins
            return
        }

        guard let remoteURL = URL(string: registryURL), !registryURL.isEmpty else {
            return
        }

        do {
            let (data, response) = try await URLSession.shared.data(from: remoteURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                lastError = "Catalog request failed (HTTP \(http.statusCode))"
                return
            }
            let decoded = try JSONDecoder().decode(PluginCatalogDTO.self, from: data)
            activeCatalogURL = remoteURL
            catalog = decoded.plugins
        } catch {
            if catalog.isEmpty {
                lastError = "Could not reach plugin catalog: \(error.localizedDescription)"
            }
        }
    }

    /// Downloads, verifies SHA-256, installs, and live-loads a pure-Rust plugin without restarting Maitils.
    public func install(entry: PluginCatalogEntryDTO) async {
        guard !busyPluginIDs.contains(entry.id) else { return }
        busyPluginIDs.insert(entry.id)
        lastError = nil
        defer { busyPluginIDs.remove(entry.id) }

        guard let url = resolveDownloadURL(for: entry.downloadURL) else {
            lastError = "Invalid download URL for \(entry.name)"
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
                let stagingURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("maitils-\(entry.id)-\(UUID().uuidString).tar.gz")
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
                existing.shutdown()
            }
            pluginCancellables.removeValue(forKey: entry.id)
            _ = runtime.unloadNativePlugin(id: entry.id)

            guard let result = runtime.installPluginArchive(
                id: entry.id,
                archivePath: archivePath,
                expectedSHA256: entry.sha256
            ) else {
                lastError = "Failed to invoke Rust plugin installer"
                return
            }

            guard result.ok, let info = result.installed else {
                lastError = result.error ?? "Failed to install \(entry.name)"
                return
            }

            installedInfo[info.id] = info
            do {
                try loadPluginBundle(info)
                loadErrors.removeValue(forKey: info.id)
            } catch {
                loadErrors[info.id] = error.localizedDescription
                lastError = error.localizedDescription
            }
            stateRevision &+= 1
        } catch {
            lastError = "Failed to install \(entry.name): \(error.localizedDescription)"
        }
    }

    /// Stops all hooks/timers, unloads the `libloading` handle, and removes `<pluginID>.maitilsplugin` from disk.
    public func uninstall(pluginID: String) {
        lastError = nil
        if let plugin = loadedPlugins.removeValue(forKey: pluginID) {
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
        } else {
            lastError = result.error ?? "Failed to uninstall \(pluginID)"
        }
        stateRevision &+= 1
    }

    /// Fans out an external TOML reload to every loaded plugin.
    public func reloadAllConfigs(_ result: OperationResultDTO) {
        registryURL = result.state.pluginRegistryURL
        pluginsDir = result.state.pluginsDir
        for plugin in loadedPlugins.values {
            plugin.applyExternalReload(result)
        }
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
        for (id, plugin) in loadedPlugins {
            plugin.shutdown()
            _ = runtime.unloadNativePlugin(id: id)
        }
        loadedPlugins.removeAll()
        pluginCancellables.removeAll()
    }

    private func resolveDownloadURL(for raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = URL(string: trimmed), direct.scheme != nil {
            return direct
        }
        if let activeCatalogURL,
           let resolved = URL(string: trimmed, relativeTo: activeCatalogURL)?.absoluteURL {
            return resolved
        }
        if let catalogDir = localCatalogURL()?.deletingLastPathComponent() {
            return catalogDir.appendingPathComponent(trimmed)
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

        let capability: any HostPluginCapability
        switch info.id {
        case "music-action":
            capability = MusicActionCapability(runtime: runtime)
        case "superkey":
            capability = SuperKeyCapability(runtime: runtime, openPluginPage: openFeatureSheet)
        case "clipboard":
            capability = ClipboardCapability(runtime: runtime)
        default:
            capability = GenericPureRustCapability(id: info.id)
        }

        let instance = NativeHostedPlugin(id: info.id, runtime: runtime, capability: capability)
        loadedPlugins[info.id] = instance
        pluginCancellables[info.id] = instance.stateChangedPublisher
            .sink { [weak self] in
                self?.stateRevision &+= 1
            }
    }
}
