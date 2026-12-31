import AppKit
import Foundation
import MaitilsBridge
import Observation
import ServiceManagement
import SwiftUI

/// Owns the shared Rust runtime, dynamic plugin host manager, unified config watcher, router, and login state.
@Observable
@MainActor
final class AppModel {
    /// Thread-safe handle to the Rust core runtime.
    let runtime: RustRuntime

    /// Router controlling unified toolbar tab selection and modal feature sheet presentation.
    let router: SettingsRouter

    /// Dynamic `.maitilsplugin` loader, installer, and uninstaller.
    let plugins: PluginHostManager

    /// On-demand, SHA-256 verified GitHub Releases self-updater.
    let updater = AppUpdater()

    /// Root XDG configuration directory.
    let configDir: String

    /// Most recent TOML configuration load error, if any.
    var lastConfigError: String?

    /// Whether Maitils is registered to launch automatically at user login.
    var launchAtLogin: Bool = false

    /// Most recent error returned by `SMAppService`, if any.
    var launchAtLoginError: String?

    /// Controls whether the main Settings window is currently presented.
    var isMainWindowVisible: Bool = true

    /// Whether closing the main window keeps the Maitils icon visible in the macOS Dock.
    var keepDockIconWhenClosed: Bool = false

    /// Invoked when a background plugin or shortcut requests presenting the main window.
    @ObservationIgnored
    var onRequestShowMainWindow: (() -> Void)? {
        didSet {
            showWindowBox.handler = onRequestShowMainWindow
        }
    }

    @ObservationIgnored private let showWindowBox = MainWindowRequestBox()
    @ObservationIgnored private let reloadConfigBox = MainWindowRequestBox()
    @ObservationIgnored private var configWatcher: ConfigFileWatcher?

    /// Creates the application graph backed by the Rust runtime core and dynamic plugin host.
    init() {
        // Automatically isolate config, data, and plugins when running the Dev app flavor.
        if Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true,
           ProcessInfo.processInfo.environment["MAITILS_APP_DIR"] == nil {
            setenv("MAITILS_APP_DIR", "maitils-dev", 0)
        }

        guard let rustRuntime = RustRuntime() else {
            fatalError("Failed to initialize Maitils Rust runtime core")
        }
        let settingsRouter = SettingsRouter()
        let requestBox = showWindowBox
        let reloadBox = reloadConfigBox
        let updaterRef = self.updater
        self.runtime = rustRuntime
        self.router = settingsRouter
        self.plugins = PluginHostManager(
            runtime: rustRuntime,
            openFeatureSheet: { [weak settingsRouter, weak requestBox] id in
                settingsRouter?.openFeatureSheet(id)
                requestBox?.handler?()
            },
            openPluginShortcuts: { [weak settingsRouter, weak requestBox] id in
                settingsRouter?.openPluginShortcuts(id)
                requestBox?.handler?()
            },
            openMainTab: { [weak settingsRouter, weak requestBox] tab in
                settingsRouter?.navigate(to: tab)
                requestBox?.handler?()
            },
            reloadAllConfigsAction: { [weak reloadBox] in
                reloadBox?.handler?()
            },
            checkForUpdatesAction: { [weak updaterRef] in
                Task { await updaterRef?.checkForUpdates() }
            }
        )

        if let state = rustRuntime.getState() {
            self.configDir = state.configDir
            self.lastConfigError = state.lastConfigError
            self.keepDockIconWhenClosed = state.keepDockIconWhenClosed
            let watcher = ConfigFileWatcher(
                configDir: state.configDir,
                filePaths: [
                    state.generalConfigPath,
                    state.superKeyConfigPath,
                    state.clipboardConfigPath,
                ]
            ) { [weak self] in
                self?.reloadAllConfigs()
            }
            watcher.start()
            self.configWatcher = watcher
        } else {
            self.configDir = ""
        }

        refreshLoginItemStatus()
        reloadBox.handler = { [weak self] in
            self?.reloadAllConfigs()
        }
    }

    /// Reloads all per-module TOML files from disk and fans out updates to every loaded plugin.
    func reloadAllConfigs() {
        guard let result = runtime.reloadConfig() else { return }
        lastConfigError = result.error ?? result.state.lastConfigError
        keepDockIconWhenClosed = result.state.keepDockIconWhenClosed
        syncDockActivationPolicy()
        plugins.reloadAllConfigs(result)
    }

    /// Persists whether closing the main window keeps the Maitils icon in the Dock.
    func setKeepDockIconWhenClosed(_ enabled: Bool) {
        guard let state = runtime.getState() else { return }
        let primary = state.pluginRegistryURL
        let extras = state.pluginRegistryURLs.filter { $0 != primary }
        if let res = runtime.saveGeneralConfig(
            GeneralConfigDTO(
                pluginRegistryURL: primary,
                pluginRegistryURLs: extras,
                pluginToggleHotkeys: state.pluginToggleHotkeys,
                keepDockIconWhenClosed: enabled
            )
        ) {
            keepDockIconWhenClosed = res.state.keepDockIconWhenClosed
        } else {
            keepDockIconWhenClosed = enabled
        }
        syncDockActivationPolicy()
    }

    /// Updates `NSApp` activation policy when the main window is closed based on `keepDockIconWhenClosed`.
    func syncDockActivationPolicy() {
        let target = MaitilsWindowPolicy.activationPolicy(
            isMainWindowVisible: isMainWindowVisible,
            keepDockIconWhenClosed: keepDockIconWhenClosed
        )
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }

    /// Opens the root Maitils XDG configuration directory in Finder.
    func openConfigDirectory() {
        guard !configDir.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configDir, isDirectory: true))
    }

    /// Reads the current launch-at-login registration state from `SMAppService`.
    func refreshLoginItemStatus() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    /// Enables or disables launch-at-login registration for Maitils.
    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLoginItemStatus()
    }

    /// Stops watchers and cleanly shuts down every loaded plugin.
    func shutdown() {
        configWatcher?.stop()
        configWatcher = nil
        plugins.shutdownAll()
    }
}

/// Manages background lifetime, dynamic Dock visibility when closed, reopen, and graceful shutdown.
/// Lightweight reference box forwarding background window-show requests without pre-init `self` capture.
@MainActor
private final class MainWindowRequestBox {
    var handler: (() -> Void)?
}

/// Manages AppKit lifecycle, main menu, main window controller, Dock visibility, reopen, and shutdown.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appModel: AppModel!
    private var mainWindowController: MainWindowController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        let windowController = MainWindowController(appModel: model)
        model.onRequestShowMainWindow = { [weak windowController] in
            windowController?.showAndActivate()
        }
        self.appModel = model
        self.mainWindowController = windowController

        NSApp.mainMenu = MainMenuBuilder.build(target: self)
        windowController.showAndActivate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindowController?.showAndActivate()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        WorkspaceFlowRegistry.shared.buildDockMenu()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            _ = PluginBus.shared.dispatchURL(url, bypassExternalGate: false)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        mainWindowController?.tearDownObserver()
        mainWindowController?.tearDownWindow()
        appModel?.shutdown()
        SingleInstance.release()
    }

    // MARK: - Main Menu Actions

    @objc func openSettingsPane(_ sender: Any?) {
        appModel?.router.openSettings(.general)
        mainWindowController?.showAndActivate()
    }

    @objc func focusSearch(_ sender: Any?) {
        if let uninstaller = AppUninstallerWindowController.active,
           uninstaller.window === NSApp.keyWindow {
            uninstaller.activateSearch()
            return
        }
        mainWindowController?.showAndActivate()
        appModel?.router.activateSearch()
    }

    @objc func navigateBack(_ sender: Any?) {
        appModel?.router.goBack()
    }

    @objc func navigateForward(_ sender: Any?) {
        appModel?.router.goForward()
    }

    @objc func reloadAllConfigs(_ sender: Any?) {
        appModel?.reloadAllConfigs()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        appModel?.router.openSettings(.diagnosticsAndAbout)
        mainWindowController?.showAndActivate()
        Task { await appModel?.updater.checkForUpdates() }
    }
}

/// Entry point for the Maitils macOS utility host application backed by AppKit lifecycle ownership.
@main
struct MaitilsApp {
    @MainActor
    static func main() {
        SingleInstance.claimOrForwardAndExit()
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
