import AppKit
import Combine
import Foundation
import MaitilsBridge

/// Loads, installs (SHA-256 verified), updates, and uninstalls `.maitilsplugin` bundles at runtime.
@MainActor
public final class PluginHostManager: ObservableObject {
    /// Shared Rust core runtime handle.
    public let runtime: RustRuntime

    /// Available plugins discovered from local `dist/plugins/catalog.json` or `plugin_registry_url`.
    @Published public private(set) var catalog: [PluginCatalogEntryDTO] = []

    /// Currently loaded live plugin instances keyed by plugin ID.
    @Published public private(set) var loadedPlugins: [String: any MaitilsLoadedPlugin] = [:]

    /// Installed plugin metadata discovered on disk keyed by plugin ID.
    @Published public private(set) var installedInfo: [String: InstalledPluginDTO] = [:]

    /// Plugin IDs currently being downloaded or installed.
    @Published public private(set) var busyPluginIDs: Set<String> = []

    /// Most recent catalog or plugin install/uninstall error message, if any.
    @Published public private(set) var lastError: String?

    /// Directory where `.maitilsplugin` bundles are installed on disk.
    @Published public private(set) var pluginsDir: String = ""

    /// Configured remote registry JSON URL loaded from `general.toml`.
    @Published public private(set) var registryURL: String = ""

    /// Incrementing revision bumped whenever any plugin's visible host state changes.
    @Published public private(set) var stateRevision: UInt64 = 0

    /// Cached factory classes so uninstalling and reinstalling in one session reuses the loaded Mach-O image.
    private var loadedFactories: [String: MaitilsPluginFactory.Type] = [:]
    private var pluginCancellables: [String: AnyCancellable] = [:]
    private var activeCatalogURL: URL?
    private let openFeatureSheet: @MainActor (String) -> Void

    /// Creates a plugin host manager and loads every already-installed `.maitilsplugin` bundle.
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

    /// Scans `pluginsDir` and loads every valid installed `.maitilsplugin` bundle.
    public func loadAllInstalled() {
        let installed = runtime.listInstalledPlugins()
        installedInfo = Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0) })
        for info in installed where loadedPlugins[info.id] == nil {
            do {
                try loadPluginBundle(info)
            } catch {
                lastError = error.localizedDescription
            }
        }
        stateRevision &+= 1
    }

    /// Returns merged catalog + installed entries ordered cleanly by category and name.
    public func displayEntries() -> [PluginCatalogEntryDTO] {
        var byID: [String: PluginCatalogEntryDTO] = [:]
        for entry in catalog {
            byID[entry.id] = entry
        }
        // Keep installed plugins visible even when offline or missing from the remote catalog.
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

        // Prefer a local sibling plugins/catalog.json when running dist/Maitils.app during development.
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
            // Keep installed plugins usable offline; only surface error if catalog is empty.
            if catalog.isEmpty {
                lastError = "Could not reach plugin catalog: \(error.localizedDescription)"
            }
        }
    }

    /// Downloads, verifies SHA-256, installs, and live-loads a plugin without restarting Maitils.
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
            try loadPluginBundle(info)
            stateRevision &+= 1
        } catch {
            lastError = "Failed to install \(entry.name): \(error.localizedDescription)"
        }
    }

    /// Stops all hooks/timers and removes `<pluginID>.maitilsplugin` from disk (keeping TOML config).
    public func uninstall(pluginID: String) {
        lastError = nil
        if let plugin = loadedPlugins.removeValue(forKey: pluginID) {
            plugin.shutdown()
        }
        pluginCancellables.removeValue(forKey: pluginID)

        guard let result = runtime.uninstallPlugin(id: pluginID) else {
            lastError = "Failed to invoke Rust plugin uninstaller"
            return
        }
        if result.ok {
            installedInfo.removeValue(forKey: pluginID)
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

    /// Shuts down every loaded plugin cleanly before app exit.
    public func shutdownAll() {
        for plugin in loadedPlugins.values {
            plugin.shutdown()
        }
        loadedPlugins.removeAll()
        pluginCancellables.removeAll()
    }

    /// Resolves absolute URLs or relative archive filenames against `activeCatalogURL` or sibling `plugins/`.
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

    /// Finds `dist/plugins/catalog.json` next to `dist/Maitils.app` when running locally.
    private func localCatalogURL() -> URL? {
        let appParent = Bundle.main.bundleURL.deletingLastPathComponent()
        let candidate = appParent.appendingPathComponent("plugins/catalog.json")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Dynamically loads a `.maitilsplugin` bundle via `NSBundle` and instantiates its factory.
    private func loadPluginBundle(_ info: InstalledPluginDTO) throws {
        let factoryType: MaitilsPluginFactory.Type
        if let cached = loadedFactories[info.id] {
            factoryType = cached
        } else {
            let url = URL(fileURLWithPath: info.bundlePath)
            guard let bundle = Bundle(url: url) else {
                throw NSError(
                    domain: "MaitilsPluginHost",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Could not open bundle at \(info.bundlePath)"]
                )
            }
            var loadError: NSError?
            if !bundle.isLoaded {
                do {
                    try bundle.loadAndReturnError()
                } catch let error as NSError {
                    loadError = error
                }
            }
            if let loadError {
                throw loadError
            }
            guard let principal = bundle.principalClass as? MaitilsPluginFactory.Type else {
                throw NSError(
                    domain: "MaitilsPluginHost",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Plugin \(info.id) has invalid principal class"]
                )
            }
            loadedFactories[info.id] = principal
            factoryType = principal
        }

        let factory = factoryType.init()
        guard factory.pluginAPIVersion == MaitilsPluginABI.currentVersion else {
            throw NSError(
                domain: "MaitilsPluginHost",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Plugin \(info.id) requires ABI v\(factory.pluginAPIVersion), host supports v\(MaitilsPluginABI.currentVersion)"
                ]
            )
        }

        let context = MaitilsPluginHostContext(
            runtime: runtime,
            openFeatureSheet: openFeatureSheet
        )
        let instance = factory.createPlugin(context: context)
        loadedPlugins[info.id] = instance
        pluginCancellables[info.id] = instance.stateChangedPublisher
            .sink { [weak self] in
                self?.stateRevision &+= 1
            }
    }
}
