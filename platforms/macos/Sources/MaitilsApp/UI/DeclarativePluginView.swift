import MaitilsBridge
import SwiftUI

/// Single generic Apple System Settings renderer for ALL pure-Rust declarative UI plugins.
///
/// Zero per-plugin Swift UI views are required: every plugin returns a `PluginUiPageDTO`
/// from Rust, and user interactions flow back as `PluginUiEventDTO` returning `PluginHostEffectDTO`.
struct DeclarativePluginView: View {
    let plugin: NativeHostedPlugin
    let onUninstall: () -> Void

    private let observableState: PluginStateProxy

    init(plugin: NativeHostedPlugin, onUninstall: @escaping () -> Void) {
        self.plugin = plugin
        self.onUninstall = onUninstall
        self.observableState = plugin.stateProxy
    }

    var body: some View {
        let _ = observableState.revision
        switch plugin.renderPage() {
        case .success(let page):
            SettingsSheetContainer(
                title: page.title,
                subtitle: page.subtitle,
                systemImage: page.systemImage,
                tint: settingsTintColor(for: page.tint),
                helpText: page.helpText,
                isEnabled: Binding(
                    get: { page.enabled },
                    set: { plugin.dispatch(.setEnabled($0)) }
                ),
                onResetDefaults: { plugin.dispatch(.resetDefaults) },
                onUninstall: onUninstall,
                onDone: {}
            ) {
                ForEach(Array(page.sections.enumerated()), id: \.offset) { _, section in
                    sectionView(section)
                }

                Section {
                    Button {
                        plugin.openShortcuts()
                    } label: {
                        HStack(spacing: 10) {
                            Text(L10n.tr("Shortcuts"))
                                .foregroundStyle(.primary)
                            Spacer()
                            if let shortcutSummary = plugin.toggleBindingSummary() {
                                Text(shortcutSummary)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        case .failure(let error):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(.orange)
                Text("Could not render plugin UI")
                    .font(.headline)
                Text(error.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Uninstall", role: .destructive, action: onUninstall)
                    .controlSize(.small)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsCanvasBackground())
        }
    }

    @ViewBuilder
    private func sectionView(_ section: PluginUiSectionDTO) -> some View {
        let info = section.infoText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasInfo = info.map { !$0.isEmpty } ?? false
        if let title = section.title, hasInfo, let info {
            Section {
                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                    rowView(row)
                }
            } header: {
                Text(title).textCase(nil)
            } footer: {
                SettingsInlineDescription(text: info)
            }
        } else if let title = section.title {
            Section {
                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                    rowView(row)
                }
            } header: {
                Text(title).textCase(nil)
            }
        } else if hasInfo, let info {
            Section {
                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                    rowView(row)
                }
            } footer: {
                SettingsInlineDescription(text: info)
            }
        } else {
            Section {
                ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                    rowView(row)
                }
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: PluginUiRowDTO) -> some View {
        switch row {
        case .status(let label, let value, let isWarning, let monospace):
            LabeledContent(label) {
                if monospace {
                    Text(value)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(isWarning ? Color.orange : Color.secondary)
                        .contextMenu {
                            Button(L10n.tr("Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(value, forType: .string)
                            }
                        }
                } else {
                    SettingsStatusText(text: value, isWarning: isWarning)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contextMenu {
                            Button(L10n.tr("Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(value, forType: .string)
                            }
                        }
                }
            }

        case .statusWithActions(let label, let value, let isWarning, let actions):
            LabeledContent(label) {
                HStack(spacing: 6) {
                    SettingsStatusText(text: value, isWarning: isWarning)
                        .contextMenu {
                            Button(L10n.tr("Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(value, forType: .string)
                            }
                        }
                    ForEach(actions) { action in
                        Button(action.label) {
                            plugin.dispatch(.triggerAction(id: action.id))
                        }
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(action.disabled)
                    }
                }
            }

        case .toggle(let id, let label, let value, let infoText, let pathPreview):
            let binding = Binding(
                get: { value },
                set: { plugin.dispatch(.setBool(id: id, value: $0)) }
            )
            let hasInfo = infoText.map { !$0.isEmpty } ?? false
            let hasPath = pathPreview.map { !$0.isEmpty } ?? false
            if hasInfo || hasPath {
                Toggle(isOn: binding) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(label)
                            if let pathPreview, !pathPreview.isEmpty {
                                HoverPathButton(path: pathPreview)
                            }
                        }
                        if let infoText, !infoText.isEmpty {
                            SettingsInlineDescription(text: infoText)
                        }
                    }
                }
            } else {
                Toggle(label, isOn: binding)
            }

        case .textField(let id, let label, let value, let placeholder, let actionID, let actionLabel):
            DeclarativeTextFieldRow(
                label: label,
                value: value,
                placeholder: placeholder,
                actionLabel: actionLabel,
                onCommit: { plugin.dispatch(.setString(id: id, value: $0)) },
                onAction: actionID.map { act in { plugin.dispatch(.triggerAction(id: act)) } }
            )

        case .intField(let id, let label, let value, let defaultValue, let minVal, let maxVal):
            LabeledContent(label) {
                DeclarativeIntFieldRow(
                    value: value,
                    defaultValue: defaultValue,
                    range: minVal...maxVal,
                    onCommit: { plugin.dispatch(.setInt(id: id, value: $0)) }
                )
            }

        case .doubleField(let id, let label, let value, let defaultValue, let minVal):
            LabeledContent(label) {
                DeclarativeDoubleFieldRow(
                    value: value,
                    defaultValue: defaultValue,
                    minimum: minVal,
                    onCommit: { plugin.dispatch(.setDouble(id: id, value: $0)) }
                )
            }

        case .picker(let id, let label, let value, let segmented, let options):
            let selectionBinding = Binding(
                get: { value },
                set: { plugin.dispatch(.setString(id: id, value: $0)) }
            )
            if segmented {
                Picker(label, selection: selectionBinding) {
                    ForEach(options) { option in
                        if let symbol = option.systemImage, !symbol.isEmpty {
                            Image(systemName: symbol)
                                .help(option.label)
                                .accessibilityLabel(option.label)
                                .tag(option.value)
                        } else {
                            Text(option.label).tag(option.value)
                        }
                    }
                }
                .pickerStyle(.segmented)
            } else {
                Picker(label, selection: selectionBinding) {
                    ForEach(options) { option in
                        Text(option.label).tag(option.value)
                    }
                }
            }

        case .editableList(let id, let emptyPlaceholder, let icon, let addPrompt, let extraID, let extraLabel, let asciiOnly, let items):
            SettingsEditableListBox(
                items: items,
                emptyPlaceholder: emptyPlaceholder,
                iconName: icon,
                addPrompt: addPrompt,
                extraButtonTitle: extraLabel,
                asciiOnly: asciiOnly,
                onAdd: { plugin.dispatch(.addListItem(id: id, value: $0)) },
                onExtraAction: extraID.map { act in { plugin.dispatch(.triggerAction(id: act)) } },
                onEdit: { old, new in plugin.dispatch(.editListItem(id: id, oldValue: old, newValue: new)) },
                onMove: { from, to in plugin.dispatch(.moveListItem(id: id, fromIndex: from, toIndex: to)) },
                onRemove: { plugin.dispatch(.removeListItem(id: id, value: $0)) }
            )

        case .actionBar(let leading, let trailing):
            HStack(spacing: 8) {
                ForEach(leading) { action in
                    Button(action.label) {
                        plugin.dispatch(.triggerAction(id: action.id))
                    }
                    .disabled(action.disabled)
                }
                Spacer()
                ForEach(trailing) { action in
                    Button(action.label) {
                        plugin.dispatch(.triggerAction(id: action.id))
                    }
                    .disabled(action.disabled)
                }
            }
            .controlSize(.small)

        case .compactDetail(let title, let value, let caption, let secondaryID, let secondaryLabel, let primaryID, let primaryLabel):
            SettingsCompactDetailRows(
                title: title,
                value: value,
                caption: caption,
                secondaryButtonTitle: secondaryLabel,
                onSecondaryAction: secondaryID.map { act in { plugin.dispatch(.triggerAction(id: act)) } },
                primaryButtonTitle: primaryLabel,
                onPrimaryAction: primaryID.map { act in { plugin.dispatch(.triggerAction(id: act)) } }
            )

        case .errorCaption(let text):
            Text(text)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)

        case .unknown(let kind, _):
            Text("Unsupported control (\(kind))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct DeclarativeTextFieldRow: View {
    let label: String
    let value: String
    let placeholder: String
    let actionLabel: String?
    let onCommit: (String) -> Void
    let onAction: (() -> Void)?

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(
        label: String,
        value: String,
        placeholder: String,
        actionLabel: String?,
        onCommit: @escaping (String) -> Void,
        onAction: (() -> Void)?
    ) {
        self.label = label
        self.value = value
        self.placeholder = placeholder
        self.actionLabel = actionLabel
        self.onCommit = onCommit
        self.onAction = onAction
        self._draft = State(initialValue: value)
    }

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                TextField("", text: $draft, prompt: Text(placeholder))
                    .labelsHidden()
                    .font(.system(.callout, design: .monospaced))
                    .focused($isFocused)
                    .onSubmit { onCommit(draft) }
                    .onChange(of: isFocused) { _, focused in
                        if !focused && draft != value {
                            onCommit(draft)
                        }
                    }
                    .onChange(of: value) { _, newValue in
                        if !isFocused && draft != newValue {
                            draft = newValue
                        }
                    }
                if let actionLabel, let onAction {
                    Button(actionLabel) {
                        if draft != value {
                            onCommit(draft)
                        }
                        onAction()
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}

private struct DeclarativeIntFieldRow: View {
    let value: Int
    let defaultValue: Int
    let range: ClosedRange<Int>
    let onCommit: (Int) -> Void

    @State private var current: Int

    init(value: Int, defaultValue: Int, range: ClosedRange<Int>, onCommit: @escaping (Int) -> Void) {
        self.value = value
        self.defaultValue = defaultValue
        self.range = range
        self.onCommit = onCommit
        self._current = State(initialValue: value)
    }

    var body: some View {
        SettingsIntField(value: $current, defaultValue: defaultValue, range: range) {
            onCommit(current)
        }
        .onChange(of: value) { _, newValue in
            if current != newValue {
                current = newValue
            }
        }
        .onChange(of: current) { _, newValue in
            if newValue != value {
                onCommit(newValue)
            }
        }
    }
}

private struct DeclarativeDoubleFieldRow: View {
    let value: Double
    let defaultValue: Double
    let minimum: Double
    let onCommit: (Double) -> Void

    @State private var current: Double

    init(value: Double, defaultValue: Double, minimum: Double, onCommit: @escaping (Double) -> Void) {
        self.value = value
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.onCommit = onCommit
        self._current = State(initialValue: value)
    }

    var body: some View {
        SettingsDoubleField(value: $current, defaultValue: defaultValue, minimum: minimum) {
            onCommit(current)
        }
        .onChange(of: value) { _, newValue in
            if abs(current - newValue) >= 1e-9 {
                current = newValue
            }
        }
        .onChange(of: current) { _, newValue in
            if abs(newValue - value) >= 1e-9 {
                onCommit(newValue)
            }
        }
    }
}
