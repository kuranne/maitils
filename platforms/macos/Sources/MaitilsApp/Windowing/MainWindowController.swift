import AppKit
import MaitilsBridge
import SwiftUI

/// Owns the main Settings window lifecycle, sizing floor, frame persistence, and zero-leak teardown.
///
/// The hosted SwiftUI `MainWindowView` bridges its `.toolbar` and `.navigationTitle` into the
/// window through `NSHostingController.sceneBridgingOptions` so macOS 27's unified Liquid Glass
/// segmented control renders natively without a competing manual `NSToolbar`.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    static let minimumContentSize = NSSize(width: 780, height: 500)
    static let initialContentSize = NSSize(width: 820, height: 580)

    static var frameAutosaveName: NSWindow.FrameAutosaveName {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
            ? "MaitilsDevMainWindow"
            : "MaitilsMainWindow"
    }

    private let appModel: AppModel
    private var isTearingDown = false

    var isWindowVisible: Bool { window?.isVisible == true }

    init(appModel: AppModel) {
        self.appModel = appModel
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Restores `.regular` activation policy, lazily builds the window if torn down, and brings it to front.
    func showAndActivate() {
        appModel.isMainWindowVisible = true
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        let targetWindow = window ?? buildWindow()
        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Saves the window frame, clears bridged toolbar items before detaching the host controller,
    /// releases the window, and syncs the background Dock activation policy.
    func tearDownWindow() {
        guard !isTearingDown else { return }
        isTearingDown = true
        defer { isTearingDown = false }

        if let current = window {
            current.saveFrame(usingName: Self.frameAutosaveName)
            current.delegate = nil
            current.orderOut(nil)
            // Detach bridged SwiftUI toolbar items before releasing the hosting controller so
            // toolbar observers cannot retain the view hierarchy in background memory.
            current.toolbar = nil
            current.contentViewController = nil
            window = nil
        }

        appModel.isMainWindowVisible = false
        appModel.syncDockActivationPolicy()
    }

    private func buildWindow() -> NSWindow {
        let created = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.initialContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let displayName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "Maitils"
        created.title = displayName
        created.toolbarStyle = .unified
        created.isReleasedWhenClosed = false
        created.delegate = self

        let hosting = NSHostingController(
            rootView: MainWindowView(
                appModel: appModel,
                router: appModel.router,
                plugins: appModel.plugins
            )
        )
        hosting.sizingOptions = []
        hosting.sceneBridgingOptions = [.title, .toolbars]
        created.contentViewController = hosting
        created.toolbar?.allowsUserCustomization = false
        created.contentMinSize = Self.minimumContentSize

        if !created.setFrameUsingName(Self.frameAutosaveName) {
            created.setContentSize(Self.initialContentSize)
            created.center()
        }
        created.setFrameAutosaveName(Self.frameAutosaveName)

        window = created
        return created
    }

    // MARK: - NSWindowDelegate

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let minFrame = sender.frameRect(
            forContentRect: NSRect(origin: .zero, size: Self.minimumContentSize)
        ).size
        return MaitilsWindowPolicy.clampedFrameSize(proposed: frameSize, minimum: minFrame)
    }

    func windowWillClose(_ notification: Notification) {
        tearDownWindow()
    }
}
