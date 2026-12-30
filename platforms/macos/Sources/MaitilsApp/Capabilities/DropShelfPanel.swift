import AppKit
import ImageIO
import MaitilsBridge
import Observation
import Quartz
import SwiftUI

/// Segmented tabs inside the floating Drop Shelf window.
enum DropShelfTab: String, CaseIterable, Identifiable {
    case shelf
    case clipboard

    var id: String { rawValue }
}

/// Quick Look preview data source for items staged on the Shelf.
@MainActor
private final class ShelfQuickLookHelper: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var previewURL: URL?

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }

    func toggle(for url: URL) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible && previewURL == url {
            panel.orderOut(nil)
            return
        }
        previewURL = url
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }
}

/// AppKit drop-accepting container wrapping the SwiftUI Shelf so Finder/Safari/Mail drops
/// read `draggingPasteboard` deterministically and ignore self-drags from the Shelf itself.
private final class DropAcceptingContainerView: NSView {
    var onDropTargetedChanged: ((Bool) -> Void)?
    var onDropPasteboard: ((NSPasteboard) -> Bool)?
    var isSelfDraggingProvider: (() -> Bool)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, .URL, .png, .tiff, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    private func shouldReject(_ sender: any NSDraggingInfo) -> Bool {
        if isSelfDraggingProvider?() == true { return true }
        if sender.draggingSource != nil { return true }
        return false
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !shouldReject(sender) else { return [] }
        onDropTargetedChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !shouldReject(sender) else { return [] }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDropTargetedChanged?(false)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !shouldReject(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDropTargetedChanged?(false)
        guard !shouldReject(sender) else { return false }
        return onDropPasteboard?(sender.draggingPasteboard) ?? false
    }
}

/// AppKit drag-source wrapper enabling true multi-file `NSDraggingSession` drag-out with exact
/// completion callbacks (`succeeded = operation != []`).
private struct ShelfDragSourceView<Content: View>: NSViewRepresentable {
    let urlsProvider: @MainActor () -> [URL]
    let previewImageProvider: @MainActor () -> NSImage?
    let onDragStarted: @MainActor () -> Void
    let onDragEnded: @MainActor (Bool) -> Void
    let onTap: (@MainActor () -> Void)?
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> DragSourceHostView<Content> {
        let view = DragSourceHostView<Content>(rootView: content())
        view.updateCallbacks(
            urlsProvider: urlsProvider,
            previewImageProvider: previewImageProvider,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded,
            onTap: onTap
        )
        return view
    }

    func updateNSView(_ nsView: DragSourceHostView<Content>, context: Context) {
        nsView.updateRootView(content())
        nsView.updateCallbacks(
            urlsProvider: urlsProvider,
            previewImageProvider: previewImageProvider,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded,
            onTap: onTap
        )
    }
}

private final class DragSourceHostView<Content: View>: NSView, NSDraggingSource {
    private let hosting: NSHostingView<Content>
    private var urlsProvider: (@MainActor () -> [URL])?
    private var previewImageProvider: (@MainActor () -> NSImage?)?
    private var onDragStarted: (@MainActor () -> Void)?
    private var onDragEnded: (@MainActor (Bool) -> Void)?
    private var onTap: (@MainActor () -> Void)?
    private var mouseDownPoint: CGPoint?
    private var startedDrag = false

    init(rootView: Content) {
        self.hosting = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func updateRootView(_ view: Content) {
        hosting.rootView = view
    }

    func updateCallbacks(
        urlsProvider: @escaping @MainActor () -> [URL],
        previewImageProvider: @escaping @MainActor () -> NSImage?,
        onDragStarted: @escaping @MainActor () -> Void,
        onDragEnded: @escaping @MainActor (Bool) -> Void,
        onTap: (@MainActor () -> Void)?
    ) {
        self.urlsProvider = urlsProvider
        self.previewImageProvider = previewImageProvider
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onTap = onTap
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        startedDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !startedDrag, let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        let dist = hypot(current.x - start.x, current.y - start.y)
        guard dist >= 4 else { return }

        guard let urls = urlsProvider?(), !urls.isEmpty else { return }
        startedDrag = true

        let icon = previewImageProvider?() ?? NSWorkspace.shared.icon(forFile: urls[0].path)
        let dragItems: [NSDraggingItem] = urls.enumerated().map { idx, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let frame = NSRect(
                x: current.x - 18 + CGFloat(idx * 3),
                y: current.y - 18 - CGFloat(idx * 3),
                width: 36,
                height: 36
            )
            item.setDraggingFrame(frame, contents: icon)
            return item
        }

        onDragStarted?()
        beginDraggingSession(with: dragItems, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if !startedDrag {
            onTap?()
        }
        mouseDownPoint = nil
        startedDrag = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .move, .link] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragEnded?(operation != [])
        mouseDownPoint = nil
        startedDrag = false
    }
}

/// Non-activating Liquid Glass floating controller for `Drop Shelf` with bidirectional Clipboard tab.
@Observable
@MainActor
final class DropShelfPanelController {
    var activeTab: DropShelfTab = .shelf
    var isPinned: Bool = false
    var isClipboardAvailable: Bool = false
    var clipboardQuery: String = ""
    var clipboardItems: [ClipboardEntryViewDTO] = []
    var selectedItemID: UUID?
    var isDropTargeted: Bool = false

    @ObservationIgnored var isSelfDragging: Bool = false
    @ObservationIgnored private var panel: MaitilsFloatingPanel?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private let quickLook = ShelfQuickLookHelper()

    let capability: DropShelfCapability

    var isVisible: Bool { panel?.isVisible == true }

    init(capability: DropShelfCapability) {
        self.capability = capability
    }

    func refreshClipboardAvailability() {
        let available = (PluginBus.shared.invokeService(capability: "clipboard.history", action: "is_available") as? Bool) ?? false
        isClipboardAvailable = available
        if !available && activeTab == .clipboard {
            activeTab = .shelf
        }
    }

    func refreshClipboardItems() {
        guard isClipboardAvailable else {
            clipboardItems = []
            return
        }
        let payload: [String: Any] = ["query": clipboardQuery, "limit": 30]
        if let result = PluginBus.shared.invokeService(capability: "clipboard.history", action: "list", payload: payload) as? [ClipboardEntryViewDTO] {
            clipboardItems = result
        }
    }

    func show(nearCursor: Bool = true, tab: DropShelfTab? = nil) {
        refreshClipboardAvailability()
        if let tab {
            activeTab = (tab == .clipboard && !isClipboardAvailable) ? .shelf : tab
        }
        if activeTab == .clipboard {
            refreshClipboardItems()
        }

        let panel = ensurePanel()
        if nearCursor || !panel.isVisible {
            positionNearCursor(panel)
        }
        panel.orderFrontRegardless()
        installKeyMonitor()
    }

    func hide() {
        removeKeyMonitor()
        isDropTargeted = false
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show(nearCursor: true)
        }
    }

    func openFullClipboardPopup() {
        hide()
        _ = PluginBus.shared.invokeService(capability: "clipboard.history", action: "open_popup")
    }

    func previewSelectedItem() {
        guard let id = selectedItemID,
              let item = capability.items.first(where: { $0.id == id }),
              let url = ShelfFileExporter.materializeURL(for: item, defaultTextExtension: capability.defaultTextExtension) else {
            return
        }
        quickLook.toggle(for: url)
    }

    func handleDragCompleted(itemIDs: [UUID], succeeded: Bool) {
        isSelfDragging = false
        guard succeeded else { return }
        if capability.autoRemoveAfterDrag {
            capability.removeItems(ids: Set(itemIDs))
            if capability.items.isEmpty && capability.autoHideWhenEmpty && !isPinned && activeTab == .shelf {
                hide()
            }
        }
    }

    func exportURLs(for clipboardEntry: ClipboardEntryViewDTO) -> [URL] {
        guard let fetched = PluginBus.shared.invokeService(
            capability: "clipboard.history",
            action: "get_payload",
            payload: ["id": clipboardEntry.id]
        ) as? (payload: ClipboardPayloadDTO, resolvedImagePath: String?) else {
            return []
        }
        return ShelfFileExporter.materializeClipboardEntry(
            payload: fetched.payload,
            resolvedImagePath: fetched.resolvedImagePath,
            preview: clipboardEntry.preview,
            defaultTextExtension: capability.defaultTextExtension
        )
    }

    func addClipboardEntryToShelf(_ entry: ClipboardEntryViewDTO) {
        guard let fetched = PluginBus.shared.invokeService(
            capability: "clipboard.history",
            action: "get_payload",
            payload: ["id": entry.id]
        ) as? (payload: ClipboardPayloadDTO, resolvedImagePath: String?) else {
            return
        }
        switch fetched.payload {
        case .text(let content, _):
            capability.addText(content)
        case .files(let paths):
            for path in paths {
                capability.addFile(path: path)
            }
        case .image(_, _, _):
            if let path = fetched.resolvedImagePath {
                capability.addImage(fromPath: path, suggestedName: entry.preview)
            }
        }
        activeTab = .shelf
    }

    func copyClipboardEntry(_ entry: ClipboardEntryViewDTO) {
        _ = PluginBus.shared.invokeService(
            capability: "clipboard.history",
            action: "copy_item",
            payload: ["id": entry.id]
        )
    }

    // MARK: - Private Panel Construction

    private func ensurePanel() -> MaitilsFloatingPanel {
        if let existing = panel {
            return existing
        }
        let created = MaitilsFloatingPanel.make(
            contentRect: NSRect(x: 0, y: 0, width: 324, height: 356),
            styleMask: [.titled, .fullSizeContentView],
            level: .floating,
            acceptsKey: true,
            hasShadow: true,
            movableByBackground: true,
            hideTitleBarChrome: true,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary]
        )

        let container = DropAcceptingContainerView(frame: NSRect(x: 0, y: 0, width: 324, height: 356))
        container.isSelfDraggingProvider = { [weak self] in self?.isSelfDragging ?? false }
        container.onDropTargetedChanged = { [weak self] targeted in
            self?.isDropTargeted = targeted
        }
        container.onDropPasteboard = { [weak self] pb in
            guard let self else { return false }
            let added = self.capability.ingestPasteboard(pb)
            if added {
                self.activeTab = .shelf
            }
            return added
        }

        let hosting = NSHostingView(rootView: DropShelfPopupView(controller: self, capability: capability))
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        created.contentView = container
        panel = created
        return created
    }

    private func positionNearCursor(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let w = panel.frame.width
        let h = panel.frame.height
        let rawX = mouse.x - w / 2
        let rawY = mouse.y - h / 2
        let x = max(visible.minX + 12, min(visible.maxX - w - 12, rawX))
        let y = max(visible.minY + 12, min(visible.maxY - h - 12, rawY))
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            if event.keyCode == 53 { // Esc
                self.hide()
                return nil
            }
            if event.keyCode == 49 && self.activeTab == .shelf && !(self.panel?.firstResponder is NSTextView) {
                self.previewSelectedItem()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

/// Floating Liquid Glass UI rendered inside `DropShelfPanelController`.
private struct DropShelfPopupView: View {
    @Bindable var controller: DropShelfPanelController
    @Bindable var capability: DropShelfCapability

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if controller.activeTab == .clipboard && controller.isClipboardAvailable {
                clipboardBody
            } else {
                shelfBody
            }
        }
        .frame(width: 324, height: 356)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    controller.isDropTargeted ? Color.accentColor : Color.primary.opacity(0.10),
                    lineWidth: controller.isDropTargeted ? 2 : 0.75
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onChange(of: controller.activeTab) { _, next in
            if next == .clipboard {
                controller.refreshClipboardItems()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if controller.isClipboardAvailable {
                Picker("", selection: $controller.activeTab) {
                    Text("Shelf").tag(DropShelfTab.shelf)
                    Text("Clipboard").tag(DropShelfTab.clipboard)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 168)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("Drop Shelf")
                        .font(.callout.weight(.semibold))
                }
            }

            Spacer(minLength: 4)

            Button {
                controller.isPinned.toggle()
            } label: {
                Image(systemName: controller.isPinned ? "pin.fill" : "pin")
                    .font(.caption)
                    .foregroundStyle(controller.isPinned ? Color.accentColor : .secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(controller.isPinned ? "Unpin Shelf" : "Keep Shelf Open When Empty")

            Button {
                controller.hide()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("Close (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var shelfBody: some View {
        VStack(spacing: 0) {
            if capability.items.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: controller.isDropTargeted ? "tray.and.arrow.down.fill" : "tray")
                        .font(.system(size: 28))
                        .foregroundStyle(controller.isDropTargeted ? Color.accentColor : .secondary)
                    Text("Drop files, images, text, or links here")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("Text exports as .\(capability.defaultTextExtension) when dragged out")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(capability.items) { item in
                            shelfRow(item)
                        }
                    }
                    .padding(8)
                }
                .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            }

            if !capability.items.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    ShelfDragSourceView(
                        urlsProvider: {
                            capability.items.compactMap {
                                ShelfFileExporter.materializeURL(for: $0, defaultTextExtension: capability.defaultTextExtension)
                            }
                        },
                        previewImageProvider: {
                            NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: nil)
                        },
                        onDragStarted: { controller.isSelfDragging = true },
                        onDragEnded: { ok in
                            controller.handleDragCompleted(
                                itemIDs: capability.items.map(\.id),
                                succeeded: ok
                            )
                        },
                        onTap: nil
                    ) {
                        HStack(spacing: 5) {
                            Image(systemName: "hand.draw")
                                .font(.caption2)
                            Text("Drag All (\(capability.items.count))")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.18))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    }
                    .frame(height: 26)

                    Spacer()

                    Button("Copy All") {
                        capability.copyAllToClipboard()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)

                    Button("Clear") {
                        capability.clearAll()
                        if capability.autoHideWhenEmpty && !controller.isPinned {
                            controller.hide()
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    private func shelfRow(_ item: ShelfItem) -> some View {
        let isSelected = controller.selectedItemID == item.id
        return ShelfDragSourceView(
            urlsProvider: {
                if let url = ShelfFileExporter.materializeURL(for: item, defaultTextExtension: capability.defaultTextExtension) {
                    return [url]
                }
                return []
            },
            previewImageProvider: {
                thumbnailImage(for: item)
            },
            onDragStarted: { controller.isSelfDragging = true },
            onDragEnded: { ok in
                controller.handleDragCompleted(itemIDs: [item.id], succeeded: ok)
            },
            onTap: {
                controller.selectedItemID = item.id
            }
        ) {
            HStack(spacing: 8) {
                itemThumbnailView(item)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.displayName)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    Text(item.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    capability.removeItems(ids: [item.id])
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04))
            )
        }
        .frame(height: 44)
        .contextMenu {
            Button("Copy to Clipboard") {
                capability.copyItemToClipboard(item)
            }
            Button("Quick Look (Space)") {
                controller.selectedItemID = item.id
                controller.previewSelectedItem()
            }
            if case .file(let url) = item.kind {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            Divider()
            Button("Remove", role: .destructive) {
                capability.removeItems(ids: [item.id])
            }
        }
    }

    private var clipboardBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search Clipboard…", text: $controller.clipboardQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .onChange(of: controller.clipboardQuery) { _, _ in
                        controller.refreshClipboardItems()
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if controller.clipboardItems.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "doc.on.clipboard")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("No clipboard entries")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(controller.clipboardItems) { entry in
                            clipboardRow(entry)
                        }
                    }
                    .padding(8)
                }
                .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            }

            Divider()

            HStack {
                Text("Drag row to export as file (.\(capability.defaultTextExtension))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Button("Open Popup") {
                    controller.openFullClipboardPopup()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
    }

    private func clipboardRow(_ entry: ClipboardEntryViewDTO) -> some View {
        ShelfDragSourceView(
            urlsProvider: { controller.exportURLs(for: entry) },
            previewImageProvider: {
                if entry.kindLabel == "image", let path = entry.imagePath {
                    return NSImage(contentsOfFile: path)
                }
                return NSImage(systemSymbolName: entry.kindLabel == "files" ? "doc" : "doc.text", accessibilityDescription: nil)
            },
            onDragStarted: { controller.isSelfDragging = true },
            onDragEnded: { _ in controller.isSelfDragging = false },
            onTap: {
                controller.copyClipboardEntry(entry)
            }
        ) {
            HStack(spacing: 8) {
                Image(systemName: entry.kindLabel == "files" ? "doc" : (entry.kindLabel == "image" ? "photo" : "text.alignleft"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.preview)
                        .font(.callout)
                        .lineLimit(1)
                    Text(entry.kindLabel == "text" ? "Exports as .\(capability.defaultTextExtension)" : entry.kindLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    controller.addClipboardEntryToShelf(entry)
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Send to Shelf")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
        }
        .frame(height: 44)
    }

    @ViewBuilder
    private func itemThumbnailView(_ item: ShelfItem) -> some View {
        if let nsImage = thumbnailImage(for: item) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else {
            Image(systemName: item.systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }

    private func thumbnailImage(for item: ShelfItem) -> NSImage? {
        switch item.kind {
        case .file(let url):
            return NSWorkspace.shared.icon(forFile: url.path)
        case .image(let data, _):
            return NSImage(data: data)
        case .text:
            return nil
        case .url:
            return nil
        }
    }
}
