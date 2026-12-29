import AppKit
import ApplicationServices
import Foundation
import MaitilsBridge

/// Live behavior configuration consumed by `MenuBarManager`.
struct MenuBarSettings: Equatable, Sendable {
    var showOnHover: Bool = true
    var hoverDelaySecs: Double = 0.2
    var showOnScroll: Bool = true
    var invertScrollDirection: Bool = false
    var iconStyle: String = "chevron"
    var autoRehide: Bool = true
    var autoRehideDelaySecs: Double = 3.0
    var rehideOnClickOutside: Bool = true
}

/// Manages an Ice-style two-section (`Visible | Hidden`) collapsible macOS menu bar.
///
/// On macOS 27 (`MenuBarAgent`), any `NSStatusItem` wider than the available region is discarded
/// instead of overflowing neighbors. This manager dynamically computes exact concealing spacer
/// lengths for both sides of a notched display (and falls back to `10_000pt` on older macOS).
///
/// Creates its `NSStatusItem`s only while enabled and removes them immediately on `stop()`.
/// Requires zero Accessibility or Screen Recording permissions (uses AX opportunistically if granted
/// solely to measure the frontmost app's menu bar width for tighter spacer sizing).
@MainActor
final class MenuBarManager: NSObject {
    private static let toggleAutosaveName = "MaitilsMenuBarToggle"
    private static let dividerAutosaveName = "MaitilsMenuBarDivider"
    private static let overflowAutosaveName = "MaitilsMenuBarOverflowSpacer"
    private static let toggleLength: CGFloat = 22.0
    private static let dividerShownLength: CGFloat = 18.0
    private static let dividerHiddenLegacyLength: CGFloat = 10_000.0
    private static let scrollCooldownSecs: TimeInterval = 0.35
    private static let outsideClickGraceSecs: TimeInterval = 0.35

    private var toggleItem: NSStatusItem?
    private var dividerItem: NSStatusItem?
    private var overflowSpacerItem: NSStatusItem?
    private var cachedBoundaryRightX: CGFloat?
    private var currentPrimaryHiddenLength: CGFloat = 32.0
    private var currentOverflowHiddenLength: CGFloat?
    private var settings = MenuBarSettings()
    private var workspaceOverride: String = "keep"
    private var isStarted = false

    private(set) var isHidden = false
    private(set) var isArrangeMode = false
    private(set) var dividerOutOfOrder = false
    private(set) var lastAction = ""

    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalScrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var appActivateObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    private var hoverTask: Task<Void, Never>?
    private var rehideTask: Task<Void, Never>?
    private var adaptiveShrinkTask: Task<Void, Never>?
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

        // Seed initial positions only if unset so divider always sorts strictly left of toggle.
        Self.seedPreferredPositionIfUnset(0.0, for: Self.toggleAutosaveName)
        Self.seedPreferredPositionIfUnset(1.0, for: Self.dividerAutosaveName)

        let toggle = NSStatusBar.system.statusItem(withLength: Self.toggleLength)
        toggle.autosaveName = Self.toggleAutosaveName
        if let button = toggle.button {
            button.target = self
            button.action = #selector(handleToggleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Maitils Menu Bar (Click to toggle, Right-click for options)"
        }
        toggleItem = toggle

        let divider = NSStatusBar.system.statusItem(withLength: Self.dividerShownLength)
        divider.autosaveName = Self.dividerAutosaveName
        if let button = divider.button {
            button.toolTip = "⌘-drag left of icons you want to hide"
            button.appearsDisabled = false
        }
        dividerItem = divider

        installMonitors()
        applyWorkspaceOverrideIfNeeded()
        updateVisuals()
        lastAction = "Active"
        onStateChanged()
    }

    func stop() {
        guard isStarted || toggleItem != nil || dividerItem != nil || overflowSpacerItem != nil else { return }
        isStarted = false
        cancelTimers()
        removeMonitors()
        interactingWithMenuItem = false
        dividerOutOfOrder = false
        isArrangeMode = false
        isHidden = false
        cachedBoundaryRightX = nil
        currentOverflowHiddenLength = nil
        workspaceOverride = "keep"

        removePreservingPosition(&overflowSpacerItem, autosaveName: Self.overflowAutosaveName)
        removePreservingPosition(&dividerItem, autosaveName: Self.dividerAutosaveName)
        removePreservingPosition(&toggleItem, autosaveName: Self.toggleAutosaveName)
        lastAction = "Stopped"
        onStateChanged()
    }

    func applySettings(_ newSettings: MenuBarSettings) {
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

    func setArrangeMode(_ enabled: Bool) {
        isArrangeMode = enabled
        if enabled {
            cancelTimers()
            if isStarted && isHidden {
                show(reason: "Arrange Mode")
                return
            }
            lastAction = "Arrange Mode enabled (auto-hide paused)"
        } else {
            lastAction = "Arrange Mode disabled"
            if isStarted && !isHidden {
                scheduleRehideIfEligible()
            }
        }
        updateVisuals()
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

        isHidden = false
        dividerOutOfOrder = false
        interactingWithMenuItem = false
        currentOverflowHiddenLength = nil
        lastShownDate = Date()

        withdrawOverflowSpacer()
        updateVisuals()
        lastAction = "Shown (\(reason))"
        onStateChanged()
    }

    func hide(reason: String = "Manual") {
        guard isStarted else { return }
        cancelTimers()
        interactingWithMenuItem = false

        let divFrame = itemScreenFrame(dividerItem)
        let togFrame = itemScreenFrame(toggleItem)

        // Safety guard: never expand the divider if the user accidentally dragged it right of toggle.
        if let divFrame, let togFrame,
           divFrame.width > 0, togFrame.width > 0,
           !MenuBarGestureMath.isDividerOrderValid(dividerMinX: divFrame.minX, toggleMinX: togFrame.minX) {
            dividerOutOfOrder = true
            isHidden = false
            withdrawOverflowSpacer()
            updateVisuals()
            lastAction = "Skipped hide: ⌘-drag '|' left of toggle"
            onStateChanged()
            return
        }

        // Capture right edge of the divider while it is still at its compact visible width.
        let screen = dividerItem?.button?.window?.screen
            ?? toggleItem?.button?.window?.screen
            ?? screenContaining(NSEvent.mouseLocation)
        if !isHidden, let divFrame, divFrame.width > 0 {
            cachedBoundaryRightX = divFrame.maxX
        } else if cachedBoundaryRightX == nil {
            cachedBoundaryRightX = togFrame?.minX ?? (screen.map { $0.frame.maxX - 180.0 } ?? 1200.0)
        }

        dividerOutOfOrder = false
        isHidden = true
        recomputeAndApplyConcealPlan(on: screen)
        lastAction = "Hidden (\(reason))"
        onStateChanged()
    }

    // MARK: - macOS 27 Conceal Plan & Adaptive Shrink

    private func recomputeAndApplyConcealPlan(on targetScreen: NSScreen?) {
        guard isStarted, isHidden else { return }
        guard #available(macOS 27.0, *), let screen = targetScreen ?? NSScreen.main else {
            currentPrimaryHiddenLength = Self.dividerHiddenLegacyLength
            currentOverflowHiddenLength = nil
            withdrawOverflowSpacer()
            updateVisuals()
            return
        }

        let boundaryX = cachedBoundaryRightX
            ?? itemScreenFrame(toggleItem)?.minX
            ?? (screen.frame.maxX - 180.0)
        let menusMaxX = detectFrontmostAppMenusMaxX(on: screen)
        let plan = MenuBarGestureMath.concealPlan(
            boundaryRightX: boundaryX,
            screenFrame: screen.frame,
            leftAuxArea: screen.auxiliaryTopLeftArea,
            rightAuxArea: screen.auxiliaryTopRightArea,
            appMenusMaxX: menusMaxX
        )

        currentPrimaryHiddenLength = plan.primaryLength
        currentOverflowHiddenLength = plan.overflowSpacerLength
        applyOverflowSpacer(length: plan.overflowSpacerLength)
        updateVisuals()
        verifyConcealmentFit(on: screen, attempt: 0)
    }

    private func ensureOverflowSpacer() -> NSStatusItem {
        if let existing = overflowSpacerItem {
            return existing
        }
        // Strictly left of dividerItem (higher preferred position = further left).
        let dividerPos = Self.preferredPosition(for: Self.dividerAutosaveName) ?? 1.0
        let overflowKey = Self.preferredPositionKey(for: Self.overflowAutosaveName)
        let desired = dividerPos + 0.5
        if UserDefaults.standard.object(forKey: overflowKey) == nil {
            UserDefaults.standard.set(desired, forKey: overflowKey)
        }
        let item = NSStatusBar.system.statusItem(withLength: 24.0)
        item.autosaveName = Self.overflowAutosaveName
        if let button = item.button {
            button.title = ""
            button.image = nil
            button.isEnabled = false
        }
        overflowSpacerItem = item
        return item
    }

    private func applyOverflowSpacer(length: CGFloat?) {
        guard let length, length >= 1.0 else {
            withdrawOverflowSpacer()
            return
        }
        let spacer = ensureOverflowSpacer()
        if let button = spacer.button {
            button.image = nil
            button.title = ""
            button.isEnabled = false
        }
        if abs(spacer.length - length) > 0.5 {
            spacer.length = length
        }
        if !spacer.isVisible {
            spacer.isVisible = true
        }
    }

    private func withdrawOverflowSpacer() {
        guard let spacer = overflowSpacerItem, spacer.isVisible else { return }
        let key = Self.preferredPositionKey(for: Self.overflowAutosaveName)
        let cached = UserDefaults.standard.object(forKey: key)
        spacer.isVisible = false
        if let cached {
            UserDefaults.standard.set(cached, forKey: key)
        }
    }

    /// Detects apps with unusually wide menu bars that pushed our spacer off-screen on macOS 27
    /// and shrinks the spacer in `64pt` steps until `MenuBarAgent` keeps it on-screen.
    private func verifyConcealmentFit(on screen: NSScreen, attempt: Int) {
        guard attempt < 4 else { return }
        adaptiveShrinkTask?.cancel()
        adaptiveShrinkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, let self, self.isStarted, self.isHidden else { return }
            guard #available(macOS 27.0, *) else { return }

            var shrank = false
            if let overflow = self.overflowSpacerItem,
               overflow.isVisible,
               let len = self.currentOverflowHiddenLength,
               len > 32.0,
               !self.isItemRenderedOnScreen(overflow, on: screen) {
                let next = max(32.0, len - 64.0)
                self.currentOverflowHiddenLength = next
                overflow.length = next
                shrank = true
            }

            if let divider = self.dividerItem,
               self.currentPrimaryHiddenLength > 32.0,
               !self.isItemRenderedOnScreen(divider, on: screen) {
                let next = max(32.0, self.currentPrimaryHiddenLength - 64.0)
                self.currentPrimaryHiddenLength = next
                divider.length = next
                shrank = true
            }

            if shrank {
                self.verifyConcealmentFit(on: screen, attempt: attempt + 1)
            }
        }
    }

    private func isItemRenderedOnScreen(_ item: NSStatusItem, on screen: NSScreen) -> Bool {
        guard let frame = itemScreenFrame(item) else { return false }
        return frame.width >= 10.0 && screen.frame.intersects(frame)
    }

    /// Opportunistically reads the frontmost app's rightmost AXMenuBarItem X when Accessibility
    /// is already granted (never prompts for permission).
    private func detectFrontmostAppMenusMaxX(on screen: NSScreen) -> CGFloat? {
        guard AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.1)

        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef,
              CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let menuBar = unsafeDowncast(menuBarRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(menuBar, 0.1)

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement],
              !children.isEmpty else {
            return nil
        }

        let maxAllowedX = screen.auxiliaryTopLeftArea?.maxX ?? screen.frame.midX
        var rightmost = screen.frame.minX
        for child in children {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
                  let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
                continue
            }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &point),
                  AXValueGetValue(unsafeDowncast(sizeVal, to: AXValue.self), .cgSize, &size) else {
                continue
            }
            let maxX = point.x + size.width
            if point.x >= screen.frame.minX && maxX <= maxAllowedX && maxX > rightmost {
                rightmost = maxX
            }
        }
        return rightmost > screen.frame.minX ? rightmost : nil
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

        let arrangeTitle = isArrangeMode ? "Resume Auto-Hide" : "Arrange Mode (Pause Auto-Hide)"
        let arrangeMenuItem = NSMenuItem(title: arrangeTitle, action: #selector(menuToggleArrangeMode), keyEquivalent: "")
        arrangeMenuItem.target = self
        arrangeMenuItem.state = isArrangeMode ? .on : .off
        menu.addItem(arrangeMenuItem)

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

    @objc private func menuToggleArrangeMode() {
        setArrangeMode(!isArrangeMode)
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
        if let toggleItem {
            toggleItem.length = Self.toggleLength
            if let button = toggleItem.button {
                button.image = makeToggleImage(hidden: isHidden, style: settings.iconStyle)
                button.image?.isTemplate = true
                button.appearsDisabled = false
            }
        }

        if let dividerItem {
            if isHidden {
                dividerItem.length = currentPrimaryHiddenLength
                if let button = dividerItem.button {
                    button.image = nil
                    button.isEnabled = false
                }
            } else {
                dividerItem.length = Self.dividerShownLength
                if let button = dividerItem.button {
                    button.image = makeVerticalLineImage(width: 1.0, height: 14.0, alpha: dividerOutOfOrder ? 1.0 : 0.65)
                    button.isEnabled = true
                }
            }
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
            return makeVerticalLineImage(width: hidden ? 2.0 : 1.5, height: hidden ? 12.0 : 15.0, alpha: 0.9)
        default:
            let symbolName = hidden ? "chevron.left" : "chevron.right"
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            return NSImage(systemSymbolName: symbolName, accessibilityDescription: "Menu Bar")?
                .withSymbolConfiguration(config)
        }
    }

    private func makeVerticalLineImage(width: CGFloat, height: CGFloat, alpha: CGFloat) -> NSImage {
        let size = NSSize(width: 12, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.withAlphaComponent(alpha).setFill()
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

        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                if self.interactingWithMenuItem {
                    self.interactingWithMenuItem = false
                    if !self.isHidden {
                        self.scheduleRehideIfEligible()
                    }
                } else if self.isHidden {
                    let screen = self.toggleItem?.button?.window?.screen ?? NSScreen.main
                    self.recomputeAndApplyConcealPlan(on: screen)
                }
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted, self.isHidden else { return }
                let screen = self.toggleItem?.button?.window?.screen ?? NSScreen.main
                self.recomputeAndApplyConcealPlan(on: screen)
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
        if let appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivateObserver)
            self.appActivateObserver = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    private func cancelTimers() {
        hoverTask?.cancel()
        hoverTask = nil
        rehideTask?.cancel()
        rehideTask = nil
        adaptiveShrinkTask?.cancel()
        adaptiveShrinkTask = nil
    }

    private func handleMouseMoved() {
        guard isStarted, !isArrangeMode else { return }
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
        case .hide where !isHidden && !isArrangeMode && workspaceOverride != "show":
            lastScrollFlipDate = now
            hide(reason: "Scroll up")
        default:
            break
        }
    }

    private func handleMouseDown() {
        guard isStarted, !isHidden, !isArrangeMode, workspaceOverride != "show" else { return }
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
        guard isStarted, !isHidden, settings.autoRehide, !isArrangeMode, workspaceOverride != "show" else {
            return
        }
        guard rehideTask == nil else { return }
        let delayNs = UInt64(max(0.5, settings.autoRehideDelaySecs) * 1_000_000_000)
        rehideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.rehideTask = nil
            guard self.isStarted, !self.isHidden, self.settings.autoRehide,
                  !self.isArrangeMode, self.workspaceOverride != "show" else {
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
        let divFrame = itemScreenFrame(dividerItem)
        let togFrame = itemScreenFrame(toggleItem)
        if let divFrame, divFrame.contains(point) {
            return true
        }
        if let togFrame, togFrame.contains(point) {
            return true
        }
        let minTriggerX = max(screen.frame.midX - 100.0, (togFrame?.minX ?? screen.frame.midX) - 320.0)
        return point.x >= minTriggerX
    }

    private func screenContaining(_ point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    }

    private func itemScreenFrame(_ item: NSStatusItem?) -> CGRect? {
        guard let window = item?.button?.window else { return nil }
        return window.frame
    }

    // MARK: - Preferred Position Persistence

    private static func preferredPositionKey(for autosaveName: String) -> String {
        "NSStatusItem Preferred Position \(autosaveName)"
    }

    private static func preferredPosition(for autosaveName: String) -> Double? {
        let key = preferredPositionKey(for: autosaveName)
        return UserDefaults.standard.object(forKey: key) as? Double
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
