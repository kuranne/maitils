import AppKit
import SwiftUI

/// Non-activating floating panel presenting fuzzy-searchable menu bar commands for the target app.
@MainActor
final class MenuActionPopupController: ObservableObject {
    @Published var searchQuery: String = ""
    @Published var displayedItems: [MenuBarActionItem] = []
    @Published var recentIDs: Set<String> = []
    @Published var selectedIndex: Int = 0
    @Published var focusTrigger: UInt64 = 0
    @Published var targetAppName: String = ""
    @Published var targetAppIcon: NSImage?
    @Published var copiedFlashID: String?
    @Published var statusNote: String?

    var isVisible: Bool { panel?.isVisible == true }

    private var panel: MenuActionFloatingPanel?
    private var keyMonitor: Any?
    private var globalClickMonitor: Any?
    private var copiedFlashTask: Task<Void, Never>?

    private var scannedItems: [ScannedMenuItem] = []
    private var scannedByID: [String: ScannedMenuItem] = [:]
    private var targetApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private nonisolated(unsafe) var workspaceObserver: NSObjectProtocol?

    private let recentPathsProvider: (String) -> [String]
    private let includeDisabledProvider: () -> Bool
    private let showRecentProvider: () -> Bool
    private let onRecordRecent: (String, String) -> Void
    private let onActionCompleted: (String) -> Void

    init(
        includeDisabledProvider: @escaping () -> Bool,
        showRecentProvider: @escaping () -> Bool,
        recentPathsProvider: @escaping (String) -> [String],
        onRecordRecent: @escaping (String, String) -> Void,
        onActionCompleted: @escaping (String) -> Void
    ) {
        self.includeDisabledProvider = includeDisabledProvider
        self.showRecentProvider = showRecentProvider
        self.recentPathsProvider = recentPathsProvider
        self.onRecordRecent = onRecordRecent
        self.onActionCompleted = onActionCompleted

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
            hide(restoreFocus: false)
        } else {
            show()
        }
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        let resolvedApp: NSRunningApplication?
        if let front, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            resolvedApp = front
            lastExternalApp = front
        } else {
            resolvedApp = lastExternalApp
        }

        targetApp = resolvedApp
        targetAppName = resolvedApp?.localizedName ?? "No Active App"
        targetAppIcon = resolvedApp?.icon
        searchQuery = ""
        selectedIndex = 0
        copiedFlashID = nil
        statusNote = nil

        if !AXIsProcessTrusted() {
            scannedItems = []
            scannedByID = [:]
            displayedItems = []
            statusNote = "Accessibility permission required to scan menu bar."
        } else if let app = resolvedApp {
            let scanned = AXMenuBarScanner.scan(app: app, includeDisabled: includeDisabledProvider())
            scannedItems = scanned
            scannedByID = Dictionary(uniqueKeysWithValues: scanned.map { ($0.id, $0) })
            if scanned.isEmpty {
                statusNote = "No menu items found for \(targetAppName)."
            }
            refreshFilteredItems()
        } else {
            scannedItems = []
            scannedByID = [:]
            displayedItems = []
            statusNote = "Switch to an app first, then press your Menu Action shortcut."
        }

        let panel = ensurePanel()
        positionPanel(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
        focusTrigger &+= 1
        installMonitors()
    }

    func hide(restoreFocus: Bool = false) {
        removeMonitors()
        copiedFlashTask?.cancel()
        copiedFlashTask = nil
        copiedFlashID = nil
        scannedItems.removeAll()
        scannedByID.removeAll()
        displayedItems.removeAll()
        recentIDs.removeAll()
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
        if panel != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, let current = self.panel, !current.isVisible else { return }
                current.contentView = nil
                self.panel = nil
            }
        }
        if restoreFocus,
           let target = targetApp,
           target.bundleIdentifier != Bundle.main.bundleIdentifier,
           (NSApp.isActive || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier) {
            target.activate()
        }
    }

    func refreshFilteredItems() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleID = targetApp?.bundleIdentifier ?? ""
        let recents = showRecentProvider() && !bundleID.isEmpty ? recentPathsProvider(bundleID) : []

        if query.isEmpty {
            let recentSet = Set(recents)
            let pinnedRecent = recents.compactMap { scannedByID[$0]?.item }
            let rest = scannedItems.map(\.item).filter { !recentSet.contains($0.id) }
            recentIDs = Set(pinnedRecent.map(\.id))
            displayedItems = pinnedRecent + rest
        } else {
            recentIDs.removeAll()
            let scored: [(item: MenuBarActionItem, score: Int)] = scannedItems.compactMap { entry in
                guard let score = AXMenuBarScanner.fuzzyScore(query: query, item: entry.item) else {
                    return nil
                }
                return (entry.item, score)
            }
            displayedItems = scored
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
                }
                .map(\.item)
        }

        if displayedItems.isEmpty {
            selectedIndex = 0
        } else if selectedIndex >= displayedItems.count {
            selectedIndex = displayedItems.count - 1
        }
    }

    func triggerSelected(at index: Int? = nil) {
        let idx = index ?? selectedIndex
        guard displayedItems.indices.contains(idx) else { return }
        let chosen = displayedItems[idx]
        guard let scanned = scannedByID[chosen.id], chosen.isEnabled else { return }

        let bundleID = targetApp?.bundleIdentifier ?? ""
        let element = scanned.element
        hide(restoreFocus: true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            let ok = AXMenuBarScanner.performPress(element)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if ok {
                    if !bundleID.isEmpty {
                        self.onRecordRecent(bundleID, chosen.id)
                    }
                    self.onActionCompleted("Ran \(chosen.id)")
                } else {
                    self.onActionCompleted("Failed to press \(chosen.id)")
                }
            }
        }
    }

    func copySelectedPath(at index: Int? = nil) {
        let idx = index ?? selectedIndex
        guard displayedItems.indices.contains(idx) else { return }
        let chosen = displayedItems[idx]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(chosen.id, forType: .string)
        copiedFlashID = chosen.id
        onActionCompleted("Copied '\(chosen.id)'")
        copiedFlashTask?.cancel()
        copiedFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled, let self, self.copiedFlashID == chosen.id else { return }
            self.copiedFlashID = nil
        }
    }

    private func ensurePanel() -> MenuActionFloatingPanel {
        if let existing = panel {
            return existing
        }
        let created = MenuActionFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isMovableByWindowBackground = true
        created.standardWindowButton(.closeButton)?.isHidden = true
        created.standardWindowButton(.miniaturizeButton)?.isHidden = true
        created.standardWindowButton(.zoomButton)?.isHidden = true
        created.backgroundColor = .clear
        created.hasShadow = true
        // Must stay false on a non-activating panel so it does not vanish while NSApp is inactive.
        created.hidesOnDeactivate = false
        created.onResignKey = { [weak self] in
            self?.hide(restoreFocus: false)
        }

        let hosting = NSHostingView(rootView: MenuActionPopupView(popup: self))
        hosting.sizingOptions = []
        created.contentView = hosting
        panel = created
        return created
    }

    private func positionPanel(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let frame = panel.frame
        let originX = visible.midX - frame.width / 2
        let originY = visible.maxY - frame.height - max(80, visible.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // Esc closes immediately.
            if event.keyCode == 53 {
                self.hide(restoreFocus: false)
                return nil
            }
            // Return / Enter triggers the selected menu bar item.
            if event.keyCode == 36 || event.keyCode == 76 {
                self.triggerSelected()
                return nil
            }
            // Cmd+C copies canonical menu_path (`File > Export > PDF…`).
            if mods == .command && event.keyCode == 8 {
                self.copySelectedPath()
                return nil
            }
            // Up / Down arrows move selection.
            if mods.isEmpty && event.keyCode == 126 {
                if !self.displayedItems.isEmpty {
                    self.selectedIndex = max(0, self.selectedIndex - 1)
                }
                return nil
            }
            if mods.isEmpty && event.keyCode == 125 {
                if !self.displayedItems.isEmpty {
                    self.selectedIndex = min(self.displayedItems.count - 1, self.selectedIndex + 1)
                }
                return nil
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

/// Non-activating panel subclass allowed to become key so search typing works immediately.
private final class MenuActionFloatingPanel: NSPanel {
    var onResignKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

private struct MenuActionPopupView: View {
    @ObservedObject var popup: MenuActionPopupController
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // App context + search header
            HStack(spacing: 8) {
                if let icon = popup.targetAppIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: "menubar.rectangle")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }

                TextField("Search \(popup.targetAppName) menu…", text: $popup.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($searchFocused)
                    .onChange(of: popup.searchQuery) { _, _ in
                        popup.selectedIndex = 0
                        popup.refreshFilteredItems()
                    }

                Text(popup.targetAppName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if popup.displayedItems.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "menubar.rectangle")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text(popup.statusNote ?? "No matching menu items")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(popup.displayedItems.enumerated()), id: \.element.id) { index, item in
                                let showRecentHeader = popup.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && index == 0
                                    && popup.recentIDs.contains(item.id)
                                let showAllHeader = popup.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && index > 0
                                    && popup.recentIDs.contains(popup.displayedItems[index - 1].id)
                                    && !popup.recentIDs.contains(item.id)

                                if showRecentHeader {
                                    sectionHeader("RECENT")
                                } else if showAllHeader {
                                    sectionHeader("MENU BAR")
                                }

                                MenuActionPopupRow(
                                    item: item,
                                    isSelected: index == popup.selectedIndex,
                                    isCopied: popup.copiedFlashID == item.id,
                                    onTap: { popup.triggerSelected(at: index) },
                                    onCopyPath: { popup.copySelectedPath(at: index) }
                                )
                                .id(item.id)
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: popup.selectedIndex) { _, newIndex in
                        if popup.displayedItems.indices.contains(newIndex) {
                            proxy.scrollTo(popup.displayedItems[newIndex].id, anchor: .center)
                        }
                    }
                    .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                }
            }

            Divider()

            HStack(spacing: 12) {
                Text("↑↓ Navigate")
                Text("↩ Run")
                Text("⌘C Copy Path")
                Spacer()
                Text("Esc Close")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background {
            // Static Liquid Glass backdrop behind scrolling content (macOS 26/27 rule).
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            searchFocused = true
        }
        .onChange(of: popup.focusTrigger) { _, _ in
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

private struct MenuActionPopupRow: View {
    let item: MenuBarActionItem
    let isSelected: Bool
    let isCopied: Bool
    let onTap: () -> Void
    let onCopyPath: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.isChecked ? "checkmark" : "command")
                .font(.system(size: 11, weight: item.isChecked ? .bold : .regular))
                .foregroundStyle(item.isChecked ? Color.accentColor : Color.secondary.opacity(0.65))
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(item.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                if !item.breadcrumb.isEmpty {
                    Text(item.breadcrumb)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if isCopied {
                Text("Copied")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
            } else if !item.shortcutDisplay.isEmpty {
                Text(item.shortcutDisplay)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .opacity(item.isEnabled ? 1.0 : 0.55)
        .background(
            ConcentricRectangle(corners: .concentric(minimum: .fixed(7)), isUniform: true)
                .fill(isSelected
                      ? Color.accentColor.opacity(0.22)
                      : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
        )
        .overlay(
            ConcentricRectangle(corners: .concentric(minimum: .fixed(7)), isUniform: true)
                .stroke(isCopied ? Color.green.opacity(0.8) : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(perform: onTap)
        .contextMenu {
            Button("Run", action: onTap)
                .disabled(!item.isEnabled)
            Button("Copy Menu Path", action: onCopyPath)
        }
    }
}
