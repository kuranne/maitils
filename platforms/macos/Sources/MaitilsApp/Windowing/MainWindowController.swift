import AppKit
import MaitilsBridge
import SwiftUI

/// Owns the main Settings window lifecycle, sizing floor, screen clamping, Space activation,
/// frame persistence, and zero-leak teardown.
///
/// The hosted SwiftUI `MainWindowView` bridges its `.toolbar`, `.searchable`, and `.navigationTitle`
/// through `NSHostingController.sceneBridgingOptions` so macOS 27's unified Liquid Glass controls
/// render natively without a competing manual `NSToolbar`.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    static let minimumContentSize = NSSize(width: 780, height: 500)
    static let initialContentSize = NSSize(width: 860, height: 600)

    static var frameAutosaveName: NSWindow.FrameAutosaveName {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
            ? "MaitilsDevMainWindow"
            : "MaitilsMainWindow"
    }

    private let appModel: AppModel
    private var isTearingDown = false
    private nonisolated(unsafe) var reopenObserver: NSObjectProtocol?

    var isWindowVisible: Bool { window?.isVisible == true }

    init(appModel: AppModel) {
        self.appModel = appModel
        super.init(window: nil)

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: SingleInstance.reopenNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showAndActivate()
            }
        }
    }

    deinit {
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Removes the distributed reopen observer during explicit shutdown.
    func tearDownObserver() {
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
            self.reopenObserver = nil
        }
    }

    /// Restores `.regular` activation policy, lazily builds the window if torn down, keeps it
    /// inside a visible screen, moves off-Space windows to the active Space, and brings it forward.
    func showAndActivate() {
        appModel.isMainWindowVisible = true
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }

        let targetWindow = window ?? buildWindow()
        constrainToVisibleScreen(targetWindow)

        // Never leave `.canJoinAllSpaces` or `.moveToActiveSpace` stuck on a normal managed window.
        var behavior = targetWindow.collectionBehavior
        behavior.remove(.canJoinAllSpaces)
        let shouldHopSpace = targetWindow.isVisible
            && !targetWindow.isOnActiveSpace
            && !targetWindow.styleMask.contains(.fullScreen)
        if shouldHopSpace {
            behavior.insert(.moveToActiveSpace)
        } else {
            behavior.remove(.moveToActiveSpace)
        }
        if behavior != targetWindow.collectionBehavior {
            targetWindow.collectionBehavior = behavior
        }

        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if shouldHopSpace {
            DispatchQueue.main.async { [weak targetWindow] in
                guard let targetWindow else { return }
                var restored = targetWindow.collectionBehavior
                restored.remove(.moveToActiveSpace)
                targetWindow.collectionBehavior = restored
            }
        }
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
        constrainToVisibleScreen(created)
        created.setFrameAutosaveName(Self.frameAutosaveName)

        window = created
        return created
    }

    private func constrainToVisibleScreen(_ targetWindow: NSWindow) {
        let screen = targetWindow.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(targetWindow.frame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visibleFrame = screen?.visibleFrame else { return }
        let minFrame = targetWindow.frameRect(
            forContentRect: NSRect(origin: .zero, size: Self.minimumContentSize)
        ).size
        let constrained = MaitilsWindowPolicy.constrainedFrame(
            targetWindow.frame,
            within: visibleFrame,
            minimumSize: minFrame
        )
        if constrained != targetWindow.frame {
            targetWindow.setFrame(constrained, display: false)
        }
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
