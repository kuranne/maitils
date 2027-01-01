import AppKit
import SwiftUI

/// Declarative widget template kinds matching `maitils_plugin_sdk::widget_kinds`.
enum PaletteWidgetKind: String, Sendable {
    case tile = "maitils.widget.tile/1"
    case meter = "maitils.widget.meter/1"
    case actionStrip = "maitils.widget.action_strip/1"
    case keyValue = "maitils.widget.key_value/1"
    case resultCard = "maitils.widget.result_card/1"
}

/// Interactive button inside a `PaletteWidgetDTO`.
struct PaletteWidgetButtonDTO: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let systemImage: String?
    let style: String?
}

/// Parsed widget node contributed dynamically by any `palette.widget` plugin provider.
struct PaletteWidgetDTO: Identifiable, Equatable, Sendable {
    struct KeyValueRow: Identifiable, Equatable, Sendable {
        let key: String
        let value: String
        var id: String { "\(key)=\(value)" }
    }

    let kind: PaletteWidgetKind
    let id: String
    let pluginID: String
    let title: String
    let subtitle: String?
    let systemImage: String?
    let tint: String?
    let buttons: [PaletteWidgetButtonDTO]
    let meterValue: Double?
    let meterLabel: String?
    let rows: [KeyValueRow]
    let defaultSpan: Int
}

/// Full-width (`8u`) live query result card returned by `palette.widget` `"query_widget"`
/// or produced by the built-in Calculator.
struct PaletteResultCardDTO: Identifiable, Equatable, Sendable {
    let id: String
    let pluginID: String
    let title: String
    let systemImage: String
    let tint: String?
    let inputText: String
    let outputText: String
    let copyValue: String?
    let priority: Int
    let buttons: [PaletteWidgetButtonDTO]
    let isBuiltInCalculator: Bool
}

/// Secondary action presented inside the `⌘K` Action Drawer.
struct PaletteSecondaryAction: Identifiable, Sendable {
    let id: String
    let title: String
    let systemImage: String
    let isDestructive: Bool
    let requiresConfirmation: Bool
    let perform: @MainActor () -> Void
}

/// Parses and dispatches `palette.widget` entries and `⌘K` secondary actions over `PluginBus`.
@MainActor
enum PaletteWidgetLoader {
    static func loadAllWidgets() -> [PaletteWidgetDTO] {
        let responses = PluginBus.shared.invokeAllServices(
            capability: "palette.widget",
            action: "get_widgets"
        )
        var widgets: [PaletteWidgetDTO] = []
        for entry in responses {
            guard let rawList = entry.result as? [[String: Any]] else { continue }
            for dict in rawList {
                guard let parsed = parseWidget(dict, fallbackPluginID: entry.pluginID) else { continue }
                widgets.append(parsed)
            }
        }
        return widgets
    }

    static func loadWidgets(hiddenIDs: Set<String>) -> [PaletteWidgetDTO] {
        loadAllWidgets().filter { !hiddenIDs.contains($0.id) }
    }

    static func invokeButton(pluginID: String, widgetID: String, actionID: String) {
        _ = PluginBus.shared.invokeService(
            pluginID: pluginID,
            capability: "palette.widget",
            action: "invoke_widget_action",
            payload: [
                "widget_id": widgetID,
                "action_id": actionID,
            ]
        )
    }

    static func queryResultCards(query: String) -> [PaletteResultCardDTO] {
        let responses = PluginBus.shared.invokeAllServices(
            capability: "palette.widget",
            action: "query_widget",
            payload: ["query": query]
        )
        var cards: [PaletteResultCardDTO] = []
        for entry in responses {
            if let dict = entry.result as? [String: Any],
               let card = parseResultCard(dict, fallbackPluginID: entry.pluginID) {
                cards.append(card)
            } else if let list = entry.result as? [[String: Any]] {
                for dict in list {
                    if let card = parseResultCard(dict, fallbackPluginID: entry.pluginID) {
                        cards.append(card)
                        break
                    }
                }
            }
        }
        return cards.sorted { $0.priority > $1.priority }
    }

    static func invokeResultCardButton(card: PaletteResultCardDTO, button: PaletteWidgetButtonDTO) {
        _ = PluginBus.shared.invokeService(
            pluginID: card.pluginID,
            capability: "palette.widget",
            action: "invoke_widget_action",
            payload: [
                "widget_id": card.id,
                "action_id": button.id,
                "copy_value": card.copyValue ?? card.outputText,
            ]
        )
    }

    private static func parseResultCard(_ dict: [String: Any], fallbackPluginID: String) -> PaletteResultCardDTO? {
        guard (dict["kind"] as? String) == PaletteWidgetKind.resultCard.rawValue,
              let id = dict["id"] as? String,
              let title = dict["title"] as? String,
              let payload = dict["payload"] as? [String: Any],
              let outputText = payload["output_text"] as? String,
              !outputText.isEmpty else {
            return nil
        }
        let rawButtons = (payload["buttons"] as? [[String: Any]]) ?? []
        let buttons: [PaletteWidgetButtonDTO] = rawButtons.compactMap { b in
            guard let bid = b["id"] as? String,
                  let label = b["label"] as? String else { return nil }
            return PaletteWidgetButtonDTO(
                id: bid,
                label: label,
                systemImage: b["system_image"] as? String,
                style: b["style"] as? String
            )
        }
        return PaletteResultCardDTO(
            id: id,
            pluginID: (dict["plugin_id"] as? String) ?? fallbackPluginID,
            title: title,
            systemImage: (dict["system_image"] as? String) ?? "sparkles",
            tint: dict["tint"] as? String,
            inputText: (payload["input_text"] as? String) ?? "",
            outputText: outputText,
            copyValue: payload["copy_value"] as? String,
            priority: min(max((payload["priority"] as? Int) ?? 50, 0), 100),
            buttons: buttons,
            isBuiltInCalculator: false
        )
    }

    static func buildSecondaryActions(
        for item: PaletteItem,
        hostCallbacks: HostCommandCallbacks,
        onDismiss: @escaping @MainActor (Bool) -> Void,
        onCopy: @escaping @MainActor (String) -> Void,
        onRun: @escaping @MainActor () -> Void
    ) -> [PaletteSecondaryAction] {
        var actions: [PaletteSecondaryAction] = [
            PaletteSecondaryAction(
                id: "run",
                title: item.needsInlineArg ? L10n.tr("Enter Argument…") : L10n.tr("Run"),
                systemImage: "play.fill",
                isDestructive: false,
                requiresConfirmation: false,
                perform: onRun
            ),
        ]

        switch item.payload {
        case .openApp(let path):
            actions.append(
                PaletteSecondaryAction(
                    id: "reveal_finder",
                    title: L10n.tr("Reveal in Finder"),
                    systemImage: "folder",
                    isDestructive: false,
                    requiresConfirmation: false,
                    perform: {
                        onDismiss(false)
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                )
            )
            actions.append(
                PaletteSecondaryAction(
                    id: "copy_path",
                    title: L10n.tr("Copy Path"),
                    systemImage: "doc.on.doc",
                    isDestructive: false,
                    requiresConfirmation: false,
                    perform: { onCopy(path) }
                )
            )
            if PluginBus.shared.hasServiceProvider("uninstaller.app") {
                actions.append(
                    PaletteSecondaryAction(
                        id: "uninstall_app",
                        title: L10n.tr("Uninstall in App Uninstaller…"),
                        systemImage: "trash",
                        isDestructive: true,
                        requiresConfirmation: true,
                        perform: {
                            onDismiss(false)
                            _ = PluginBus.shared.invokeService(
                                capability: "uninstaller.app",
                                action: "inspect_app",
                                payload: ["app_path": path]
                            )
                        }
                    )
                )
            }

        case .pluginAction, .pluginActionNeedsArg:
            if let urlExample = item.urlExample, !urlExample.isEmpty {
                actions.append(
                    PaletteSecondaryAction(
                        id: "copy_url",
                        title: L10n.tr("Copy maitils:// URL"),
                        systemImage: "link",
                        isDestructive: false,
                        requiresConfirmation: false,
                        perform: { onCopy(urlExample) }
                    )
                )
            }
            if let ownerID = item.ownerPluginID {
                actions.append(
                    PaletteSecondaryAction(
                        id: "open_plugin_settings",
                        title: L10n.tr("Open Plugin Settings"),
                        systemImage: "gearshape",
                        isDestructive: false,
                        requiresConfirmation: false,
                        perform: {
                            onDismiss(false)
                            hostCallbacks.openFeatureSheet(ownerID)
                        }
                    )
                )
            }

        case .openPluginSettings(let pluginID):
            actions.append(
                PaletteSecondaryAction(
                    id: "copy_id",
                    title: L10n.tr("Copy Plugin ID"),
                    systemImage: "doc.on.doc",
                    isDestructive: false,
                    requiresConfirmation: false,
                    perform: { onCopy(pluginID) }
                )
            )

        case .copyText(let text):
            actions.append(
                PaletteSecondaryAction(
                    id: "copy_value",
                    title: L10n.tr("Copy"),
                    systemImage: "doc.on.doc",
                    isDestructive: false,
                    requiresConfirmation: false,
                    perform: { onCopy(text) }
                )
            )

        default:
            actions.append(
                PaletteSecondaryAction(
                    id: "copy_title",
                    title: L10n.tr("Copy Title"),
                    systemImage: "doc.on.doc",
                    isDestructive: false,
                    requiresConfirmation: false,
                    perform: { onCopy(item.title) }
                )
            )
        }

        return actions
    }

    private static func parseWidget(_ dict: [String: Any], fallbackPluginID: String) -> PaletteWidgetDTO? {
        guard let kindRaw = dict["kind"] as? String,
              let kind = PaletteWidgetKind(rawValue: kindRaw),
              kind != .resultCard,
              let id = dict["id"] as? String,
              let title = dict["title"] as? String else {
            return nil
        }
        let pluginID = (dict["plugin_id"] as? String) ?? fallbackPluginID
        let payload = (dict["payload"] as? [String: Any]) ?? [:]
        let rawButtons = (payload["buttons"] as? [[String: Any]]) ?? []
        let buttons: [PaletteWidgetButtonDTO] = rawButtons.compactMap { b in
            guard let bid = b["id"] as? String,
                  let label = b["label"] as? String else { return nil }
            return PaletteWidgetButtonDTO(
                id: bid,
                label: label,
                systemImage: b["system_image"] as? String,
                style: b["style"] as? String
            )
        }
        let rawRows = (payload["rows"] as? [[String: Any]]) ?? []
        let rows: [PaletteWidgetDTO.KeyValueRow] = rawRows.compactMap { r in
            guard let k = r["key"] as? String,
                  let v = r["value"] as? String else { return nil }
            return .init(key: k, value: v)
        }
        let rawSpan = (dict["default_span"] as? Int) ?? (payload["default_span"] as? Int) ?? 2
        let defaultSpan = min(max(rawSpan, 1), CommandPaletteCapability.maxWidgetSpan)
        return PaletteWidgetDTO(
            kind: kind,
            id: id,
            pluginID: pluginID,
            title: title,
            subtitle: dict["subtitle"] as? String,
            systemImage: dict["system_image"] as? String,
            tint: dict["tint"] as? String,
            buttons: buttons,
            meterValue: payload["value"] as? Double,
            meterLabel: payload["label"] as? String,
            rows: rows,
            defaultSpan: defaultSpan
        )
    }

    static func tintColor(for name: String?) -> Color {
        switch name?.lowercased() {
        case "blue": return .blue
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        case "purple": return .purple
        case "indigo": return .indigo
        case "cyan": return .cyan
        case "pink": return .pink
        case "yellow": return .yellow
        case "secondary": return .secondary
        default: return .accentColor
        }
    }
}

/// Reports each grid cell's frame inside the shared `"paletteWidgetGrid"` coordinate space.
struct PaletteWidgetSlotFrameKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// Adaptive static backdrop for Command Palette cards and glass widgets.
/// Keeps `.glassEffect(.regular, in:)` strictly on a background layer (never inside
/// `GlassEffectContainer`) while adding a Light Mode tint and window fill so `.primary`
/// text and icons stay crisp over dark wallpapers, dark windows, or `Desktop Curtain`.
struct PaletteGlassSurfaceBackground: View {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape
                .fill(.clear)
                .glassEffect(
                    colorScheme == .dark
                        ? .regular
                        : .regular.tint(Color.white.opacity(0.68)),
                    in: shape
                )

            if colorScheme != .dark {
                shape
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.76))
            }
        }
    }
}

/// Variable-span grid zone (`0..<8` in `Glass Stage`, or `0..<8` Left / `8..<16` Right in `Desktop Curtain`).
///
/// Widgets support spans from `1` to `8` units, drag-to-move across cells (even across the notch
/// in `Desktop Curtain`), right-edge drag resizing in `⌘` mode, a `Width` (`1u..8u`) context menu,
/// red circular `×` removal outside `.clipShape`, and `+` insertion menus on empty cells.
struct PaletteWidgetGridZoneView: View {
    @Environment(\.colorScheme) private var colorScheme
    let columnRange: Range<Int>
    let mode: PaletteGridLayoutMode
    let placedWidgets: [(placement: PaletteWidgetPlacement, widget: PaletteWidgetDTO)]
    let unplacedWidgets: [PaletteWidgetDTO]
    let isCompact: Bool
    let useGlassCards: Bool
    let isEditMode: Bool
    let draggingWidgetID: String?
    let dragOffset: CGSize
    let hoveredSlotIndex: Int?
    let resizingWidgetID: String?
    let previewResizeSpan: Int?
    let onInvokeButton: (PaletteWidgetDTO, PaletteWidgetButtonDTO) -> Void
    let onDelete: (String) -> Void
    let onAddWidget: (String, Int) -> Void
    let onDragChanged: (String, CGPoint, CGSize) -> Void
    let onDragEnded: (String, CGPoint) -> Void
    let onResizeChanged: (String, Int) -> Void
    let onResizeEnded: (String, Int) -> Void

    private var spacing: CGFloat { isCompact ? 4 : 6 }

    private var occupiedCells: Set<Int> {
        var set = Set<Int>()
        for entry in placedWidgets {
            let p = entry.placement
            for c in p.slot..<(p.slot + p.span) {
                set.insert(c)
            }
        }
        return set
    }

    private var activeDragRange: Range<Int>? {
        guard let draggingID = draggingWidgetID,
              let hovered = hoveredSlotIndex,
              let entry = placedWidgets.first(where: { $0.placement.id == draggingID }) else {
            return nil
        }
        let zone = mode.zoneBounds(for: hovered)
        let span = entry.placement.span
        let start = min(max(hovered, zone.lowerBound), max(zone.lowerBound, zone.upperBound - span))
        return start..<(start + span)
    }

    private var activeResizeRange: Range<Int>? {
        guard let resizingID = resizingWidgetID,
              let previewSpan = previewResizeSpan,
              let entry = placedWidgets.first(where: { $0.placement.id == resizingID }) else {
            return nil
        }
        let p = entry.placement
        return p.slot..<(p.slot + previewSpan)
    }

    private func maxFreeSpan(for placement: PaletteWidgetPlacement) -> Int {
        let zone = mode.zoneBounds(for: placement.slot)
        var upper = min(zone.upperBound, placement.slot + CommandPaletteCapability.maxWidgetSpan)
        for other in placedWidgets where other.placement.id != placement.id {
            if other.placement.slot >= placement.slot && other.placement.slot < upper {
                upper = min(upper, other.placement.slot)
            }
        }
        return max(1, upper - placement.slot)
    }

    var body: some View {
        let colCount = columnRange.count
        let height: CGFloat = isCompact ? 42 : 48
        let occupied = occupiedCells
        let isDraggingAny = draggingWidgetID != nil
        let isResizingAny = resizingWidgetID != nil

        GeometryReader { geo in
            let totalWidth = max(0, geo.size.width)
            let cellWidth = max(8, (totalWidth - spacing * CGFloat(max(0, colCount - 1))) / CGFloat(max(1, colCount)))

            ZStack(alignment: .topLeading) {
                // Layer 1: Underlying cell geometry & edit/drop grid
                HStack(spacing: spacing) {
                    ForEach(Array(columnRange), id: \.self) { col in
                        gridCellBackground(
                            col: col,
                            isOccupied: occupied.contains(col),
                            isDraggingAny: isDraggingAny,
                            isResizingAny: isResizingAny
                        )
                        .frame(width: cellWidth, height: height)
                        .background(
                            GeometryReader { cellGeo in
                                Color.clear.preference(
                                    key: PaletteWidgetSlotFrameKey.self,
                                    value: [col: cellGeo.frame(in: .named("paletteWidgetGrid"))]
                                )
                            }
                        )
                    }
                }

                // Layer 2: Variable-span positioned widget cards
                ForEach(placedWidgets.filter { columnRange.contains($0.placement.slot) }, id: \.placement.id) { entry in
                    let p = entry.placement
                    let isBeingResized = (resizingWidgetID == p.id)
                    let effectiveSpan = isBeingResized ? (previewResizeSpan ?? p.span) : p.span
                    let localOffset = p.slot - columnRange.lowerBound
                    let cardX = CGFloat(localOffset) * (cellWidth + spacing)
                    let cardWidth = max(cellWidth, CGFloat(effectiveSpan) * cellWidth + CGFloat(max(0, effectiveSpan - 1)) * spacing)
                    let isBeingDragged = (draggingWidgetID == p.id)
                    let maxSpan = maxFreeSpan(for: p)

                    widgetCard(
                        widget: entry.widget,
                        placement: p,
                        span: effectiveSpan,
                        maxSpan: maxSpan,
                        cellWidth: cellWidth,
                        height: height,
                        isBeingDragged: isBeingDragged,
                        isBeingResized: isBeingResized
                    )
                    .frame(width: cardWidth, height: height)
                    .offset(
                        x: cardX + (isBeingDragged ? dragOffset.width : 0),
                        y: isBeingDragged ? dragOffset.height : 0
                    )
                    .zIndex(isBeingDragged ? 30 : (isBeingResized ? 25 : (isEditMode ? 5 : 1)))
                }
            }
            .frame(width: totalWidth, height: height, alignment: .topLeading)
        }
        .frame(height: height)
    }

    @ViewBuilder
    private func gridCellBackground(
        col: Int,
        isOccupied: Bool,
        isDraggingAny: Bool,
        isResizingAny: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: isCompact ? 8 : 10, style: .continuous)
        let inDragTarget = activeDragRange?.contains(col) == true
        let inResizeTarget = activeResizeRange?.contains(col) == true

        if isEditMode || isDraggingAny || isResizingAny {
            ZStack {
                shape.fill(
                    (inDragTarget || inResizeTarget)
                        ? Color.accentColor.opacity(0.22)
                        : (useGlassCards
                            ? (colorScheme == .dark
                                ? Color.primary.opacity(0.06)
                                : Color(nsColor: .windowBackgroundColor).opacity(0.55))
                            : Color.white.opacity(0.05))
                )
                shape.strokeBorder(
                    (inDragTarget || inResizeTarget)
                        ? Color.accentColor
                        : (useGlassCards
                            ? (colorScheme == .dark
                                ? Color.secondary.opacity(0.35)
                                : Color.primary.opacity(0.24))
                            : Color.white.opacity(0.22)),
                    style: StrokeStyle(lineWidth: (inDragTarget || inResizeTarget) ? 1.4 : 0.8, dash: [3, 2.5])
                )

                if !isOccupied && isEditMode && !isDraggingAny && !isResizingAny && !unplacedWidgets.isEmpty {
                    Menu {
                        ForEach(unplacedWidgets) { candidate in
                            Button {
                                onAddWidget(candidate.id, col)
                            } label: {
                                Label(candidate.title, systemImage: candidate.systemImage ?? "square.grid.2x2")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: isCompact ? 9 : 11, weight: .semibold))
                            .foregroundStyle(useGlassCards ? Color.secondary : Color.white.opacity(0.75))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .help(L10n.tr("Add Widget"))
                }
            }
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func widgetCard(
        widget: PaletteWidgetDTO,
        placement: PaletteWidgetPlacement,
        span: Int,
        maxSpan: Int,
        cellWidth: CGFloat,
        height: CGFloat,
        isBeingDragged: Bool,
        isBeingResized: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: isCompact ? 10 : 12, style: .continuous)
        let cardBody = adaptiveContent(widget: widget, span: span)
            .padding(.horizontal, span == 1 ? 4 : (isCompact ? 7 : 9))
            .padding(.vertical, isCompact ? 4 : 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: span == 1 ? .center : .leading)

        let styledCard = Group {
            if useGlassCards {
                cardBody
                    .background {
                        PaletteGlassSurfaceBackground(cornerRadius: isCompact ? 10 : 12)
                    }
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                    .clipShape(shape)
            } else {
                cardBody
                    .background(Color.white.opacity(0.11), in: shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
                    .clipShape(shape)
            }
        }

        styledCard
            .overlay {
                if isEditMode || isBeingResized {
                    shape.strokeBorder(
                        isBeingResized ? Color.accentColor : Color.accentColor.opacity(0.55),
                        style: StrokeStyle(lineWidth: isBeingResized ? 1.5 : 1, dash: isBeingResized ? [] : [4, 3])
                    )
                }
            }
            // Right-edge resize pill (higher priority gesture so edge dragging resizes, not moves).
            .overlay(alignment: .trailing) {
                if isEditMode && !isBeingDragged {
                    ZStack {
                        Capsule(style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: 4, height: height * 0.48)
                    }
                    .frame(width: 14, height: height)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                let step = max(1, cellWidth + spacing)
                                let deltaUnits = Int((value.translation.width / step).rounded())
                                let nextSpan = min(max(placement.span + deltaUnits, 1), maxSpan)
                                onResizeChanged(placement.id, nextSpan)
                            }
                            .onEnded { value in
                                let step = max(1, cellWidth + spacing)
                                let deltaUnits = Int((value.translation.width / step).rounded())
                                let nextSpan = min(max(placement.span + deltaUnits, 1), maxSpan)
                                onResizeEnded(placement.id, nextSpan)
                            }
                    )
                    .help(String(format: L10n.tr("%du"), span))
                }
            }
            // Live span badge while resizing.
            .overlay(alignment: .bottomTrailing) {
                if isBeingResized {
                    Text(String(format: L10n.tr("%du"), span))
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.accentColor))
                        .offset(x: -4, y: -3)
                }
            }
            // Red circular delete badge placed outside `.clipShape` so it is never clipped.
            .overlay(alignment: .topTrailing) {
                if isEditMode && !isBeingDragged && !isBeingResized {
                    Button {
                        onDelete(widget.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Color.red))
                            .shadow(color: .black.opacity(0.32), radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                    .offset(x: 5, y: -5)
                    .help(L10n.tr("Remove widget"))
                }
            }
            .scaleEffect(isBeingDragged ? 1.03 : 1.0)
            .shadow(color: isBeingDragged ? .black.opacity(0.34) : .clear, radius: 10, y: 4)
            .contentShape(shape)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named("paletteWidgetGrid"))
                    .onChanged { value in
                        guard !isBeingResized else { return }
                        onDragChanged(placement.id, value.location, value.translation)
                    }
                    .onEnded { value in
                        guard !isBeingResized else { return }
                        onDragEnded(placement.id, value.location)
                    }
            )
            .contextMenu {
                Menu(L10n.tr("Width")) {
                    ForEach(1...max(1, maxSpan), id: \.self) { units in
                        Button {
                            onResizeEnded(placement.id, units)
                        } label: {
                            if units == placement.span {
                                Label(String(format: L10n.tr("%du"), units), systemImage: "checkmark")
                            } else {
                                Text(String(format: L10n.tr("%du"), units))
                            }
                        }
                    }
                }
                Divider()
                Button(role: .destructive) {
                    onDelete(widget.id)
                } label: {
                    Label(L10n.tr("Remove widget"), systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private func adaptiveContent(widget: PaletteWidgetDTO, span: Int) -> some View {
        let accent = PaletteWidgetLoader.tintColor(for: widget.tint)
        let primaryColor: Color = useGlassCards ? .primary : .white
        let secondaryColor: Color = useGlassCards ? .secondary : .white.opacity(0.68)

        if span == 1 {
            Button {
                if let first = widget.buttons.first {
                    onInvokeButton(widget, first)
                }
            } label: {
                Image(systemName: widget.systemImage ?? "square.grid.2x2")
                    .font(isCompact ? .subheadline : .body)
                    .foregroundStyle(accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(widget.title + (widget.subtitle.map { " — \($0)" } ?? ""))
        } else {
            switch widget.kind {
            case .tile:
                HStack(spacing: isCompact ? 5 : 7) {
                    if let icon = widget.systemImage {
                        Image(systemName: icon)
                            .font(span >= 3 ? .subheadline : .caption)
                            .foregroundStyle(accent)
                            .frame(width: 16, height: 16)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(widget.title)
                            .font((span >= 3 ? Font.caption : Font.caption2).weight(.semibold))
                            .foregroundStyle(primaryColor)
                            .lineLimit(1)
                        if let sub = widget.subtitle, !sub.isEmpty {
                            Text(sub)
                                .font(.system(size: span >= 3 ? 10 : 9.5))
                                .foregroundStyle(secondaryColor)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    let maxButtons = span >= 5 ? widget.buttons.count : (span >= 3 ? 2 : 1)
                    if maxButtons > 0 && !widget.buttons.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(widget.buttons.prefix(maxButtons))) { btn in
                                slotButton(widget: widget, button: btn, showLabel: span >= 5)
                            }
                        }
                    }
                }

            case .actionStrip:
                HStack(spacing: 4) {
                    if let icon = widget.systemImage {
                        Image(systemName: icon)
                            .font(.caption2)
                            .foregroundStyle(accent)
                    }
                    let maxButtons = span >= 5 ? widget.buttons.count : (span >= 3 ? 3 : 2)
                    ForEach(Array(widget.buttons.prefix(maxButtons))) { btn in
                        slotButton(widget: widget, button: btn, showLabel: span >= 4)
                    }
                    Spacer(minLength: 0)
                }

            case .meter:
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        if let icon = widget.systemImage {
                            Image(systemName: icon)
                                .font(.caption2)
                                .foregroundStyle(accent)
                        }
                        Text(widget.title)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(primaryColor)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if let label = widget.meterLabel {
                            Text(label)
                                .font(.system(size: 9.5))
                                .foregroundStyle(secondaryColor)
                        }
                    }
                    ProgressView(value: min(max(widget.meterValue ?? 0, 0), 1))
                        .tint(accent)
                        .controlSize(.small)
                }

            case .keyValue:
                VStack(alignment: .leading, spacing: 1) {
                    Text(widget.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(secondaryColor)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        ForEach(widget.rows.prefix(span >= 4 ? 3 : 1)) { row in
                            HStack(spacing: 3) {
                                Text(row.key)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(secondaryColor)
                                Text(row.value)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(primaryColor)
                            }
                            .lineLimit(1)
                        }
                    }
                }

            case .resultCard:
                EmptyView()
            }
        }
    }

    private func slotButton(widget: PaletteWidgetDTO, button: PaletteWidgetButtonDTO, showLabel: Bool) -> some View {
        Button {
            onInvokeButton(widget, button)
        } label: {
            HStack(spacing: 3) {
                if let icon = button.systemImage {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .medium))
                }
                if showLabel || button.systemImage == nil {
                    Text(button.label)
                        .font(.system(size: 9.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .foregroundStyle(useGlassCards ? Color.primary : Color.white)
            .background(
                Capsule(style: .continuous)
                    .fill(useGlassCards ? Color.primary.opacity(0.08) : Color.white.opacity(0.16))
            )
        }
        .buttonStyle(.plain)
        .help(button.label)
    }
}

/// 8-column interactive variable-span widget grid bar rendered above `Glass Stage`.
struct CommandPaletteWidgetGridBar: View {
    @Bindable var session: CommandPaletteSession
    @State private var slotFrames: [Int: CGRect] = [:]
    @State private var dragOffset: CGSize = .zero
    @State private var hoveredSlotIndex: Int? = nil
    @State private var resizingWidgetID: String? = nil
    @State private var previewResizeSpan: Int? = nil

    var body: some View {
        PaletteWidgetGridZoneView(
            columnRange: 0..<CommandPaletteCapability.glassGridColumns,
            mode: .glassStage,
            placedWidgets: session.placedWidgets,
            unplacedWidgets: session.unplacedWidgets,
            isCompact: false,
            useGlassCards: true,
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
        .padding(.top, 8)
        .padding(.horizontal, 2)
        .coordinateSpace(name: "paletteWidgetGrid")
        .onPreferenceChange(PaletteWidgetSlotFrameKey.self) { frames in
            slotFrames = frames
        }
    }
}

/// Keyboard-navigable `⌘K` Action Drawer listing secondary actions for the selected result.
struct CommandPaletteActionDrawerView: View {
    @Environment(\.colorScheme) private var colorScheme
    let itemTitle: String
    let actions: [PaletteSecondaryAction]
    let selectedIndex: Int
    let pendingConfirmActionID: String?
    let onSelect: (PaletteSecondaryAction) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(itemTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(L10n.tr("Esc")) {
                    onDismiss()
                }
                .buttonStyle(.borderless)
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()
                .opacity(0.5)

            VStack(spacing: 2) {
                ForEach(Array(actions.enumerated()), id: \.element.id) { idx, action in
                    let isSelected = idx == selectedIndex
                    let isArmed = pendingConfirmActionID == action.id
                    Button {
                        onSelect(action)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: action.systemImage)
                                .font(.caption)
                                .frame(width: 16)
                                .foregroundStyle(action.isDestructive ? Color.red : (isSelected ? Color.accentColor : Color.secondary))
                            Text(isArmed ? L10n.tr("Press ↵ again to confirm") : action.title)
                                .font(.subheadline)
                                .foregroundStyle(action.isDestructive ? Color.red : Color.primary)
                                .lineLimit(1)
                            Spacer()
                            if isSelected {
                                Text("↵")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? (action.isDestructive ? Color.red.opacity(0.16) : Color.accentColor.opacity(0.18)) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
        }
        .frame(width: 280)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.75)
        )
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.28 : 0.14),
            radius: colorScheme == .dark ? 14 : 12,
            y: 6
        )
    }
}

/// Full-width (`8u`) live instant-answer card rendered statically at the top of palette results.
/// Never applies `.glassEffect()` so it stays crisp inside `Glass Stage` and `Desktop Curtain`.
struct PaletteResultCardView: View {
    let card: PaletteResultCardDTO
    let onTrigger: (PaletteWidgetButtonDTO?) -> Void

    var body: some View {
        let accent = PaletteWidgetLoader.tintColor(for: card.tint)
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.16))
                    .frame(width: 36, height: 36)
                Image(systemName: card.systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(card.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accent)
                    if !card.inputText.isEmpty {
                        Text("· \(card.inputText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(card.outputText)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                ForEach(Array(card.buttons.enumerated()), id: \.element.id) { idx, button in
                    Button {
                        onTrigger(button)
                    } label: {
                        HStack(spacing: 4) {
                            if idx == 0 {
                                Text("⌘↵")
                                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            if let icon = button.systemImage {
                                Image(systemName: icon)
                                    .font(.caption2)
                            }
                            Text(button.label)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(idx == 0 ? accent.opacity(0.18) : Color.primary.opacity(0.08))
                        )
                        .foregroundStyle(idx == 0 ? Color.primary : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            onTrigger(card.buttons.first)
        }
    }
}
