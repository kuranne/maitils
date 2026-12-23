import AppKit
import Foundation
import MaitilsBridge
import ServiceManagement
import SwiftUI

/// Owns the shared Rust runtime, macOS module controller, router, and launch-at-login state.
@MainActor
final class AppModel: ObservableObject {
    /// Thread-safe handle to the Rust core runtime.
    let runtime: RustRuntime

    /// macOS controller for the `Muactln` (*Music activate link*) module.
    let muactln: MuactlnController

    /// Router controlling sidebar selection and search state.
    let router: SettingsRouter

    /// Whether Maitils is registered to launch automatically at user login.
    @Published var launchAtLogin: Bool = false

    /// Most recent error returned by `SMAppService`, if any.
    @Published var launchAtLoginError: String?

    /// Creates the application graph backed by the Rust runtime core.
    init() {
        guard let rustRuntime = RustRuntime() else {
            fatalError("Failed to initialize Maitils Rust runtime core")
        }
        self.runtime = rustRuntime
        self.muactln = MuactlnController(runtime: rustRuntime)
        self.router = SettingsRouter()
        refreshLoginItemStatus()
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

    /// Flushes pending config saves and stops background subprocesses.
    func shutdown() {
        muactln.shutdown()
    }
}

/// Manages background lifetime when the window closes, Dock reopen, and graceful shutdown.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Weak reference to the shared application model for shutdown cleanup.
    weak var appModel: AppModel?

    /// Callback registered by `MaitilsApp` to reopen the single main window.
    var reopenMainWindow: (() -> Void)?

    /// Keeps Maitils running in the background after closing its main window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Reopens the main window when the user clicks the Dock icon with no visible windows.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            reopenMainWindow?()
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }

    /// Flushes pending writes and stops module subprocesses on application exit.
    func applicationWillTerminate(_ notification: Notification) {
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
                muactln: appModel.muactln
            )
            .onAppear {
                appDelegate.appModel = appModel
                appDelegate.reopenMainWindow = {
                    openWindow(id: "main")
                }
            }
        }
        .defaultSize(width: 860, height: 600)
        .windowResizability(.contentMinSize)
        .commands {
            // Single-window host app: disable Cmd+N so duplicate windows cannot be spawned.
            CommandGroup(replacing: .newItem) {}
        }
    }
}
