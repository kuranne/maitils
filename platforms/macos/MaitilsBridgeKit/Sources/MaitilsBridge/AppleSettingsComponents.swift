import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Maps a manifest tint token name into a SwiftUI `Color`.
public func settingsTintColor(for name: String) -> Color {
    switch name.lowercased() {
    case "orange": return .orange
    case "indigo": return .indigo
    case "cyan": return .cyan
    case "blue": return .blue
    case "green": return .green
    case "teal": return .teal
    case "purple": return .purple
    case "pink": return .pink
    case "red": return .red
    default: return .accentColor
    }
}

/// Adaptive native macOS System Settings canvas background (`#1E1E1E` dark / light window canvas).
public struct SettingsCanvasBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        if colorScheme == .dark {
            Color(nsColor: .underPageBackgroundColor)
        } else {
            Color(nsColor: .windowBackgroundColor)
        }
    }
}

/// Native macOS System Settings squircle icon badge (vibrant gradient in Light mode, Tahoe dark-glass in Dark mode).
public struct SettingsIconBadge: View {
    public let systemImage: String
    public let tint: Color
    public var size: CGFloat
    public var isSelected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(systemImage: String, tint: Color, size: CGFloat = 28, isSelected: Bool = false) {
        self.systemImage = systemImage
        self.tint = tint
        self.size = size
        self.isSelected = isSelected
    }

    public var body: some View {
        let radius = size * 0.26
        ZStack {
            if colorScheme == .dark {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(
                        reduceTransparency
                            ? Color(nsColor: .controlBackgroundColor)
                            : Color.black.opacity(isSelected ? 0.42 : 0.55)
                    )
                if !reduceTransparency {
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
                }
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.86), tint],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.24), Color.clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
            }
            Image(systemName: systemImage)
                .font(.system(size: size * 0.50, weight: .semibold))
                .foregroundStyle(colorScheme == .dark ? tint : Color.white)
                .shadow(
                    color: colorScheme == .dark ? tint.opacity(0.28) : Color.black.opacity(0.16),
                    radius: colorScheme == .dark ? 2 : 1,
                    y: 0.5
                )
        }
        .frame(width: size, height: size)
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(
                    colorScheme == .dark
                        ? Color.white.opacity(reduceTransparency ? (isSelected ? 0.45 : 0.24) : (isSelected ? 0.35 : 0.14))
                        : (isSelected ? Color.white.opacity(0.75) : Color.black.opacity(0.10)),
                    lineWidth: (colorScheme == .light && isSelected) ? 1.0 : 0.6
                )
        )
    }
}

/// Tactile circular `ⓘ` inspect button matching Apple System Settings (e.g. Bluetooth device info).
public struct SettingsInspectButton: View {
    public let helpText: String
    public let action: () -> Void

    @State private var isHovered = false

    public init(helpText: String, action: @escaping () -> Void) {
        self.helpText = helpText
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "info.circle")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(isHovered ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct SettingsPaneCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .background(
                reduceTransparency || colorScheme == .light
                    ? Color(nsColor: .controlBackgroundColor)
                    : Color.white.opacity(0.045)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        colorScheme == .dark
                            ? Color.white.opacity(reduceTransparency ? 0.18 : 0.09)
                            : Color.black.opacity(reduceTransparency ? 0.16 : 0.08),
                        lineWidth: 0.6
                    )
            )
            .shadow(
                color: colorScheme == .dark ? .clear : Color.black.opacity(0.04),
                radius: 2,
                y: 1
            )
    }
}

public extension View {
    /// Applies a native macOS System Settings card surface with subtle border and Light-mode shadow.
    func settingsPaneCard() -> some View {
        modifier(SettingsPaneCardModifier())
    }
}

/// Circular magnifying-glass icon that previews a filesystem path on hover and reveals it in Finder on click.
public struct HoverPathButton: View {
    public let path: String
    public var arrowEdge: Edge
    public var iconSize: CGFloat

    @State private var isPresented = false
    @State private var isHoveringIcon = false
    @State private var dismissTask: Task<Void, Never>?

    public init(path: String, arrowEdge: Edge = .trailing, iconSize: CGFloat = 14) {
        self.path = path
        self.arrowEdge = arrowEdge
        self.iconSize = iconSize
    }

    private var preferredNSRectEdge: NSRectEdge {
        switch arrowEdge {
        case .leading: return .minX
        case .trailing: return .maxX
        case .top: return .maxY
        case .bottom: return .minY
        }
    }

    public var body: some View {
        Button {
            dismissTask?.cancel()
            isPresented = false
            Self.revealInFinder(path: path)
        } label: {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(isPresented || isHoveringIcon ? Color.primary : Color.secondary)
                .frame(width: max(20, iconSize + 6), height: max(20, iconSize + 6))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show \(path) in Finder")
        .background(
            InfoPopoverAnchor(
                isPresented: $isPresented,
                text: path,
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

    private static func revealInFinder(path: String) {
        let expanded = NSString(string: path).expandingTildeInPath
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: expanded, isDirectory: &isDir) {
            let url = URL(fileURLWithPath: expanded, isDirectory: isDir.boolValue)
            if isDir.boolValue {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            return
        }
        // Walk up to the nearest existing parent directory without creating files silently.
        var parent = URL(fileURLWithPath: expanded).deletingLastPathComponent()
        while parent.path != "/" && !fm.fileExists(atPath: parent.path) {
            parent = parent.deletingLastPathComponent()
        }
        NSWorkspace.shared.open(parent)
    }
}

/// Splits long settings descriptions into a compact inline preview plus a `Learn More…` flag.
public enum SettingsDescriptionFormatter {
    /// Returns a compact preview string and whether full text should be exposed via `Learn More…`.
    public static func preview(for text: String, maxLength: Int = 96) -> (preview: String, isTruncated: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false) }

        if trimmed.contains("\n") {
            let firstLine = trimmed
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? trimmed
            if firstLine.count <= maxLength {
                return (firstLine, true)
            }
            return (truncateSingleLine(firstLine, maxLength: maxLength), true)
        }

        if trimmed.count <= maxLength {
            return (trimmed, false)
        }
        return (truncateSingleLine(trimmed, maxLength: maxLength), true)
    }

    private static func truncateSingleLine(_ line: String, maxLength: Int) -> String {
        let limit = max(maxLength, 35)
        let chars = Array(line)

        // Prefer stopping cleanly at an early sentence boundary (". ", "? ", "! ") inside 35...limit.
        if chars.count > limit {
            let searchUpper = min(limit, chars.count - 1)
            for idx in 34..<searchUpper {
                let ch = chars[idx]
                if (ch == "." || ch == "?" || ch == "!") && chars[idx + 1] == " " {
                    return String(chars[...idx])
                }
            }
        }

        var cut = min(limit, chars.count)
        let windowStart = max(30, cut - 22)
        if cut < chars.count, windowStart < cut {
            for idx in stride(from: cut - 1, through: windowStart, by: -1) {
                if chars[idx].isWhitespace {
                    cut = idx
                    break
                }
            }
        }

        let trailingTrim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:-—"))
        let head = String(chars[..<cut]).trimmingCharacters(in: trailingTrim)
        return head + "…"
    }
}

private func nsRectEdge(for edge: Edge) -> NSRectEdge {
    switch edge {
    case .leading: return .minX
    case .trailing: return .maxX
    case .top: return .maxY
    case .bottom: return .minY
    }
}

/// Inline macOS System Settings description with automatic `Learn More…` AppKit popover when truncated.
public struct SettingsInlineDescription: View {
    public let text: String
    public var maxInlineLength: Int
    public var arrowEdge: Edge

    @State private var isExpanded = false

    public init(text: String, maxInlineLength: Int = 96, arrowEdge: Edge = .bottom) {
        self.text = text
        self.maxInlineLength = maxInlineLength
        self.arrowEdge = arrowEdge
    }

    public var body: some View {
        let result = SettingsDescriptionFormatter.preview(for: text, maxLength: maxInlineLength)
        if !result.preview.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(result.preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if result.isTruncated {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        Text(Bundle.main.localizedString(forKey: "Learn More…", value: "Learn More…", table: nil))
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Learn More")
                    .background(
                        InfoPopoverAnchor(
                            isPresented: $isExpanded,
                            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                            preferredEdge: nsRectEdge(for: arrowEdge)
                        )
                    )
                }
            }
            .onDisappear {
                isExpanded = false
            }
        }
    }
}

/// Click-only circular `?` help button for sheet and page footers matching macOS System Settings.
public struct SettingsHelpButton: View {
    public let text: String
    public var arrowEdge: Edge
    public var iconSize: CGFloat

    @State private var isPresented = false
    @State private var isHoveringIcon = false

    public init(text: String, arrowEdge: Edge = .top, iconSize: CGFloat = 17) {
        self.text = text
        self.arrowEdge = arrowEdge
        self.iconSize = iconSize
    }

    public var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(isPresented || isHoveringIcon ? Color.primary : Color.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Help")
        .background(
            InfoPopoverAnchor(
                isPresented: $isPresented,
                text: text,
                preferredEdge: nsRectEdge(for: arrowEdge)
            )
        )
        .onHover { hovering in
            isHoveringIcon = hovering
        }
        .onDisappear {
            isPresented = false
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
            label.preferredMaxLayoutWidth = 288
            label.translatesAutoresizingMaskIntoConstraints = false

            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
                label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
                label.widthAnchor.constraint(lessThanOrEqualToConstant: 288),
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

/// Plain Apple System Settings trailing status readout (muted by default, orange for attention states).
public struct SettingsStatusText: View {
    public let text: String
    public var isWarning: Bool

    public init(text: String, isWarning: Bool = false) {
        self.text = text
        self.isWarning = isWarning
    }

    public var body: some View {
        Text(text)
            .foregroundStyle(isWarning ? Color.orange : Color.secondary)
    }
}

/// Installed feature row matching Apple System Settings (icon + title/subtitle + toggle + `›` chevron).
public struct SettingsFeatureRow: View {
    public let title: String
    public var subtitle: String?
    public let systemImage: String
    public let tint: Color
    public var needsAttention: Bool
    public var attentionLabel: String
    public var attentionHelp: String
    @Binding public var isEnabled: Bool
    public let onInspect: () -> Void
    @State private var isHovered = false

    public init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        tint: Color,
        needsAttention: Bool = false,
        attentionLabel: String = "Permission Required",
        attentionHelp: String = "Accessibility permission required",
        isEnabled: Binding<Bool>,
        onInspect: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.needsAttention = needsAttention
        self.attentionLabel = attentionLabel
        self.attentionHelp = attentionHelp
        self._isEnabled = isEnabled
        self.onInspect = onInspect
    }

    public var body: some View {
        HStack(spacing: 12) {
            Button(action: onInspect) {
                HStack(spacing: 12) {
                    SettingsIconBadge(systemImage: systemImage, tint: tint, size: 28)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.body)
                            .foregroundStyle(.primary)
                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    if needsAttention {
                        Text(attentionLabel)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .help(attentionHelp)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("Enable \(title)", isOn: $isEnabled)
                .labelsHidden()
                .toggleStyle(.switch)

            Button(action: onInspect) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isHovered ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .offset(x: isHovered ? 1.5 : 0)
                    .frame(width: 14, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Configure \(title)")
            .accessibilityLabel("Configure \(title)")
        }
        .padding(.vertical, 2)
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.14), value: isHovered)
    }
}

/// Uninstalled plugin row displaying an inline description and an `Install` button.
public struct SettingsInstallableFeatureRow: View {
    public let title: String
    public let systemImage: String
    public let tint: Color
    public let summary: String
    public let isInstalling: Bool
    public let onInstall: () -> Void

    public init(
        title: String,
        systemImage: String,
        tint: Color,
        summary: String,
        isInstalling: Bool,
        onInstall: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.summary = summary
        self.isInstalling = isInstalling
        self.onInstall = onInstall
    }

    public var body: some View {
        HStack(spacing: 12) {
            SettingsIconBadge(systemImage: systemImage, tint: tint.opacity(0.65), size: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.secondary)
                if !summary.isEmpty {
                    SettingsInlineDescription(text: summary)
                }
            }

            Spacer()

            if isInstalling {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 58)
            } else {
                Button("Install", action: onInstall)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Section header pairing a concise title with an optional inline description.
public struct SettingsSectionHeader: View {
    public let title: String
    public var infoText: String?

    public init(title: String, infoText: String? = nil) {
        self.title = title
        self.infoText = infoText
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let infoText, !infoText.isEmpty {
                SettingsInlineDescription(text: infoText)
            }
        }
        .textCase(nil)
    }
}

/// Presentation style for `SettingsSheetContainer` (`page` fills a `NavigationStack`; `sheet` is a fixed modal).
public enum SettingsPresentationMode: Sendable {
    case page
    case sheet
}

/// Native macOS settings container supporting both `NavigationStack` drill-down pages and modal `.sheet` popups.
public struct SettingsSheetContainer<Content: View>: View {
    public let title: String
    public let subtitle: String
    public let systemImage: String
    public let tint: Color
    public let helpText: String
    @Binding public var isEnabled: Bool
    public var presentationMode: SettingsPresentationMode
    public var onResetDefaults: (() -> Void)?
    public var onUninstall: (() -> Void)?
    public let onDone: () -> Void
    @ViewBuilder public let content: () -> Content

    public init(
        title: String,
        subtitle: String,
        systemImage: String,
        tint: Color,
        helpText: String,
        isEnabled: Binding<Bool>,
        presentationMode: SettingsPresentationMode = .page,
        onResetDefaults: (() -> Void)? = nil,
        onUninstall: (() -> Void)? = nil,
        onDone: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.helpText = helpText
        self._isEnabled = isEnabled
        self.presentationMode = presentationMode
        self.onResetDefaults = onResetDefaults
        self.onUninstall = onUninstall
        self.onDone = onDone
        self.content = content
    }

    public var body: some View {
        let base = VStack(spacing: 0) {
            Form {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        SettingsIconBadge(systemImage: systemImage, tint: tint, size: 34)

                        VStack(alignment: .leading, spacing: 3) {
                            let stateLabel = Bundle.main.localizedString(
                                forKey: isEnabled ? "On" : "Off",
                                value: isEnabled ? "On" : "Off",
                                table: nil
                            )
                            Text("\(title): \(stateLabel)")
                                .font(.headline)
                                .contentTransition(.numericText())
                                .animation(.snappy(duration: 0.18), value: isEnabled)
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
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])

            Divider()

            HStack(spacing: 10) {
                SettingsHelpButton(
                    text: helpText,
                    arrowEdge: .top,
                    iconSize: 17
                )

                if let onResetDefaults {
                    Button(
                        Bundle.main.localizedString(forKey: "Reset Defaults", value: "Reset Defaults", table: nil),
                        action: onResetDefaults
                    )
                    .controlSize(.small)
                }

                if let onUninstall {
                    Button(
                        Bundle.main.localizedString(forKey: "Uninstall", value: "Uninstall", table: nil),
                        role: .destructive,
                        action: onUninstall
                    )
                    .controlSize(.small)
                    .foregroundStyle(.red)
                }

                Spacer()

                if presentationMode == .sheet {
                    Button(
                        Bundle.main.localizedString(forKey: "Done", value: "Done", table: nil),
                        action: onDone
                    )
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(SettingsCanvasBackground())

        if presentationMode == .sheet {
            base.frame(width: 520, height: 560)
        } else {
            base.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Two-row grouped card mirroring System Settings' "Local hostname / description + Edit…" pattern.
public struct SettingsCompactDetailRows: View {
    public let title: String
    public let value: String
    public let caption: String
    public var secondaryButtonTitle: String?
    public var onSecondaryAction: (() -> Void)?
    public var primaryButtonTitle: String?
    public var onPrimaryAction: (() -> Void)?

    public init(
        title: String,
        value: String,
        caption: String,
        secondaryButtonTitle: String? = nil,
        onSecondaryAction: (() -> Void)? = nil,
        primaryButtonTitle: String? = nil,
        onPrimaryAction: (() -> Void)? = nil
    ) {
        self.title = title
        self.value = value
        self.caption = caption
        self.secondaryButtonTitle = secondaryButtonTitle
        self.onSecondaryAction = onSecondaryAction
        self.primaryButtonTitle = primaryButtonTitle
        self.onPrimaryAction = onPrimaryAction
    }

    public var body: some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .contextMenu {
                    let isTH = Locale.preferredLanguages.first?.lowercased().hasPrefix("th") == true
                    Button(isTH ? "คัดลอก" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                }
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

/// Focus-stable `TextField` that keeps typing state local, debounces disk/model commits,
/// flushes immediately on Return or blur, and ignores external refreshes while focused.
public struct SettingsCommitTextField: View {
    public let placeholder: String
    public let value: String
    public var debounceNanoseconds: UInt64
    public var isMonospaced: Bool
    public let onCommit: (String) -> Void

    @State private var draft: String
    @State private var lastCommittedValue: String?
    @State private var debounceTask: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    /// Creates a focus-stable text field bound to an external string value and commit handler.
    public init(
        _ placeholder: String,
        value: String,
        debounceNanoseconds: UInt64 = 350_000_000,
        isMonospaced: Bool = false,
        onCommit: @escaping (String) -> Void
    ) {
        self.placeholder = placeholder
        self.value = value
        self.debounceNanoseconds = debounceNanoseconds
        self.isMonospaced = isMonospaced
        self.onCommit = onCommit
        self._draft = State(initialValue: value)
    }

    public var body: some View {
        TextField("", text: $draft, prompt: Text(placeholder))
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .textFieldStyle(.roundedBorder)
            .font(isMonospaced ? .system(.callout, design: .monospaced) : .body)
            .focused($isFocused)
            .onSubmit {
                flushCommit()
            }
            .onChange(of: draft) { _, next in
                guard isFocused, next != value else { return }
                debounceTask?.cancel()
                let delay = debounceNanoseconds
                debounceTask = Task { @MainActor in
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: delay)
                    }
                    guard !Task.isCancelled else { return }
                    let committed = draft
                    if committed != value {
                        lastCommittedValue = committed
                        onCommit(committed)
                    }
                }
            }
            .onChange(of: isFocused) { _, focused in
                if !focused {
                    flushCommit()
                }
            }
            .onChange(of: value) { _, newValue in
                if newValue == lastCommittedValue {
                    lastCommittedValue = nil
                    return
                }
                // External update (e.g. Finder picker, quick insert, reset, or TOML reload)
                // always replaces the draft even if the field still holds keyboard focus.
                debounceTask?.cancel()
                debounceTask = nil
                lastCommittedValue = nil
                if draft != newValue {
                    draft = newValue
                }
            }
            .onDisappear {
                flushCommit()
            }
    }

    private func flushCommit() {
        debounceTask?.cancel()
        debounceTask = nil
        let committed = draft
        if committed != value {
            lastCommittedValue = committed
            onCommit(committed)
        }
    }
}

/// Single-line borderless AppKit text field restricted to Roman/ASCII keyboard layouts.
///
/// Automatically switches away from non-Roman input sources (e.g. Thai, CJK) while focused so
/// URLs, bundle IDs, and command strings can be edited reliably without layout switching friction.
public struct SettingsRomanTextField: NSViewRepresentable {
    @Binding public var text: String
    public var placeholder: String
    public var onSubmit: () -> Void
    public var onCancel: () -> Void

    public init(
        text: Binding<String>,
        placeholder: String = "",
        onSubmit: @escaping () -> Void = {},
        onCancel: @escaping () -> Void = {}
    ) {
        self._text = text
        self.placeholder = placeholder
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit, onCancel: onCancel)
    }

    public func makeNSView(context: Context) -> FocusRomanTextField {
        let field = FocusRomanTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.isAutomaticTextCompletionEnabled = false
        field.font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.stringValue = text
        if let cell = field.cell as? NSTextFieldCell {
            cell.isScrollable = true
            cell.wraps = false
            cell.allowedInputSourceLocales = [NSAllRomanInputSourcesLocaleIdentifier]
        }
        field.delegate = context.coordinator
        field.onFirstWindowAttach = { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            if let editor = field.currentEditor() {
                editor.selectedRange = NSRange(location: 0, length: field.stringValue.utf16.count)
            }
        }
        return field
    }

    public func updateNSView(_ nsView: FocusRomanTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onCancel = onCancel
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
    }

    public final class FocusRomanTextField: NSTextField {
        var onFirstWindowAttach: (() -> Void)?
        private var didRequestFocus = false

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !didRequestFocus else { return }
            didRequestFocus = true
            DispatchQueue.main.async { [weak self] in
                self?.onFirstWindowAttach?()
            }
        }
    }

    public final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void
        var onCancel: () -> Void
        private var didFinishWithAction = false

        init(text: Binding<String>, onSubmit: @escaping () -> Void, onCancel: @escaping () -> Void) {
            self.text = text
            self.onSubmit = onSubmit
            self.onCancel = onCancel
        }

        public func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        public func controlTextDidEndEditing(_ obj: Notification) {
            guard !didFinishWithAction else {
                didFinishWithAction = false
                return
            }
            if let field = obj.object as? NSTextField {
                text.wrappedValue = field.stringValue
            }
            onSubmit()
        }

        public func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                didFinishWithAction = true
                text.wrappedValue = control.stringValue
                onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                didFinishWithAction = true
                onCancel()
                return true
            }
            return false
        }
    }
}

private struct EditableListDropDelegate: DropDelegate {
    let targetIndex: Int
    @Binding var draggingIndex: Int?
    @Binding var dropTargetIndex: Int?
    let onMove: (Int, Int) -> Void

    func dropEntered(info: DropInfo) {
        if draggingIndex != nil && draggingIndex != targetIndex {
            dropTargetIndex = targetIndex
        }
    }

    func dropExited(info: DropInfo) {
        if dropTargetIndex == targetIndex {
            dropTargetIndex = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            draggingIndex = nil
            dropTargetIndex = nil
        }
        guard let from = draggingIndex, from != targetIndex else {
            return false
        }
        onMove(from, targetIndex)
        return true
    }
}

/// Bordered editable list box with inline double-click edit, `Edit`/`Copy`/`Move`/`Delete` context menu,
/// optional drag-to-reorder, optional ASCII-only Roman input, and a bottom `+ | −` action bar.
public struct SettingsEditableListBox: View {
    public let items: [String]
    public let emptyPlaceholder: String
    public let iconName: String
    public let addPrompt: String
    public var extraButtonTitle: String?
    public var asciiOnly: Bool
    public let onAdd: (String) -> Void
    public var onExtraAction: (() -> Void)?
    public var onEdit: ((String, String) -> Void)?
    public var onMove: ((Int, Int) -> Void)?
    public let onRemove: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var selection: String?
    @State private var isAdding = false
    @State private var draft = ""
    @State private var editingIndex: Int?
    @State private var editingOriginal = ""
    @State private var editingDraft = ""
    @State private var draggingIndex: Int?
    @State private var dropTargetIndex: Int?
    @FocusState private var focusedEditIndex: Int?
    @FocusState private var isAddFieldFocused: Bool

    private var isTH: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("th") == true
    }

    public init(
        items: [String],
        emptyPlaceholder: String,
        iconName: String,
        addPrompt: String,
        extraButtonTitle: String? = nil,
        asciiOnly: Bool = false,
        onAdd: @escaping (String) -> Void,
        onExtraAction: (() -> Void)? = nil,
        onEdit: ((String, String) -> Void)? = nil,
        onMove: ((Int, Int) -> Void)? = nil,
        onRemove: @escaping (String) -> Void
    ) {
        self.items = items
        self.emptyPlaceholder = emptyPlaceholder
        self.iconName = iconName
        self.addPrompt = addPrompt
        self.extraButtonTitle = extraButtonTitle
        self.asciiOnly = asciiOnly
        self.onAdd = onAdd
        self.onExtraAction = onExtraAction
        self.onEdit = onEdit
        self.onMove = onMove
        self.onRemove = onRemove
    }

    public var body: some View {
        VStack(spacing: 0) {
            if items.isEmpty && !isAdding {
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
                        ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                            let isEditing = (editingIndex == idx)
                            let isSelected = (selection == item)
                            if isEditing {
                                HStack(spacing: 8) {
                                    Image(systemName: iconName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 14)
                                    if asciiOnly {
                                        SettingsRomanTextField(
                                            text: $editingDraft,
                                            placeholder: addPrompt,
                                            onSubmit: commitEdit,
                                            onCancel: cancelEdit
                                        )
                                    } else {
                                        TextField("", text: $editingDraft)
                                            .labelsHidden()
                                            .textFieldStyle(.plain)
                                            .font(.system(.callout, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .focused($focusedEditIndex, equals: idx)
                                            .onSubmit(commitEdit)
                                            .onExitCommand(perform: cancelEdit)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    ConcentricRectangle(corners: .concentric(minimum: .fixed(4)), isUniform: true)
                                        .fill(Color(nsColor: .textBackgroundColor))
                                )
                                .overlay(
                                    ConcentricRectangle(corners: .concentric(minimum: .fixed(4)), isUniform: true)
                                        .stroke(Color.accentColor, lineWidth: 1.5)
                                )
                            } else {
                                listItemRow(index: idx, item: item, isSelected: isSelected)
                            }

                            if !isEditing && !isSelected && (idx < items.count - 1 || isAdding) {
                                Divider()
                                    .opacity(0.45)
                                    .padding(.leading, 32)
                            }
                        }

                        if isAdding {
                            HStack(spacing: 8) {
                                Image(systemName: iconName)
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 14)
                                if asciiOnly {
                                    SettingsRomanTextField(
                                        text: $draft,
                                        placeholder: addPrompt,
                                        onSubmit: commitAdd,
                                        onCancel: cancelAdd
                                    )
                                } else {
                                    TextField("", text: $draft, prompt: Text(addPrompt))
                                        .labelsHidden()
                                        .textFieldStyle(.plain)
                                        .font(.system(.callout, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .focused($isAddFieldFocused)
                                        .onSubmit(commitAdd)
                                        .onExitCommand(perform: cancelAdd)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                ConcentricRectangle(corners: .concentric(minimum: .fixed(4)), isUniform: true)
                                    .fill(Color(nsColor: .textBackgroundColor))
                            )
                            .overlay(
                                ConcentricRectangle(corners: .concentric(minimum: .fixed(4)), isUniform: true)
                                    .stroke(Color.accentColor, lineWidth: 1.5)
                            )
                        }
                    }
                }
                .frame(height: 108)
            }

            Divider()

            HStack(spacing: 0) {
                Button {
                    startAdding()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add item")

                Divider()
                    .frame(height: 14)

                Button {
                    if let selected = selection {
                        cancelEdit()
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
                .opacity(selection == nil ? 0.35 : 1)
                .help("Remove selected item")

                Spacer()

                if isAdding {
                    HStack(spacing: 6) {
                        Button(Bundle.main.localizedString(forKey: "Cancel", value: "Cancel", table: nil), action: cancelAdd)
                            .controlSize(.mini)
                        Button(Bundle.main.localizedString(forKey: "Add", value: "Add", table: nil), action: commitAdd)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.trailing, 6)
                } else if let extraButtonTitle, let onExtraAction {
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
                .stroke(Color.primary.opacity(reduceTransparency ? 0.22 : 0.10), lineWidth: 1)
        )
        .onChange(of: focusedEditIndex) { _, newFocus in
            if editingIndex != nil && newFocus == nil {
                commitEdit()
            }
        }
        .onChange(of: items) { _, updated in
            if let current = selection, !updated.contains(current) {
                selection = nil
            }
            if let idx = editingIndex {
                if !updated.indices.contains(idx) || updated[idx] != editingOriginal {
                    cancelEdit()
                }
            }
        }
    }

    @ViewBuilder
    private func listItemRow(index idx: Int, item: String, isSelected: Bool) -> some View {
        let canReorder = (onMove != nil && editingIndex == nil && !isAdding && items.count > 1)
        let rowView = HStack(spacing: 8) {
            Image(systemName: iconName)
                .font(.caption)
                .foregroundStyle(isSelected ? .white : .secondary)
                .frame(width: 14)
            Text(item)
                .font(.system(.callout, design: .monospaced).weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .white : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor : Color.clear)
        .overlay(alignment: .top) {
            if dropTargetIndex == idx, let from = draggingIndex, from > idx {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
            }
        }
        .overlay(alignment: .bottom) {
            if dropTargetIndex == idx, let from = draggingIndex, from < idx {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
            }
        }
        .opacity(draggingIndex == idx ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                startEditing(index: idx, item: item)
            } else {
                if editingIndex != nil {
                    commitEdit()
                }
                selection = item
            }
        }
        .contextMenu {
            Button(isTH ? "แก้ไข" : "Edit") {
                startEditing(index: idx, item: item)
            }
            Button(isTH ? "คัดลอก" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item, forType: .string)
            }
            if let onMove {
                Divider()
                Button(isTH ? "เลื่อนขึ้น" : "Move Up") {
                    onMove(idx, idx - 1)
                }
                .disabled(idx == 0)
                Button(isTH ? "เลื่อนลง" : "Move Down") {
                    onMove(idx, idx + 1)
                }
                .disabled(idx >= items.count - 1)
            }
            Divider()
            Button(isTH ? "ลบ" : "Delete", role: .destructive) {
                cancelEdit()
                onRemove(item)
                if selection == item {
                    selection = nil
                }
            }
        }
        .accessibilityAction(named: Text(isTH ? "แก้ไข" : "Edit")) {
            startEditing(index: idx, item: item)
        }
        .accessibilityAction(named: Text(isTH ? "คัดลอก" : "Copy")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item, forType: .string)
        }
        .accessibilityAction(named: Text(isTH ? "ลบ" : "Delete")) {
            cancelEdit()
            onRemove(item)
            if selection == item {
                selection = nil
            }
        }

        if canReorder, let onMove {
            rowView
                .onDrag {
                    draggingIndex = idx
                    return NSItemProvider(object: String(idx) as NSString)
                }
                .onDrop(
                    of: [UTType.text],
                    delegate: EditableListDropDelegate(
                        targetIndex: idx,
                        draggingIndex: $draggingIndex,
                        dropTargetIndex: $dropTargetIndex,
                        onMove: onMove
                    )
                )
        } else {
            rowView
        }
    }

    /// Starts inline adding at the bottom of the list box, committing any active edit first.
    private func startAdding() {
        if editingIndex != nil {
            commitEdit()
        }
        draft = ""
        isAdding = true
        if !asciiOnly {
            Task { @MainActor in
                isAddFieldFocused = true
            }
        }
    }

    /// Cancels inline adding without mutating the list.
    private func cancelAdd() {
        isAdding = false
        draft = ""
        isAddFieldFocused = false
    }

    /// Begins inline editing for the row at `index`, committing any other active edit first.
    private func startEditing(index: Int, item: String) {
        if isAdding {
            cancelAdd()
        }
        if editingIndex != nil && editingIndex != index {
            commitEdit()
        }
        selection = item
        editingIndex = index
        editingOriginal = item
        editingDraft = item
        if !asciiOnly {
            Task { @MainActor in
                focusedEditIndex = index
            }
        }
    }

    /// Cancels the active inline edit without invoking `onEdit`.
    private func cancelEdit() {
        editingIndex = nil
        editingOriginal = ""
        editingDraft = ""
        focusedEditIndex = nil
    }

    /// Commits the trimmed inline edit value via `onEdit` (or `onRemove` + `onAdd` fallback).
    private func commitEdit() {
        guard editingIndex != nil else { return }
        let old = editingOriginal
        let trimmed = editingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingIndex = nil
        editingOriginal = ""
        editingDraft = ""
        focusedEditIndex = nil
        guard !trimmed.isEmpty, trimmed != old else { return }
        if let onEdit {
            onEdit(old, trimmed)
        } else {
            onRemove(old)
            onAdd(trimmed)
        }
        selection = trimmed
    }

    private func commitAdd() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAdd(trimmed)
        draft = ""
        isAdding = false
        isAddFieldFocused = false
    }
}

/// Interactive row matching Apple System Settings → Keyboard Shortcuts (`checkbox + title/description + keycap pill`).
public struct ShortcutRecorderRow: View {
    public let title: String
    public var infoText: String?
    @Binding public var binding: HotkeyBindingDTO
    public var onClear: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var isRecording = false
    @State private var isKeycapHovered = false
    @State private var monitor: Any?

    public init(
        title: String,
        infoText: String? = nil,
        binding: Binding<HotkeyBindingDTO>,
        onClear: (() -> Void)? = nil
    ) {
        self.title = title
        self.infoText = infoText
        self._binding = binding
        self.onClear = onClear
    }

    private var hasBinding: Bool {
        binding.modifiers != 0 && !binding.display.isEmpty
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(
                    title,
                    isOn: Binding(
                        get: { hasBinding && binding.enabled },
                        set: { newValue in
                            guard hasBinding else { return }
                            var updated = binding
                            updated.enabled = newValue
                            binding = updated
                        }
                    )
                )
                .toggleStyle(.checkbox)
                .disabled(!hasBinding)

                if let infoText, !infoText.isEmpty {
                    SettingsInlineDescription(text: infoText)
                        .padding(.leading, 22)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if hasBinding && !isRecording, let onClear {
                    Button(action: onClear) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear shortcut")
                    .accessibilityLabel("Clear shortcut for \(title)")
                }

                Button {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                } label: {
                    let pillText = isRecording ? "Type Shortcut…" : (hasBinding ? binding.display : "none")
                    Text(pillText)
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .foregroundStyle(
                            isRecording
                                ? Color.accentColor
                                : (hasBinding ? (binding.enabled ? Color.primary : Color.secondary) : (isKeycapHovered ? Color.secondary : Color.secondary.opacity(0.55)))
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(keycapFill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(keycapStroke, lineWidth: isRecording ? 1.5 : 0.8)
                        )
                        .shadow(
                            color: (!isRecording && hasBinding && colorScheme == .light) ? Color.black.opacity(0.08) : .clear,
                            radius: 0.8,
                            y: 0.6
                        )
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isKeycapHovered = hovering
                }
                .help("Click and press a key combination. Press Esc to cancel.")
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private var keycapFill: Color {
        if isRecording {
            return Color.accentColor.opacity(0.14)
        }
        if hasBinding {
            return colorScheme == .dark ? Color.white.opacity(0.10) : Color(nsColor: .controlBackgroundColor)
        }
        return isKeycapHovered ? Color.primary.opacity(0.05) : Color.clear
    }

    private var keycapStroke: Color {
        if isRecording {
            return Color.accentColor
        }
        if hasBinding {
            return colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.16)
        }
        return isKeycapHovered ? Color.primary.opacity(0.12) : Color.clear
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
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

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        isRecording = false
    }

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

/// Collapsible parent-child shortcut group matching Apple System Settings → Keyboard Shortcuts.
public struct ShortcutDisclosureGroup<Content: View>: View {
    public let title: String
    public var infoText: String?
    public var groupToggle: Binding<Bool>?
    @State private var isExpanded: Bool
    @ViewBuilder public let content: () -> Content

    public init(
        title: String,
        infoText: String? = nil,
        isExpanded: Bool = true,
        groupToggle: Binding<Bool>? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.infoText = infoText
        self._isExpanded = State(initialValue: isExpanded)
        self.groupToggle = groupToggle
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if let groupToggle {
                        Toggle("", isOn: groupToggle)
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                    }

                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Text(title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }

                if let infoText, !infoText.isEmpty {
                    SettingsInlineDescription(text: infoText)
                        .padding(.leading, groupToggle != nil ? 42 : 20)
                }
            }
            .padding(.vertical, 3)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .padding(.leading, 22)
                .padding(.top, 6)
                .padding(.bottom, 2)
                .transition(.opacity)
            }
        }
    }
}

/// Numeric integer field that stays blank when empty, showing `defaultValue` as faint placeholder text.
public struct SettingsIntField: View {
    @Binding public var value: Int
    public let defaultValue: Int
    public let range: ClosedRange<Int>
    public let onCommit: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    public init(
        value: Binding<Int>,
        defaultValue: Int,
        range: ClosedRange<Int>,
        onCommit: @escaping () -> Void
    ) {
        self._value = value
        self.defaultValue = defaultValue
        self.range = range
        self.onCommit = onCommit
        self._text = State(
            initialValue: value.wrappedValue == defaultValue ? "" : String(value.wrappedValue)
        )
    }

    public var body: some View {
        TextField("", text: $text, prompt: Text(String(defaultValue)))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 80)
            .focused($isFocused)
            .onChange(of: text) { _, newText in
                let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if value != defaultValue {
                        value = defaultValue
                    }
                } else if let parsed = Int(trimmed) {
                    let clamped = min(range.upperBound, max(range.lowerBound, parsed))
                    if value != clamped {
                        value = clamped
                    }
                }
            }
            .onChange(of: value) { _, newValue in
                guard !isFocused else { return }
                syncTextFromValue(newValue)
            }
            .onChange(of: isFocused) { _, focused in
                if !focused {
                    finalizeEditing()
                }
            }
            .onSubmit {
                finalizeEditing()
                onCommit()
            }
    }

    private func finalizeEditing() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if value != defaultValue {
                value = defaultValue
            }
            if !text.isEmpty {
                text = ""
            }
        } else if let parsed = Int(trimmed) {
            let clamped = min(range.upperBound, max(range.lowerBound, parsed))
            if value != clamped {
                value = clamped
            }
            text = String(clamped)
        } else {
            syncTextFromValue(value)
        }
    }

    private func syncTextFromValue(_ newValue: Int) {
        text = (newValue == defaultValue) ? "" : String(newValue)
    }
}

/// Numeric decimal field that stays blank when empty, showing `defaultValue` as faint placeholder text.
public struct SettingsDoubleField: View {
    @Binding public var value: Double
    public let defaultValue: Double
    public var minimum: Double
    public let onCommit: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    private static let formatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    public init(
        value: Binding<Double>,
        defaultValue: Double,
        minimum: Double = 0,
        onCommit: @escaping () -> Void
    ) {
        self._value = value
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.onCommit = onCommit
        if abs(value.wrappedValue - defaultValue) < 1e-9 {
            self._text = State(initialValue: "")
        } else {
            self._text = State(initialValue: Self.format(value.wrappedValue))
        }
    }

    public var body: some View {
        TextField("", text: $text, prompt: Text(Self.format(defaultValue)))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 80)
            .focused($isFocused)
            .onChange(of: text) { _, newText in
                let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if abs(value - defaultValue) >= 1e-9 {
                        value = defaultValue
                    }
                } else if let parsed = Self.parse(trimmed) {
                    let clamped = max(minimum, parsed)
                    if abs(value - clamped) >= 1e-9 {
                        value = clamped
                    }
                }
            }
            .onChange(of: value) { _, newValue in
                guard !isFocused else { return }
                syncTextFromValue(newValue)
            }
            .onChange(of: isFocused) { _, focused in
                if !focused {
                    finalizeEditing()
                }
            }
            .onSubmit {
                finalizeEditing()
                onCommit()
            }
    }

    private func finalizeEditing() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if abs(value - defaultValue) >= 1e-9 {
                value = defaultValue
            }
            if !text.isEmpty {
                text = ""
            }
        } else if let parsed = Self.parse(trimmed) {
            let clamped = max(minimum, parsed)
            if abs(value - clamped) >= 1e-9 {
                value = clamped
            }
            text = Self.format(clamped)
        } else {
            syncTextFromValue(value)
        }
    }

    private func syncTextFromValue(_ newValue: Double) {
        text = abs(newValue - defaultValue) < 1e-9 ? "" : Self.format(newValue)
    }

    private static func format(_ value: Double) -> String {
        formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    private static func parse(_ raw: String) -> Double? {
        if let direct = Double(raw) {
            return direct
        }
        return formatter.number(from: raw)?.doubleValue
    }
}

/// Aligns form label columns dynamically across languages using hidden sibling measurements.
public struct SettingsColumnLabel: View {
    private let text: Text
    private let column: [Text]

    /// Creates a label sized to match the widest entry in `column` without hardcoding widths.
    public init(_ text: Text, column: [Text]) {
        self.text = text
        self.column = column
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            ForEach(column.indices, id: \.self) { index in
                column[index]
                    .hidden()
                    .accessibilityHidden(true)
            }
            text
        }
    }
}
