import AppKit
import Foundation
import MaitilsBridge

/// Live behavior configuration consumed by `MenuBarManager`.
struct MenuBarSettings: Equatable, Sendable {
    var hiddenApps: [String] = []
    var showOnHover: Bool = true
    var hoverDelaySecs: Double = 0.2
    var showOnScroll: Bool = true
    var invertScrollDirection: Bool = false
    var iconStyle: String = "chevron"
    var autoRehide: Bool = true
    var autoRehideDelaySecs: Double = 3.0
    var rehideOnClickOutside: Bool = true
}

/// Manages a single toggle arrow (`<` / `>`) and hides selected app menu bar icons natively
/// via macOS 27's `MenuBarClientCore` (`MBAssessmentModeAssertion`) allowlist engine.
///
/// Creates its `NSStatusItem` only while enabled and releases both the assertion and status item
/// immediately on `stop()`. Requires zero Accessibility or Screen Recording permissions.
@MainActor
final class MenuBarManager: NSObject {
    private static let toggleAutosaveName = "MaitilsMenuBarToggle"
    private static let toggleLength: CGFloat = 22.0
    private static let scrollCooldownSecs: TimeInterval = 0.35
    private static let outsideClickGraceSecs: TimeInterval = 0.35

    private var toggleItem: NSStatusItem?
    private var settings = MenuBarSettings()
    private var workspaceOverride: String = "keep"
    private var isStarted = false

    private var activeAssertion: AnyObject?
    private var pendingAssertion: AnyObject?
    private var requestedAllowed: [String]?
    private var assertionGeneration: UInt64 = 0
    private var activationTimeoutTask: Task<Void, Never>?

    private(set) var isHidden = false
    private(set) var lastAction = ""

    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalScrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var appActivateObserver: NSObjectProtocol?
    private var appLaunchObserver: NSObjectProtocol?
    private var appTerminateObserver: NSObjectProtocol?

    private var hoverTask: Task<Void, Never>?
    private var rehideTask: Task<Void, Never>?
    private var lastScrollFlipDate: Date = .distantPast
    private var lastShownDate: Date = .distantPast
    private var interactingWithMenuItem = false

    private let onStateChanged: @MainActor () -> Void

    init(onStateChanged: @escaping @MainActor () -> Void) {
        self.onStateChanged = onStateChanged
        super.init()
    }

    func start(settings: MenuBarSettings) {
        self.settings = settings
        guard !isStarted else {
            updateVisuals()
            return
        }
        isStarted = true

        Self.seedPreferredPositionIfUnset(0.0, for: Self.toggleAutosaveName)
        let toggle = NSStatusBar.system.statusItem(withLength: Self.toggleLength)
        toggle.autosaveName = Self.toggleAutosaveName
        if let button = toggle.button {
            button.target = self
            button.action = #selector(handleToggleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Maitils Menu Bar (Click to toggle, Right-click for options)"
        }
        toggleItem = toggle

        installMonitors()
        applyWorkspaceOverrideIfNeeded()
        updateVisuals()
        lastAction = MenuBarNativeBridge.isAvailable ? "Active" : "MenuBarClientCore unavailable"
        onStateChanged()
    }

    func stop() {
        guard isStarted || toggleItem != nil || activeAssertion != nil || pendingAssertion != nil else { return }
        isStarted = false
        cancelTimers()
        removeMonitors()
        releaseAssertions()
        interactingWithMenuItem = false
        isHidden = false
        workspaceOverride = "keep"

        removePreservingPosition(&toggleItem, autosaveName: Self.toggleAutosaveName)
        lastAction = "Stopped"
        onStateChanged()
    }

    func applySettings(_ newSettings: MenuBarSettings) {
        let hiddenListChanged = settings.hiddenApps != newSettings.hiddenApps
        settings = newSettings
        guard isStarted else { return }

        if !settings.autoRehide {
            rehideTask?.cancel()
            rehideTask = nil
        }
        if !settings.showOnHover {
            hoverTask?.cancel()
            hoverTask = nil
        }

        if isHidden && hiddenListChanged {
            if settings.hiddenApps.isEmpty {
                show(reason: "List cleared")
                return
            }
            refreshAssertionIfNeeded()
        }

        updateVisuals()
        onStateChanged()
    }

    func setWorkspaceOverride(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "hide":
            workspaceOverride = "hide"
            if isStarted { hide(reason: "Workspace override") }
        case "show":
            workspaceOverride = "show"
            if isStarted { show(reason: "Workspace override") }
        default:
            workspaceOverride = "keep"
            if isStarted, !isHidden {
                scheduleRehideIfEligible()
            }
        }
        onStateChanged()
    }

    func toggle() {
        guard isStarted else { return }
        if isHidden {
            show(reason: "Toggle")
        } else {
            hide(reason: "Toggle")
        }
    }

    func show(reason: String = "Manual") {
        guard isStarted else { return }
        cancelTimers()
        releaseAssertions()

        isHidden = false
        interactingWithMenuItem = false
        lastShownDate = Date()
        updateVisuals()
        lastAction = "Shown (\(reason))"
        onStateChanged()
    }

    func hide(reason: String = "Manual") {
        guard isStarted else { return }
        cancelTimers()
        interactingWithMenuItem = false

        guard MenuBarNativeBridge.isAvailable else {
            isHidden = false
            updateVisuals()
            lastAction = "MenuBarClientCore unavailable on this macOS"
            onStateChanged()
            return
        }

        guard !settings.hiddenApps.isEmpty else {
            isHidden = false
            updateVisuals()
            lastAction = "Add apps in Hidden Apps first"
            onStateChanged()
            return
        }

        isHidden = true
        updateVisuals()
        refreshAssertionIfNeeded(force: true)
        lastAction = "Hidden (\(reason))"
        onStateChanged()
    }

    // MARK: - Native MenuBarClientCore Assertion Lifecycle

    private func refreshAssertionIfNeeded(force: Bool = false) {
        guard isStarted, isHidden, MenuBarNativeBridge.isAvailable, !settings.hiddenApps.isEmpty else {
            return
        }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        let allowed = MenuBarGestureMath.allowedBundleIDs(
            runningBundleIDs: running,
            hiddenBundleIDs: settings.hiddenApps,
            hostBundleID: Bundle.main.bundleIdentifier
        )
        if !force && allowed == requestedAllowed && (activeAssertion != nil || pendingAssertion != nil) {
            return
        }

        assertionGeneration &+= 1
        let generation = assertionGeneration
        activationTimeoutTask?.cancel()
        activationTimeoutTask = nil

        if let pending = pendingAssertion {
            MenuBarNativeBridge.invalidate(pending)
            pendingAssertion = nil
        }
        requestedAllowed = allowed

        guard let token = MenuBarNativeBridge.activate(allowedBundleIDs: allowed, completion: { [weak self] errorMessage in
            Task { @MainActor [weak self] in
                guard let self, generation == self.assertionGeneration else { return }
                self.activationTimeoutTask?.cancel()
                self.activationTimeoutTask = nil

                let confirmed = self.pendingAssertion
                self.pendingAssertion = nil

                if let errorMessage {
                    MenuBarNativeBridge.invalidate(confirmed)
                    self.releaseAssertions()
                    self.isHidden = false
                    self.updateVisuals()
                    self.lastAction = "Hide failed: \(errorMessage)"
                    self.onStateChanged()
                    return
                }

                // Replace previous assertion only after the new one is confirmed to avoid icon flicker.
                if let previous = self.activeAssertion {
                    MenuBarNativeBridge.invalidate(previous)
                }
                self.activeAssertion = confirmed
            }
        }) else {
            releaseAssertions()
            isHidden = false
            updateVisuals()
            lastAction = "macOS could not create menu bar assertion"
            onStateChanged()
            return
        }

        pendingAssertion = token
        activationTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, generation == self.assertionGeneration, self.pendingAssertion != nil else {
                return
            }
            self.releaseAssertions()
            self.isHidden = false
            self.updateVisuals()
            self.lastAction = "Menu bar hide timed out — icons restored"
            self.onStateChanged()
        }
    }

    private func releaseAssertions() {
        assertionGeneration &+= 1
        activationTimeoutTask?.cancel()
        activationTimeoutTask = nil
        if let pending = pendingAssertion {
            MenuBarNativeBridge.invalidate(pending)
            pendingAssertion = nil
        }
        if let active = activeAssertion {
            MenuBarNativeBridge.invalidate(active)
            activeAssertion = nil
        }
        requestedAllowed = nil
    }

    // MARK: - Actions & Context Menu

    @objc private func handleToggleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            presentContextMenu(from: sender)
        } else {
            toggle()
        }
    }

    private func presentContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        let toggleTitle = isHidden ? "Show Hidden Icons" : "Hide Icons"
        let toggleMenuItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggleVisibility), keyEquivalent: "")
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open Maitils", action: #selector(menuOpenMaitils), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        interactingWithMenuItem = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        interactingWithMenuItem = false
    }

    @objc private func menuToggleVisibility() {
        toggle()
    }

    @objc private func menuOpenMaitils() {
        NSWorkspace.shared.open(Bundle.main.bundleURL)
    }

    // MARK: - Visuals

    private func applyWorkspaceOverrideIfNeeded() {
        if workspaceOverride == "hide" {
            hide(reason: "Workspace override")
        } else if workspaceOverride == "show" {
            show(reason: "Workspace override")
        }
    }

    private func updateVisuals() {
        guard let toggleItem else { return }
        toggleItem.length = Self.toggleLength
        if let button = toggleItem.button {
            button.image = makeToggleImage(hidden: isHidden, style: settings.iconStyle)
            button.image?.isTemplate = true
            button.appearsDisabled = false
        }
    }

    private func makeToggleImage(hidden: Bool, style: String) -> NSImage? {
        switch style {
        case "dot":
            let config = NSImage.SymbolConfiguration(pointSize: hidden ? 6 : 8, weight: .semibold)
            let name = hidden ? "circle" : "circle.fill"
            return NSImage(systemSymbolName: name, accessibilityDescription: "Menu Bar")?
                .withSymbolConfiguration(config)
        case "line":
            let size = NSSize(width: 12, height: 18)
            let width: CGFloat = hidden ? 2.0 : 1.5
            let height: CGFloat = hidden ? 12.0 : 15.0
            let image = NSImage(size: size, flipped: false) { rect in
                NSColor.labelColor.withAlphaComponent(0.9).setFill()
                let barRect = NSRect(
                    x: (rect.width - width) / 2.0,
                    y: (rect.height - height) / 2.0,
                    width: width,
                    height: height
                )
                NSBezierPath(roundedRect: barRect, xRadius: width / 2.0, yRadius: width / 2.0).fill()
                return true
            }
            image.isTemplate = true
            return image
        default:
            let symbolName = hidden ? "chevron.left" : "chevron.right"
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            return NSImage(systemSymbolName: symbolName, accessibilityDescription: "Menu Bar")?
                .withSymbolConfiguration(config)
        }
    }

    // MARK: - Event Monitors (Zero Permissions Required)

    private func installMonitors() {
        removeMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMouseMoved()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleMouseMoved()
            }
            return event
        }

        globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            let deltaY = Double(event.scrollingDeltaY)
            let inverted = event.isDirectionInvertedFromDevice
            let precise = event.hasPreciseScrollingDeltas
            let momentum = !event.momentumPhase.isEmpty
            Task { @MainActor [weak self] in
                self?.handleScroll(deltaY: deltaY, inverted: inverted, precise: precise, momentum: momentum)
            }
        }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            let deltaY = Double(event.scrollingDeltaY)
            let inverted = event.isDirectionInvertedFromDevice
            let precise = event.hasPreciseScrollingDeltas
            let momentum = !event.momentumPhase.isEmpty
            Task { @MainActor [weak self] in
                self?.handleScroll(deltaY: deltaY, inverted: inverted, precise: precise, momentum: momentum)
            }
            return event
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMouseDown()
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleMouseDown()
            }
            return event
        }

        let center = NSWorkspace.shared.notificationCenter
        appActivateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted, self.interactingWithMenuItem else { return }
                self.interactingWithMenuItem = false
                if !self.isHidden {
                    self.scheduleRehideIfEligible()
                }
            }
        }

        appLaunchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted, self.isHidden else { return }
                self.refreshAssertionIfNeeded()
            }
        }

        appTerminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted, self.isHidden else { return }
                self.refreshAssertionIfNeeded()
            }
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor); self.globalMouseMonitor = nil }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor); self.localMouseMonitor = nil }
        if let globalScrollMonitor { NSEvent.removeMonitor(globalScrollMonitor); self.globalScrollMonitor = nil }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor); self.localScrollMonitor = nil }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor); self.globalClickMonitor = nil }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor); self.localClickMonitor = nil }
        let center = NSWorkspace.shared.notificationCenter
        if let appActivateObserver { center.removeObserver(appActivateObserver); self.appActivateObserver = nil }
        if let appLaunchObserver { center.removeObserver(appLaunchObserver); self.appLaunchObserver = nil }
        if let appTerminateObserver { center.removeObserver(appTerminateObserver); self.appTerminateObserver = nil }
    }

    private func cancelTimers() {
        hoverTask?.cancel()
        hoverTask = nil
        rehideTask?.cancel()
        rehideTask = nil
    }

    private func handleMouseMoved() {
        guard isStarted else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = screenContaining(mouse) else { return }

        if isHidden {
            guard settings.showOnHover else { return }
            if isPointInHoverRevealZone(mouse, on: screen) {
                guard hoverTask == nil else { return }
                let delayNs = UInt64(max(0.0, settings.hoverDelaySecs) * 1_000_000_000)
                hoverTask = Task { @MainActor [weak self] in
                    if delayNs > 0 {
                        try? await Task.sleep(nanoseconds: delayNs)
                    }
                    guard !Task.isCancelled, let self, self.isStarted, self.isHidden else { return }
                    self.hoverTask = nil
                    let current = NSEvent.mouseLocation
                    if let currentScreen = self.screenContaining(current),
                       self.isPointInHoverRevealZone(current, on: currentScreen) {
                        self.show(reason: "Hover")
                    }
                }
            } else {
                hoverTask?.cancel()
                hoverTask = nil
            }
        } else {
            let insideBar = MenuBarGestureMath.isPointInMenuBar(
                point: mouse,
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame,
                extraBottomPadding: 8.0
            )
            if insideBar {
                rehideTask?.cancel()
                rehideTask = nil
            } else {
                scheduleRehideIfEligible()
            }
        }
    }

    private func handleScroll(deltaY: Double, inverted: Bool, precise: Bool, momentum: Bool) {
        guard isStarted, settings.showOnScroll else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = screenContaining(mouse),
              MenuBarGestureMath.isPointInMenuBar(
                  point: mouse,
                  screenFrame: screen.frame,
                  visibleFrame: screen.visibleFrame,
                  extraBottomPadding: 4.0
              ) else {
            return
        }

        let now = Date()
        guard now.timeIntervalSince(lastScrollFlipDate) >= Self.scrollCooldownSecs else {
            return
        }

        let intent = MenuBarGestureMath.scrollIntent(
            deltaY: deltaY,
            isDirectionInvertedFromDevice: inverted,
            hasPreciseDeltas: precise,
            isMomentum: momentum,
            invertUserDirection: settings.invertScrollDirection
        )
        switch intent {
        case .show where isHidden:
            lastScrollFlipDate = now
            show(reason: "Scroll down")
        case .hide where !isHidden && workspaceOverride != "show":
            lastScrollFlipDate = now
            hide(reason: "Scroll up")
        default:
            break
        }
    }

    private func handleMouseDown() {
        guard isStarted, !isHidden, workspaceOverride != "show" else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = screenContaining(mouse) else { return }

        let inMenuBar = MenuBarGestureMath.isPointInMenuBar(
            point: mouse,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            extraBottomPadding: 2.0
        )
        if inMenuBar {
            interactingWithMenuItem = true
            rehideTask?.cancel()
            rehideTask = nil
            return
        }

        guard settings.rehideOnClickOutside, !interactingWithMenuItem else { return }
        if Date().timeIntervalSince(lastShownDate) < Self.outsideClickGraceSecs {
            return
        }
        hide(reason: "Clicked outside")
    }

    private func scheduleRehideIfEligible() {
        guard isStarted, !isHidden, settings.autoRehide, !settings.hiddenApps.isEmpty, workspaceOverride != "show" else {
            return
        }
        guard rehideTask == nil else { return }
        let delayNs = UInt64(max(0.5, settings.autoRehideDelaySecs) * 1_000_000_000)
        rehideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.rehideTask = nil
            guard self.isStarted, !self.isHidden, self.settings.autoRehide,
                  !self.settings.hiddenApps.isEmpty, self.workspaceOverride != "show" else {
                return
            }
            let mouse = NSEvent.mouseLocation
            if let screen = self.screenContaining(mouse),
               MenuBarGestureMath.isPointInMenuBar(
                   point: mouse,
                   screenFrame: screen.frame,
                   visibleFrame: screen.visibleFrame,
                   extraBottomPadding: 8.0
               ) {
                return
            }
            self.hide(reason: "Auto re-hide")
        }
    }

    private func isPointInHoverRevealZone(_ point: CGPoint, on screen: NSScreen) -> Bool {
        guard MenuBarGestureMath.isPointInMenuBar(
            point: point,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        ) else {
            return false
        }
        let togFrame = toggleItem?.button?.window?.frame
        if let togFrame, togFrame.contains(point) {
            return true
        }
        let minTriggerX = max(screen.frame.midX - 100.0, (togFrame?.minX ?? screen.frame.midX) - 320.0)
        return point.x >= minTriggerX
    }

    private func screenContaining(_ point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    }

    // MARK: - Preferred Position Persistence

    private static func preferredPositionKey(for autosaveName: String) -> String {
        "NSStatusItem Preferred Position \(autosaveName)"
    }

    private static func seedPreferredPositionIfUnset(_ value: Double, for autosaveName: String) {
        let key = preferredPositionKey(for: autosaveName)
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    private func removePreservingPosition(_ item: inout NSStatusItem?, autosaveName: String) {
        guard let current = item else { return }
        let key = Self.preferredPositionKey(for: autosaveName)
        let cached = UserDefaults.standard.object(forKey: key)
        NSStatusBar.system.removeStatusItem(current)
        if let cached {
            UserDefaults.standard.set(cached, forKey: key)
        }
        item = nil
    }
}
