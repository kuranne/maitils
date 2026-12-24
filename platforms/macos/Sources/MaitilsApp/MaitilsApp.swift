import AppKit
import Foundation
import MaitilsBridge
import ServiceManagement
import SwiftUI

/// Owns the shared Rust runtime, module controllers, unified file watcher, router, and login state.
@MainActor
final class AppModel: ObservableObject {
    /// Thread-safe handle to the Rust core runtime.
    let runtime: RustRuntime

    /// macOS controller for the `Muactln` (*Music activate link*) module.
    let muactln: MuactlnController

    /// macOS controller for the `Super Key` module.
    let superKey: SuperKeyController

    /// macOS controller for the `Clipboard` (Maccy + Always-on FIFO) module.
    let clipboard: ClipboardController

    /// Floating non-activating Maccy-style clipboard popup controller.
    let clipboardPopup: ClipboardPopupController

    /// Router controlling sidebar selection and search state.
    let router: SettingsRouter

    /// Whether Maitils is registered to launch automatically at user login.
    @Published var launchAtLogin: Bool = false

    /// Most recent error returned by `SMAppService`, if any.
    @Published var launchAtLoginError: String?

    private var configWatcher: ConfigFileWatcher?

    /// Creates the application graph backed by the Rust runtime core and a shared config watcher.
    init() {
        guard let rustRuntime = RustRuntime() else {
            fatalError("Failed to initialize Maitils Rust runtime core")
        }
        self.runtime = rustRuntime
        self.muactln = MuactlnController(runtime: rustRuntime, watchConfigFiles: false)
        self.superKey = SuperKeyController(runtime: rustRuntime)
        let clipController = ClipboardController(runtime: rustRuntime)
        self.clipboard = clipController
        self.clipboardPopup = ClipboardPopupController(clipboard: clipController)
        self.router = SettingsRouter()

        if let state = rustRuntime.getState() {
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
        }

        refreshLoginItemStatus()
    }

    /// Reloads all per-module TOML files from disk and fans out updates to every controller.
    func reloadAllConfigs() {
        guard let result = runtime.reloadConfig() else { return }
        muactln.applyExternalReload(result)
        superKey.applyExternalReload(result)
        clipboard.applyExternalReload(result)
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

    /// Stops watchers, flushes pending config/history saves, and cleans up every module hook.
    func shutdown() {
        configWatcher?.stop()
        configWatcher = nil
        clipboardPopup.hide()
        muactln.shutdown()
        superKey.shutdown()
        clipboard.shutdown()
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
                  !(closingWindow is NSPanel),
                  closingWindow.sheetParent == nil else {
                return
            }
            Task { @MainActor [weak self] in
                guard self != nil else { return }
                // Wait one tick so the closing window finishes updating its visibility state.
                await Task.yield()
                let hasVisibleMainWindow = NSApp.windows.contains {
                    !($0 is NSPanel) && $0.sheetParent == nil && $0.isVisible && $0.canBecomeMain
                }
                if !hasVisibleMainWindow && NSApp.activationPolicy() != .accessory {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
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
            MainWindowView(
                appModel: appModel,
                router: appModel.router,
                muactln: appModel.muactln,
                superKey: appModel.superKey,
                clipboard: appModel.clipboard
            )
            .onAppear {
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
                appDelegate.appModel = appModel
                appDelegate.reopenMainWindow = {
                    openWindow(id: "main")
                }
            }
        }
        .defaultSize(width: 900, height: 640)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            // Single-window host app: disable Cmd+N so duplicate windows cannot be spawned.
            CommandGroup(replacing: .newItem) {}
        }
    }
}
