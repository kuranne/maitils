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
    static func loadWidgets(hiddenIDs: Set<String>) -> [PaletteWidgetDTO] {
        let responses = PluginBus.shared.invokeAllServices(
            capability: "palette.widget",
            action: "get_widgets"
        )
        var widgets: [PaletteWidgetDTO] = []
        for entry in responses {
            guard let rawList = entry.result as? [[String: Any]] else { continue }
            for dict in rawList {
                guard let parsed = parseWidget(dict, fallbackPluginID: entry.pluginID) else { continue }
                if !hiddenIDs.contains(parsed.id) {
                    widgets.append(parsed)
                }
            }
        }
        return widgets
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
