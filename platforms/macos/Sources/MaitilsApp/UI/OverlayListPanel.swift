import AppKit
import MaitilsBridge
import SwiftUI

/// Non-activating Liquid Glass floating list panel rendering any pure-Rust `PluginUiOverlayListDTO`.
@MainActor
final class OverlayListController: ObservableObject {
    @Published var list: PluginUiOverlayListDTO?
    @Published var query: String = ""
    @Published var selectedIndex: Int = 0

    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var globalClickMonitor: Any?
    private var onSelect: ((String) -> Void)?

    var filteredItems: [PluginUiOverlayItemDTO] {
        guard let list else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return list.items }
        return list.items.filter { item in
            item.title.lowercased().contains(trimmed)
                || (item.subtitle?.lowercased().contains(trimmed) ?? false)
                || (item.badge?.lowercased().contains(trimmed) ?? false)
        }
    }

    func show(list: PluginUiOverlayListDTO, onSelect: @escaping (String) -> Void) {
        self.list = list
        self.query = ""
        self.selectedIndex = 0
        self.onSelect = onSelect

        if panel == nil {
            let created = OverlayKeyablePanel(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
                styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.isFloatingPanel = true
            created.level = .floating
            created.hidesOnDeactivate = false
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            created.isMovableByWindowBackground = true
            let hosting = NSHostingView(rootView: OverlayListPopupView(controller: self))
            hosting.sizingOptions = []
            created.contentView = hosting
            self.panel = created
        }

        if let panel {
            positionCentered(panel)
            panel.orderFrontRegardless()
            panel.makeKey()
        }
        installMonitors()
    }

    func selectItem(_ id: String) {
        let handler = onSelect
        hide()
        handler?(id)
    }

    func hide() {
        removeMonitors()
        list = nil
        query = ""
        onSelect = nil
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
    }

    private func positionCentered(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.midX - panel.frame.width / 2
        let y = visible.midY - panel.frame.height / 2 + 80
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            let items = self.filteredItems
            switch event.keyCode {
            case 53: // Esc
                self.hide()
                return nil
            case 125: // Down
                if !items.isEmpty {
                    self.selectedIndex = min(items.count - 1, self.selectedIndex + 1)
                }
                return nil
            case 126: // Up
                if !items.isEmpty {
                    self.selectedIndex = max(0, self.selectedIndex - 1)
                }
                return nil
            case 36: // Return
                if items.indices.contains(self.selectedIndex) {
                    self.selectItem(items[self.selectedIndex].id)
                }
                return nil
            default:
                return event
            }
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hide()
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

private final class OverlayKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct OverlayListPopupView: View {
    @ObservedObject var controller: OverlayListController
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let items = controller.filteredItems
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(
                    controller.list?.placeholder ?? "Filter…",
                    text: $controller.query
                )
                .textFieldStyle(.plain)
                .font(.body)
                .focused($isSearchFocused)
                .onChange(of: controller.query) { _, _ in
                    controller.selectedIndex = 0
                }
                if let title = controller.list?.title {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider()

            if items.isEmpty {
                VStack(spacing: 6) {
                    Text("No matching items")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                let isSelected = (idx == controller.selectedIndex)
                                Button {
                                    controller.selectItem(item.id)
                                } label: {
                                    HStack(spacing: 10) {
                                        if let symbol = item.systemImage {
                                            Image(systemName: symbol)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(isSelected ? .white : .secondary)
                                                .frame(width: 20)
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.title)
                                                .font(.body.weight(isSelected ? .semibold : .regular))
                                                .foregroundStyle(isSelected ? .white : .primary)
                                            if let subtitle = item.subtitle, !subtitle.isEmpty {
                                                Text(subtitle)
                                                    .font(.caption)
                                                    .foregroundStyle(isSelected ? .white.opacity(0.8) : .secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        if let badge = item.badge, !badge.isEmpty {
                                            Text(badge)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundStyle(isSelected ? .white.opacity(0.9) : .secondary)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        ConcentricRectangle(corners: .concentric(minimum: .fixed(8)), isUniform: true)
                                            .fill(isSelected ? Color.accentColor : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .onHover { hovering in
                                    if hovering {
                                        controller.selectedIndex = idx
                                    }
                                }
                                .id(item.id)
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: controller.selectedIndex) { _, newIdx in
                        if items.indices.contains(newIdx) {
                            proxy.scrollTo(items[newIdx].id, anchor: .center)
                        }
                    }
                    .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                }
            }

            Divider()

            HStack {
                Text("↑↓ Navigate   ↩ Select   Esc Close")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(width: 460, height: 340)
        .background {
            // Keep Liquid Glass on a static backdrop layer so list scrolling does not re-render it.
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            isSearchFocused = true
        }
    }
}
