import AppKit
import MaitilsBridge
import Observation
import Quartz
import SwiftUI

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

/// AppKit drop-accepting container wrapping the SwiftUI Shelf so Finder/Safari/Mail/Clipboard drops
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
///
/// When `isDragEnabled` is `false`, mouse events pass through to SwiftUI so gestures like
/// `⌘+Drag` reordering and `⌘+Click` multi-selection remain unhindered.
struct ShelfDragSourceView<Content: View>: NSViewRepresentable {
    var isDragEnabled: Bool = true
    var fillsWidth: Bool = true
    let urlsProvider: @MainActor () -> [URL]
    let previewImageProvider: @MainActor () -> NSImage?
    let onDragStarted: @MainActor () -> Void
    let onDragEnded: @MainActor (Bool) -> Void
    let onTap: (@MainActor () -> Void)?
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> DragSourceHostView<Content> {
        let view = DragSourceHostView<Content>(rootView: content())
        view.updateCallbacks(
            isDragEnabled: isDragEnabled,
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
            isDragEnabled: isDragEnabled,
            urlsProvider: urlsProvider,
            previewImageProvider: previewImageProvider,
            onDragStarted: onDragStarted,
            onDragEnded: onDragEnded,
            onTap: onTap
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DragSourceHostView<Content>, context: Context) -> CGSize? {
        let fitting = nsView.fittingSize
        if fillsWidth {
            return CGSize(width: proposal.width ?? fitting.width, height: fitting.height)
        }
        return fitting
    }
}

final class DragSourceHostView<Content: View>: NSView, NSDraggingSource {
    private let hosting: NSHostingView<Content>
    private var isDragEnabled: Bool = true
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

    override var fittingSize: NSSize {
        hosting.fittingSize
    }

    func updateRootView(_ view: Content) {
        hosting.rootView = view
        invalidateIntrinsicContentSize()
    }

    func updateCallbacks(
        isDragEnabled: Bool,
        urlsProvider: @escaping @MainActor () -> [URL],
        previewImageProvider: @escaping @MainActor () -> NSImage?,
        onDragStarted: @escaping @MainActor () -> Void,
        onDragEnded: @escaping @MainActor (Bool) -> Void,
        onTap: (@MainActor () -> Void)?
    ) {
        self.isDragEnabled = isDragEnabled
        self.urlsProvider = urlsProvider
        self.previewImageProvider = previewImageProvider
        self.onDragStarted = onDragStarted
        self.onDragEnded = onDragEnded
        self.onTap = onTap
    }

    override func mouseDown(with event: NSEvent) {
        guard isDragEnabled else {
            super.mouseDown(with: event)
            return
        }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        startedDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragEnabled else {
            super.mouseDragged(with: event)
            return
        }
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
                x: current.x - 20 + CGFloat(idx * 3),
                y: current.y - 20 - CGFloat(idx * 3),
                width: 40,
                height: 40
            )
            item.setDraggingFrame(frame, contents: icon)
            return item
        }

        onDragStarted?()
        beginDraggingSession(with: dragItems, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragEnabled else {
            super.mouseUp(with: event)
            return
        }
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

/// Non-activating Liquid Glass floating controller for `Drop Shelf`.
@Observable
@MainActor
final class DropShelfPanelController {
    var isPinned: Bool = false
    var isClipboardAvailable: Bool = false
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
    }

    func show(nearCursor: Bool = true) {
        refreshClipboardAvailability()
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

    func openClipboardPopup() {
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
            if capability.items.isEmpty && capability.autoHideWhenEmpty && !isPinned {
                hide()
            }
        }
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
            return self.capability.ingestPasteboard(pb)
        }

        let hosting = NSHostingView(rootView: DropShelfPopupView(controller: self, capability: capability))
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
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
            if event.keyCode == 49 && !(self.panel?.firstResponder is NSTextView) {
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
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            shelfBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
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
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .foregroundStyle(Color.accentColor)
                Text("Drop Shelf")
                    .font(.callout.weight(.semibold))
            }

            Spacer(minLength: 4)

            if controller.isClipboardAvailable {
                Button {
                    controller.openClipboardPopup()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 8, weight: .bold))
                        Text("Clipboard")
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.16))
                    .foregroundStyle(.primary)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Switch to Clipboard")
            }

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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            }

            if !capability.items.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    ShelfDragSourceView(
                        fillsWidth: false,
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
                .padding(.vertical, 10)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func shelfRow(_ item: ShelfItem) -> some View {
        let isSelected = controller.selectedItemID == item.id
        return ShelfDragSourceView(
            fillsWidth: true,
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
            HStack(spacing: 10) {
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

    @ViewBuilder
    private func itemThumbnailView(_ item: ShelfItem) -> some View {
        switch item.kind {
        case .file(let url):
            if let thumb = MaitilsThumbnailLoader.loadThumbnail(
                forFileURL: url,
                maxPixelSize: 96,
                requireImageExtension: true
            ) {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
            } else {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 36, height: 36)
            }
        case .image(let data, _):
            if let thumb = MaitilsThumbnailLoader.loadThumbnail(
                forData: data,
                cacheKey: item.id.uuidString,
                maxPixelSize: 96
            ) {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
            } else {
                symbolBadge(item.systemImage)
            }
        case .text, .url:
            symbolBadge(item.systemImage)
        }
    }

    private func symbolBadge(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 36, height: 36)
            .background(Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func thumbnailImage(for item: ShelfItem) -> NSImage? {
        switch item.kind {
        case .file(let url):
            return MaitilsThumbnailLoader.loadThumbnail(
                forFileURL: url,
                maxPixelSize: 96,
                requireImageExtension: true
            ) ?? NSWorkspace.shared.icon(forFile: url.path)
        case .image(let data, _):
            return MaitilsThumbnailLoader.loadThumbnail(
                forData: data,
                cacheKey: item.id.uuidString,
                maxPixelSize: 96
            )
        case .text, .url:
            return nil
        }
    }
}
