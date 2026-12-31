import AppKit
import CoreGraphics
import Observation
import ScreenCaptureKit
import SwiftUI

/// Signature MacBook `Desktop Curtain` presentation (2× notch pull-down ≈ 72–76pt).
///
/// - When Screen Recording is granted: captures a single frame via `SCScreenshotManager`,
///   slides a rounded-top snapshot downward on a 120Hz spring over pure `#000000`, and releases
///   the `CGImage` immediately on dismiss (zero persistent stream, zero idle memory).
/// - When Screen Recording is missing: shows a sleek black Top Bezel Curtain (0 permissions)
///   with a subtle opt-in button to grant Screen Recording.
@Observable
@MainActor
final class CommandPaletteCurtainController {
    var capturedSnapshot: CGImage?
    var backingScale: CGFloat = 2.0
    var curtainHeight: CGFloat = 76
    var notchHeight: CGFloat = 38
    var isExpanded: Bool = false
    var usesFullPullDown: Bool = false
    var showScreenRecordingHint: Bool = false

    @ObservationIgnored let session: CommandPaletteSession
    @ObservationIgnored private var panel: MaitilsFloatingPanel?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var globalClickMonitor: Any?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var showGeneration: UInt64 = 0

    var isVisible: Bool { panel?.isVisible == true }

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
        hideTask?.cancel()
        hideTask = nil
        showGeneration &+= 1
        let gen = showGeneration

        session.onDismissRequest = { [weak self] restore in
            self?.hide(restoreFocus: restore)
        }
        session.prepareForShow(initialQuery: initialQuery, gridMode: .desktopCurtain, ignoringPanel: panel)

        let screen = Self.activeScreen()
        guard let screen else { return }

        let topInset = screen.safeAreaInsets.top
        notchHeight = max(36, topInset)
        curtainHeight = max(84, notchHeight * 2 + 12)
        backingScale = screen.backingScaleFactor

        let hasPermission = CGPreflightScreenCaptureAccess()
        usesFullPullDown = hasPermission
        showScreenRecordingHint = !hasPermission
        capturedSnapshot = nil

        if hasPermission {
            Task { @MainActor [weak self] in
                let image = await Self.captureDisplaySnapshot(for: screen)
                guard let self, self.showGeneration == gen else { return }
                if let image {
                    self.capturedSnapshot = image
                    self.usesFullPullDown = true
                    self.showScreenRecordingHint = false
                } else {
                    self.usesFullPullDown = false
                }
                self.presentPanel(on: screen)
            }
        } else {
            presentPanel(on: screen)
        }
    }

    func hide(restoreFocus: Bool) {
        showGeneration &+= 1
        removeMonitors()
        hideTask?.cancel()

        withAnimation(.spring(duration: 0.18, bounce: 0.0)) {
            isExpanded = false
        }

        let restoreAction = session.takeRestoreFocusAction()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(190))
            guard let self, !Task.isCancelled else { return }
            self.session.cleanupAfterHide()
            self.panel?.orderOut(nil)
            self.capturedSnapshot = nil
            if restoreFocus {
                restoreAction()
            }
        }
    }

    func tearDown() {
        showGeneration &+= 1
        hideTask?.cancel()
        hideTask = nil
        removeMonitors()
        capturedSnapshot = nil
        panel?.tearDown()
        panel = nil
    }

    func refreshResults() {
        session.refreshWidgets()
        session.refreshResults()
    }

    private func presentPanel(on screen: NSScreen) {
        let targetPanel = ensurePanel(screen: screen)
        if usesFullPullDown, capturedSnapshot != nil {
            targetPanel.setFrame(screen.frame, display: true)
        } else {
            let fallbackHeight = min(screen.frame.height, curtainHeight + 430)
            let frame = NSRect(
                x: screen.frame.minX,
                y: screen.frame.maxY - fallbackHeight,
                width: screen.frame.width,
                height: fallbackHeight
            )
            targetPanel.setFrame(frame, display: true)
        }

        isExpanded = false
        targetPanel.orderFrontRegardless()
        targetPanel.makeKey()
        installMonitors()

        withAnimation(.spring(duration: 0.28, bounce: 0.08)) {
            isExpanded = true
        }
    }

    private func ensurePanel(screen: NSScreen) -> MaitilsFloatingPanel {
        if let panel { return panel }
        let created = MaitilsFloatingPanel.make(
            contentRect: screen.frame,
            styleMask: [.borderless],
            level: .screenSaver,
            acceptsKey: true,
            hasShadow: false,
            movableByBackground: false,
            hideTitleBarChrome: true,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        )
        created.backgroundColor = .clear
        created.isOpaque = false
        created.onCancel = { [weak self] in
            self?.session.handleEscape()
        }
        created.onResignKey = { [weak self] in
            self?.hide(restoreFocus: false)
        }

        let hosting = NSHostingView(
            rootView: CommandPaletteCurtainView(controller: self, session: session)
        )
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        created.contentView = hosting
        panel = created
        return created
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

    static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    }

    private static func captureDisplaySnapshot(for screen: NSScreen) async -> CGImage? {
        guard let screenNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let targetDisplayID = CGDirectDisplayID(screenNum.uint32Value)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == targetDisplayID })
                ?? content.displays.first else {
                return nil
            }
            let selfPID = ProcessInfo.processInfo.processIdentifier
            let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
            let excludedWindows = content.windows.filter {
                $0.owningApplication?.processID == selfPID && $0.windowLayer >= screenSaverLayer
            }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)

            let scale = screen.backingScaleFactor
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(x: 0, y: 0, width: display.width, height: display.height)
            config.width = max(1, Int((CGFloat(display.width) * scale).rounded()))
            config.height = max(1, Int((CGFloat(display.height) * scale).rounded()))
            config.showsCursor = false
            config.scalesToFit = true

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            NSLog("CommandPaletteCurtain: ScreenCaptureKit snapshot failed: %@", error.localizedDescription)
            return nil
        }
    }
}

private struct CommandPaletteCurtainView: View {
    let controller: CommandPaletteCurtainController
    @Bindable var session: CommandPaletteSession
    @FocusState private var searchFocused: Bool
    @State private var slotFrames: [Int: CGRect] = [:]
    @State private var dragOffset: CGSize = .zero
    @State private var hoveredSlotIndex: Int? = nil
    @State private var resizingWidgetID: String? = nil
    @State private var previewResizeSpan: Int? = nil

    private var shouldShowDropdown: Bool {
        !session.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
            || session.showDropdownOnEmpty
            || session.inlineArgSession != nil
            || session.showActionDrawer
            || session.calcResult != nil
    }

    private var quickPlugins: [HostCommandCallbacks.LoadedPluginSummary] {
        let preferred = [
            "kuranne/drop-shelf",
            "kuranne/clipboard",
            "kuranne/screen-ocr",
            "kuranne/app-uninstaller",
            "kuranne/audio-router",
        ]
        let loaded = session.capability.hostCallbacks.listLoadedPlugins()
        let byID = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
        return preferred.compactMap { byID[$0] }
    }

    var body: some View {
        ZStack(alignment: .top) {
            if controller.usesFullPullDown, let snapshot = controller.capturedSnapshot {
                Color.black
                    .ignoresSafeArea()

                // Slid-down Desktop snapshot (tap anywhere to dismiss).
                Image(decorative: snapshot, scale: controller.backingScale)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: 16,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 16,
                            style: .continuous
                        )
                    )
                    .offset(y: controller.isExpanded ? controller.curtainHeight : 0)
                    .onTapGesture {
                        controller.hide(restoreFocus: true)
                    }
            }

            VStack(spacing: 10) {
                topCurtainStrip
                    .zIndex(10)
                if shouldShowDropdown {
                    dropdownCard
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                Spacer(minLength: 0)
            }
        }
        .ignoresSafeArea()
        .onChange(of: session.focusTrigger) { _, _ in
            searchFocused = true
        }
        .onAppear {
            searchFocused = true
        }
    }

    private var topCurtainStrip: some View {
        ZStack(alignment: .bottom) {
            if controller.usesFullPullDown {
                Color.black
                    .frame(height: controller.curtainHeight)
            } else {
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 18,
                    bottomTrailingRadius: 18,
                    topTrailingRadius: 0,
                    style: .continuous
                )
                .fill(Color.black)
                .frame(height: controller.curtainHeight)
                .shadow(color: .black.opacity(0.42), radius: 18, y: 6)
            }

            HStack(spacing: 12) {
                // Left zone: 8 cells (0..<8)
                curtainZone(columnRange: 0..<8)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 8)

                // Center zone: Search pill directly beneath the physical notch clearance
                searchPill
                    .frame(width: 340)
                    .padding(.bottom, 8)

                // Right zone: 8 cells (8..<16) + compact Settings / permission button
                HStack(spacing: 6) {
                    curtainZone(columnRange: 8..<16)
                        .frame(maxWidth: .infinity)

                    if controller.showScreenRecordingHint {
                        Button {
                            controller.hide(restoreFocus: false)
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Image(systemName: "record.circle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .frame(width: 28, height: 28)
                                .background(Color.orange.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.tr("Grant Screen Recording for live Desktop pull-down"))
                    }

                    Button {
                        controller.hide(restoreFocus: false)
                        session.capability.hostCallbacks.openMainTab(.settings)
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("Settings"))
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 8)
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .coordinateSpace(name: "paletteWidgetGrid")
            .onPreferenceChange(PaletteWidgetSlotFrameKey.self) { frames in
                slotFrames = frames
            }
            .frame(height: controller.curtainHeight, alignment: .bottom)
        }
        .offset(y: controller.isExpanded ? 0 : -controller.curtainHeight)
    }

    private func curtainZone(columnRange: Range<Int>) -> some View {
        PaletteWidgetGridZoneView(
            columnRange: columnRange,
            mode: .desktopCurtain,
            placedWidgets: session.placedWidgets,
            unplacedWidgets: session.unplacedWidgets,
            isCompact: true,
            useGlassCards: false,
            isEditMode: session.isCommandHeld,
            draggingWidgetID: session.draggingWidgetID,
            dragOffset: dragOffset,
            hoveredSlotIndex: hoveredSlotIndex,
            resizingWidgetID: resizingWidgetID,
            previewResizeSpan: previewResizeSpan,
            onInvokeButton: { w, btn in
                session.invokeWidgetButton(widget: w, button: btn)
            },
            onDelete: { widgetID in
                session.hideWidget(id: widgetID)
            },
            onAddWidget: { widgetID, col in
                session.placeWidget(id: widgetID, atSlot: col)
            },
            onDragChanged: { widgetID, point, translation in
                session.draggingWidgetID = widgetID
                dragOffset = translation
                hoveredSlotIndex = slotFrames.first(where: { $0.value.contains(point) })?.key
            },
            onDragEnded: { widgetID, point in
                let target = slotFrames.first(where: { $0.value.contains(point) })?.key
                session.draggingWidgetID = nil
                dragOffset = .zero
                hoveredSlotIndex = nil
                if let target {
                    session.moveWidget(id: widgetID, toSlot: target)
                }
            },
            onResizeChanged: { widgetID, nextSpan in
                resizingWidgetID = widgetID
                previewResizeSpan = nextSpan
            },
            onResizeEnded: { widgetID, nextSpan in
                resizingWidgetID = nil
                previewResizeSpan = nil
                session.resizeWidget(id: widgetID, toSpan: nextSpan)
            }
        )
    }

    private var searchPill: some View {
        HStack(spacing: 8) {
            if let argSession = session.inlineArgSession {
                Text(argSession.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.45), in: Capsule())

                TextField(
                    argSession.paramPlaceholder.isEmpty ? argSession.paramLabel : argSession.paramPlaceholder,
                    text: Binding(
                        get: { session.inlineArgSession?.argText ?? "" },
                        set: { session.inlineArgSession?.argText = $0 }
                    )
                )
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(.white)
                .focused($searchFocused)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))

                TextField(
                    L10n.tr("Search plugins, apps, commands, or = math…"),
                    text: $session.searchQuery
                )
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(.white)
                .focused($searchFocused)
                .onChange(of: session.searchQuery) { _, _ in
                    session.handleSearchQueryChanged()
                }
            }

            if let toast = session.toastMessage {
                Text(toast)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
            } else if !session.searchQuery.isEmpty && session.inlineArgSession == nil {
                Button {
                    session.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.14), in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7)
        )
    }

    private var dropdownCard: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                if let calc = session.calcResult, session.inlineArgSession == nil {
                    Button {
                        session.executeSelected()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(calc.expression)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(calc.formatted)
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            Spacer()
                            Text(L10n.tr("↵ Copy"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().opacity(0.45)
                }

                if let argSession = session.inlineArgSession {
                    VStack(spacing: 6) {
                        Text(String(format: L10n.tr("Enter %@ for %@"), argSession.paramLabel, argSession.pluginName))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(L10n.tr("Press ↵ to run or Esc to go back"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else {
                    PaletteResultsListView(session: session)
                        .frame(maxHeight: 330)
                }

                Divider().opacity(0.45)
                PaletteFooterBarView(isCommandHeld: session.isCommandHeld)
            }
            .frame(width: 620)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.clear)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.32), radius: 24, y: 12)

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
}
