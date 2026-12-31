import AppKit
import SwiftUI

/// Declarative widget template kinds matching `maitils_plugin_sdk::widget_kinds`.
enum PaletteWidgetKind: String, Sendable {
    case tile = "maitils.widget.tile/1"
    case meter = "maitils.widget.meter/1"
    case actionStrip = "maitils.widget.action_strip/1"
    case keyValue = "maitils.widget.key_value/1"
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
            rows: rows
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

/// Horizontal scrollable strip rendering declarative `palette.widget` templates.
///
/// Uses static `.glassEffect(.regular, in:)` backdrops per card without nesting
/// `.glassEffect()` or wrapping foreground text inside a `GlassEffectContainer`.
struct CommandPaletteWidgetStripView: View {
    let widgets: [PaletteWidgetDTO]
    let isCompact: Bool
    let useGlassCards: Bool
    let onInvokeButton: (PaletteWidgetDTO, PaletteWidgetButtonDTO) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: isCompact ? 6 : 8) {
                ForEach(widgets) { widget in
                    widgetCard(widget)
                }
            }
            .padding(.horizontal, isCompact ? 2 : 0)
        }
    }

    @ViewBuilder
    private func widgetCard(_ widget: PaletteWidgetDTO) -> some View {
        let shape = RoundedRectangle(cornerRadius: isCompact ? 12 : 14, style: .continuous)
        let content = widgetContent(widget)
            .padding(.horizontal, isCompact ? 9 : 11)
            .padding(.vertical, isCompact ? 6 : 8)

        if useGlassCards {
            content
                .background {
                    shape
                        .fill(.clear)
                        .glassEffect(.regular, in: shape)
                }
                .overlay(shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6))
                .clipShape(shape)
        } else {
            content
                .background(Color.white.opacity(0.09), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6))
        }
    }

    @ViewBuilder
    private func widgetContent(_ widget: PaletteWidgetDTO) -> some View {
        let accent = PaletteWidgetLoader.tintColor(for: widget.tint)
        let primaryColor: Color = useGlassCards ? .primary : .white
        let secondaryColor: Color = useGlassCards ? .secondary : .white.opacity(0.68)

        switch widget.kind {
        case .tile:
            HStack(spacing: isCompact ? 7 : 9) {
                if let icon = widget.systemImage {
                    Image(systemName: icon)
                        .font(isCompact ? .caption : .subheadline)
                        .foregroundStyle(accent)
                        .frame(width: isCompact ? 18 : 22, height: isCompact ? 18 : 22)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(widget.title)
                        .font((isCompact ? Font.caption2 : Font.caption).weight(.semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    if let sub = widget.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption2)
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: isCompact ? 96 : 120, alignment: .leading)

                if !widget.buttons.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(isCompact ? Array(widget.buttons.prefix(2)) : widget.buttons) { btn in
                            widgetButton(widget: widget, button: btn, isCompact: isCompact)
                        }
                    }
                }
            }

        case .actionStrip:
            HStack(spacing: 5) {
                if let icon = widget.systemImage {
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(accent)
                }
                ForEach(isCompact ? Array(widget.buttons.prefix(2)) : Array(widget.buttons.prefix(4))) { btn in
                    widgetButton(widget: widget, button: btn, isCompact: isCompact)
                }
            }

        case .meter:
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let icon = widget.systemImage {
                        Image(systemName: icon)
                            .font(.caption2)
                            .foregroundStyle(accent)
                    }
                    Text(widget.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let label = widget.meterLabel {
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(secondaryColor)
                    }
                }
                ProgressView(value: min(max(widget.meterValue ?? 0, 0), 1))
                    .tint(accent)
                    .controlSize(.small)
                    .frame(width: isCompact ? 96 : 130)
            }

        case .keyValue:
            VStack(alignment: .leading, spacing: 2) {
                Text(widget.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
                ForEach(widget.rows.prefix(isCompact ? 1 : 3)) { row in
                    HStack(spacing: 6) {
                        Text(row.key)
                            .font(.caption2)
                            .foregroundStyle(secondaryColor)
                        Text(row.value)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(primaryColor)
                    }
                    .lineLimit(1)
                }
            }
        }
    }

    private func widgetButton(
        widget: PaletteWidgetDTO,
        button: PaletteWidgetButtonDTO,
        isCompact: Bool
    ) -> some View {
        Button {
            onInvokeButton(widget, button)
        } label: {
            HStack(spacing: 3) {
                if let icon = button.systemImage {
                    Image(systemName: icon)
                        .font(.system(size: isCompact ? 9 : 10, weight: .medium))
                }
                if !isCompact || button.systemImage == nil {
                    Text(button.label)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, isCompact ? 6 : 7)
            .padding(.vertical, isCompact ? 3 : 4)
            .foregroundStyle(useGlassCards ? Color.primary : Color.white)
            .background(
                Capsule(style: .continuous)
                    .fill(useGlassCards ? Color.primary.opacity(0.08) : Color.white.opacity(0.14))
            )
        }
        .buttonStyle(.plain)
        .help(button.label)
    }
}

/// Reports each widget slot's frame inside the shared `"paletteWidgetGrid"` coordinate space.
struct PaletteWidgetSlotFrameKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// Single interactive grid slot supporting drag-to-slot reordering and `⌘`-hold red `×` removal.
struct PaletteWidgetGridSlotView: View {
    let slotIndex: Int
    let widget: PaletteWidgetDTO?
    let unplacedWidgets: [PaletteWidgetDTO]
    let isCompact: Bool
    let useGlassCards: Bool
    let isEditMode: Bool
    let isDraggingAny: Bool
    let isBeingDragged: Bool
    let isDropTarget: Bool
    let dragOffset: CGSize
    let onInvokeButton: (PaletteWidgetDTO, PaletteWidgetButtonDTO) -> Void
    let onDelete: (String) -> Void
    let onAddWidget: (String) -> Void
    let onDragChanged: (Int, CGPoint, CGSize) -> Void
    let onDragEnded: (Int, CGPoint) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isCompact ? 11 : 13, style: .continuous)
        Group {
            if let widget {
                occupiedSlot(widget: widget, shape: shape)
            } else {
                emptySlot(shape: shape)
            }
        }
        .frame(maxWidth: .infinity, minHeight: isCompact ? 42 : 48, maxHeight: isCompact ? 44 : 50)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: PaletteWidgetSlotFrameKey.self,
                    value: [slotIndex: geo.frame(in: .named("paletteWidgetGrid"))]
                )
            }
        )
        .zIndex(isBeingDragged ? 20 : (isEditMode ? 2 : 0))
    }

    @ViewBuilder
    private func occupiedSlot(widget: PaletteWidgetDTO, shape: RoundedRectangle) -> some View {
        let cardBody = slotContent(widget)
            .padding(.horizontal, isCompact ? 7 : 9)
            .padding(.vertical, isCompact ? 5 : 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

        let styledCard = Group {
            if useGlassCards {
                cardBody
                    .background {
                        shape
                            .fill(.clear)
                            .glassEffect(.regular, in: shape)
                    }
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.6))
                    .clipShape(shape)
            } else {
                cardBody
                    .background(Color.white.opacity(0.10), in: shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.13), lineWidth: 0.6))
                    .clipShape(shape)
            }
        }

        styledCard
            .overlay {
                if isDropTarget {
                    shape.strokeBorder(Color.accentColor, lineWidth: 1.5)
                } else if isEditMode {
                    shape.strokeBorder(
                        Color.accentColor.opacity(0.55),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
                }
            }
            // Place the red circular delete badge outside `.clipShape` so it is never clipped.
            .overlay(alignment: .topTrailing) {
                if isEditMode && !isBeingDragged {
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
            .scaleEffect(isBeingDragged ? 1.04 : 1.0)
            .shadow(color: isBeingDragged ? .black.opacity(0.32) : .clear, radius: 10, y: 4)
            .offset(isBeingDragged ? dragOffset : .zero)
            .contentShape(shape)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named("paletteWidgetGrid"))
                    .onChanged { value in
                        onDragChanged(slotIndex, value.location, value.translation)
                    }
                    .onEnded { value in
                        onDragEnded(slotIndex, value.location)
                    }
            )
    }

    @ViewBuilder
    private func emptySlot(shape: RoundedRectangle) -> some View {
        if isEditMode || isDraggingAny {
            ZStack {
                shape
                    .fill(isDropTarget ? Color.accentColor.opacity(0.18) : (useGlassCards ? Color.primary.opacity(0.05) : Color.white.opacity(0.06)))
                shape
                    .strokeBorder(
                        isDropTarget ? Color.accentColor : (useGlassCards ? Color.secondary.opacity(0.45) : Color.white.opacity(0.28)),
                        style: StrokeStyle(lineWidth: isDropTarget ? 1.5 : 1, dash: [4, 3])
                    )

                if !isDraggingAny && !unplacedWidgets.isEmpty {
                    Menu {
                        ForEach(unplacedWidgets) { candidate in
                            Button {
                                onAddWidget(candidate.id)
                            } label: {
                                Label(candidate.title, systemImage: candidate.systemImage ?? "square.grid.2x2")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(useGlassCards ? Color.secondary : Color.white.opacity(0.75))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .help(L10n.tr("Add Widget"))
                } else if isDraggingAny {
                    Text(L10n.tr("Drop here"))
                        .font(.caption2)
                        .foregroundStyle(isDropTarget ? Color.accentColor : (useGlassCards ? Color.secondary : Color.white.opacity(0.55)))
                }
            }
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func slotContent(_ widget: PaletteWidgetDTO) -> some View {
        let accent = PaletteWidgetLoader.tintColor(for: widget.tint)
        let primaryColor: Color = useGlassCards ? .primary : .white
        let secondaryColor: Color = useGlassCards ? .secondary : .white.opacity(0.68)

        switch widget.kind {
        case .tile:
            HStack(spacing: isCompact ? 5 : 6) {
                if let icon = widget.systemImage {
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(accent)
                        .frame(width: 15, height: 15)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(widget.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    if let sub = widget.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 9.5))
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let firstBtn = widget.buttons.first {
                    slotButton(widget: widget, button: firstBtn)
                }
            }

        case .actionStrip:
            HStack(spacing: 4) {
                if let icon = widget.systemImage {
                    Image(systemName: icon)
                        .font(.caption2)
                        .foregroundStyle(accent)
                }
                ForEach(Array(widget.buttons.prefix(isCompact ? 2 : 3))) { btn in
                    slotButton(widget: widget, button: btn)
                }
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
                if let row = widget.rows.first {
                    HStack(spacing: 4) {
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
    }

    private func slotButton(widget: PaletteWidgetDTO, button: PaletteWidgetButtonDTO) -> some View {
        Button {
            onInvokeButton(widget, button)
        } label: {
            Group {
                if let icon = button.systemImage {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .medium))
                } else {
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

/// 4-column interactive widget grid bar rendered above `Glass Stage`.
struct CommandPaletteWidgetGridBar: View {
    @Bindable var session: CommandPaletteSession
    @State private var slotFrames: [Int: CGRect] = [:]
    @State private var dragOffset: CGSize = .zero
    @State private var hoveredSlotIndex: Int? = nil

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<CommandPaletteCapability.widgetSlotCount, id: \.self) { idx in
                let widget = session.widgetSlots.indices.contains(idx) ? session.widgetSlots[idx] : nil
                PaletteWidgetGridSlotView(
                    slotIndex: idx,
                    widget: widget,
                    unplacedWidgets: session.unplacedWidgets,
                    isCompact: false,
                    useGlassCards: true,
                    isEditMode: session.isCommandHeld,
                    isDraggingAny: session.draggingSlotIndex != nil,
                    isBeingDragged: session.draggingSlotIndex == idx,
                    isDropTarget: hoveredSlotIndex == idx && session.draggingSlotIndex != idx && session.draggingSlotIndex != nil,
                    dragOffset: dragOffset,
                    onInvokeButton: { w, btn in
                        session.invokeWidgetButton(widget: w, button: btn)
                    },
                    onDelete: { widgetID in
                        session.hideWidgetFromSlot(id: widgetID)
                    },
                    onAddWidget: { widgetID in
                        session.placeWidget(id: widgetID, into: idx)
                    },
                    onDragChanged: { slotIdx, point, translation in
                        session.draggingSlotIndex = slotIdx
                        dragOffset = translation
                        hoveredSlotIndex = slotFrames.first(where: { $0.value.contains(point) })?.key
                    },
                    onDragEnded: { slotIdx, point in
                        let target = slotFrames.first(where: { $0.value.contains(point) })?.key
                        session.draggingSlotIndex = nil
                        dragOffset = .zero
                        hoveredSlotIndex = nil
                        if let target, target != slotIdx {
                            session.moveWidgetSlot(from: slotIdx, to: target)
                        }
                    }
                )
            }
        }
        .padding(.top, 6)
        .padding(.horizontal, 2)
        .coordinateSpace(name: "paletteWidgetGrid")
        .onPreferenceChange(PaletteWidgetSlotFrameKey.self) { frames in
            slotFrames = frames
        }
    }
}

/// Keyboard-navigable `⌘K` Action Drawer listing secondary actions for the selected result.
struct CommandPaletteActionDrawerView: View {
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
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }
}
