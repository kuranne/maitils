import AppKit
import CoreGraphics
import Foundation

/// Selected region in display-local top-left points matching `SCStreamConfiguration.sourceRect`.
struct ScreenRegionSelection: Sendable {
    let displayID: CGDirectDisplayID
    let localTopLeftRect: CGRect
    let backingScaleFactor: CGFloat
}

private final class SelectionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class SelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    let modeLabel: String
    let showInitialHint: Bool
    var onComplete: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var dragStart: CGPoint?
    private var dragCurrent: CGPoint?

    init(frame: NSRect, modeLabel: String, showInitialHint: Bool) {
        self.modeLabel = modeLabel
        self.showInitialHint = showInitialHint
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragStart = clampedPoint(pt)
        dragCurrent = dragStart
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragStart != nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        dragCurrent = clampedPoint(pt)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = dragStart else { return }
        let end = clampedPoint(convert(event.locationInWindow, from: nil))
        dragStart = nil
        dragCurrent = nil
        needsDisplay = true

        let rect = rectBetween(start, end).integral
        if rect.width < 8 || rect.height < 8 {
            onCancel?()
        } else {
            onComplete?(rect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let activeRect: CGRect? = {
            guard let start = dragStart, let current = dragCurrent else { return nil }
            let r = rectBetween(start, current).integral
            return (r.width >= 1 || r.height >= 1) ? r : nil
        }()

        // Dim full screen while punching out the active selection so content stays crisp.
        ctx.saveGState()
        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        if let activeRect {
            dimPath.addRect(activeRect)
        }
        ctx.addPath(dimPath)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.26).cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        if let activeRect {
            drawSelectionChrome(in: activeRect, ctx: ctx)
            drawBadge(
                text: "\(modeLabel) · \(Int(activeRect.width)) × \(Int(activeRect.height))",
                near: activeRect
            )
        } else if showInitialHint {
            drawTopHintPill(text: "\(modeLabel) · Drag to select · Esc to cancel")
        }
    }

    private func drawSelectionChrome(in rect: CGRect, ctx: CGContext) {
        let accent = NSColor.controlAccentColor.cgColor

        ctx.saveGState()
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(1.5)
        ctx.stroke(rect.insetBy(dx: -0.75, dy: -0.75))

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(0.5)
        ctx.stroke(rect.insetBy(dx: 0.25, dy: 0.25))

        // Corner ticks for crisp visual feedback on dark or bright wallpapers.
        let tickLen = min(14, max(4, min(rect.width, rect.height) * 0.25))
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(2.5)
        ctx.setLineCap(.round)

        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: rect.minX, y: rect.minY), 1, 1),
            (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
            (CGPoint(x: rect.minX, y: rect.maxY), 1, -1),
            (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
        ]
        for (origin, dx, dy) in corners {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: origin.x, y: origin.y + dy * tickLen))
            ctx.addLine(to: origin)
            ctx.addLine(to: CGPoint(x: origin.x + dx * tickLen, y: origin.y))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawTopHintPill(text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 14
        let padY: CGFloat = 7
        let pillW = size.width + padX * 2
        let pillH = size.height + padY * 2
        let pillRect = CGRect(
            x: ((bounds.width - pillW) / 2).rounded(),
            y: 44,
            width: pillW,
            height: pillH
        )
        drawPill(in: pillRect, text: text, attrs: attrs)
    }

    private func drawBadge(text: String, near rect: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 9
        let padY: CGFloat = 4
        let pillW = size.width + padX * 2
        let pillH = size.height + padY * 2

        var y = rect.minY - pillH - 8
        if y < 8 {
            y = min(bounds.height - pillH - 8, rect.maxY + 8)
        }
        let x = max(8, min(bounds.width - pillW - 8, rect.minX))
        drawPill(in: CGRect(x: x.rounded(), y: y.rounded(), width: pillW, height: pillH), text: text, attrs: attrs)
    }

    private func drawPill(in rect: CGRect, text: String, attrs: [NSAttributedString.Key: Any]) {
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor.black.withAlphaComponent(0.74).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let textSize = (text as NSString).size(withAttributes: attrs)
        let origin = NSPoint(
            x: rect.minX + (rect.width - textSize.width) / 2,
            y: rect.minY + (rect.height - textSize.height) / 2
        )
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func clampedPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(
            x: max(bounds.minX, min(bounds.maxX, p.x)),
            y: max(bounds.minY, min(bounds.maxY, p.y))
        )
    }

    private func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }
}

/// Coordinates a multi-display, 120Hz native AppKit crosshair selection overlay.
@MainActor
final class ScreenSelectionOverlayController {
    private var panels: [SelectionOverlayPanel] = []
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var continuation: CheckedContinuation<ScreenRegionSelection?, Never>?

    func selectRegion(modeLabel: String) async -> ScreenRegionSelection? {
        cancel()
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        let mouseLocation = NSEvent.mouseLocation
        let focusedScreen = screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main ?? screens[0]

        let selection: ScreenRegionSelection? = await withCheckedContinuation { cont in
            self.continuation = cont

            var createdPanels: [SelectionOverlayPanel] = []
            var keyPanel: SelectionOverlayPanel?

            for screen in screens {
                let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                let displayID = CGDirectDisplayID(num?.uint32Value ?? 0)
                let scale = screen.backingScaleFactor
                let panel = SelectionOverlayPanel(
                    contentRect: screen.frame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                panel.level = .screenSaver
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = false
                panel.hidesOnDeactivate = false
                panel.ignoresMouseEvents = false
                panel.acceptsMouseMovedEvents = true
                panel.isReleasedWhenClosed = false
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

                let canvas = SelectionCanvasView(
                    frame: CGRect(origin: .zero, size: screen.frame.size),
                    modeLabel: modeLabel,
                    showInitialHint: screen == focusedScreen
                )
                canvas.onComplete = { [weak self] rect in
                    self?.finish(with: ScreenRegionSelection(
                        displayID: displayID,
                        localTopLeftRect: rect,
                        backingScaleFactor: scale
                    ))
                }
                canvas.onCancel = { [weak self] in
                    self?.finish(with: nil)
                }

                panel.contentView = canvas
                panel.setFrame(screen.frame, display: true)
                panel.orderFrontRegardless()
                createdPanels.append(panel)
                if screen == focusedScreen {
                    keyPanel = panel
                }
            }

            self.panels = createdPanels
            keyPanel?.makeKey()
            if let canvas = keyPanel?.contentView {
                keyPanel?.makeFirstResponder(canvas)
            }
            NSCursor.crosshair.push()
            self.installKeyMonitors()
        }

        if selection != nil {
            // Allow WindowServer one brief frame to finish removing the dim overlay panels.
            try? await Task.sleep(nanoseconds: 35_000_000)
        }
        return selection
    }

    func cancel() {
        finish(with: nil)
    }

    private func installKeyMonitors() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {
                self?.finish(with: nil)
                return nil
            }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in
                    self?.finish(with: nil)
                }
            }
        }
    }

    private func removeKeyMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
    }

    private func finish(with selection: ScreenRegionSelection?) {
        removeKeyMonitors()
        let hadPanels = !panels.isEmpty
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
        if hadPanels {
            NSCursor.pop()
        }
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: selection)
        }
    }
}
