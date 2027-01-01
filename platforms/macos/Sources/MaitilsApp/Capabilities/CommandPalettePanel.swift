import AppKit
import Observation
import SwiftUI

/// Shared `@Observable` Command Palette engine backing both `Glass Stage` and `Desktop Curtain`.
@Observable
@MainActor
final class CommandPaletteSession {
    var searchQuery: String = ""
    var displayedItems: [PaletteItem] = []
    var calcResult: PaletteCalcResultDTO?
    var activeResultCard: PaletteResultCardDTO?
    var userMovedSelection: Bool = false
    var widgets: [PaletteWidgetDTO] = []
    var activeGridMode: PaletteGridLayoutMode = .glassStage
    var placedWidgets: [(placement: PaletteWidgetPlacement, widget: PaletteWidgetDTO)] = []
    var unplacedWidgets: [PaletteWidgetDTO] = []
    var isCommandHeld: Bool = false
    var draggingWidgetID: String? = nil
    var selectedIndex: Int = 0
    var inlineArgSession: PaletteInlineArgSession?
    var showActionDrawer: Bool = false
    var drawerSelectedIndex: Int = 0
    var pendingConfirmActionID: String?
    var secondaryActions: [PaletteSecondaryAction] = []
    var drawerTargetTitle: String = ""
    var showDropdownOnEmpty: Bool = false
    var focusTrigger: UInt64 = 0
    var toastMessage: String?

    @ObservationIgnored let capability: CommandPaletteCapability
    @ObservationIgnored var onDismissRequest: ((Bool) -> Void)?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private(set) var lastExternalApp: NSRunningApplication?
    @ObservationIgnored private var previousFocusApp: NSRunningApplication?
    @ObservationIgnored private weak var previousMaitilsWindow: NSWindow?
    @ObservationIgnored private nonisolated(unsafe) var workspaceObserver: NSObjectProtocol?
    @ObservationIgnored private var allItemsByID: [String: PaletteItem] = [:]

    var hasActiveProviderPrefix: Bool {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix(">") || trimmed == "cb" || trimmed.hasPrefix("cb ")
    }

    init(capability: CommandPaletteCapability) {
        self.capability = capability

        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            self.lastExternalApp = front
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let app else { return }
                if app.bundleIdentifier != Bundle.main.bundleIdentifier {
                    self.lastExternalApp = app
                    self.onDismissRequest?(false)
                }
            }
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    func prepareForShow(initialQuery: String?, gridMode: PaletteGridLayoutMode = .glassStage, ignoringPanel: NSPanel? = nil) {
        activeGridMode = gridMode
        if let front = NSWorkspace.shared.frontmostApplication {
            if front.bundleIdentifier == Bundle.main.bundleIdentifier {
                previousFocusApp = nil
                let candidate = NSApp.keyWindow ?? NSApp.mainWindow
                previousMaitilsWindow = (candidate !== ignoringPanel) ? candidate : nil
            } else {
                lastExternalApp = front
                previousFocusApp = front
                previousMaitilsWindow = nil
            }
        } else {
            previousFocusApp = nil
            previousMaitilsWindow = nil
        }
        inlineArgSession = nil
        closeActionDrawer()
        showDropdownOnEmpty = false
        userMovedSelection = false
        activeResultCard = nil
        isCommandHeld = false
        draggingWidgetID = nil
        toastMessage = nil
        selectedIndex = 0
        searchQuery = initialQuery ?? ""
        capability.refreshAppsIfNeeded { [weak self] in
            self?.refreshResults()
        }
        refreshWidgets()
        refreshResults()
        focusTrigger &+= 1
    }

    /// Captures and clears the previous focus target so `Esc` returns cleanly to Maitils
    /// when Maitils was frontmost, or back to the previously active external app otherwise.
    func takeRestoreFocusAction() -> (@MainActor () -> Void) {
        let win = previousMaitilsWindow
        let app = previousFocusApp
        previousMaitilsWindow = nil
        previousFocusApp = nil
        return {
            if let win {
                win.makeKeyAndOrderFront(nil)
            } else if let app, !app.isTerminated {
                app.activate()
            }
        }
    }

    func cleanupAfterHide() {
        toastTask?.cancel()
        toastTask = nil
        toastMessage = nil
        inlineArgSession = nil
        closeActionDrawer()
        showDropdownOnEmpty = false
        userMovedSelection = false
        activeResultCard = nil
        isCommandHeld = false
        draggingWidgetID = nil
    }

    func updateCommandHeld(_ held: Bool) {
        if isCommandHeld != held {
            isCommandHeld = held
            if !held {
                draggingWidgetID = nil
            }
        }
    }

    private func rangeOverlaps(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        a.lowerBound < b.upperBound && b.lowerBound < a.upperBound
    }

    func refreshWidgets() {
        let all = PaletteWidgetLoader.loadAllWidgets()
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let hiddenSet = Set(capability.hiddenWidgets)
        let mode = activeGridMode

        var resolved: [PaletteWidgetPlacement] = []
        var occupied = Set<Int>()
        var seen = Set<String>()

        for saved in capability.savedWidgetLayout(for: mode) {
            guard !hiddenSet.contains(saved.id),
                  byID[saved.id] != nil,
                  seen.insert(saved.id).inserted else { continue }
            let range = saved.slot..<(saved.slot + saved.span)
            guard range.allSatisfy({ !occupied.contains($0) }) else { continue }
            for c in range { occupied.insert(c) }
            resolved.append(saved)
        }

        // Auto-place newly available non-hidden widgets into contiguous free space (zone-aware).
        let searchZones: [Range<Int>] = (mode == .desktopCurtain) ? [0..<8, 8..<16] : [0..<8]
        for candidate in all where !hiddenSet.contains(candidate.id) && !seen.contains(candidate.id) {
            var placed: PaletteWidgetPlacement?
            let desired = min(max(candidate.defaultSpan, 1), CommandPaletteCapability.maxWidgetSpan)
            outer: for span in stride(from: desired, through: 1, by: -1) {
                for zone in searchZones {
                    if zone.upperBound - span < zone.lowerBound { continue }
                    for slot in zone.lowerBound...(zone.upperBound - span) {
                        let r = slot..<(slot + span)
                        if r.allSatisfy({ !occupied.contains($0) }) {
                            placed = PaletteWidgetPlacement(id: candidate.id, slot: slot, span: span)
                            for c in r { occupied.insert(c) }
                            break outer
                        }
                    }
                }
            }
            if let placed {
                seen.insert(candidate.id)
                resolved.append(placed)
            }
        }

        resolved.sort { $0.slot < $1.slot }
        placedWidgets = resolved.compactMap { p in
            guard let w = byID[p.id] else { return nil }
            return (placement: p, widget: w)
        }
        widgets = placedWidgets.map(\.widget)
        let placedIDs = Set(resolved.map(\.id))
        unplacedWidgets = all.filter { !placedIDs.contains($0.id) }
    }

    func moveWidget(id widgetID: String, toSlot targetSlot: Int) {
        capability.moveWidget(
            id: widgetID,
            to: targetSlot,
            mode: activeGridMode,
            currentPlacements: placedWidgets.map(\.placement)
        )
        refreshWidgets()
    }

    func resizeWidget(id widgetID: String, toSpan span: Int) {
        capability.resizeWidget(
            id: widgetID,
            toSpan: span,
            mode: activeGridMode,
            currentPlacements: placedWidgets.map(\.placement)
        )
        refreshWidgets()
    }

    func hideWidget(id widgetID: String) {
        capability.hideWidget(
            id: widgetID,
            mode: activeGridMode,
            currentPlacements: placedWidgets.map(\.placement)
        )
        refreshWidgets()
        showToast(L10n.tr("Widget removed"))
    }

    func placeWidget(id widgetID: String, atSlot slot: Int) {
        let defaultSpan = unplacedWidgets.first(where: { $0.id == widgetID })?.defaultSpan ?? 2
        capability.placeWidget(
            id: widgetID,
            at: slot,
            span: defaultSpan,
            mode: activeGridMode,
            currentPlacements: placedWidgets.map(\.placement)
        )
        refreshWidgets()
    }

    func invokeWidgetButton(widget: PaletteWidgetDTO, button: PaletteWidgetButtonDTO) {
        PaletteWidgetLoader.invokeButton(
            pluginID: widget.pluginID,
            widgetID: widget.id,
            actionID: button.id
        )
        refreshWidgets()
        showToast(button.label)
    }

    func handleSearchQueryChanged() {
        showDropdownOnEmpty = false
        selectedIndex = 0
        userMovedSelection = false
        refreshResults()
    }

    func refreshResults() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        // Live `>` Menu Action provider routing
        if trimmed.hasPrefix(">") {
            calcResult = nil
            activeResultCard = nil
            let subQuery = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            displayedItems = queryLiveProviders(
                prefix: ">",
                query: subQuery,
                extraPayload: ["target_app_pid": lastExternalApp?.processIdentifier ?? 0]
            )
            clampSelection()
            return
        }

        // Live `cb ` Clipboard provider routing
        let lower = trimmed.lowercased()
        if lower == "cb" || lower.hasPrefix("cb ") {
            calcResult = nil
            activeResultCard = nil
            let subQuery = lower == "cb" ? "" : String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            displayedItems = queryLiveProviders(
                prefix: "cb",
                query: subQuery,
                extraPayload: [:]
            )
            clampSelection()
            return
        }

        let allItems = capability.buildIndexedItems()
        allItemsByID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })

        var candidateCards: [PaletteResultCardDTO] = []
        if capability.showCalculator {
            calcResult = capability.evaluateCalculator(query: searchQuery)
            if let calc = calcResult {
                candidateCards.append(
                    PaletteResultCardDTO(
                        id: "builtin.calc",
                        pluginID: capability.id,
                        title: L10n.tr("Calculator"),
                        systemImage: "function",
                        tint: "blue",
                        inputText: calc.expression,
                        outputText: calc.formatted,
                        copyValue: calc.copyValue,
                        priority: 95,
                        buttons: [
                            PaletteWidgetButtonDTO(
                                id: "copy",
                                label: L10n.tr("Copy"),
                                systemImage: "doc.on.doc",
                                style: nil
                            ),
                        ],
                        isBuiltInCalculator: true
                    )
                )
            }
        } else {
            calcResult = nil
        }

        if !trimmed.isEmpty {
            candidateCards.append(contentsOf: PaletteWidgetLoader.queryResultCards(query: searchQuery))
        }
        activeResultCard = candidateCards.max(by: { $0.priority < $1.priority })

        let rankedIDs = capability.rankCandidates(query: searchQuery, items: allItems)
        var ordered: [PaletteItem] = rankedIDs.compactMap { allItemsByID[$0] }
        if ordered.isEmpty && trimmed.isEmpty {
            ordered = Array(allItems.prefix(capability.maxResults))
        }
        displayedItems = ordered
        clampSelection()
    }

    private func queryLiveProviders(
        prefix: String,
        query: String,
        extraPayload: [String: Any]
    ) -> [PaletteItem] {
        var req = extraPayload
        req["prefix"] = prefix
        req["query"] = query

        let responses = PluginBus.shared.invokeAllServices(
            capability: "palette.provider",
            action: "query",
            payload: req
        )

        var items: [PaletteItem] = []
        for entry in responses {
            guard let rows = entry.result as? [[String: Any]] else { continue }
            for row in rows {
                guard let itemID = row["id"] as? String,
                      let title = row["title"] as? String else { continue }
                let subtitle = (row["subtitle"] as? String) ?? entry.pluginID
                let icon = (row["system_image"] as? String) ?? "sparkles"
                let badge = row["badge"] as? String
                let rawPayload = (row["payload"] as? [String: Any]) ?? [:]
                var stringPayload: [String: String] = [:]
                for (k, v) in rawPayload {
                    stringPayload[k] = "\(v)"
                }
                items.append(
                    PaletteItem(
                        id: itemID,
                        title: title,
                        subtitle: subtitle,
                        keywords: "",
                        category: .providerItem,
                        systemImage: icon,
                        appIconPath: nil,
                        badgeText: badge,
                        urlExample: nil,
                        ownerPluginID: entry.pluginID,
                        payload: .providerExecute(
                            pluginID: entry.pluginID,
                            capability: "palette.provider",
                            itemID: itemID,
                            payload: stringPayload
                        )
                    )
                )
            }
        }
        return Array(items.prefix(capability.maxResults))
    }

    private func clampSelection() {
        if displayedItems.isEmpty {
            selectedIndex = 0
        } else if selectedIndex >= displayedItems.count {
            selectedIndex = 0
        }
    }

    func moveSelection(_ delta: Int) {
        if showActionDrawer {
            let count = secondaryActions.count
            guard count > 0 else { return }
            drawerSelectedIndex = (drawerSelectedIndex + delta + count) % count
            pendingConfirmActionID = nil
            return
        }
        showDropdownOnEmpty = true
        userMovedSelection = true
        let count = displayedItems.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    func toggleActionDrawer() {
        if showActionDrawer {
            closeActionDrawer()
            return
        }
        guard inlineArgSession == nil,
              displayedItems.indices.contains(selectedIndex) else { return }
        let item = displayedItems[selectedIndex]
        drawerTargetTitle = item.title
        secondaryActions = PaletteWidgetLoader.buildSecondaryActions(
            for: item,
            hostCallbacks: capability.hostCallbacks,
            onDismiss: { [weak self] restoreFocus in
                self?.onDismissRequest?(restoreFocus)
            },
            onCopy: { [weak self] text in
                self?.copyToPasteboard(text)
                self?.showToast(String(format: L10n.tr("Copied %@"), text.count > 24 ? "URL" : text))
                self?.closeActionDrawer()
            },
            onRun: { [weak self] in
                self?.closeActionDrawer()
                self?.execute(item: item)
            }
        )
        drawerSelectedIndex = 0
        pendingConfirmActionID = nil
        showActionDrawer = !secondaryActions.isEmpty
    }

    func closeActionDrawer() {
        showActionDrawer = false
        drawerSelectedIndex = 0
        pendingConfirmActionID = nil
        secondaryActions = []
    }

    func triggerSecondaryAction(_ action: PaletteSecondaryAction) {
        if action.requiresConfirmation && pendingConfirmActionID != action.id {
            pendingConfirmActionID = action.id
            return
        }
        closeActionDrawer()
        action.perform()
    }

    func enterInlineArgIfPossible() -> Bool {
        guard inlineArgSession == nil,
              !showActionDrawer,
              displayedItems.indices.contains(selectedIndex) else { return false }
        let item = displayedItems[selectedIndex]
        guard case .pluginActionNeedsArg(
            let pluginID,
            let pluginName,
            let action,
            let paramKey,
            let paramLabel,
            let paramPlaceholder
        ) = item.payload else {
            return false
        }
        inlineArgSession = PaletteInlineArgSession(
            itemID: item.id,
            pluginID: pluginID,
            pluginName: pluginName,
            action: action,
            title: item.title,
            systemImage: item.systemImage,
            paramKey: paramKey,
            paramLabel: paramLabel,
            paramPlaceholder: paramPlaceholder,
            argText: ""
        )
        focusTrigger &+= 1
        return true
    }

    func triggerResultCard(_ card: PaletteResultCardDTO, button: PaletteWidgetButtonDTO? = nil) {
        if card.isBuiltInCalculator {
            let value = card.copyValue ?? card.outputText
            copyToPasteboard(value)
            showToast(String(format: L10n.tr("Copied %@"), value))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.onDismissRequest?(true)
            }
            return
        }
        guard let btn = button ?? card.buttons.first else { return }
        if btn.id == "copy" {
            let value = card.copyValue ?? card.outputText
            copyToPasteboard(value)
            showToast(String(format: L10n.tr("Copied %@"), value))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.onDismissRequest?(true)
            }
            return
        }
        PaletteWidgetLoader.invokeResultCardButton(card: card, button: btn)
        refreshWidgets()
        showToast(btn.label)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.onDismissRequest?(true)
        }
    }

    func executeSelected() {
        if showActionDrawer {
            if secondaryActions.indices.contains(drawerSelectedIndex) {
                triggerSecondaryAction(secondaryActions[drawerSelectedIndex])
            }
            return
        }

        if let session = inlineArgSession {
            let trimmed = session.argText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            onDismissRequest?(true)
            DispatchQueue.main.async {
                _ = PluginBus.shared.invokeAutomationAction(
                    pluginID: session.pluginID,
                    action: session.action,
                    params: [session.paramKey: .string(trimmed)]
                )
            }
            capability.recordItemUse(id: session.itemID)
            return
        }

        if let card = activeResultCard,
           displayedItems.isEmpty
               || (!userMovedSelection && (card.priority >= 85 || searchQuery.trimmingCharacters(in: .whitespaces).hasPrefix("="))) {
            triggerResultCard(card)
            return
        }

        guard displayedItems.indices.contains(selectedIndex) else { return }
        execute(item: displayedItems[selectedIndex])
    }

    func execute(item: PaletteItem) {
        if item.needsInlineArg {
            if let idx = displayedItems.firstIndex(where: { $0.id == item.id }) {
                selectedIndex = idx
            }
            _ = enterInlineArgIfPossible()
            return
        }

        capability.recordItemUse(id: item.id)

        switch item.payload {
        case .pluginAction(let pluginID, let action, let params):
            onDismissRequest?(true)
            DispatchQueue.main.async {
                _ = PluginBus.shared.invokeAutomationAction(
                    pluginID: pluginID,
                    action: action,
                    params: params
                )
            }
        case .pluginActionNeedsArg:
            break
        case .openApp(let path):
            onDismissRequest?(false)
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        case .openMainTab(let tab):
            onDismissRequest?(false)
            capability.hostCallbacks.openMainTab(tab)
        case .openPluginSettings(let pluginID):
            onDismissRequest?(false)
            capability.hostCallbacks.openFeatureSheet(pluginID)
        case .togglePlugin(let pluginID, let targetEnabled):
            capability.hostCallbacks.setPluginEnabled(pluginID, targetEnabled)
            refreshWidgets()
            refreshResults()
            showToast(targetEnabled ? L10n.tr("Enabled") : L10n.tr("Disabled"))
        case .reloadAllConfigs:
            onDismissRequest?(true)
            capability.hostCallbacks.reloadAllConfigs()
        case .checkForUpdates:
            onDismissRequest?(false)
            capability.hostCallbacks.checkForUpdates()
        case .copyText(let text):
            copyToPasteboard(text)
            onDismissRequest?(true)
        case .providerExecute(let pluginID, let capabilityName, let itemID, let payload):
            onDismissRequest?(true)
            DispatchQueue.main.async {
                var body: [String: Any] = payload
                body["item_id"] = itemID
                _ = PluginBus.shared.invokeService(
                    pluginID: pluginID,
                    capability: capabilityName,
                    action: "execute",
                    payload: body
                )
            }
        }
    }

    private static let digitKeyCodeMap: [UInt16: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
    ]

    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if mods == .command && (event.keyCode == 36 || event.keyCode == 76) {
            if let card = activeResultCard, inlineArgSession == nil {
                triggerResultCard(card)
                return nil
            }
        }

        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "k" {
            toggleActionDrawer()
            return nil
        }

        // Cmd+1..9 triggers the matching visible item (or drawer action), with ANSI keycode fallback for Thai layout.
        if mods == .command {
            let digit: Int?
            if let chars = event.charactersIgnoringModifiers, let parsed = Int(chars), (1...9).contains(parsed) {
                digit = parsed
            } else {
                digit = Self.digitKeyCodeMap[event.keyCode]
            }
            if let digit {
                let idx = digit - 1
                if showActionDrawer {
                    if secondaryActions.indices.contains(idx) {
                        triggerSecondaryAction(secondaryActions[idx])
                        return nil
                    }
                } else if inlineArgSession == nil && displayedItems.indices.contains(idx) {
                    selectedIndex = idx
                    execute(item: displayedItems[idx])
                    return nil
                }
            }
        }

        switch event.keyCode {
        case 125: // Down arrow
            if inlineArgSession == nil {
                moveSelection(1)
                return nil
            }
        case 126: // Up arrow
            if inlineArgSession == nil {
                moveSelection(-1)
                return nil
            }
        case 48: // Tab
            if inlineArgSession == nil && !showActionDrawer && enterInlineArgIfPossible() {
                return nil
            }
        case 36, 76: // Return / Enter
            executeSelected()
            return nil
        case 53: // Escape
            handleEscape()
            return nil
        default:
            break
        }
        return event
    }

    func handleEscape() {
        if showActionDrawer {
            closeActionDrawer()
        } else if inlineArgSession != nil {
            inlineArgSession = nil
        } else {
            onDismissRequest?(true)
        }
    }

    func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func showToast(_ text: String) {
        toastTask?.cancel()
        toastMessage = text
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}

/// Non-activating Liquid Glass `Glass Stage` floating panel controller for `Command Palette`.
@MainActor
final class CommandPalettePanelController {
    let session: CommandPaletteSession
    var isVisible: Bool { panel?.isVisible == true }

    private var panel: MaitilsFloatingPanel?
    private var keyMonitor: Any?
    private var globalClickMonitor: Any?

    init(session: CommandPaletteSession) {
        self.session = session
    }

    func toggle() {
        if isVisible {
            hide(restoreFocus: true)
        } else {
            show(initialQuery: nil)
        }
    }

    func show(initialQuery: String? = nil) {
        session.onDismissRequest = { [weak self] restore in
            self?.hide(restoreFocus: restore)
        }
        session.prepareForShow(initialQuery: initialQuery, gridMode: .glassStage, ignoringPanel: panel)

        let targetPanel = ensurePanel()
        positionPanel(targetPanel)
        targetPanel.orderFrontRegardless()
        targetPanel.makeKey()
        installMonitors()
    }

    func hide(restoreFocus: Bool) {
        removeMonitors()
        let restoreAction = session.takeRestoreFocusAction()
        session.cleanupAfterHide()
        panel?.orderOut(nil)

        if restoreFocus {
            restoreAction()
        }
    }

    func tearDown() {
        removeMonitors()
        panel?.tearDown()
        panel = nil
    }

    func refreshResults() {
        session.refreshWidgets()
        session.refreshResults()
    }

    private func ensurePanel() -> MaitilsFloatingPanel {
        if let panel { return panel }
        let created = MaitilsFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: 672, height: 530),
            styleMask: [.borderless],
            level: .floating,
            acceptsKey: true,
            hasShadow: false,
            movableByBackground: false,
            hideTitleBarChrome: true,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        )
        created.onCancel = { [weak self] in
            self?.session.handleEscape()
        }
        created.onResignKey = { [weak self] in
            self?.hide(restoreFocus: false)
        }

        let hosting = NSHostingView(rootView: CommandPaletteGlassStageView(session: session))
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        created.contentView = hosting
        panel = created
        return created
    }

    private func positionPanel(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let w = panel.frame.width
        let h = panel.frame.height
        let x = visible.midX - w / 2
        let y = visible.maxY - h - max(64, visible.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 24, y)))
    }

    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if event.type == .flagsChanged {
                self.session.updateCommandHeld(event.modifierFlags.contains(.command))
                return event
            }
            return self.session.handleKeyDown(event)
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hide(restoreFocus: false)
                }
            }
        }
    }

    private func removeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }
}

/// Static Liquid Glass `Glass Stage` with detached horizontal `palette.widget` strip.
/// Avoids wrapping `mainStageCard` in `GlassEffectContainer` so macOS 27's compositor
/// never renders glass blur over foreground text and list rows.
private struct CommandPaletteGlassStageView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var session: CommandPaletteSession
    @FocusState private var searchFocused: Bool

    private var shouldShowWidgets: Bool {
        guard session.inlineArgSession == nil else { return false }
        guard !session.placedWidgets.isEmpty || !session.unplacedWidgets.isEmpty else { return false }
        return session.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
            || session.capability.pinWidgetsVisible
            || session.isCommandHeld
            || session.draggingWidgetID != nil
    }

    var body: some View {
        VStack(spacing: 10) {
            if shouldShowWidgets {
                CommandPaletteWidgetGridBar(session: session)
                    .frame(width: 640, height: 64, alignment: .leading)
                    .zIndex(10)
            } else {
                Spacer()
                    .frame(height: 64)
            }

            ZStack(alignment: .bottomTrailing) {
                mainStageCard

                if session.showActionDrawer {
                    CommandPaletteActionDrawerView(
                        itemTitle: session.drawerTargetTitle,
                        actions: session.secondaryActions,
                        selectedIndex: session.drawerSelectedIndex,
                        pendingConfirmActionID: session.pendingConfirmActionID,
                        onSelect: { session.triggerSecondaryAction($0) },
                        onDismiss: { session.closeActionDrawer() }
                    )
                    .padding(.trailing, 14)
                    .padding(.bottom, 42)
                }
            }
        }
        .frame(width: 640, height: 498)
        .padding(16)
        .frame(width: 672, height: 530)
        .ignoresSafeArea()
        .onChange(of: session.focusTrigger) { _, _ in
            searchFocused = true
        }
        .onAppear {
            searchFocused = true
        }
    }

    private var mainStageCard: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
                .opacity(0.6)

            if let card = session.activeResultCard, session.inlineArgSession == nil {
                PaletteResultCardView(card: card) { btn in
                    session.triggerResultCard(card, button: btn)
                }
                Divider()
                    .opacity(0.45)
            }

            if let argSession = session.inlineArgSession {
                inlineArgHint(argSession)
            } else {
                PaletteResultsListView(session: session)
            }

            Divider()
                .opacity(0.45)
            PaletteFooterBarView(isCommandHeld: session.isCommandHeld, hasResultCard: session.activeResultCard != nil)
        }
        .frame(width: 640, height: 420)
        .background {
            PaletteGlassSurfaceBackground(cornerRadius: 18)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.28 : 0.14),
            radius: colorScheme == .dark ? 26 : 18,
            y: colorScheme == .dark ? 12 : 8
        )
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            if let argSession = session.inlineArgSession {
                HStack(spacing: 6) {
                    Image(systemName: argSession.systemImage)
                        .foregroundStyle(Color.accentColor)
                    Text(argSession.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))

                TextField(
                    argSession.paramPlaceholder.isEmpty ? argSession.paramLabel : argSession.paramPlaceholder,
                    text: Binding(
                        get: { session.inlineArgSession?.argText ?? "" },
                        set: { session.inlineArgSession?.argText = $0 }
                    )
                )
                .textFieldStyle(.plain)
                .font(.title3)
                .foregroundStyle(.primary)
                .focused($searchFocused)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.secondary)

                TextField(
                    L10n.tr("Search plugins, apps, commands, or = math…"),
                    text: $session.searchQuery
                )
                .textFieldStyle(.plain)
                .font(.title3)
                .foregroundStyle(.primary)
                .focused($searchFocused)
                .onChange(of: session.searchQuery) { _, _ in
                    session.handleSearchQueryChanged()
                }
            }

            if let toast = session.toastMessage {
                Text(toast)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else if !session.searchQuery.isEmpty && session.inlineArgSession == nil {
                Button {
                    session.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func calcBanner(_ calc: PaletteCalcResultDTO) -> some View {
        Button {
            session.executeSelected()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(calc.expression)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(calc.formatted)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Spacer()
                Text(L10n.tr("↵ Copy"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func inlineArgHint(_ argSession: PaletteInlineArgSession) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Text(String(format: L10n.tr("Enter %@ for %@"), argSession.paramLabel, argSession.pluginName))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(L10n.tr("Press ↵ to run or Esc to go back"))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shared results list rendered inside both `Glass Stage` and `Desktop Curtain` dropdown.
struct PaletteResultsListView: View {
    let session: CommandPaletteSession

    var body: some View {
        // Read @Observable properties synchronously before ScrollViewReader so SwiftUI tracks changes.
        let items = session.displayedItems
        let selectedIdx = session.selectedIndex
        let cmdHeld = session.isCommandHeld

        if items.isEmpty {
            VStack {
                Text(L10n.tr("No matching commands."))
                    .foregroundStyle(.secondary)
                    .padding(.top, 48)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            PaletteResultRow(
                                item: item,
                                shortcutNumber: idx < 9 ? idx + 1 : nil,
                                isSelected: idx == selectedIdx,
                                isCommandHeld: cmdHeld
                            )
                                .id(item.id)
                                .onTapGesture {
                                    session.selectedIndex = idx
                                    session.execute(item: item)
                                }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
                .onChange(of: selectedIdx) { _, newIdx in
                    guard items.indices.contains(newIdx) else { return }
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(items[newIdx].id)
                    }
                }
            }
        }
    }
}

/// Shared keyboard-shortcut footer bar rendered inside both palette presentations.
struct PaletteFooterBarView: View {
    var isCommandHeld: Bool = false
    var hasResultCard: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            if isCommandHeld {
                Text(L10n.tr("⌘1–9 Run · Drag to move · Drag edge to resize (1–8u) · × Remove · + Add"))
                    .foregroundStyle(Color.accentColor)
                Spacer()
            } else {
                Text("↑↓ Navigate")
                Text("↵ Run")
                if hasResultCard {
                    Text(L10n.tr("⌘↵ Card"))
                }
                Text(L10n.tr("⌘1–9 Run"))
                Text("Tab Arg")
                Text("⌘K Actions")
                Text(L10n.tr("⌘ Edit Widgets"))
                Spacer()
                Text("@ Apps · : Plugins · > Menus · cb Clip · = Calc")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct PaletteResultRow: View {
    let item: PaletteItem
    let shortcutNumber: Int?
    let isSelected: Bool
    let isCommandHeld: Bool

    var body: some View {
        HStack(spacing: 10) {
            if let path = item.appIconPath {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable()
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: item.systemImage)
                    .font(.body)
                    .frame(width: 24, height: 24)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.body.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let badge = item.badgeText {
                Text(badge)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let shortcutNumber {
                Text("⌘\(shortcutNumber)")
                    .font(.system(.caption2, design: .monospaced).weight(isCommandHeld ? .semibold : .regular))
                    .foregroundStyle(isCommandHeld ? Color.accentColor : Color.secondary.opacity(0.75))
                    .padding(.horizontal, isCommandHeld ? 5 : 2)
                    .padding(.vertical, 1)
                    .background(
                        Capsule()
                            .fill(isCommandHeld ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}
