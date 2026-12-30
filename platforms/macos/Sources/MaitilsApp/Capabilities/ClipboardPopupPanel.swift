import AppKit
import MaitilsBridge
import Observation
import SwiftUI

/// Non-activating floating Maccy-style panel presenting searchable clipboard history and FIFO badges.
@Observable
@MainActor
final class ClipboardPopupController {
    var searchQuery: String = ""
    var items: [ClipboardEntryViewDTO] = []
    var selectedIndex: Int = 0
    var focusTrigger: UInt64 = 0
    var isCommandHeld: Bool = false
    var cmdPickedIDs: [UInt64] = []
    var draggingItemID: UInt64? = nil
    var isLayoutFixerAvailable: Bool = false
    var layoutFixerHotkeyDisplay: String? = nil
    var isShelfAvailable: Bool = false
    var recentlyTransformedID: UInt64? = nil

    @ObservationIgnored var skipNextSearchReset: Bool = false
    @ObservationIgnored var isDraggingOut: Bool = false
    var isVisible: Bool { panel?.isVisible == true }

    let clipboard: ClipboardController

    @ObservationIgnored private var panel: MaitilsFloatingPanel?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var globalClickMonitor: Any?
    @ObservationIgnored private var transformFlashTask: Task<Void, Never>?
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private var lastExternalApp: NSRunningApplication?
    @ObservationIgnored private nonisolated(unsafe) var workspaceObserver: NSObjectProtocol?

    /// Creates a popup controller attached to `clipboard`.
    init(clipboard: ClipboardController) {
        self.clipboard = clipboard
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
                    if self.panel?.isVisible == true && !self.isDraggingOut {
                        self.hide(restoreFocus: false)
                    }
                }
            }
        }

        clipboard.onTogglePopup = { [weak self] in
            self?.toggle()
        }
        clipboard.onBeforePaste = { [weak self] in
            self?.hide(restoreFocus: true)
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    /// Shows the popup if hidden, or dismisses it if visible.
    func toggle(preferExternalApp: Bool = false) {
        if panel?.isVisible == true {
            hide(restoreFocus: false)
        } else {
            show(preferExternalApp: preferExternalApp)
        }
    }

    /// Opens the floating panel centered near the upper middle of the screen containing the pointer
    /// without activating Maitils's main application window.
    func show(preferExternalApp: Bool = false) {
        clipboard.syncPasteboardNow()

        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
            lastExternalApp = front
        } else if preferExternalApp || !(NSApp.keyWindow?.firstResponder is NSTextView) {
            previousApp = lastExternalApp
        } else {
            // Preserve focus when triggered while actively typing inside a Maitils text field.
            previousApp = nil
        }

        searchQuery = ""
        refreshItems()
        selectedIndex = 0
        isCommandHeld = false
        cmdPickedIDs.removeAll()
        draggingItemID = nil
        isDraggingOut = false
        isLayoutFixerAvailable = (PluginBus.shared.invokeService(capability: "text.transform", action: "is_available") as? Bool) ?? false
        layoutFixerHotkeyDisplay = PluginBus.shared.invokeService(capability: "text.transform", action: "hotkey") as? String
        isShelfAvailable = (PluginBus.shared.invokeService(capability: "shelf.drop", action: "is_available") as? Bool) ?? false
        recentlyTransformedID = nil

        let panel = ensurePanel()
        positionPanel(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
        focusTrigger &+= 1
        installMonitors()
    }

    /// Closes the floating panel, removes temporary monitors, and restores focus to `previousApp` when pasting.
    func hide(restoreFocus: Bool = false) {
        removeMonitors()
        transformFlashTask?.cancel()
        transformFlashTask = nil
        recentlyTransformedID = nil
        isCommandHeld = false
        cmdPickedIDs.removeAll()
        draggingItemID = nil
        isDraggingOut = false
        items.removeAll()
        MaitilsThumbnailLoader.clearCache()
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
        if panel != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, let current = self.panel, !current.isVisible else { return }
                current.tearDown()
                self.panel = nil
            }
        }
        if restoreFocus,
           let target = previousApp,
           target.bundleIdentifier != Bundle.main.bundleIdentifier,
           (NSApp.isActive || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier) {
            target.activate()
        }
    }

    /// Refreshes visible entries from Rust matching the current search query.
    func refreshItems() {
        items = clipboard.search(query: searchQuery)
        if items.isEmpty {
            selectedIndex = 0
        } else if selectedIndex >= items.count {
            selectedIndex = items.count - 1
        }
    }

    /// Pastes the currently selected item (or `index` if supplied).
    func pasteItem(at index: Int? = nil) {
        let targetIndex = index ?? selectedIndex
        guard items.indices.contains(targetIndex) else { return }
        clipboard.pasteEntry(id: items[targetIndex].id)
    }

    /// Toggles pin state for the currently selected item.
    func togglePinSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        clipboard.togglePin(id: items[selectedIndex].id)
        refreshItems()
    }

    /// Converts the selected (or specified) text entry in place using Layout Typo Fixer.
    func fixLayout(for entryID: UInt64? = nil) {
        let target: ClipboardEntryViewDTO?
        if let entryID {
            target = items.first(where: { $0.id == entryID })
        } else if items.indices.contains(selectedIndex) {
            target = items[selectedIndex]
        } else {
            target = nil
        }
        guard let item = target,
              item.kindLabel == "text",
              let original = clipboard.textContent(for: item.id),
              let converted = PluginBus.shared.invokeService(
                  capability: "text.transform",
                  action: "transform",
                  payload: ["text": original]
              ) as? String,
              converted != original else {
            return
        }
        guard clipboard.updateEntryText(id: item.id, newText: converted, previousText: original) else {
            return
        }
        refreshItems()
        if !searchQuery.isEmpty && !items.contains(where: { $0.id == item.id }) {
            skipNextSearchReset = true
            searchQuery = ""
            refreshItems()
        }
        if let newIndex = items.firstIndex(where: { $0.id == item.id }) {
            selectedIndex = newIndex
        }
        recentlyTransformedID = item.id
        transformFlashTask?.cancel()
        transformFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled, let self, self.recentlyTransformedID == item.id else { return }
            self.recentlyTransformedID = nil
        }
    }

    /// Deletes the currently selected item.
    func deleteSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        clipboard.deleteEntry(id: items[selectedIndex].id)
        refreshItems()
    }

    /// Switches sequential paste order between FIFO and LIFO immediately.
    func toggleSequentialMode() {
        clipboard.toggleSequentialMode()
        refreshItems()
    }

    /// Moves the currently selected row up (`-1`) or down (`+1`) in both history and paste queue.
    func moveSelected(by delta: Int) {
        let nextIndex = selectedIndex + delta
        guard items.indices.contains(selectedIndex), items.indices.contains(nextIndex) else { return }
        if clipboard.moveEntry(sourceID: items[selectedIndex].id, targetID: items[nextIndex].id) {
            refreshItems()
            selectedIndex = nextIndex
        }
    }

    /// Moves `sourceID` to `targetID`'s slot during `⌘+Drag` reordering.
    func moveItem(sourceID: UInt64, targetID: UInt64) {
        if clipboard.moveEntry(sourceID: sourceID, targetID: targetID) {
            refreshItems()
            if let newIndex = items.firstIndex(where: { $0.id == sourceID }) {
                selectedIndex = newIndex
            }
        }
    }

    /// Picks/unpicks rows while holding `⌘` to assign custom `#1, #2, ...` order.
    func commandClickItem(id: UInt64) {
        if let existingIdx = cmdPickedIDs.firstIndex(of: id) {
            cmdPickedIDs.remove(at: existingIdx)
        } else {
            cmdPickedIDs.append(id)
        }
        if !cmdPickedIDs.isEmpty {
            clipboard.setCustomOrder(ids: cmdPickedIDs)
            refreshItems()
            if let newIndex = items.firstIndex(where: { $0.id == id }) {
                selectedIndex = newIndex
            }
        }
    }

    /// Hides Clipboard popup and opens Drop Shelf through `PluginBus`.
    func switchToShelf() {
        hide(restoreFocus: false)
        _ = PluginBus.shared.invokeService(capability: "shelf.drop", action: "open")
    }

    /// Sends clipboard item `id` to Drop Shelf and reveals the Shelf.
    func sendToShelf(id: UInt64) {
        guard let (payload, imagePath) = clipboard.entryPayload(id: id) else { return }
        let dict: [String: Any]
        switch payload {
        case .text(let content, _):
            dict = ["kind": "text", "content": content]
        case .files(let paths):
            dict = ["kind": "files", "paths": paths]
        case .image(_, _, _):
            guard let imagePath else { return }
            dict = ["kind": "image", "image_path": imagePath]
        }
        _ = PluginBus.shared.invokeService(capability: "shelf.drop", action: "add_item", payload: dict)
        hide(restoreFocus: false)
        _ = PluginBus.shared.invokeService(capability: "shelf.drop", action: "open")
    }

    /// Materializes a clipboard entry into real file URLs for native drag-out.
    func exportURLs(for item: ClipboardEntryViewDTO) -> [URL] {
        guard let (payload, imagePath) = clipboard.entryPayload(id: item.id) else { return [] }
        let ext = (PluginBus.shared.invokeService(
            capability: "shelf.drop",
            action: "default_text_extension"
        ) as? String) ?? "txt"
        return ShelfFileExporter.materializeClipboardEntry(
            payload: payload,
            resolvedImagePath: imagePath,
            preview: item.preview,
            defaultTextExtension: ext
        )
    }

    /// Returns a crisp preview image for an active Clipboard drag session.
    func dragPreviewImage(for item: ClipboardEntryViewDTO) -> NSImage? {
        if item.kindLabel == "image", let path = item.imagePath {
            return MaitilsThumbnailLoader.loadThumbnail(
                forFileURL: URL(fileURLWithPath: path),
                maxPixelSize: 96,
                requireImageExtension: false
            )
        }
        if item.kindLabel == "files", let firstPath = item.filePaths.first {
            let url = URL(fileURLWithPath: firstPath)
            return MaitilsThumbnailLoader.loadThumbnail(
                forFileURL: url,
                maxPixelSize: 96,
                requireImageExtension: true
            ) ?? NSWorkspace.shared.icon(forFile: firstPath)
        }
        return NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
    }

    /// Finishes an external drag-out session, dismissing the popup only if dropped successfully.
    func handleDragEnded(succeeded: Bool) {
        isDraggingOut = false
        if succeeded {
            hide(restoreFocus: false)
        }
    }

    /// Lazily constructs the non-activating floating `MaitilsFloatingPanel`.
    private func ensurePanel() -> MaitilsFloatingPanel {
        if let existing = panel {
            return existing
        }
        let width: CGFloat = 460
        let height: CGFloat = 420
        let created = MaitilsFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .fullSizeContentView],
            level: .floating,
            acceptsKey: true,
            hasShadow: true,
            movableByBackground: true,
            hideTitleBarChrome: true
        )
        created.onResignKey = { [weak self] in
            guard let self, !self.isDraggingOut else { return }
            self.hide(restoreFocus: false)
        }

        let rootView = ClipboardPopupView(popup: self, clipboard: clipboard)
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        created.contentView = hosting
        panel = created
        return created
    }

    /// Places the panel cleanly in the upper-center region of the screen hosting the cursor.
    private func positionPanel(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let frame = panel.frame
        let originX = visible.midX - frame.width / 2
        let originY = visible.maxY - frame.height - max(80, visible.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    /// Intercepts navigation shortcuts, `⌘` hold state, and outside clicks while the popup is visible.
    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }

            if event.type == .flagsChanged {
                let cmdDown = event.modifierFlags.contains(.command)
                if self.isCommandHeld != cmdDown {
                    self.isCommandHeld = cmdDown
                    if !cmdDown {
                        self.cmdPickedIDs.removeAll()
                        self.draggingItemID = nil
                    }
                }
                return event
            }

            // Mask out .numericPad and .function flags automatically added to arrow keys on macOS.
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // Esc dismisses immediately.
            if event.keyCode == 53 {
                self.hide(restoreFocus: false)
                return nil
            }
            // Return / Enter pastes the highlighted row.
            if event.keyCode == 36 || event.keyCode == 76 {
                self.pasteItem()
                return nil
            }
            // Cmd+Up / Cmd+Down reorders the selected row in both history and paste queue.
            if mods == .command && event.keyCode == 126 {
                self.moveSelected(by: -1)
                return nil
            }
            if mods == .command && event.keyCode == 125 {
                self.moveSelected(by: 1)
                return nil
            }
            // Cmd+M toggles FIFO <-> LIFO sequential mode.
            if mods == .command && event.keyCode == 46 {
                self.toggleSequentialMode()
                return nil
            }
            // Up / Down arrows move selection.
            if mods.isEmpty && event.keyCode == 126 {
                if !self.items.isEmpty {
                    self.selectedIndex = max(0, self.selectedIndex - 1)
                }
                return nil
            }
            if mods.isEmpty && event.keyCode == 125 {
                if !self.items.isEmpty {
                    self.selectedIndex = min(self.items.count - 1, self.selectedIndex + 1)
                }
                return nil
            }
            // Cmd+P pins/unpins selected row.
            if mods == .command && event.keyCode == 35 {
                self.togglePinSelected()
                return nil
            }
            // Cmd+Delete removes selected row.
            if mods == .command && event.keyCode == 51 {
                self.deleteSelected()
                return nil
            }
            // Cmd+1..9 pastes the matching row directly.
            if mods == .command, let chars = event.charactersIgnoringModifiers, let digit = Int(chars), (1...9).contains(digit) {
                self.pasteItem(at: digit - 1)
                return nil
            }
            return event
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible, !self.isDraggingOut else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hide(restoreFocus: false)
                }
            }
        }
    }

    /// Removes temporary key and global click monitors when the panel closes.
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

/// Tracks row bounding frames in the popup list coordinate space for `⌘+Drag` reordering.
private struct RowFramePreferenceKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: [UInt64: CGRect] = [:]

    static func reduce(value: inout [UInt64: CGRect], nextValue: () -> [UInt64: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Keyboard-first Maccy-style SwiftUI content inside the floating panel.
private struct ClipboardPopupView: View {
    @Bindable var popup: ClipboardPopupController
    @ObservedObject var clipboard: ClipboardController
    @FocusState private var searchFocused: Bool
    @State private var rowFrames: [UInt64: CGRect] = [:]

    var body: some View {
        VStack(spacing: 0) {
            // Search & FIFO/LIFO mode header
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search clipboard history…", text: $popup.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($searchFocused)
                    .onChange(of: popup.searchQuery) { _, _ in
                        if popup.skipNextSearchReset {
                            popup.skipNextSearchReset = false
                        } else {
                            popup.selectedIndex = 0
                        }
                        popup.refreshItems()
                    }

                HStack(spacing: 4) {
                    Button {
                        popup.toggleSequentialMode()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 8, weight: .bold))
                            Text(clipboard.fifoCount > 0
                                 ? "\(clipboard.sequentialModeLabel) \(clipboard.fifoCount)"
                                 : clipboard.sequentialModeLabel)
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.18))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Click or press ⌘M to switch FIFO / LIFO")

                    if popup.isShelfAvailable {
                        Button {
                            popup.switchToShelf()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "tray.and.arrow.down.fill")
                                    .font(.system(size: 8, weight: .bold))
                                Text("Shelf")
                                    .font(.caption2.weight(.semibold))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.16))
                            .foregroundStyle(.primary)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Switch to Drop Shelf")
                    }

                    if clipboard.fifoCount > 0 {
                        Button {
                            clipboard.clearFIFO()
                            popup.refreshItems()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .padding(4)
                                .background(Color.secondary.opacity(0.16))
                                .foregroundStyle(.secondary)
                                .clipShape(Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Clear \(clipboard.sequentialModeLabel) queue")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            // History list
            if popup.items.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "doc.on.clipboard")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text(popup.searchQuery.isEmpty ? "Clipboard history is empty" : "No matching items")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(popup.items.enumerated()), id: \.element.id) { index, item in
                                ShelfDragSourceView(
                                    isDragEnabled: !popup.isCommandHeld,
                                    fillsWidth: true,
                                    urlsProvider: { popup.exportURLs(for: item) },
                                    previewImageProvider: { popup.dragPreviewImage(for: item) },
                                    onDragStarted: { popup.isDraggingOut = true },
                                    onDragEnded: { ok in popup.handleDragEnded(succeeded: ok) },
                                    onTap: { popup.pasteItem(at: index) }
                                ) {
                                    ClipboardPopupRow(
                                        item: item,
                                        shortcutNumber: index < 9 ? index + 1 : nil,
                                        isSelected: index == popup.selectedIndex,
                                        isCommandHeld: popup.isCommandHeld,
                                        isCmdPicked: popup.cmdPickedIDs.contains(item.id),
                                        isDragging: popup.draggingItemID == item.id,
                                        isRecentlyTransformed: popup.recentlyTransformedID == item.id
                                    )
                                }
                                .contextMenu {
                                    if popup.isLayoutFixerAvailable && item.kindLabel == "text" {
                                        if let layoutFixerHotkey = popup.layoutFixerHotkeyDisplay {
                                            Button("Fix Layout (\(layoutFixerHotkey))") {
                                                popup.fixLayout(for: item.id)
                                            }
                                        } else {
                                            Button("Fix Layout") {
                                                popup.fixLayout(for: item.id)
                                            }
                                        }
                                    }
                                    if popup.isShelfAvailable {
                                        Button("Send to Shelf") {
                                            popup.sendToShelf(id: item.id)
                                        }
                                    }
                                    Button(item.pinned ? "Unpin" : "Pin") {
                                        clipboard.togglePin(id: item.id)
                                        popup.refreshItems()
                                    }
                                    Button("Delete", role: .destructive) {
                                        clipboard.deleteEntry(id: item.id)
                                        popup.refreshItems()
                                    }
                                }
                                .background(
                                    GeometryReader { geo in
                                        Color.clear.preference(
                                            key: RowFramePreferenceKey.self,
                                            value: [item.id: geo.frame(in: .named("clipboardList"))]
                                        )
                                    }
                                )
                                .highPriorityGesture(
                                    DragGesture(minimumDistance: 6, coordinateSpace: .named("clipboardList"))
                                        .onChanged { value in
                                            popup.draggingItemID = item.id
                                            let y = value.location.y
                                            if let hit = rowFrames.first(where: { $0.value.minY...$0.value.maxY ~= y }),
                                               hit.key != item.id {
                                                popup.moveItem(sourceID: item.id, targetID: hit.key)
                                            }
                                        }
                                        .onEnded { _ in
                                            popup.draggingItemID = nil
                                        },
                                    including: popup.isCommandHeld ? .all : .none
                                )
                                .simultaneousGesture(
                                    TapGesture().onEnded {
                                        popup.commandClickItem(id: item.id)
                                    },
                                    including: popup.isCommandHeld ? .all : .none
                                )
                                .id(item.id)
                            }
                        }
                        .padding(6)
                        .coordinateSpace(name: "clipboardList")
                        .onPreferenceChange(RowFramePreferenceKey.self) { frames in
                            rowFrames = frames
                        }
                    }
                    .onChange(of: popup.selectedIndex) { _, newIndex in
                        if popup.items.indices.contains(newIndex) {
                            proxy.scrollTo(popup.items[newIndex].id, anchor: .center)
                        }
                    }
                    .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                }
            }

            Divider()

            // Compact shortcut footer (adapts when holding Command)
            HStack(spacing: 8) {
                if popup.isCommandHeld {
                    Text("⌘ Reorder — Drag or ⌘↑↓ to move • Click to pick #1, #2… • ⌘M FIFO/LIFO")
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                    Spacer()
                } else {
                    Text("↵ Paste")
                    Text("Drag as File")
                    if let hotkey = popup.layoutFixerHotkeyDisplay {
                        Text("\(hotkey) Layout")
                    }
                    Text("Hold ⌘ Reorder")
                    Text("⌘M FIFO/LIFO")
                    Spacer()
                    Text("\(clipboard.fifoPasteHotkey.display) \(clipboard.sequentialModeLabel)")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background {
            // Keep Liquid Glass on a static backdrop layer so list scrolling does not re-render it.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear {
            searchFocused = true
        }
        .onChange(of: popup.focusTrigger) { _, _ in
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
        .onChange(of: clipboard.historyRevision) { _, _ in
            popup.refreshItems()
        }
    }
}

/// Single row inside the Maccy-style clipboard popup.
private struct ClipboardPopupRow: View {
    let item: ClipboardEntryViewDTO
    let shortcutNumber: Int?
    let isSelected: Bool
    let isCommandHeld: Bool
    let isCmdPicked: Bool
    let isDragging: Bool
    let isRecentlyTransformed: Bool

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            if isCommandHeld {
                Image(systemName: "line.3.horizontal")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
            }

            rowIcon

            VStack(alignment: .leading, spacing: 2) {
                Text(item.preview)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                HStack(spacing: 6) {
                    if let source = item.sourceApp, !source.isEmpty {
                        Text(source)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if item.kindLabel == "files" {
                        Text("\(item.filePaths.count) ref")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else if item.byteLen > 0 {
                        Text(formattedSize(item.byteLen))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 4)

            if item.pinned {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if let pos = item.fifoPosition {
                Text("#\(pos)")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.18))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(Capsule())
            }

            if let shortcutNumber {
                Text("⌘\(shortcutNumber)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            ConcentricRectangle(corners: .concentric(minimum: .fixed(7)), isUniform: true)
                .fill(isDragging
                      ? Color.accentColor.opacity(0.3)
                      : (isSelected
                         ? Color.accentColor.opacity(0.22)
                         : (isHovered ? Color.primary.opacity(0.06) : Color.clear)))
        )
        .overlay(
            ConcentricRectangle(corners: .concentric(minimum: .fixed(7)), isUniform: true)
                .stroke(
                    isRecentlyTransformed
                        ? Color.green.opacity(0.85)
                        : ((isCmdPicked || isDragging) ? Color.accentColor : Color.clear),
                    lineWidth: isRecentlyTransformed ? 1.5 : 1
                )
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
    }

    @ViewBuilder
    private var rowIcon: some View {
        if item.kindLabel == "image",
           let path = item.imagePath,
           let nsImage = MaitilsThumbnailLoader.loadThumbnail(
               forFileURL: URL(fileURLWithPath: path),
               maxPixelSize: 64,
               requireImageExtension: false
           ) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else if item.kindLabel == "files",
                  let first = item.filePaths.first,
                  let nsImage = MaitilsThumbnailLoader.loadThumbnail(
                      forFileURL: URL(fileURLWithPath: first),
                      maxPixelSize: 64,
                      requireImageExtension: true
                  ) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            Image(systemName: symbolName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }

    private var symbolName: String {
        switch item.kindLabel {
        case "files": return "doc"
        case "image": return "photo"
        default: return "text.alignleft"
        }
    }

    private func formattedSize(_ bytes: Int) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        if bytes < 1024 * 1024 {
            return "\(bytes / 1024) KB"
        }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }
}
