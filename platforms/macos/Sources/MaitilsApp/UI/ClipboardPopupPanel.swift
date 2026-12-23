import AppKit
import MaitilsBridge
import SwiftUI

/// Non-activating floating Maccy-style panel presenting searchable clipboard history and FIFO badges.
@MainActor
final class ClipboardPopupController: ObservableObject {
    @Published var searchQuery: String = ""
    @Published var items: [ClipboardEntryViewDTO] = []
    @Published var selectedIndex: Int = 0
    @Published var focusTrigger: UInt64 = 0

    let clipboard: ClipboardController

    private var panel: KeyableFloatingPanel?
    private var keyMonitor: Any?
    private var globalClickMonitor: Any?
    private var previousApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private nonisolated(unsafe) var workspaceObserver: NSObjectProtocol?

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
                    if self.panel?.isVisible == true {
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
        if let panel, panel.isVisible {
            panel.orderOut(nil)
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

    /// Deletes the currently selected item.
    func deleteSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        clipboard.deleteEntry(id: items[selectedIndex].id)
        refreshItems()
    }

    /// Lazily constructs the non-activating floating `NSPanel`.
    private func ensurePanel() -> KeyableFloatingPanel {
        if let existing = panel {
            return existing
        }
        let width: CGFloat = 460
        let height: CGFloat = 420
        let created = KeyableFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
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
        // Must stay false on a non-activating panel so it does not vanish immediately while NSApp is inactive.
        created.hidesOnDeactivate = false
        created.onResignKey = { [weak self] in
            self?.hide(restoreFocus: false)
        }

        let rootView = ClipboardPopupView(popup: self, clipboard: clipboard)
        created.contentView = NSHostingView(rootView: rootView)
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

    /// Intercepts navigation shortcuts and outside clicks while the popup is visible.
    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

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
            // Up / Down arrows move selection.
            if event.keyCode == 126 {
                if !self.items.isEmpty {
                    self.selectedIndex = max(0, self.selectedIndex - 1)
                }
                return nil
            }
            if event.keyCode == 125 {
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
                guard let self, let panel = self.panel, panel.isVisible else { return }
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

/// Non-activating panel subclass allowed to become key so typing filters immediately.
private final class KeyableFloatingPanel: NSPanel {
    var onResignKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

/// Keyboard-first Maccy-style SwiftUI content inside the floating panel.
private struct ClipboardPopupView: View {
    @ObservedObject var popup: ClipboardPopupController
    @ObservedObject var clipboard: ClipboardController
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Search & FIFO header
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search clipboard history…", text: $popup.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($searchFocused)
                    .onChange(of: popup.searchQuery) { _, _ in
                        popup.selectedIndex = 0
                        popup.refreshItems()
                    }

                if clipboard.fifoCount > 0 {
                    Button {
                        clipboard.clearFIFO()
                        popup.refreshItems()
                    } label: {
                        HStack(spacing: 4) {
                            Text("FIFO \(clipboard.fifoCount)")
                                .font(.caption2.weight(.semibold))
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.18))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Clear FIFO queue")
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
                                ClipboardPopupRow(
                                    item: item,
                                    shortcutNumber: index < 9 ? index + 1 : nil,
                                    isSelected: index == popup.selectedIndex,
                                    onTap: { popup.pasteItem(at: index) },
                                    onPin: {
                                        clipboard.togglePin(id: item.id)
                                        popup.refreshItems()
                                    },
                                    onDelete: {
                                        clipboard.deleteEntry(id: item.id)
                                        popup.refreshItems()
                                    }
                                )
                                .id(item.id)
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: popup.selectedIndex) { _, newIndex in
                        if popup.items.indices.contains(newIndex) {
                            proxy.scrollTo(popup.items[newIndex].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()

            // Compact shortcut footer
            HStack(spacing: 12) {
                Text("↵ Paste")
                Text("⌘1-9 Quick")
                Text("⌘P Pin")
                Text("⌘⌫ Delete")
                Spacer()
                Text("\(clipboard.fifoPasteHotkey.display) FIFO Next")
                    .foregroundStyle(Color.accentColor)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
        )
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
    let onTap: () -> Void
    let onPin: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            rowIcon

            VStack(alignment: .leading, spacing: 2) {
                Text(item.preview)
                    .font(.callout)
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
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .contextMenu {
            Button(item.pinned ? "Unpin" : "Pin", action: onPin)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }

    @ViewBuilder
    private var rowIcon: some View {
        if item.kindLabel == "image",
           let path = item.imagePath,
           let nsImage = NSImage(contentsOfFile: path) {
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
