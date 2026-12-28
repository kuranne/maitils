import AppKit
import CoreSpotlight
import Foundation
import MaitilsBridge
import ServiceManagement
import SwiftUI

/// Owns the shared Rust runtime, dynamic plugin host manager, unified config watcher, router, and login state.
@MainActor
final class AppModel: ObservableObject {
    /// Thread-safe handle to the Rust core runtime.
    let runtime: RustRuntime

    /// Router controlling unified toolbar tab selection and modal feature sheet presentation.
    let router: SettingsRouter

    /// Dynamic `.maitilsplugin` loader, installer, and uninstaller.
    let plugins: PluginHostManager

    /// Root XDG configuration directory.
    let configDir: String

    /// Most recent TOML configuration load error, if any.
    @Published var lastConfigError: String?

    /// Whether Maitils is registered to launch automatically at user login.
    @Published var launchAtLogin: Bool = false

    /// Most recent error returned by `SMAppService`, if any.
    @Published var launchAtLoginError: String?

    /// Controls whether the heavy Settings view tree is mounted (torn down while hidden in background).
    @Published var isMainWindowVisible: Bool = true

    /// Whether closing the main window keeps the Maitils icon visible in the macOS Dock.
    @Published var keepDockIconWhenClosed: Bool = false

    private var configWatcher: ConfigFileWatcher?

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
        self.runtime = rustRuntime
        self.router = settingsRouter
        self.plugins = PluginHostManager(
            runtime: rustRuntime,
            openFeatureSheet: { [weak settingsRouter] id in
                settingsRouter?.openFeatureSheet(id)
            },
            openPluginShortcuts: { [weak settingsRouter] id in
                settingsRouter?.openPluginShortcuts(id)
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
                    state.muactlnConfigPath,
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
        guard !isMainWindowVisible else { return }
        let target: NSApplication.ActivationPolicy = keepDockIconWhenClosed ? .regular : .accessory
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
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appModel: AppModel?
    var reopenMainWindow: (() -> Void)?
    private nonisolated(unsafe) var windowCloseObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let closingWindow = note.object as? NSWindow,
                  !(closingWindow is NSPanel) else {
                return
            }
            Task { @MainActor [weak self] in
                guard self != nil else { return }
                await Task.yield()
                let hasVisibleMainWindow = NSApp.windows.contains {
                    !($0 is NSPanel) && $0.sheetParent == nil && $0.isVisible && $0.canBecomeMain
                }
                if !hasVisibleMainWindow {
                    self?.appModel?.isMainWindowVisible = false
                    if self?.appModel?.keepDockIconWhenClosed != true && NSApp.activationPolicy() != .accessory {
                        NSApp.setActivationPolicy(.accessory)
                    }
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        appModel?.isMainWindowVisible = true
        if sender.activationPolicy() != .regular {
            sender.setActivationPolicy(.regular)
        }
        if !flag {
            reopenMainWindow?()
        }
        DispatchQueue.main.async {
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        WorkspaceFlowRegistry.shared.buildDockMenu()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if MusicSpotlightRegistry.shared.handleURL(url) {
                continue
            }
            if KeepAwakeRegistry.shared.handleURL(url) {
                continue
            }
            _ = WorkspaceFlowRegistry.shared.handleURL(url)
        }
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String else {
            return false
        }
        return MusicSpotlightRegistry.shared.handleSpotlightActivity(identifier: identifier)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
        appModel?.shutdown()
    }
}

/// Entry point for the Maitils macOS utility host application.
@main
struct MaitilsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appModel = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Maitils", id: "main") {
            Group {
                if appModel.isMainWindowVisible {
                    MainWindowView(
                        appModel: appModel,
                        router: appModel.router,
                        plugins: appModel.plugins
                    )
                } else {
                    Color.clear
                }
            }
            .frame(minWidth: 780, minHeight: 500)
            .background(WindowMinSizeConfigurator(minSize: NSSize(width: 780, height: 500)))
            .onAppear {
                appModel.isMainWindowVisible = true
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
                appDelegate.appModel = appModel
                appDelegate.reopenMainWindow = {
                    appModel.isMainWindowVisible = true
                    openWindow(id: "main")
                }
            }
        }
        .defaultSize(width: 820, height: 580)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

/// Locks the hosting `NSWindow` minimum size to the full unified toolbar width (Activity Monitor style).
private struct WindowMinSizeConfigurator: NSViewRepresentable {
    let minSize: NSSize

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.contentMinSize = minSize
            window.toolbar?.allowsUserCustomization = false
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window, window.contentMinSize != minSize {
            window.contentMinSize = minSize
        }
    }
}
