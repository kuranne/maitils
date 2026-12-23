import AppKit
import MaitilsBridge
import SwiftUI

/// Adaptive native macOS System Settings canvas background (`#1E1E1E` dark / light window canvas).
struct SettingsCanvasBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            Color(nsColor: .underPageBackgroundColor)
        } else {
            Color(nsColor: .windowBackgroundColor)
        }
    }
}

/// Dark-glass squircle icon badge matching Apple System Settings (macOS Tahoe / Sequoia style).
struct SettingsIconBadge: View {
    let systemImage: String
    let tint: Color
    var size: CGFloat = 28

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let radius = size * 0.26
        ZStack {
            if colorScheme == .dark {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.black.opacity(0.55))
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.14),
                                Color.white.opacity(0.02),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.white)
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(tint.opacity(0.12))
            }
            Image(systemName: systemImage)
                .font(.system(size: size * 0.50, weight: .semibold))
                .foregroundStyle(tint)
                .shadow(color: colorScheme == .dark ? tint.opacity(0.28) : .clear, radius: 2, y: 0.5)
        }
        .frame(width: size, height: size)
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(
                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                    lineWidth: 0.6
                )
        )
    }
}

/// Compact circular `i` / `?` icon that shows an accurately sized native `NSPopover` on hover or click.
struct HoverInfoButton: View {
    let text: String
    var systemImage: String = "info.circle"
    var arrowEdge: Edge = .trailing
    var iconSize: CGFloat = 14

    @State private var isPresented = false
    @State private var isHoveringIcon = false
    @State private var dismissTask: Task<Void, Never>?

    private var preferredNSRectEdge: NSRectEdge {
        switch arrowEdge {
        case .leading: return .minX
        case .trailing: return .maxX
        case .top: return .maxY
        case .bottom: return .minY
        }
    }

    var body: some View {
        Button {
            dismissTask?.cancel()
            isPresented.toggle()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(isPresented || isHoveringIcon ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More information")
        .background(
            InfoPopoverAnchor(
                isPresented: $isPresented,
                text: text,
                preferredEdge: preferredNSRectEdge
            )
        )
        .onHover { hovering in
            isHoveringIcon = hovering
            if hovering {
                dismissTask?.cancel()
                isPresented = true
            } else {
                scheduleDismiss()
            }
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
            isPresented = false
        }
    }

    /// Delays dismissal slightly when leaving the icon so hovering feels steady.
    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            if !isHoveringIcon {
                isPresented = false
            }
        }
    }
}

/// AppKit `NSPopover` bridge avoiding SwiftUI `.popover`'s oversized blank layout bug inside `Form(.grouped)`.
private struct InfoPopoverAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    let text: String
    let preferredEdge: NSRectEdge

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: { isPresented = false })
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onDismiss = { isPresented = false }
        if isPresented {
            if context.coordinator.popover?.isShown != true || context.coordinator.lastText != text {
                context.coordinator.show(relativeTo: nsView, text: text, edge: preferredEdge)
            }
        } else if context.coordinator.popover?.isShown == true {
            context.coordinator.close()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.close()
    }

    /// Owns the transient `NSPopover` and keeps SwiftUI's binding synced when closed externally.
    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate {
        var popover: NSPopover?
        var lastText: String = ""
        var onDismiss: @MainActor () -> Void

        init(onDismiss: @escaping @MainActor () -> Void) {
            self.onDismiss = onDismiss
        }

        /// Builds a tightly fitted AppKit wrapping label popover relative to `view`.
        func show(relativeTo view: NSView, text: String, edge: NSRectEdge) {
            guard view.window != nil else { return }
            close()

            let label = NSTextField(wrappingLabelWithString: text)
            label.font = NSFont.systemFont(ofSize: 12)
            label.textColor = .labelColor
            label.alignment = .left
            label.preferredMaxLayoutWidth = 248
            label.translatesAutoresizingMaskIntoConstraints = false

            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
                label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
                label.widthAnchor.constraint(lessThanOrEqualToConstant: 248),
            ])
            container.layoutSubtreeIfNeeded()
            let fit = container.fittingSize
            let contentSize = NSSize(
                width: ceil(max(fit.width, 100)),
                height: ceil(max(fit.height, 36))
            )
            container.frame = NSRect(origin: .zero, size: contentSize)

            let controller = NSViewController()
            controller.view = container

            let newPopover = NSPopover()
            newPopover.behavior = .transient
            newPopover.animates = true
            newPopover.delegate = self
            newPopover.contentViewController = controller
            newPopover.contentSize = contentSize
            popover = newPopover
            lastText = text
            newPopover.show(relativeTo: view.bounds, of: view, preferredEdge: edge)
        }

        /// Closes the active popover immediately if shown.
        func close() {
            if let existing = popover {
                existing.delegate = nil
                if existing.isShown {
                    existing.performClose(nil)
                }
                popover = nil
            }
        }

        nonisolated func popoverDidClose(_ notification: Notification) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.popover = nil
                self.onDismiss()
            }
        }
    }
}

/// Small colored status capsule used inside modal feature sheets and permission rows.
struct SettingsStatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }
}

/// Single feature row matching Apple System Settings (icon + title + toggle + `ⓘ` button).
struct SettingsFeatureRow: View {
    let title: String
    let systemImage: String
    let tint: Color
    var needsAttention: Bool = false
    var attentionHelp: String = "Accessibility permission required"
    @Binding var isEnabled: Bool
    let onInspect: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            SettingsIconBadge(systemImage: systemImage, tint: tint, size: 28)

            HStack(spacing: 6) {
                Text(title)
                    .font(.body)
                if needsAttention {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .help(attentionHelp)
                }
            }

            Spacer()

            Toggle("Enable \(title)", isOn: $isEnabled)
                .labelsHidden()
                .toggleStyle(.switch)

            Button(action: onInspect) {
                Image(systemName: "info.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Configure \(title)")
            .accessibilityLabel("Configure \(title)")
        }
        .padding(.vertical, 2)
    }
}

/// Section header pairing a concise title with an optional hover `ⓘ` popover.
struct SettingsSectionHeader: View {
    let title: String
    var infoText: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            if let infoText {
                HoverInfoButton(text: infoText, arrowEdge: .top, iconSize: 12)
            }
        }
        .textCase(nil)
    }
}

/// Native macOS sheet wrapper matching Apple System Settings detail popups (`Header + Grouped Form + Footer`).
struct SettingsSheetContainer<Content: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let helpText: String
    @Binding var isEnabled: Bool
    var onResetDefaults: (() -> Void)? = nil
    let onDone: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Form {
                // Header card mirroring "Screen Sharing: On/Off"
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        SettingsIconBadge(systemImage: systemImage, tint: tint, size: 34)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(title): \(isEnabled ? "On" : "Off")")
                                .font(.headline)
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 12)

                        Toggle("Enable \(title)", isOn: $isEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }
                    .padding(.vertical, 2)
                }

                content()
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack(spacing: 10) {
                HoverInfoButton(
                    text: helpText,
                    systemImage: "questionmark.circle",
                    arrowEdge: .top,
                    iconSize: 17
                )

                if let onResetDefaults {
                    Button("Reset Defaults", action: onResetDefaults)
                        .controlSize(.small)
                }

                Spacer()

                Button("Done", action: onDone)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 560)
        .background(SettingsCanvasBackground())
    }
}

/// Two-row grouped card mirroring System Settings' "Local hostname / description + Edit…" pattern.
struct SettingsCompactDetailRows: View {
    let title: String
    let value: String
    let caption: String
    var secondaryButtonTitle: String? = nil
    var onSecondaryAction: (() -> Void)? = nil
    var primaryButtonTitle: String? = nil
    var onPrimaryAction: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }

        HStack(alignment: .center, spacing: 12) {
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if let secondaryButtonTitle, let onSecondaryAction {
                    Button(secondaryButtonTitle, action: onSecondaryAction)
                        .controlSize(.small)
                }
                if let primaryButtonTitle, let onPrimaryAction {
                    Button(primaryButtonTitle, action: onPrimaryAction)
                        .controlSize(.small)
                }
            }
        }
    }
}

/// Bordered editable list box with a bottom `+ | −` action bar matching Apple System Settings.
struct SettingsEditableListBox: View {
    let items: [String]
    let emptyPlaceholder: String
    let iconName: String
    let addPrompt: String
    var extraButtonTitle: String? = nil
    let onAdd: (String) -> Void
    var onExtraAction: (() -> Void)? = nil
    let onRemove: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var selection: String?
    @State private var showAddPopover = false
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            if items.isEmpty {
                VStack {
                    Spacer()
                    Text(emptyPlaceholder)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .frame(height: 108)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items, id: \.self) { item in
                            let isSelected = (selection == item)
                            HStack(spacing: 8) {
                                Image(systemName: iconName)
                                    .font(.caption)
                                    .foregroundStyle(isSelected ? .white : .secondary)
                                    .frame(width: 14)
                                Text(item)
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(isSelected ? Color.accentColor : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selection = item
                            }
                        }
                    }
                }
                .frame(height: 108)
            }

            Divider()

            HStack(spacing: 0) {
                Button {
                    draft = ""
                    showAddPopover = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add item")
                .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField(addPrompt, text: $draft)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 260)
                            .onSubmit(commitAdd)
                        HStack {
                            Spacer()
                            Button("Cancel") {
                                showAddPopover = false
                            }
                            .controlSize(.small)
                            Button("Add", action: commitAdd)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(12)
                }

                Divider()
                    .frame(height: 14)

                Button {
                    if let selected = selection {
                        onRemove(selected)
                        selection = nil
                    }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(selection == nil)
                .help("Remove selected item")

                Spacer()

                if let extraButtonTitle, let onExtraAction {
                    Button(extraButtonTitle, action: onExtraAction)
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                        .padding(.trailing, 8)
                }
            }
            .frame(height: 24)
            .background(Color.primary.opacity(0.03))
        }
        .background(
            colorScheme == .dark
                ? Color.black.opacity(0.26)
                : Color(nsColor: .textBackgroundColor)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .onChange(of: items) { _, updated in
            if let current = selection, !updated.contains(current) {
                selection = nil
            }
        }
    }

    /// Commits the new entry from the `+` popover and closes it.
    private func commitAdd() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAdd(trimmed)
        draft = ""
        showAddPopover = false
    }
}

/// Interactive row matching Apple System Settings → Keyboard Shortcuts (`checkbox + title + ⓘ + keycap pill`).
struct ShortcutRecorderRow: View {
    let title: String
    var infoText: String? = nil
    @Binding var binding: HotkeyBindingDTO

    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 8) {
            Toggle(
                title,
                isOn: Binding(
                    get: { binding.enabled },
                    set: { newValue in
                        var updated = binding
                        updated.enabled = newValue
                        binding = updated
                    }
                )
            )
            .toggleStyle(.checkbox)

            if let infoText {
                HoverInfoButton(text: infoText, arrowEdge: .trailing, iconSize: 13)
            }

            Spacer()

            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                Text(isRecording ? "Type Shortcut…" : binding.display)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .foregroundStyle(isRecording ? Color.accentColor : (binding.enabled ? Color.primary : Color.secondary))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isRecording ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(isRecording ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Click and press a key combination. Press Esc to cancel.")
        }
        .onDisappear {
            stopRecording()
        }
    }

    /// Captures the next non-modifier keyDown event with its active modifier flags.
    private func startRecording() {
        stopRecording()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc cancels recording cleanly.
            if event.keyCode == 53 {
                stopRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection([.control, .option, .command, .shift])
            guard !flags.isEmpty else {
                return nil
            }

            var mask: UInt8 = 0
            var display = ""
            if flags.contains(.control) { mask |= (1 << 0); display += "⌃" }
            if flags.contains(.option) { mask |= (1 << 1); display += "⌥" }
            if flags.contains(.shift) { mask |= (1 << 3); display += "⇧" }
            if flags.contains(.command) { mask |= (1 << 2); display += "⌘" }

            display += Self.labelForKeyCode(event.keyCode, event: event)

            binding = HotkeyBindingDTO(
                keyCode: event.keyCode,
                modifiers: mask,
                display: display,
                enabled: true
            )
            stopRecording()
            return nil
        }
    }

    /// Stops active shortcut recording and removes the local event monitor.
    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        isRecording = false
    }

    /// Formats a virtual key code cleanly into a short keycap label.
    private static func labelForKeyCode(_ keyCode: UInt16, event: NSEvent) -> String {
        switch keyCode {
        case 49: return "Space"
        case 36: return "↩"
        case 48: return "⇥"
        case 51: return "⌫"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
                return chars.uppercased()
            }
            return "K\(keyCode)"
        }
    }
}
