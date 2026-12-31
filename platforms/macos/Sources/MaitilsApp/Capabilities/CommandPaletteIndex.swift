import AppKit
import Foundation
import MaitilsBridge

/// Event-driven pre-warmed command index assembling `PluginBus` actions, dynamic options,
/// Maitils host controls, and installed macOS applications with zero polling.
@MainActor
final class CommandPaletteIndex {
    private var cachedApps: [PaletteItem] = []
    private var hasScannedApps = false
    private var isScanningApps = false

    /// All currently indexed items filtered by the user's source toggles.
    func buildAllItems(
        includeApps: Bool,
        includePluginActions: Bool,
        includeHostCommands: Bool,
        hostCallbacks: HostCommandCallbacks
    ) -> [PaletteItem] {
        var items: [PaletteItem] = []

        if includePluginActions {
            items.append(contentsOf: buildPluginBusItems())
        }
        if includeHostCommands {
            items.append(contentsOf: buildHostCommandItems(hostCallbacks: hostCallbacks))
        }
        if includeApps {
            items.append(contentsOf: cachedApps)
        }
        return items
    }

    var cachedAppCount: Int { cachedApps.count }

    /// Scans `/Applications`, `~/Applications`, and `/System/Applications` off the main actor.
    func refreshAppsIfNeeded(force: Bool = false, onUpdated: (@MainActor () -> Void)? = nil) {
        if !force && (hasScannedApps || isScanningApps) {
            return
        }
        isScanningApps = true
        Task {
            let discovered = await Task.detached(priority: .utility) { () -> [PaletteItem] in
                let fm = FileManager.default
                let home = fm.homeDirectoryForCurrentUser.path
                let roots = [
                    "/Applications",
                    "\(home)/Applications",
                    "/System/Applications",
                    "/System/Applications/Utilities",
                ]
                var seen = Set<String>()
                var results: [PaletteItem] = []

                for root in roots {
                    guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
                    for name in entries where name.hasSuffix(".app") {
                        let fullPath = (root as NSString).appendingPathComponent(name)
                        guard seen.insert(fullPath).inserted else { continue }
                        let display = Self.readAppDisplayName(at: fullPath)
                        let bundleID = Self.readBundleID(at: fullPath)
                        results.append(
                            PaletteItem(
                                id: "app:\(fullPath)",
                                title: display,
                                subtitle: fullPath,
                                keywords: "app application open launch \(bundleID)",
                                category: .app,
                                systemImage: "app.fill",
                                appIconPath: fullPath,
                                badgeText: "App",
                                urlExample: nil,
                                ownerPluginID: nil,
                                payload: .openApp(path: fullPath)
                            )
                        )
                    }
                }
                return results.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            }.value

            self.cachedApps = discovered
            self.hasScannedApps = true
            self.isScanningApps = false
            onUpdated?()
        }
    }

    // MARK: - PluginBus Dynamic Discovery (Zero Hardcoding)

    private func buildPluginBusItems() -> [PaletteItem] {
        let locale = AppLocale.effectiveLanguageCode()
        var items: [PaletteItem] = []

        for entry in PluginBus.shared.allAutomationActions {
            // Avoid suggesting opening the palette from inside itself.
            if entry.pluginID == "kuranne/command-palette" && entry.spec.action == "open_palette" {
                continue
            }

            let actionLabel = entry.spec.localizedLabel(for: locale)
            let params = entry.spec.params

            if params.isEmpty {
                items.append(
                    PaletteItem(
                        id: "bus:\(entry.pluginID).\(entry.spec.action)",
                        title: actionLabel,
                        subtitle: entry.pluginName,
                        keywords: "\(entry.pluginName) \(entry.pluginID) \(entry.spec.action)",
                        category: .pluginAction,
                        systemImage: entry.spec.systemImage,
                        appIconPath: nil,
                        badgeText: entry.pluginName,
                        urlExample: nil,
                        ownerPluginID: entry.pluginID,
                        payload: .pluginAction(pluginID: entry.pluginID, action: entry.spec.action, params: [:])
                    )
                )
            } else if params.count == 1,
                      let param = params.first,
                      param.kind == "dynamic_select",
                      let sourceKey = param.dynamicSource {
                let options = PluginBus.shared.dynamicOptions(for: sourceKey)
                for opt in options {
                    let optLabel = opt.localizedLabel(for: locale)
                    items.append(
                        PaletteItem(
                            id: "bus:\(entry.pluginID).\(entry.spec.action):\(opt.value)",
                            title: "\(actionLabel): \(optLabel)",
                            subtitle: entry.pluginName,
                            keywords: "\(entry.pluginName) \(actionLabel) \(optLabel) \(opt.value)",
                            category: .dynamicPluginAction,
                            systemImage: entry.spec.systemImage,
                            appIconPath: nil,
                            badgeText: entry.pluginName,
                            urlExample: nil,
                            ownerPluginID: entry.pluginID,
                            payload: .pluginAction(
                                pluginID: entry.pluginID,
                                action: entry.spec.action,
                                params: [param.key: .string(opt.value)]
                            )
                        )
                    )
                }
            } else if params.count == 1,
                      let param = params.first,
                      param.kind == "text" || param.kind == "string" {
                let paramLabel = param.localizedLabel(for: locale)
                items.append(
                    PaletteItem(
                        id: "bus-arg:\(entry.pluginID).\(entry.spec.action)",
                        title: actionLabel,
                        subtitle: "\(entry.pluginName) · \(paramLabel)",
                        keywords: "\(entry.pluginName) \(entry.spec.action) \(paramLabel)",
                        category: .pluginAction,
                        systemImage: entry.spec.systemImage,
                        appIconPath: nil,
                        badgeText: "Tab…",
                        urlExample: nil,
                        ownerPluginID: entry.pluginID,
                        payload: .pluginActionNeedsArg(
                            pluginID: entry.pluginID,
                            pluginName: entry.pluginName,
                            action: entry.spec.action,
                            paramKey: param.key,
                            paramLabel: paramLabel,
                            paramPlaceholder: param.placeholder ?? ""
                        )
                    )
                )
            } else if params.count == 1,
                      let param = params.first,
                      param.kind == "select",
                      !param.options.isEmpty {
                for opt in param.options {
                    let optLabel = opt.localizedLabel(for: locale)
                    items.append(
                        PaletteItem(
                            id: "bus:\(entry.pluginID).\(entry.spec.action):\(opt.value)",
                            title: "\(actionLabel): \(optLabel)",
                            subtitle: entry.pluginName,
                            keywords: "\(entry.pluginName) \(actionLabel) \(optLabel) \(opt.value)",
                            category: .dynamicPluginAction,
                            systemImage: entry.spec.systemImage,
                            appIconPath: nil,
                            badgeText: entry.pluginName,
                            urlExample: nil,
                            ownerPluginID: entry.pluginID,
                            payload: .pluginAction(
                                pluginID: entry.pluginID,
                                action: entry.spec.action,
                                params: [param.key: .string(opt.value)]
                            )
                        )
                    )
                }
            }
        }

        // Attach matching URL action examples for ⌘K Copy URL convenience.
        let urlByPlugin = Dictionary(grouping: PluginBus.shared.allUrlActions, by: \.pluginID)
        return items.map { item in
            guard let pid = item.ownerPluginID,
                  case .pluginAction(_, let action, _) = item.payload,
                  let match = urlByPlugin[pid]?.first(where: { $0.spec.action == action }) else {
                return item
            }
            return PaletteItem(
                id: item.id,
                title: item.title,
                subtitle: item.subtitle,
                keywords: item.keywords,
                category: item.category,
                systemImage: item.systemImage,
                appIconPath: item.appIconPath,
                badgeText: item.badgeText,
                urlExample: match.spec.example,
                ownerPluginID: item.ownerPluginID,
                payload: item.payload
            )
        }
    }

    // MARK: - Host Commands

    private func buildHostCommandItems(hostCallbacks: HostCommandCallbacks) -> [PaletteItem] {
        var items: [PaletteItem] = [
            PaletteItem(
                id: "host:open-installed",
                title: L10n.tr("Open Maitils — Installed"),
                subtitle: "Maitils",
                keywords: "maitils installed features home",
                category: .hostCommand,
                systemImage: "square.grid.2x2",
                appIconPath: nil,
                badgeText: "Host",
                urlExample: nil,
                ownerPluginID: nil,
                payload: .openMainTab(.installed)
            ),
            PaletteItem(
                id: "host:open-store",
                title: L10n.tr("Open Maitils — Store"),
                subtitle: "Maitils",
                keywords: "maitils store install plugins",
                category: .hostCommand,
                systemImage: "bag",
                appIconPath: nil,
                badgeText: "Host",
                urlExample: nil,
                ownerPluginID: nil,
                payload: .openMainTab(.store)
            ),
            PaletteItem(
                id: "host:open-shortcuts",
                title: L10n.tr("Open Maitils — Shortcuts"),
                subtitle: "Maitils",
                keywords: "maitils shortcuts hotkeys keybindings",
                category: .hostCommand,
                systemImage: "command",
                appIconPath: nil,
                badgeText: "Host",
                urlExample: nil,
                ownerPluginID: nil,
                payload: .openMainTab(.shortcuts)
            ),
            PaletteItem(
                id: "host:open-settings",
                title: L10n.tr("Open Maitils — Settings"),
                subtitle: "Maitils",
                keywords: "maitils settings preferences general",
                category: .hostCommand,
                systemImage: "gearshape",
                appIconPath: nil,
                badgeText: "Host",
                urlExample: nil,
                ownerPluginID: nil,
                payload: .openMainTab(.settings)
            ),
            PaletteItem(
                id: "host:reload-config",
                title: L10n.tr("Reload Config"),
                subtitle: "Maitils",
                keywords: "maitils reload toml config refresh",
                category: .hostCommand,
                systemImage: "arrow.clockwise",
                appIconPath: nil,
                badgeText: "Host",
                urlExample: nil,
                ownerPluginID: nil,
                payload: .reloadAllConfigs
            ),
            PaletteItem(
                id: "host:check-updates",
                title: L10n.tr("Check for Updates…"),
                subtitle: "Maitils",
                keywords: "maitils update version release github",
                category: .hostCommand,
                systemImage: "arrow.down.circle",
                appIconPath: nil,
                badgeText: "Host",
                urlExample: nil,
                ownerPluginID: nil,
                payload: .checkForUpdates
            ),
        ]

        for plugin in hostCallbacks.listLoadedPlugins() {
            items.append(
                PaletteItem(
                    id: "host:settings:\(plugin.id)",
                    title: String(format: L10n.tr("Open %@ Settings"), plugin.name),
                    subtitle: plugin.id,
                    keywords: "settings configure plugin \(plugin.name) \(plugin.id)",
                    category: .hostCommand,
                    systemImage: plugin.systemImage,
                    appIconPath: nil,
                    badgeText: "Settings",
                    urlExample: nil,
                    ownerPluginID: plugin.id,
                    payload: .openPluginSettings(pluginID: plugin.id)
                )
            )
            let toggleVerb = plugin.isEnabled ? L10n.tr("Disable") : L10n.tr("Enable")
            items.append(
                PaletteItem(
                    id: "host:toggle:\(plugin.id)",
                    title: "\(toggleVerb) \(plugin.name)",
                    subtitle: plugin.id,
                    keywords: "toggle enable disable plugin \(plugin.name) \(plugin.id)",
                    category: .hostCommand,
                    systemImage: plugin.isEnabled ? "power.circle" : "power.circle.fill",
                    appIconPath: nil,
                    badgeText: plugin.isEnabled ? "On" : "Off",
                    urlExample: nil,
                    ownerPluginID: plugin.id,
                    payload: .togglePlugin(pluginID: plugin.id, targetEnabled: !plugin.isEnabled)
                )
            )
        }

        return items
    }

    // MARK: - App Metadata Helpers

    nonisolated private static func readAppDisplayName(at path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            if let display = plist["CFBundleDisplayName"] as? String, !display.isEmpty {
                return display
            }
            if let name = plist["CFBundleName"] as? String, !name.isEmpty {
                return name
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }

    nonisolated private static func readBundleID(at path: String) -> String {
        let plistURL = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["CFBundleIdentifier"] as? String else {
            return ""
        }
        return id
    }
}
