import AppKit
import Observation
import SwiftUI

/// Non-activating Liquid Glass `Glass Stage` floating panel controller for `Command Palette`.
@Observable
@MainActor
final class CommandPalettePanelController {
    var searchQuery: String = "" {
        didSet {
            if searchQuery != oldValue {
                refreshResults()
            }
        }
    }
    var displayedItems: [PaletteItem] = []
    var calcResult: PaletteCalcResultDTO?
    var selectedIndex: Int = 0
    var inlineArgSession: PaletteInlineArgSession?
    var focusTrigger: UInt64 = 0
    var toastMessage: String?

    var isVisible: Bool { panel?.isVisible == true }

    @ObservationIgnored let capability: CommandPaletteCapability
    @ObservationIgnored private var panel: MaitilsFloatingPanel?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var globalClickMonitor: Any?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var lastExternalApp: NSRunningApplication?
    @ObservationIgnored private nonisolated(unsafe) var workspaceObserver: NSObjectProtocol?
    @ObservationIgnored private var allItemsByID: [String: PaletteItem] = [:]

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
                    if self.panel?.isVisible == true {
                        self.hide(restoreFocus: false)
                    }
                }
            }
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    func toggle() {
        if isVisible {
            hide(restoreFocus: true)
        } else {
            show(initialQuery: nil)
        }
    }

    func show(initialQuery: String? = nil) {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }

        inlineArgSession = nil
        toastMessage = nil
        selectedIndex = 0
        searchQuery = initialQuery ?? ""
        capability.refreshAppsIfNeeded { [weak self] in
            self?.refreshResults()
        }
        refreshResults()

        let targetPanel = ensurePanel()
        positionPanel(targetPanel)
        targetPanel.orderFrontRegardless()
        targetPanel.makeKey()
        focusTrigger &+= 1
        installMonitors()
    }

    func hide(restoreFocus: Bool) {
        removeMonitors()
        toastTask?.cancel()
        toastTask = nil
        toastMessage = nil
        inlineArgSession = nil
        panel?.orderOut(nil)

        if restoreFocus, let prev = lastExternalApp, !prev.isTerminated {
            prev.activate()
        }
    }

    func tearDown() {
        removeMonitors()
        toastTask?.cancel()
        toastTask = nil
        panel?.tearDown()
        panel = nil
    }

    func refreshResults() {
        let allItems = capability.buildIndexedItems()
        allItemsByID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })

        if capability.showCalculator {
            calcResult = capability.evaluateCalculator(query: searchQuery)
        } else {
            calcResult = nil
        }

        let rankedIDs = capability.rankCandidates(query: searchQuery, items: allItems)
        var ordered: [PaletteItem] = rankedIDs.compactMap { allItemsByID[$0] }
        if ordered.isEmpty && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ordered = Array(allItems.prefix(capability.maxResults))
        }
        displayedItems = ordered
        if selectedIndex >= displayedItems.count {
            selectedIndex = 0
        }
    }

    func moveSelection(_ delta: Int) {
        let count = displayedItems.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    func enterInlineArgIfPossible() -> Bool {
        guard inlineArgSession == nil,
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

    func executeSelected() {
        if let session = inlineArgSession {
            let trimmed = session.argText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            hide(restoreFocus: true)
            _ = PluginBus.shared.invokeAutomationAction(
                pluginID: session.pluginID,
                action: session.action,
                params: [session.paramKey: .string(trimmed)]
            )
            capability.recordItemUse(id: session.itemID)
            return
        }

        if let calc = calcResult, (displayedItems.isEmpty || searchQuery.trimmingCharacters(in: .whitespaces).hasPrefix("=")) {
            copyToPasteboard(calc.copyValue)
            showToast(String(format: L10n.tr("Copied %@"), calc.copyValue))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.hide(restoreFocus: true)
            }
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
            hide(restoreFocus: true)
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
            hide(restoreFocus: false)
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        case .openMainTab(let tab):
            hide(restoreFocus: false)
            capability.hostCallbacks.openMainTab(tab)
        case .openPluginSettings(let pluginID):
            hide(restoreFocus: false)
            capability.hostCallbacks.openFeatureSheet(pluginID)
        case .togglePlugin(let pluginID, let targetEnabled):
            capability.hostCallbacks.setPluginEnabled(pluginID, targetEnabled)
            refreshResults()
            showToast(targetEnabled ? L10n.tr("Enabled") : L10n.tr("Disabled"))
        case .reloadAllConfigs:
            hide(restoreFocus: true)
            capability.hostCallbacks.reloadAllConfigs()
        case .checkForUpdates:
            hide(restoreFocus: false)
            capability.hostCallbacks.checkForUpdates()
        case .copyText(let text):
            copyToPasteboard(text)
            hide(restoreFocus: true)
        case .providerExecute(let pluginID, let capabilityName, let itemID, let payload):
            hide(restoreFocus: true)
            DispatchQueue.main.async {
                var body: [String: Any] = payload
                body["item_id"] = itemID
                _ = PluginBus.shared.invokeService(capability: capabilityName, action: "execute", payload: body)
                _ = pluginID
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        toastMessage = text
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    // MARK: - Panel & Event Monitors

    private func ensurePanel() -> MaitilsFloatingPanel {
        if let panel { return panel }
        let created = MaitilsFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.borderless],
            level: .floating,
            acceptsKey: true,
            hasShadow: true,
            movableByBackground: false,
            hideTitleBarChrome: true,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        )
        created.onCancel = { [weak self] in
            guard let self else { return }
            if self.inlineArgSession != nil {
                self.inlineArgSession = nil
            } else {
                self.hide(restoreFocus: true)
            }
        }
        created.onResignKey = { [weak self] in
            self?.hide(restoreFocus: false)
        }

        let hosting = NSHostingView(rootView: CommandPaletteGlassStageView(controller: self))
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
        let y = visible.maxY - h - max(90, visible.height * 0.16)
        panel.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 24, y)))
    }

    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            switch event.keyCode {
            case 125: // Down arrow
                if self.inlineArgSession == nil {
                    self.moveSelection(1)
                    return nil
                }
            case 126: // Up arrow
                if self.inlineArgSession == nil {
                    self.moveSelection(-1)
                    return nil
                }
            case 48: // Tab
                if self.inlineArgSession == nil && self.enterInlineArgIfPossible() {
                    return nil
                }
            case 36, 76: // Return / Enter
                self.executeSelected()
                return nil
            case 53: // Escape
                if self.inlineArgSession != nil {
                    self.inlineArgSession = nil
                } else {
                    self.hide(restoreFocus: true)
                }
                return nil
            default:
                break
            }
            return event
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

/// Static Liquid Glass `Glass Stage` view rendered inside `CommandPalettePanelController`.
private struct CommandPaletteGlassStageView: View {
    @Bindable var controller: CommandPalettePanelController
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
                .opacity(0.6)

            if let calc = controller.calcResult, controller.inlineArgSession == nil {
                calcBanner(calc)
                Divider()
                    .opacity(0.45)
            }

            if let session = controller.inlineArgSession {
                inlineArgHint(session)
            } else {
                resultsList
            }

            Divider()
                .opacity(0.45)
            footerBar
        }
        .frame(width: 640, height: 420)
        .ignoresSafeArea()
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onChange(of: controller.focusTrigger) { _, _ in
            searchFocused = true
        }
        .onAppear {
            searchFocused = true
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            if let session = controller.inlineArgSession {
                HStack(spacing: 6) {
                    Image(systemName: session.systemImage)
                        .foregroundStyle(Color.accentColor)
                    Text(session.title)
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))

                TextField(
                    session.paramPlaceholder.isEmpty ? session.paramLabel : session.paramPlaceholder,
                    text: Binding(
                        get: { controller.inlineArgSession?.argText ?? "" },
                        set: { controller.inlineArgSession?.argText = $0 }
                    )
                )
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searchFocused)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.secondary)

                TextField(
                    L10n.tr("Search plugins, apps, commands, or = math…"),
                    text: $controller.searchQuery
                )
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searchFocused)
            }

            if let toast = controller.toastMessage {
                Text(toast)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else if !controller.searchQuery.isEmpty && controller.inlineArgSession == nil {
                Button {
                    controller.searchQuery = ""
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
            controller.executeSelected()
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

    private func inlineArgHint(_ session: PaletteInlineArgSession) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Text(String(format: L10n.tr("Enter %@ for %@"), session.paramLabel, session.pluginName))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(L10n.tr("Press ↵ to run or Esc to go back"))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultsList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if controller.displayedItems.isEmpty {
                    Text(L10n.tr("No matching commands."))
                        .foregroundStyle(.secondary)
                        .padding(.top, 48)
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(controller.displayedItems.enumerated()), id: \.element.id) { idx, item in
                            PaletteResultRow(item: item, isSelected: idx == controller.selectedIndex)
                                .id(idx)
                                .onTapGesture {
                                    controller.selectedIndex = idx
                                    controller.execute(item: item)
                                }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }
            .onChange(of: controller.selectedIndex) { _, newIdx in
                withAnimation(.easeOut(duration: 0.1)) {
                    proxy.scrollTo(newIdx)
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 14) {
            Text("↑↓ Navigate")
            Text("↵ Run")
            Text("Tab Arg")
            Text("Esc Close")
            Spacer()
            Text("@ Apps · : Plugins · = Calc")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct PaletteResultRow: View {
    let item: PaletteItem
    let isSelected: Bool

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
