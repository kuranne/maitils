import AppKit
import MaitilsBridge
import SwiftUI

/// Apple Terminal Profiles-inspired master-detail settings UI for `Automation` (`kuranne/automation`).
struct AutomationSettingsView: View {
    private enum RuleSubTab: String, CaseIterable, Identifiable {
        case triggerAndConditions
        case thenActions
        case elseActions

        var id: String { rawValue }
    }

    private static let notifySounds: [String] = [
        "", "Glass", "Ping", "Pop", "Hero", "Basso", "Submarine", "Tink",
    ]

    @Bindable var capability: AutomationCapability
    private let pluginBus = PluginBus.shared
    let openShortcuts: @MainActor () -> Void
    let toggleSummary: @MainActor () -> String?
    let onUninstall: @MainActor () -> Void

    @State private var selectedRuleID: String?
    @State private var hoveredRuleID: String?
    @State private var showingSettings: Bool = false
    @State private var ruleTab: RuleSubTab = .triggerAndConditions
    @State private var showCreateSheet: Bool = false
    @State private var draftRuleName: String = ""
    @State private var draftRuleTrigger: String = AutomationSystemIDs.mediaPlay
    @State private var editingRuleID: String?
    @State private var editingRuleDraft: String = ""
    @FocusState private var focusedRuleEditID: String?

    private var isTH: Bool { AppLocale.effectiveLanguageCode() == "th" }

    private func missingTriggerPluginID(_ trigger: String) -> String? {
        guard !trigger.hasPrefix("system.") else { return nil }
        guard !pluginBus.allTriggers.contains(where: { $0.id == trigger }) else { return nil }
        return pluginBus.ownerPluginID(for: trigger) ?? trigger
    }

    var body: some View {
        let rules = capability.config.rules

        VStack(spacing: 0) {
            headerBar

            Divider()

            HStack(spacing: 12) {
                sidebar(rules: rules)
                    .frame(width: 224)

                detailPane(rules: rules)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            footerBar(ruleCount: rules.count)
        }
        .background(SettingsCanvasBackground())
        .onAppear {
            ensureValidSelection(rules: rules)
        }
        .onChange(of: rules.map(\.id)) { _, _ in
            ensureValidSelection(rules: capability.config.rules)
        }
        .sheet(isPresented: $showCreateSheet) {
            createRuleSheet
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            SettingsIconBadge(systemImage: "gearshape.2", tint: .orange, size: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text("Automation")
                    .font(.headline)
                SettingsStatusText(text: capability.lastActionNote, isWarning: capability.statusIsWarning)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            settingsToolbarButton

            Toggle("Enable Automation", isOn: $capability.isEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var settingsToolbarButton: some View {
        let label = Label(isTH ? "ตั้งค่า" : "Settings", systemImage: showingSettings ? "gearshape.fill" : "gearshape")
        if showingSettings {
            Button {
                NSApp.keyWindow?.makeFirstResponder(nil)
                showingSettings.toggle()
            } label: {
                label
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                NSApp.keyWindow?.makeFirstResponder(nil)
                showingSettings.toggle()
            } label: {
                label
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
    }

    private func sidebar(rules: [AutomationRuleDTO]) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text(isTH ? "กฎ AUTOMATION" : "RULES")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                        .padding(.bottom, 2)

                    if rules.isEmpty {
                        Text(isTH ? "ยังไม่มีกฎ กด + เพื่อสร้าง" : "No rules yet — click + to add")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(rules) { rule in
                            let isSelected = (!showingSettings && selectedRuleID == rule.id)
                            let isHovered = (!isSelected && hoveredRuleID == rule.id)
                            let isRunning = capability.runningRuleIDs.contains(rule.id)
                            let isEditing = (editingRuleID == rule.id)
                            let scheme = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "maitils-dev" : "maitils"
                            let ruleURL = "\(scheme)://kuranne/automation/run/\(rule.id)"

                            if isEditing {
                                HStack(spacing: 8) {
                                    Image(systemName: triggerSymbol(rule.trigger))
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 20)
                                    TextField("", text: $editingRuleDraft)
                                        .labelsHidden()
                                        .textFieldStyle(.plain)
                                        .font(.callout)
                                        .focused($focusedRuleEditID, equals: rule.id)
                                        .onSubmit {
                                            commitRuleRename(ruleID: rule.id)
                                        }
                                        .onExitCommand {
                                            cancelRuleRename()
                                        }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color(nsColor: .textBackgroundColor))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Color.accentColor, lineWidth: 1.5)
                                )
                            } else {
                                HStack(spacing: 8) {
                                    Image(systemName: triggerSymbol(rule.trigger))
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(isSelected ? .white : (rule.enabled ? Color.orange : .secondary))
                                        .frame(width: 20)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(rule.name)
                                            .font(.callout.weight(isSelected ? .bold : (rule.enabled ? .regular : .light)))
                                            .foregroundStyle(isSelected ? .white : (rule.enabled ? .primary : .secondary))
                                            .lineLimit(1)
                                        Text(triggerLabel(rule.trigger))
                                            .font(.caption2)
                                            .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 2)

                                    if isRunning {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(isSelected ? .white : .orange)
                                    } else if !rule.enabled {
                                        Image(systemName: "pause.circle")
                                            .font(.system(size: 11))
                                            .foregroundStyle(isSelected ? Color.white.opacity(0.8) : .secondary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? Color.accentColor : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                                        startRuleRename(rule)
                                    } else {
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                        showingSettings = false
                                        selectedRuleID = rule.id
                                    }
                                }
                                .onHover { hovering in
                                    if hovering {
                                        hoveredRuleID = rule.id
                                    } else if hoveredRuleID == rule.id {
                                        hoveredRuleID = nil
                                    }
                                }
                                .contextMenu {
                                    Button(isTH ? "แก้ไข" : "Edit") {
                                        startRuleRename(rule)
                                    }
                                    if isRunning {
                                        Button(isTH ? "หยุด" : "Stop") {
                                            capability.stopRule(id: rule.id)
                                        }
                                    } else {
                                        Button(isTH ? "รัน" : "Run") {
                                            capability.testRule(id: rule.id)
                                        }
                                    }
                                    Button(isTH ? "ทำซ้ำ" : "Duplicate") {
                                        if let copyID = capability.duplicateRule(id: rule.id) {
                                            showingSettings = false
                                            selectedRuleID = copyID
                                        }
                                    }
                                    Button(isTH ? "คัดลอก URL" : "Copy URL") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(ruleURL, forType: .string)
                                    }
                                    Divider()
                                    Button(isTH ? "ลบ" : "Delete", role: .destructive) {
                                        capability.deleteRule(id: rule.id)
                                        if selectedRuleID == rule.id {
                                            selectedRuleID = nil
                                            ensureValidSelection(rules: capability.config.rules)
                                        }
                                    }
                                }
                                .accessibilityAction(named: Text(isTH ? "แก้ไข" : "Edit")) {
                                    startRuleRename(rule)
                                }
                                .accessibilityAction(named: Text(isTH ? "ลบ" : "Delete")) {
                                    capability.deleteRule(id: rule.id)
                                    if selectedRuleID == rule.id {
                                        selectedRuleID = nil
                                        ensureValidSelection(rules: capability.config.rules)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(6)
            }
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])

            Divider()

            HStack(spacing: 2) {
                Button {
                    draftRuleName = ""
                    draftRuleTrigger = AutomationSystemIDs.mediaPlay
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isTH ? "เพิ่มกฎใหม่" : "Add rule")

                Button {
                    if let id = selectedRuleID {
                        capability.deleteRule(id: id)
                        selectedRuleID = nil
                        ensureValidSelection(rules: capability.config.rules)
                    }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(selectedRuleID == nil)
                .opacity(selectedRuleID == nil ? 0.35 : 1)
                .help(isTH ? "ลบกฎที่เลือก" : "Delete selected rule")

                Menu {
                    if let id = selectedRuleID {
                        Button(isTH ? "ทำซ้ำกฎนี้" : "Duplicate Rule") {
                            if let copyID = capability.duplicateRule(id: id) {
                                showingSettings = false
                                selectedRuleID = copyID
                            }
                        }
                        Divider()
                    }
                    Button(isTH ? "เปิดไฟล์ automation.toml" : "Open automation.toml") {
                        capability.openConfigFile()
                    }
                    Button(isTH ? "แสดงใน Finder" : "Reveal in Finder") {
                        capability.revealConfigInFinder()
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12))
                        .frame(width: 24, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer(minLength: 4)

                if let id = selectedRuleID {
                    if capability.runningRuleIDs.contains(id) {
                        Button(isTH ? "หยุด" : "Stop") {
                            capability.stopRule(id: id)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    } else {
                        Button(isTH ? "รัน" : "Run") {
                            capability.testRule(id: id)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
        .settingsPaneCard()
        .onChange(of: focusedRuleEditID) { _, newFocus in
            if let editingID = editingRuleID, newFocus == nil {
                commitRuleRename(ruleID: editingID)
            }
        }
        .onChange(of: rules.map(\.id)) { _, ids in
            if let editingID = editingRuleID, !ids.contains(editingID) {
                cancelRuleRename()
            }
        }
    }

    private func startRuleRename(_ rule: AutomationRuleDTO) {
        showingSettings = false
        selectedRuleID = rule.id
        editingRuleID = rule.id
        editingRuleDraft = rule.name
        Task { @MainActor in
            focusedRuleEditID = rule.id
        }
    }

    private func cancelRuleRename() {
        editingRuleID = nil
        editingRuleDraft = ""
        focusedRuleEditID = nil
    }

    private func commitRuleRename(ruleID: String) {
        guard editingRuleID == ruleID else { return }
        let trimmed = editingRuleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingRuleID = nil
        editingRuleDraft = ""
        focusedRuleEditID = nil
        guard !trimmed.isEmpty else { return }
        capability.updateRule(id: ruleID) { $0.name = trimmed }
    }

    @ViewBuilder
    private func detailPane(rules: [AutomationRuleDTO]) -> some View {
        Group {
            if showingSettings {
                settingsDetailView
            } else if let id = selectedRuleID, let rule = rules.first(where: { $0.id == id }) {
                ruleDetailView(rule: rule)
                    .id(rule.id)
            } else {
                ContentUnavailableView(
                    isTH ? "ยังไม่ได้เลือกกฎ" : "No Rule Selected",
                    systemImage: "gearshape.2",
                    description: Text(
                        isTH
                            ? "กด + เพื่อสร้างกฎ WHEN / IF / THEN-ELSE ตัวแรกของคุณ"
                            : "Click + in the sidebar to create a WHEN / IF / THEN-ELSE automation rule."
                    )
                )
            }
        }
        .settingsPaneCard()
    }

    private var settingsDetailView: some View {
        Form {
            Section {
                LabeledContent(isTH ? "Cooldown ต่อกฎ (ms)" : "Per-Rule Cooldown (ms)") {
                    SettingsIntField(
                        value: Binding(
                            get: { capability.config.cooldownMs },
                            set: { capability.updateSettings(cooldownMs: $0) }
                        ),
                        defaultValue: 400,
                        range: 0...10_000,
                        onCommit: {}
                    )
                    .frame(width: 90)
                }

                LabeledContent(isTH ? "จำนวนขั้นสูงสุดกัน Loop" : "Max Loop Depth") {
                    SettingsIntField(
                        value: Binding(
                            get: { capability.config.maxLoopDepth },
                            set: { capability.updateSettings(maxLoopDepth: $0) }
                        ),
                        defaultValue: 2,
                        range: 1...5,
                        onCommit: {}
                    )
                    .frame(width: 90)
                }
            } header: {
                Text(isTH ? "การทำงาน" : "Execution")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        isTH ? "อนุญาตคำสั่ง Shell (/bin/zsh -lc)" : "Allow Shell Commands",
                        isOn: Binding(
                            get: { capability.config.allowShellCommands },
                            set: { capability.updateSettings(allowShellCommands: $0) }
                        )
                    )
                    .toggleStyle(.switch)

                    SettingsInlineDescription(
                        text: isTH
                            ? "ปิดไว้เป็นค่าเริ่มต้น คำสั่ง Shell จะถูกบล็อกเสมอหากกฎถูกเรียกจาก URL ภายนอก (maitils://)"
                            : "Disabled by default. Shell steps are always blocked unconditionally when a rule is triggered from an external URL."
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        isTH ? "อนุญาตเรียกใช้กฎผ่าน URL Scheme" : "Allow URL Scheme Triggers",
                        isOn: Binding(
                            get: { capability.config.allowUrlTriggers },
                            set: { capability.updateSettings(allowUrlTriggers: $0) }
                        )
                    )
                    .toggleStyle(.switch)

                    SettingsInlineDescription(
                        text: isTH
                            ? "เปิดให้แอพภายนอกสั่งรันกฎผ่าน maitils://kuranne/automation/run/<id>"
                            : "Allows external apps to trigger rules via maitils://kuranne/automation/run/<id>."
                    )
                }
            } header: {
                Text(isTH ? "ความปลอดภัย (Opt-In)" : "Security & Opt-In")
            }

            Section {
                LabeledContent(isTH ? "MediaRemoteAdapter" : "MediaRemoteAdapter") {
                    SettingsStatusText(
                        text: capability.mediaAdapterAvailable
                            ? (capability.isMediaStreamRunning ? (isTH ? "กำลังทำงาน" : "Streaming") : (isTH ? "พร้อม (Lazy)" : "Ready (Lazy)"))
                            : (isTH ? "ไม่พบไฟล์" : "Not Found"),
                        isWarning: capability.needsMediaListener && !capability.mediaAdapterAvailable
                    )
                }

                LabeledContent("automation.toml") {
                    HStack(spacing: 8) {
                        Button(isTH ? "แสดงใน Finder" : "Reveal") {
                            capability.revealConfigInFinder()
                        }
                        .controlSize(.small)
                        Button(isTH ? "เปิด…" : "Open…") {
                            capability.openConfigFile()
                        }
                        .controlSize(.small)
                    }
                }

                Button {
                    openShortcuts()
                } label: {
                    HStack {
                        Text(isTH ? "คีย์ลัด" : "Shortcuts")
                            .foregroundStyle(.primary)
                        Spacer()
                        if let summary = toggleSummary() {
                            Text(summary)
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
            } header: {
                Text(isTH ? "ระบบและไฟล์ตั้งค่า" : "Adapters & Configuration")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func ruleDetailView(rule: AutomationRuleDTO) -> some View {
        VStack(spacing: 0) {
            Picker("Tab", selection: $ruleTab) {
                Text(isTH ? "เงื่อนไข" : "Trigger & Conditions").tag(RuleSubTab.triggerAndConditions)
                Text("\(isTH ? "Then" : "Then") (\(rule.thenActions.count))").tag(RuleSubTab.thenActions)
                Text("\(isTH ? "Else" : "Else") (\(rule.elseActions.count))").tag(RuleSubTab.elseActions)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            switch ruleTab {
            case .triggerAndConditions:
                triggerAndConditionsTab(rule: rule)
            case .thenActions:
                actionsTab(rule: rule, isElse: false)
            case .elseActions:
                actionsTab(rule: rule, isElse: true)
            }
        }
    }

    private func triggerAndConditionsTab(rule: AutomationRuleDTO) -> some View {
        let locale = AppLocale.effectiveLanguageCode()
        return Form {
            Section {
                LabeledContent(isTH ? "ชื่อกฎ" : "Rule Name") {
                    SettingsCommitTextField(
                        isTH ? "ชื่อกฎ" : "Rule name",
                        value: rule.name,
                        onCommit: { next in
                            capability.updateRule(id: rule.id, debouncePersist: true) { $0.name = next }
                        }
                    )
                    .frame(maxWidth: 260)
                }

                Toggle(
                    isTH ? "เปิดใช้งาน" : "Enabled",
                    isOn: Binding(
                        get: { rule.enabled },
                        set: { next in capability.updateRule(id: rule.id) { $0.enabled = next } }
                    )
                )
                .toggleStyle(.switch)

                Toggle(
                    isTH ? "หยุดทำขั้นถัดไปเมื่อเกิด Error" : "Stop on First Step Error",
                    isOn: Binding(
                        get: { rule.stopOnError },
                        set: { next in capability.updateRule(id: rule.id) { $0.stopOnError = next } }
                    )
                )
                .toggleStyle(.switch)
            }

            Section {
                Picker(
                    isTH ? "เหตุการณ์" : "Trigger",
                    selection: Binding(
                        get: { rule.trigger },
                        set: { next in
                            capability.updateRule(id: rule.id) {
                                $0.trigger = next
                                if next == AutomationSystemIDs.manual {
                                    $0.triggerTarget = $0.id
                                }
                            }
                        }
                    )
                ) {
                    triggerPickerOptions(locale: locale)
                    if let missingID = missingTriggerPluginID(rule.trigger) {
                        Section(missingID) {
                            Text("\(rule.trigger) (\(isTH ? "ไม่ได้ติดตั้ง" : "Not Installed"))")
                                .tag(rule.trigger)
                        }
                    }
                }

                if let missingID = missingTriggerPluginID(rule.trigger) {
                    Text(
                        isTH
                            ? "ต้องติดตั้งปลั๊กอิน \(missingID) เพื่อให้กฎนี้ทำงาน"
                            : "Requires plugin '\(missingID)' to trigger."
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }

                if rule.trigger == AutomationSystemIDs.manual {
                    let ruleURL = "maitils://kuranne/automation/run/\(rule.id)"
                    LabeledContent("URL") {
                        HStack(spacing: 6) {
                            Text(ruleURL)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(ruleURL, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .controlSize(.small)
                            .help(isTH ? "คัดลอก URL" : "Copy URL")
                        }
                    }

                    Button {
                        openShortcuts()
                    } label: {
                        HStack {
                            Text(isTH ? "ตั้งคีย์ลัดสำหรับกฎนี้" : "Assign Shortcut")
                                .foregroundStyle(.primary)
                            Spacer()
                            let binding = capability.ruleHotkey(for: rule.id)
                            if binding.enabled, binding.modifiers != 0, !binding.display.isEmpty {
                                Text(binding.display)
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
                } else if triggerSupportsTarget(rule.trigger) {
                    HStack(spacing: 8) {
                        SettingsCommitTextField(
                            triggerTargetPlaceholder(rule.trigger),
                            value: rule.triggerTarget,
                            onCommit: { next in
                                capability.updateRule(id: rule.id, debouncePersist: true) { $0.triggerTarget = next }
                            }
                        )

                        if rule.trigger.hasPrefix("system.app.") {
                            Button(isTH ? "เลือกแอพ…" : "Pick App…") {
                                if let picked = capability.pickAppBundleID() {
                                    capability.updateRule(id: rule.id) { $0.triggerTarget = picked }
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                Text(isTH ? "WHEN — เหตุการณ์" : "WHEN — Trigger")
            }

            Section {
                if rule.matchMode == "expr" {
                    let exprError = RustRuntime.validateAutomationConditionExpr(
                        rule.conditionExpr,
                        conditionCount: rule.conditions.count
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(isTH ? "Expression" : "Expression")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            SettingsCommitTextField(
                                "1 & (2 | 3)",
                                value: rule.conditionExpr,
                                isMonospaced: true,
                                onCommit: { next in
                                    capability.updateRule(id: rule.id, debouncePersist: true) { $0.conditionExpr = next }
                                }
                            )
                        }

                        SettingsInlineDescription(
                            text: isTH
                                ? "ใช้หมายเลขเงื่อนไข (1, 2, 3, …) ร่วมกับ & (and), | (or), ! (not) และวงเล็บ ( ) เช่น 1 & (2 | 3) หรือ (1 | 2) & !3"
                                : "Combine condition numbers (1, 2, 3, …) with & (and), | (or), ! (not), and parentheses ( ). Examples: 1 & (2 | 3) or (1 | 2) & !3."
                        )

                        if let exprError {
                            Text(exprError)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        } else {
                            Text(isTH ? "นิพจน์ถูกต้อง" : "Valid expression")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                ForEach(Array(rule.conditions.enumerated()), id: \.element.id) { idx, cond in
                    conditionRow(rule: rule, index: idx, cond: cond)
                }

                Button {
                    capability.updateRule(id: rule.id) {
                        $0.conditions.append(AutomationConditionDTO(kind: AutomationSystemIDs.appRunning, value: "", negate: false))
                    }
                } label: {
                    Label(isTH ? "เพิ่มเงื่อนไข" : "Add Condition", systemImage: "plus.circle")
                }
                .controlSize(.small)
            } header: {
                HStack {
                    Text(isTH ? "IF — เงื่อนไข" : "IF — Conditions")
                    Spacer()
                    Picker(
                        "Match",
                        selection: Binding(
                            get: { rule.matchMode },
                            set: { next in
                                capability.updateRule(id: rule.id) {
                                    $0.matchMode = next
                                    if next == "expr" && $0.conditionExpr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        let count = $0.conditions.count
                                        if count == 3 {
                                            $0.conditionExpr = "1 & (2 | 3)"
                                        } else if count > 0 {
                                            $0.conditionExpr = (1...count).map(String.init).joined(separator: " & ")
                                        }
                                    }
                                }
                            }
                        )
                    ) {
                        Text(isTH ? "ทั้งหมด" : "All").tag("all")
                        Text(isTH ? "บางข้อ" : "Any").tag("any")
                        Text(isTH ? "กลุ่ม" : "Group").tag("expr")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }
                .textCase(nil)
            } footer: {
                Text(
                    isTH
                        ? "เว้นว่างไว้เพื่อให้ทำงานฝั่ง THEN เสมอ"
                        : "Leave empty to always run THEN actions."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func conditionRow(rule: AutomationRuleDTO, index: Int, cond: AutomationConditionDTO) -> some View {
        let locale = AppLocale.effectiveLanguageCode()
        let isKnownSystem = cond.kind.hasPrefix("system.")
        let isPluginInstalled = pluginBus.allConditions.contains { $0.id == cond.kind }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(index + 1)")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )

                Picker(
                    "Kind",
                    selection: Binding(
                        get: { cond.kind },
                        set: { next in
                            capability.updateRule(id: rule.id) {
                                guard $0.conditions.indices.contains(index) else { return }
                                $0.conditions[index].kind = next
                            }
                        }
                    )
                ) {
                    Text(isTH ? "แอพเปิดอยู่" : "App Running").tag(AutomationSystemIDs.appRunning)
                    Text(isTH ? "แอพด้านหน้า" : "Frontmost App").tag(AutomationSystemIDs.appFrontmost)
                    Text(isTH ? "เพลงกำลังเล่น" : "Media Playing").tag(AutomationSystemIDs.mediaPlaying)
                    Text(isTH ? "โดเมนเบราว์เซอร์" : "Browser Domain").tag(AutomationSystemIDs.browserDomain)
                    Text(isTH ? "เสียบชาร์จ (AC)" : "On AC Power").tag(AutomationSystemIDs.onACPower)
                    Text(isTH ? "คุณสมบัติแอพ (sdef)" : "App Property (sdef)").tag(AutomationSystemIDs.appProperty)
                    ForEach(pluginBus.allConditions) { spec in
                        Text(spec.localizedLabel(for: locale)).tag(spec.id)
                    }
                    if !isKnownSystem && !isPluginInstalled {
                        Text("\(cond.kind) (\(isTH ? "ไม่ได้ติดตั้ง" : "Not Installed"))").tag(cond.kind)
                    }
                }
                .labelsHidden()
                .frame(width: 164)

                Picker(
                    "Negate",
                    selection: Binding(
                        get: { cond.negate },
                        set: { next in
                            capability.updateRule(id: rule.id) {
                                guard $0.conditions.indices.contains(index) else { return }
                                $0.conditions[index].negate = next
                            }
                        }
                    )
                ) {
                    Text(isTH ? "คือ" : "is").tag(false)
                    Text(isTH ? "ไม่ใช่" : "is not").tag(true)
                }
                .labelsHidden()
                .frame(width: 68)

                if cond.kind == AutomationSystemIDs.appProperty {
                    Spacer()
                } else if conditionNeedsValue(cond.kind) {
                    SettingsCommitTextField(
                        conditionPlaceholder(cond.kind),
                        value: cond.value,
                        onCommit: { next in
                            capability.updateRule(id: rule.id, debouncePersist: true) {
                                guard $0.conditions.indices.contains(index) else { return }
                                $0.conditions[index].value = next
                            }
                        }
                    )
                    .frame(maxWidth: .infinity)

                    if cond.kind == AutomationSystemIDs.appRunning || cond.kind == AutomationSystemIDs.appFrontmost {
                        Button {
                            if let picked = capability.pickAppBundleID() {
                                capability.updateRule(id: rule.id) {
                                    guard $0.conditions.indices.contains(index) else { return }
                                    $0.conditions[index].value = picked
                                }
                            }
                        } label: {
                            Image(systemName: "folder")
                        }
                        .controlSize(.small)
                        .help(isTH ? "เลือกแอพ…" : "Pick App…")
                    }
                } else {
                    Spacer()
                }

                Button {
                    capability.updateRule(id: rule.id) {
                        guard $0.conditions.indices.contains(index) else { return }
                        $0.conditions.remove(at: index)
                    }
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isTH ? "ลบเงื่อนไขนี้" : "Remove condition")
            }

            if cond.kind == AutomationSystemIDs.appProperty {
                AppPropertyConditionEditor(
                    rawValue: cond.value,
                    isTH: isTH,
                    onPickApp: { capability.pickAppBundleID() },
                    onUpdate: { newValue, debounce in
                        capability.updateRule(id: rule.id, debouncePersist: debounce) {
                            guard $0.conditions.indices.contains(index) else { return }
                            $0.conditions[index].value = newValue
                        }
                    }
                )
                .padding(.leading, 24)
            }
        }
    }

    // MARK: - Sequential Ordered Action Cards (THEN / ELSE)

    private func actionsTab(rule: AutomationRuleDTO, isElse: Bool) -> some View {
        let steps = isElse ? rule.elseActions : rule.thenActions
        let locale = AppLocale.effectiveLanguageCode()

        return Form {
            Section {
                if steps.isEmpty {
                    Text(
                        isElse
                            ? (isTH ? "ยังไม่มีคำสั่งฝั่ง ELSE" : "No ELSE actions configured.")
                            : (isTH ? "ยังไม่มีคำสั่ง — กด Add Action เพื่อเพิ่มขั้นตอนแรก" : "No actions yet — click Add Action to add your first step.")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                } else {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                        stepCard(
                            rule: rule,
                            isElse: isElse,
                            index: idx,
                            total: steps.count,
                            step: step,
                            locale: locale
                        )
                    }
                }
            } header: {
                HStack {
                    Text(
                        isElse
                            ? (isTH ? "ELSE — ทำงานตามลำดับเมื่อเงื่อนไขเป็นเท็จ" : "ELSE — Sequential Actions")
                            : (isTH ? "THEN — ทำงานตามลำดับ" : "THEN — Sequential Actions")
                    )
                    Spacer()
                    addActionMenu(ruleID: rule.id, isElse: isElse, locale: locale)
                }
                .textCase(nil)
            } footer: {
                Text(
                    isTH
                        ? "แต่ละขั้นจะทำงานเรียงจากบนลงล่าง การสั่งรันกฎซ้ำจะยกเลิกรอบก่อนหน้าโดยอัตโนมัติ"
                        : "Steps execute sequentially from top to bottom. Re-triggering cancels any in-flight run."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func addActionMenu(ruleID: String, isElse: Bool, locale: String) -> some View {
        let groupedActions = Dictionary(grouping: pluginBus.allAutomationActions, by: \.pluginName)
        return Menu {
            Section(isTH ? "Built-in Actions" : "Built-in Actions") {
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "open_url"))
                } label: {
                    Label(isTH ? "เปิด URL" : "Open URL", systemImage: "link")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "open_app"))
                } label: {
                    Label(isTH ? "เปิดแอพ" : "Open App", systemImage: "app.badge")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "quit_app"))
                } label: {
                    Label(isTH ? "ปิดแอพ" : "Quit App", systemImage: "xmark.app")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "app_command", operation: "command"))
                } label: {
                    Label(isTH ? "คำสั่งแอพ (sdef)" : "App Command (sdef)", systemImage: "command.square")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "open_path"))
                } label: {
                    Label(isTH ? "เปิดไฟล์ / โฟลเดอร์" : "Open File / Folder", systemImage: "folder")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "run_shortcut"))
                } label: {
                    Label(isTH ? "รัน Apple Shortcut" : "Run Apple Shortcut", systemImage: "bolt.horizontal")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "notify", position: "dock"))
                } label: {
                    Label(isTH ? "แสดงการแจ้งเตือน" : "Show Notification", systemImage: "bell.badge")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "wait", seconds: 1.0))
                } label: {
                    Label(isTH ? "หน่วงเวลา (Wait)" : "Wait / Delay", systemImage: "clock")
                }
                Button {
                    appendStep(to: ruleID, isElse: isElse, step: AutomationStepDTO(kind: "shell"))
                } label: {
                    Label(isTH ? "รันคำสั่ง Shell" : "Run Shell Command", systemImage: "terminal")
                }
            }

            if !groupedActions.isEmpty {
                Divider()
                ForEach(groupedActions.keys.sorted(), id: \.self) { pluginName in
                    Menu(pluginName) {
                        ForEach(groupedActions[pluginName] ?? []) { entry in
                            Button {
                                appendPluginAction(to: ruleID, isElse: isElse, entry: entry)
                            } label: {
                                Label(
                                    entry.spec.localizedLabel(for: locale),
                                    systemImage: entry.spec.systemImage.isEmpty ? "puzzlepiece.extension" : entry.spec.systemImage
                                )
                            }
                        }
                    }
                }
            }
        } label: {
            Label(isTH ? "เพิ่มคำสั่ง" : "Add Action", systemImage: "plus.circle")
        }
        .controlSize(.small)
        .fixedSize()
    }

    private func stepCard(
        rule: AutomationRuleDTO,
        isElse: Bool,
        index: Int,
        total: Int,
        step: AutomationStepDTO,
        locale: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(index + 1)")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )

                Image(systemName: stepSymbol(step))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(step.kind == "shell" && !capability.config.allowShellCommands ? Color.orange : Color.accentColor)
                    .frame(width: 18)

                Text(stepTitle(step, locale: locale))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)

                Spacer()

                Button {
                    moveStep(ruleID: rule.id, isElse: isElse, from: index, delta: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(index == 0)
                .opacity(index == 0 ? 0.3 : 1)
                .help(isTH ? "เลื่อนขึ้น" : "Move up")

                Button {
                    moveStep(ruleID: rule.id, isElse: isElse, from: index, delta: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(index >= total - 1)
                .opacity(index >= total - 1 ? 0.3 : 1)
                .help(isTH ? "เลื่อนลง" : "Move down")

                Button {
                    deleteStep(ruleID: rule.id, isElse: isElse, at: index)
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isTH ? "ลบขั้นตอนนี้" : "Remove action")
            }

            stepEditor(ruleID: rule.id, isElse: isElse, index: index, step: step, locale: locale)
                .padding(.leading, 28)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func stepEditor(
        ruleID: String,
        isElse: Bool,
        index: Int,
        step: AutomationStepDTO,
        locale: String
    ) -> some View {
        switch step.kind {
        case "open_url":
            HStack(spacing: 8) {
                SettingsCommitTextField(
                    "https://example.com or maitils://…",
                    value: step.url,
                    onCommit: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.url = next }
                    }
                )
                PluginActionPickerMenu { exampleURL in
                    mutateStep(ruleID: ruleID, isElse: isElse, at: index) { $0.url = exampleURL }
                }
            }

        case "plugin_action":
            let registered = pluginBus.allAutomationActions.first {
                $0.pluginID == step.pluginID && $0.spec.action == step.action
            }
            if let registered {
                if registered.spec.params.isEmpty {
                    Text(isTH ? "ไม่มีพารามิเตอร์เพิ่มเติม" : "No parameters required.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(registered.spec.params) { param in
                            pluginParamEditor(
                                ruleID: ruleID,
                                isElse: isElse,
                                stepIndex: index,
                                step: step,
                                param: param,
                                locale: locale
                            )
                        }
                    }
                }
            } else {
                Text(
                    isTH
                        ? "ต้องติดตั้งปลั๊กอิน '\(step.pluginID)' เพื่อใช้งานคำสั่ง '\(step.action)'"
                        : "Requires plugin '\(step.pluginID)' for action '\(step.action)'."
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

        case "open_app", "quit_app":
            HStack(spacing: 8) {
                SettingsCommitTextField(
                    isTH ? "Bundle ID หรือชื่อแอพ (เช่น com.spotify.client)" : "Bundle ID or app name (e.g. com.spotify.client)",
                    value: step.target,
                    onCommit: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.target = next }
                    }
                )
                Button(isTH ? "เลือกแอพ…" : "Pick App…") {
                    if let picked = capability.pickAppBundleID() {
                        mutateStep(ruleID: ruleID, isElse: isElse, at: index) { $0.target = picked }
                    }
                }
                .controlSize(.small)
            }

        case "open_path":
            HStack(spacing: 8) {
                SettingsCommitTextField(
                    "~/Documents/notes.md",
                    value: step.path,
                    isMonospaced: true,
                    onCommit: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.path = next }
                    }
                )
                Button(isTH ? "เลือก…" : "Pick…") {
                    if let picked = capability.pickFileOrFolderPath() {
                        mutateStep(ruleID: ruleID, isElse: isElse, at: index) { $0.path = picked }
                    }
                }
                .controlSize(.small)
            }

        case "run_shortcut":
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(isTH ? "ชื่อ Shortcut" : "Shortcut Name") {
                    SettingsCommitTextField(
                        isTH ? "เช่น Focus Mode" : "e.g. Focus Mode",
                        value: step.name,
                        onCommit: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.name = next }
                        }
                    )
                }
                LabeledContent(isTH ? "Input (ไม่บังคับ)" : "Input (Optional)") {
                    SettingsCommitTextField(
                        isTH ? "ข้อความส่งเข้า stdin" : "Optional stdin text",
                        value: step.input,
                        onCommit: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.input = next }
                        }
                    )
                }
            }

        case "notify":
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(isTH ? "หัวข้อ" : "Title") {
                    SettingsCommitTextField(
                        "Automation",
                        value: step.title,
                        onCommit: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.title = next }
                        }
                    )
                }
                LabeledContent(isTH ? "ข้อความ" : "Subtitle") {
                    SettingsCommitTextField(
                        isTH ? "รายละเอียดเพิ่มเติม" : "Optional subtitle",
                        value: step.subtitle,
                        onCommit: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.subtitle = next }
                        }
                    )
                }
                HStack(spacing: 12) {
                    Picker(
                        isTH ? "ตำแหน่ง" : "Position",
                        selection: Binding(
                            get: { step.position == "notch" ? "notch" : "dock" },
                            set: { next in
                                mutateStep(ruleID: ruleID, isElse: isElse, at: index) { $0.position = next }
                            }
                        )
                    ) {
                        Text("Dock").tag("dock")
                        Text("Notch").tag("notch")
                    }
                    .frame(width: 150)

                    Picker(
                        isTH ? "เสียง" : "Sound",
                        selection: Binding(
                            get: { step.sound },
                            set: { next in
                                mutateStep(ruleID: ruleID, isElse: isElse, at: index) { $0.sound = next }
                            }
                        )
                    ) {
                        ForEach(Self.notifySounds, id: \.self) { sound in
                            Text(sound.isEmpty ? (isTH ? "ไม่มีเสียง" : "None") : sound).tag(sound)
                        }
                    }
                    .frame(width: 160)
                }
            }

        case "wait":
            LabeledContent(isTH ? "ระยะเวลา (วินาที)" : "Delay (seconds)") {
                SettingsDoubleField(
                    value: Binding(
                        get: { step.seconds },
                        set: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: index) {
                                $0.seconds = max(0.0, min(3600.0, next))
                            }
                        }
                    ),
                    defaultValue: 1.0,
                    minimum: 0.0,
                    onCommit: {}
                )
                .frame(width: 90)
            }

        case "app_command":
            AppCommandStepEditor(
                step: step,
                isTH: isTH,
                onPickApp: { capability.pickAppBundleID() },
                onMutate: { debounce, mutate in
                    mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: debounce, mutate: mutate)
                }
            )

        case "shell":
            VStack(alignment: .leading, spacing: 4) {
                SettingsCommitTextField(
                    "echo \"hello world\"",
                    value: step.command,
                    isMonospaced: true,
                    onCommit: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: index, debouncePersist: true) { $0.command = next }
                    }
                )
                if !capability.config.allowShellCommands {
                    Text(
                        isTH
                            ? "คำสั่ง Shell ปิดอยู่ — เปิดได้ที่เมนู Settings → Allow Shell Commands"
                            : "Shell commands are disabled — enable in Settings → Allow Shell Commands."
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }

        default:
            Text(isTH ? "ไม่รู้จักชนิดคำสั่ง: \(step.kind)" : "Unknown step kind: \(step.kind)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func pluginParamEditor(
        ruleID: String,
        isElse: Bool,
        stepIndex: Int,
        step: AutomationStepDTO,
        param: AutomationParamSpecDTO,
        locale: String
    ) -> some View {
        let label = param.localizedLabel(for: locale)
        let currentValue = step.params[param.key] ?? param.defaultValue ?? .null

        switch param.kind {
        case "text":
            let textVal: String = {
                if case .string(let s) = currentValue { return s }
                return ""
            }()
            LabeledContent(label) {
                SettingsCommitTextField(
                    param.placeholder ?? "",
                    value: textVal,
                    onCommit: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: stepIndex, debouncePersist: true) {
                            $0.params[param.key] = .string(next)
                        }
                    }
                )
            }

        case "int":
            let defaultInt: Int = {
                if case .int(let i) = param.defaultValue { return i }
                if case .double(let d) = param.defaultValue { return Int(d) }
                return Int(param.min ?? 0)
            }()
            let currentInt: Int = {
                if case .int(let i) = currentValue { return i }
                if case .double(let d) = currentValue { return Int(d) }
                return defaultInt
            }()
            let lower = Int(param.min ?? 0)
            let upper = Int(param.max ?? 100_000)
            LabeledContent(label) {
                SettingsIntField(
                    value: Binding(
                        get: { currentInt },
                        set: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: stepIndex) {
                                $0.params[param.key] = .int(next)
                            }
                        }
                    ),
                    defaultValue: defaultInt,
                    range: lower...max(lower, upper),
                    onCommit: {}
                )
                .frame(width: 90)
            }

        case "double":
            let defaultDouble: Double = {
                if case .double(let d) = param.defaultValue { return d }
                if case .int(let i) = param.defaultValue { return Double(i) }
                return param.min ?? 0.0
            }()
            let currentDouble: Double = {
                if case .double(let d) = currentValue { return d }
                if case .int(let i) = currentValue { return Double(i) }
                return defaultDouble
            }()
            LabeledContent(label) {
                SettingsDoubleField(
                    value: Binding(
                        get: { currentDouble },
                        set: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: stepIndex) {
                                $0.params[param.key] = .double(next)
                            }
                        }
                    ),
                    defaultValue: defaultDouble,
                    minimum: param.min ?? 0.0,
                    onCommit: {}
                )
                .frame(width: 90)
            }

        case "bool":
            let currentBool: Bool = {
                if case .bool(let b) = currentValue { return b }
                return false
            }()
            Toggle(
                label,
                isOn: Binding(
                    get: { currentBool },
                    set: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: stepIndex) {
                            $0.params[param.key] = .bool(next)
                        }
                    }
                )
            )
            .toggleStyle(.switch)

        case "select":
            let currentStr: String = {
                if case .string(let s) = currentValue { return s }
                return param.options.first?.value ?? ""
            }()
            Picker(
                label,
                selection: Binding(
                    get: { currentStr },
                    set: { next in
                        mutateStep(ruleID: ruleID, isElse: isElse, at: stepIndex) {
                            $0.params[param.key] = .string(next)
                        }
                    }
                )
            ) {
                ForEach(param.options) { opt in
                    Text(opt.localizedLabel(for: locale)).tag(opt.value)
                }
                if !currentStr.isEmpty && !param.options.contains(where: { $0.value == currentStr }) {
                    Text(currentStr).tag(currentStr)
                }
            }

        case "dynamic_select":
            let dynamicOptions = pluginBus.dynamicOptions(for: param.dynamicSource ?? "")
            let currentStr: String = {
                if case .string(let s) = currentValue { return s }
                return dynamicOptions.first?.value ?? ""
            }()
            VStack(alignment: .leading, spacing: 3) {
                Picker(
                    label,
                    selection: Binding(
                        get: { currentStr },
                        set: { next in
                            mutateStep(ruleID: ruleID, isElse: isElse, at: stepIndex) {
                                $0.params[param.key] = .string(next)
                            }
                        }
                    )
                ) {
                    if dynamicOptions.isEmpty && currentStr.isEmpty {
                        Text(isTH ? "ไม่มีตัวเลือก" : "None available").tag("")
                    }
                    ForEach(dynamicOptions) { opt in
                        Text(opt.localizedLabel(for: locale)).tag(opt.value)
                    }
                    if !currentStr.isEmpty && !dynamicOptions.contains(where: { $0.value == currentStr }) {
                        Text("\(currentStr) (\(isTH ? "ไม่พบ" : "Missing"))").tag(currentStr)
                    }
                }
                if dynamicOptions.isEmpty {
                    Text(isTH ? "ยังไม่มีรายการจากปลั๊กอินต้นทาง" : "No items reported by source plugin yet.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

        default:
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func footerBar(ruleCount: Int) -> some View {
        HStack(spacing: 10) {
            SettingsHelpButton(
                text: isTH
                    ? "สร้างกฎแบบ WHEN → IF → THEN / ELSE เพื่อสั่งงานตามลำดับ ทั้งแอพ, ไฟล์, URL, Apple Shortcuts, การแจ้งเตือน, คำสั่งปลั๊กอิน (ABI v4), Wait และ Shell (opt-in)"
                    : "Create sequential WHEN → IF → THEN / ELSE rules combining URLs, apps, files, Apple Shortcuts, notifications, typed plugin actions (ABI v4), waits, and opt-in shell commands.",
                arrowEdge: .top,
                iconSize: 17
            )

            Button(isTH ? "รีเซ็ตค่าเริ่มต้น" : "Reset Defaults") {
                capability.resetDefaults()
            }
            .controlSize(.small)

            Button(isTH ? "ถอนการติดตั้ง" : "Uninstall", role: .destructive, action: onUninstall)
                .controlSize(.small)
                .foregroundStyle(.red)

            Spacer()

            let mediaTag = capability.isMediaStreamRunning ? " · Media Active" : ""
            Text("\(ruleCount) \(ruleCount == 1 ? "rule" : "rules")\(mediaTag)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var createRuleSheet: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(isTH ? "สร้างกฎใหม่" : "New Automation Rule")
                    .font(.headline)

                TextField(isTH ? "เช่น Coding Music, Meeting Focus" : "e.g. Coding Music, Meeting Focus", text: $draftRuleName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitCreateRule() }

                let locale = AppLocale.effectiveLanguageCode()
                Picker(isTH ? "เหตุการณ์เริ่มต้น" : "Trigger", selection: $draftRuleTrigger) {
                    triggerPickerOptions(locale: locale)
                }
            }
            .padding(20)

            Divider()

            HStack {
                Spacer()
                Button(isTH ? "ยกเลิก" : "Cancel") {
                    showCreateSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button(isTH ? "สร้าง" : "Create") {
                    commitCreateRule()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draftRuleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 360)
        .background(SettingsCanvasBackground())
    }

    @ViewBuilder
    private func triggerPickerOptions(locale: String) -> some View {
        let groupedTriggers = Dictionary(grouping: pluginBus.allTriggers) { $0.localizedGroup(for: locale) }
        Section(isTH ? "สั่งเอง (Manual)" : "Manual") {
            Text(triggerLabel(AutomationSystemIDs.manual)).tag(AutomationSystemIDs.manual)
        }
        Section(isTH ? "สื่อ (Media)" : "Media") {
            Text(triggerLabel(AutomationSystemIDs.mediaPlay)).tag(AutomationSystemIDs.mediaPlay)
            Text(triggerLabel(AutomationSystemIDs.mediaPause)).tag(AutomationSystemIDs.mediaPause)
        }
        Section(isTH ? "แอพ (App Lifecycle)" : "App Lifecycle") {
            Text(triggerLabel(AutomationSystemIDs.appLaunch)).tag(AutomationSystemIDs.appLaunch)
            Text(triggerLabel(AutomationSystemIDs.appQuit)).tag(AutomationSystemIDs.appQuit)
            Text(triggerLabel(AutomationSystemIDs.appFocus)).tag(AutomationSystemIDs.appFocus)
        }
        Section(isTH ? "พลังงาน (Power)" : "Power") {
            Text(triggerLabel(AutomationSystemIDs.powerAC)).tag(AutomationSystemIDs.powerAC)
            Text(triggerLabel(AutomationSystemIDs.powerBattery)).tag(AutomationSystemIDs.powerBattery)
            Text(triggerLabel(AutomationSystemIDs.powerWake)).tag(AutomationSystemIDs.powerWake)
        }
        ForEach(groupedTriggers.keys.sorted(), id: \.self) { groupName in
            Section(groupName) {
                ForEach(groupedTriggers[groupName] ?? []) { spec in
                    Text(spec.localizedLabel(for: locale)).tag(spec.id)
                }
            }
        }
    }

    // MARK: - Helpers & Mutations

    private func appendStep(to ruleID: String, isElse: Bool, step: AutomationStepDTO) {
        capability.updateRule(id: ruleID) {
            if isElse {
                $0.elseActions.append(step)
            } else {
                $0.thenActions.append(step)
            }
        }
    }

    private func appendPluginAction(to ruleID: String, isElse: Bool, entry: RegisteredAutomationAction) {
        var initialParams: [String: PluginJSONValueDTO] = [:]
        for param in entry.spec.params {
            if let def = param.defaultValue {
                initialParams[param.key] = def
            } else if param.kind == "select", let first = param.options.first?.value {
                initialParams[param.key] = .string(first)
            } else if param.kind == "dynamic_select",
                      let first = pluginBus.dynamicOptions(for: param.dynamicSource ?? "").first?.value {
                initialParams[param.key] = .string(first)
            } else if param.kind == "bool" {
                initialParams[param.key] = .bool(false)
            } else if param.kind == "int" {
                initialParams[param.key] = .int(Int(param.min ?? 0))
            } else if param.kind == "double" {
                initialParams[param.key] = .double(param.min ?? 0.0)
            } else {
                initialParams[param.key] = .string("")
            }
        }
        let step = AutomationStepDTO(
            kind: "plugin_action",
            pluginID: entry.pluginID,
            action: entry.spec.action,
            params: initialParams
        )
        appendStep(to: ruleID, isElse: isElse, step: step)
    }

    private func mutateStep(
        ruleID: String,
        isElse: Bool,
        at index: Int,
        debouncePersist: Bool = false,
        mutate: (inout AutomationStepDTO) -> Void
    ) {
        capability.updateRule(id: ruleID, debouncePersist: debouncePersist) {
            if isElse {
                guard $0.elseActions.indices.contains(index) else { return }
                mutate(&$0.elseActions[index])
            } else {
                guard $0.thenActions.indices.contains(index) else { return }
                mutate(&$0.thenActions[index])
            }
        }
    }

    private func moveStep(ruleID: String, isElse: Bool, from index: Int, delta: Int) {
        let target = index + delta
        capability.updateRule(id: ruleID) {
            if isElse {
                guard $0.elseActions.indices.contains(index), $0.elseActions.indices.contains(target) else { return }
                $0.elseActions.swapAt(index, target)
            } else {
                guard $0.thenActions.indices.contains(index), $0.thenActions.indices.contains(target) else { return }
                $0.thenActions.swapAt(index, target)
            }
        }
    }

    private func deleteStep(ruleID: String, isElse: Bool, at index: Int) {
        capability.updateRule(id: ruleID) {
            if isElse {
                guard $0.elseActions.indices.contains(index) else { return }
                $0.elseActions.remove(at: index)
            } else {
                guard $0.thenActions.indices.contains(index) else { return }
                $0.thenActions.remove(at: index)
            }
        }
    }

    private func commitCreateRule() {
        let newID = capability.addRule(named: draftRuleName, trigger: draftRuleTrigger)
        showCreateSheet = false
        showingSettings = false
        selectedRuleID = newID
        ruleTab = .triggerAndConditions
    }

    private func ensureValidSelection(rules: [AutomationRuleDTO]) {
        if let selectedRuleID, rules.contains(where: { $0.id == selectedRuleID }) {
            return
        }
        selectedRuleID = rules.first?.id
    }

    private func stepSymbol(_ step: AutomationStepDTO) -> String {
        switch step.kind {
        case "open_url": return "link"
        case "open_app": return "app.badge"
        case "quit_app": return "xmark.app"
        case "app_command": return "command.square"
        case "open_path": return "folder"
        case "run_shortcut": return "bolt.horizontal"
        case "notify": return "bell.badge"
        case "wait": return "clock"
        case "shell": return "terminal"
        case "plugin_action":
            if let entry = pluginBus.allAutomationActions.first(where: {
                $0.pluginID == step.pluginID && $0.spec.action == step.action
            }), !entry.spec.systemImage.isEmpty {
                return entry.spec.systemImage
            }
            return "puzzlepiece.extension"
        default: return "gearshape"
        }
    }

    private func stepTitle(_ step: AutomationStepDTO, locale: String) -> String {
        switch step.kind {
        case "open_url": return isTH ? "เปิด URL" : "Open URL"
        case "open_app": return isTH ? "เปิดแอพ" : "Open App"
        case "quit_app": return isTH ? "ปิดแอพ" : "Quit App"
        case "app_command":
            if !step.name.isEmpty {
                let verb = step.operation == "set_property" ? (isTH ? "ตั้งค่า" : "Set") : (isTH ? "คำสั่ง" : "App")
                return "\(verb) · \(step.name)"
            }
            return isTH ? "คำสั่งแอพ (sdef)" : "App Command (sdef)"
        case "open_path": return isTH ? "เปิดไฟล์ / โฟลเดอร์" : "Open File / Folder"
        case "run_shortcut": return isTH ? "รัน Apple Shortcut" : "Run Apple Shortcut"
        case "notify": return isTH ? "แสดงการแจ้งเตือน" : "Show Notification"
        case "wait": return isTH ? "หน่วงเวลา (Wait)" : "Wait / Delay"
        case "shell": return isTH ? "รันคำสั่ง Shell" : "Run Shell Command"
        case "plugin_action":
            if let entry = pluginBus.allAutomationActions.first(where: {
                $0.pluginID == step.pluginID && $0.spec.action == step.action
            }) {
                return "\(entry.pluginName) · \(entry.spec.localizedLabel(for: locale))"
            }
            return "\(step.pluginID) · \(step.action)"
        default:
            return step.kind
        }
    }

    private func triggerSymbol(_ trigger: String) -> String {
        switch trigger {
        case AutomationSystemIDs.manual: return "play.circle"
        case AutomationSystemIDs.mediaPlay, AutomationSystemIDs.mediaPause: return "music.note"
        case AutomationSystemIDs.appLaunch, AutomationSystemIDs.appQuit, AutomationSystemIDs.appFocus: return "app.badge"
        case AutomationSystemIDs.powerAC, AutomationSystemIDs.powerBattery, AutomationSystemIDs.powerWake: return "bolt.fill"
        default:
            if let spec = pluginBus.allTriggers.first(where: { $0.id == trigger }), !spec.systemImage.isEmpty {
                return spec.systemImage
            }
            return "gearshape.2"
        }
    }

    private func triggerLabel(_ trigger: String) -> String {
        switch trigger {
        case AutomationSystemIDs.manual: return isTH ? "สั่งรันเอง (Manual)" : "Manual / Hotkey"
        case AutomationSystemIDs.mediaPlay: return isTH ? "เพลงเริ่มเล่น (Play)" : "Media Play"
        case AutomationSystemIDs.mediaPause: return isTH ? "เพลงหยุด (Pause)" : "Media Pause"
        case AutomationSystemIDs.appLaunch: return isTH ? "เปิดแอพ" : "App Launched"
        case AutomationSystemIDs.appQuit: return isTH ? "ปิดแอพ" : "App Quit"
        case AutomationSystemIDs.appFocus: return isTH ? "สลับโฟกัสแอพ" : "App Focused"
        case AutomationSystemIDs.powerAC: return isTH ? "เสียบสายชาร์จ (AC)" : "AC Power Connected"
        case AutomationSystemIDs.powerBattery: return isTH ? "ถอดสายชาร์จ (แบต)" : "Switched to Battery"
        case AutomationSystemIDs.powerWake: return isTH ? "เครื่องตื่นจาก Sleep" : "System Wake"
        default:
            if let spec = pluginBus.allTriggers.first(where: { $0.id == trigger }) {
                return spec.localizedLabel(for: AppLocale.effectiveLanguageCode())
            }
            return trigger
        }
    }

    private func triggerSupportsTarget(_ trigger: String) -> Bool {
        if trigger.hasPrefix("system.app.") {
            return true
        }
        if let spec = pluginBus.allTriggers.first(where: { $0.id == trigger }) {
            return spec.supportsTarget
        }
        return !trigger.hasPrefix("system.")
    }

    private func triggerTargetPlaceholder(_ trigger: String) -> String {
        if trigger.hasPrefix("system.app.") {
            return isTH ? "กรองตาม Bundle ID / ชื่อแอพ (ว่าง = ทุกแอพ)" : "Optional app bundle ID or name (blank = any)"
        }
        if let spec = pluginBus.allTriggers.first(where: { $0.id == trigger }) {
            return spec.localizedTargetPlaceholder(for: AppLocale.effectiveLanguageCode())
        }
        return isTH ? "ตัวกรองเพิ่มเติม (ว่าง = ทั้งหมด)" : "Optional filter (blank = any)"
    }

    private func conditionNeedsValue(_ kind: String) -> Bool {
        switch kind {
        case AutomationSystemIDs.appRunning, AutomationSystemIDs.appFrontmost, AutomationSystemIDs.browserDomain, AutomationSystemIDs.appProperty:
            return true
        case AutomationSystemIDs.mediaPlaying, AutomationSystemIDs.onACPower:
            return false
        default:
            if let spec = pluginBus.allConditions.first(where: { $0.id == kind }) {
                return spec.valueKind == "string"
            }
            return true
        }
    }

    private func conditionPlaceholder(_ kind: String) -> String {
        switch kind {
        case AutomationSystemIDs.browserDomain: return "youtube.com"
        case AutomationSystemIDs.appRunning, AutomationSystemIDs.appFrontmost: return "com.microsoft.VSCode"
        case AutomationSystemIDs.appProperty: return "com.spotify.client|player state|playing"
        default:
            if let spec = pluginBus.allConditions.first(where: { $0.id == kind }),
               let placeholder = spec.valuePlaceholder,
               !placeholder.isEmpty {
                return placeholder
            }
            return "value"
        }
    }
}

/// Inline editor for `AutomationStepDTO(kind: "app_command")` backed by live `/usr/bin/sdef` inspection.
private struct AppCommandStepEditor: View {
    let step: AutomationStepDTO
    let isTH: Bool
    let onPickApp: () -> String?
    let onMutate: (_ debounce: Bool, _ mutate: (inout AutomationStepDTO) -> Void) -> Void

    @State private var scriptableApps: [ScriptableAppEntry] = []
    @State private var dictionary: SdefAppDictionary?
    @State private var isLoadingDictionary = false

    private var selectionTag: String {
        guard !step.name.isEmpty else { return "" }
        return "\(step.operation == "set_property" ? "set_property" : "command"):\(step.name)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SettingsCommitTextField(
                    isTH ? "Bundle ID (เช่น com.spotify.client)" : "Bundle ID (e.g. com.spotify.client)",
                    value: step.bundleID,
                    onCommit: { next in
                        onMutate(true) {
                            let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                            if $0.bundleID != trimmed {
                                $0.bundleID = trimmed
                                $0.name = ""
                                $0.directValue = ""
                                $0.params = [:]
                            }
                        }
                    }
                )

                if !scriptableApps.isEmpty {
                    Menu(isTH ? "แอพที่มี…" : "Apps…") {
                        ForEach(scriptableApps) { app in
                            Button(app.name) {
                                onMutate(false) {
                                    $0.bundleID = app.bundleID
                                    $0.name = ""
                                    $0.directValue = ""
                                    $0.params = [:]
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }

                Button(isTH ? "เลือกแอพ…" : "Pick App…") {
                    if let picked = onPickApp() {
                        onMutate(false) {
                            $0.bundleID = picked
                            $0.name = ""
                            $0.directValue = ""
                            $0.params = [:]
                        }
                    }
                }
                .controlSize(.small)
            }

            if isLoadingDictionary {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(isTH ? "กำลังอ่าน Scripting Dictionary (sdef)…" : "Loading Scripting Dictionary (sdef)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if step.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(isTH ? "เลือกแอพเพื่อดูรายการคำสั่งและคุณสมบัติจาก sdef" : "Select an app to browse its sdef commands and writable properties.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let dictionary {
                Picker(
                    isTH ? "คำสั่ง" : "Action",
                    selection: Binding(
                        get: { selectionTag },
                        set: { next in
                            guard let colon = next.firstIndex(of: ":") else { return }
                            let op = String(next[..<colon])
                            let name = String(next[next.index(after: colon)...])
                            onMutate(false) {
                                $0.operation = op
                                $0.name = name
                                $0.directValue = Self.defaultValue(for: op, name: name, in: dictionary)
                                $0.params = [:]
                            }
                        }
                    )
                ) {
                    if selectionTag.isEmpty {
                        Text(isTH ? "เลือกคำสั่งหรือคุณสมบัติ…" : "Choose command or property…").tag("")
                    }
                    if !dictionary.commands.isEmpty {
                        Section(isTH ? "คำสั่ง (Commands)" : "Commands") {
                            ForEach(dictionary.commands) { cmd in
                                Text(cmd.name).tag("command:\(cmd.name)")
                            }
                        }
                    }
                    if !dictionary.writableProperties.isEmpty {
                        Section(isTH ? "ตั้งค่าคุณสมบัติ (Set Property)" : "Set Property") {
                            ForEach(dictionary.writableProperties) { prop in
                                Text(prop.name).tag("set_property:\(prop.name)")
                            }
                        }
                    }
                    if !step.name.isEmpty
                        && dictionary.command(named: step.name) == nil
                        && dictionary.property(named: step.name) == nil {
                        Text("\(step.name) (\(isTH ? "ไม่อยู่ใน sdef" : "Not in sdef"))").tag(selectionTag)
                    }
                }

                if step.operation == "set_property", let prop = dictionary.property(named: step.name) {
                    SdefValueInput(
                        label: prop.name,
                        valueType: prop.type,
                        value: step.directValue,
                        isTH: isTH,
                        onUpdate: { newVal, debounce in
                            onMutate(debounce) { $0.directValue = newVal }
                        }
                    )
                } else if step.operation == "command", let cmd = dictionary.command(named: step.name) {
                    if let direct = cmd.directParameter {
                        SdefValueInput(
                            label: direct.description.isEmpty ? (isTH ? "ค่า (Direct)" : "Value") : direct.name,
                            valueType: direct.type,
                            value: step.directValue,
                            isTH: isTH,
                            onUpdate: { newVal, debounce in
                                onMutate(debounce) { $0.directValue = newVal }
                            }
                        )
                    }
                    ForEach(cmd.parameters) { param in
                        let currentStr = Self.stringFromJSON(step.params[param.name])
                        SdefValueInput(
                            label: param.name,
                            valueType: param.type,
                            value: currentStr,
                            isTH: isTH,
                            onUpdate: { newVal, debounce in
                                onMutate(debounce) {
                                    $0.params[param.name] = Self.jsonValue(from: newVal, type: param.type)
                                }
                            }
                        )
                    }
                    if !cmd.description.isEmpty {
                        SettingsInlineDescription(text: cmd.description)
                    }
                }
            } else {
                Text(
                    isTH
                        ? "ไม่พบ Scripting Dictionary (sdef) สำหรับ '\(step.bundleID)'"
                        : "No scripting dictionary (sdef) found for '\(step.bundleID)'."
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
        .task {
            if scriptableApps.isEmpty {
                scriptableApps = await SdefInspector.shared.discoverScriptableApps()
            }
        }
        .task(id: step.bundleID) {
            let trimmed = step.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                dictionary = nil
                isLoadingDictionary = false
                return
            }
            isLoadingDictionary = true
            dictionary = await SdefInspector.shared.dictionary(for: trimmed)
            isLoadingDictionary = false
        }
    }

    private static func defaultValue(for op: String, name: String, in dict: SdefAppDictionary) -> String {
        let type: SdefValueType?
        if op == "set_property" {
            type = dict.property(named: name)?.type
        } else {
            type = dict.command(named: name)?.directParameter?.type
        }
        guard let type else { return "" }
        switch type {
        case .enumeration(let values): return values.first ?? ""
        case .boolean: return "true"
        default: return ""
        }
    }

    private static func stringFromJSON(_ value: PluginJSONValueDTO?) -> String {
        guard let value else { return "" }
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .null: return ""
        }
    }

    private static func jsonValue(from raw: String, type: SdefValueType) -> PluginJSONValueDTO {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case .integer:
            return Int(trimmed).map(PluginJSONValueDTO.int) ?? .string(raw)
        case .real:
            return Double(trimmed).map(PluginJSONValueDTO.double) ?? .string(raw)
        case .boolean:
            return .bool(["true", "yes", "1"].contains(trimmed.lowercased()))
        case .text, .enumeration:
            return .string(raw)
        }
    }
}

/// Inline editor for `system.app.property` conditions encoding `"<bundleID>|<property>|<expected>"`.
private struct AppPropertyConditionEditor: View {
    let rawValue: String
    let isTH: Bool
    let onPickApp: () -> String?
    let onUpdate: (_ newValue: String, _ debounce: Bool) -> Void

    @State private var scriptableApps: [ScriptableAppEntry] = []
    @State private var dictionary: SdefAppDictionary?
    @State private var isLoading = false

    private var parsed: (bundleID: String, property: String, expected: String) {
        let parts = rawValue.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let bundleID = parts.indices.contains(0) ? String(parts[0]) : ""
        let prop = parts.indices.contains(1) ? String(parts[1]) : ""
        let expected = parts.indices.contains(2) ? String(parts[2]) : ""
        return (bundleID, prop, expected)
    }

    private func encode(bundleID: String, property: String, expected: String) -> String {
        "\(bundleID)|\(property)|\(expected)"
    }

    var body: some View {
        let parts = parsed
        let selectedSpec = dictionary?.property(named: parts.property)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SettingsCommitTextField(
                    isTH ? "Bundle ID (เช่น com.spotify.client)" : "Bundle ID (e.g. com.spotify.client)",
                    value: parts.bundleID,
                    onCommit: { next in
                        let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        onUpdate(encode(bundleID: trimmed, property: "", expected: ""), true)
                    }
                )

                if !scriptableApps.isEmpty {
                    Menu(isTH ? "แอพที่มี…" : "Apps…") {
                        ForEach(scriptableApps) { app in
                            Button(app.name) {
                                onUpdate(encode(bundleID: app.bundleID, property: "", expected: ""), false)
                            }
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }

                Button(isTH ? "เลือกแอพ…" : "Pick App…") {
                    if let picked = onPickApp() {
                        onUpdate(encode(bundleID: picked, property: "", expected: ""), false)
                    }
                }
                .controlSize(.small)
            }

            if isLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(isTH ? "กำลังอ่าน sdef…" : "Loading sdef…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let dictionary, !dictionary.properties.isEmpty {
                HStack(spacing: 8) {
                    Picker(
                        isTH ? "คุณสมบัติ" : "Property",
                        selection: Binding(
                            get: { parts.property },
                            set: { next in
                                let defExpected: String
                                if let spec = dictionary.property(named: next) {
                                    switch spec.type {
                                    case .enumeration(let values): defExpected = values.first ?? ""
                                    case .boolean: defExpected = "true"
                                    default: defExpected = ""
                                    }
                                } else {
                                    defExpected = ""
                                }
                                onUpdate(encode(bundleID: parts.bundleID, property: next, expected: defExpected), false)
                            }
                        )
                    ) {
                        if parts.property.isEmpty {
                            Text(isTH ? "เลือกคุณสมบัติ…" : "Select property…").tag("")
                        }
                        ForEach(dictionary.properties) { prop in
                            Text(prop.name).tag(prop.name)
                        }
                        if !parts.property.isEmpty && dictionary.property(named: parts.property) == nil {
                            Text(parts.property).tag(parts.property)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 190)

                    if let spec = selectedSpec {
                        SdefValueInput(
                            label: "",
                            valueType: spec.type,
                            value: parts.expected,
                            isTH: isTH,
                            onUpdate: { newExpected, debounce in
                                onUpdate(encode(bundleID: parts.bundleID, property: parts.property, expected: newExpected), debounce)
                            }
                        )
                    } else {
                        SettingsCommitTextField(
                            isTH ? "ค่าที่คาดหวัง" : "Expected value",
                            value: parts.expected,
                            onCommit: { newExpected in
                                onUpdate(encode(bundleID: parts.bundleID, property: parts.property, expected: newExpected), true)
                            }
                        )
                    }
                }
            } else if !parts.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(
                    isTH
                        ? "ไม่พบคุณสมบัติแบบ sdef สำหรับ '\(parts.bundleID)'"
                        : "No scalar sdef properties found for '\(parts.bundleID)'."
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
        .task {
            if scriptableApps.isEmpty {
                scriptableApps = await SdefInspector.shared.discoverScriptableApps()
            }
        }
        .task(id: parts.bundleID) {
            let trimmed = parts.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                dictionary = nil
                isLoading = false
                return
            }
            isLoading = true
            dictionary = await SdefInspector.shared.dictionary(for: trimmed)
            isLoading = false
        }
    }
}

/// Typed input control matching an `SdefValueType` (text, integer, real, boolean, or enum picker).
private struct SdefValueInput: View {
    let label: String
    let valueType: SdefValueType
    let value: String
    let isTH: Bool
    let onUpdate: (_ value: String, _ debounce: Bool) -> Void

    var body: some View {
        switch valueType {
        case .enumeration(let allowed):
            let picker = Picker(
                label,
                selection: Binding(
                    get: { value },
                    set: { onUpdate($0, false) }
                )
            ) {
                if !value.isEmpty && !allowed.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                    Text(value).tag(value)
                }
                ForEach(allowed, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            if label.isEmpty {
                picker.labelsHidden()
            } else {
                picker
            }

        case .boolean:
            let boolVal = ["true", "yes", "1"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            if label.isEmpty {
                Picker(
                    "Boolean",
                    selection: Binding(
                        get: { boolVal ? "true" : "false" },
                        set: { onUpdate($0, false) }
                    )
                ) {
                    Text("true").tag("true")
                    Text("false").tag("false")
                }
                .labelsHidden()
                .frame(width: 96)
            } else {
                Toggle(
                    label,
                    isOn: Binding(
                        get: { boolVal },
                        set: { onUpdate($0 ? "true" : "false", false) }
                    )
                )
                .toggleStyle(.switch)
            }

        case .integer:
            let field = SettingsIntField(
                value: Binding(
                    get: { Int(value) ?? 0 },
                    set: { onUpdate(String($0), false) }
                ),
                defaultValue: 0,
                range: -1_000_000...1_000_000,
                onCommit: {}
            )
            .frame(width: 100)
            if label.isEmpty {
                field
            } else {
                LabeledContent(label) { field }
            }

        case .real:
            let field = SettingsDoubleField(
                value: Binding(
                    get: { Double(value) ?? 0.0 },
                    set: { onUpdate(String($0), false) }
                ),
                defaultValue: 0.0,
                minimum: -1_000_000.0,
                onCommit: {}
            )
            .frame(width: 100)
            if label.isEmpty {
                field
            } else {
                LabeledContent(label) { field }
            }

        case .text:
            let field = SettingsCommitTextField(
                label.isEmpty ? (isTH ? "ข้อความ" : "Value") : label,
                value: value,
                onCommit: { onUpdate($0, true) }
            )
            if label.isEmpty {
                field
            } else {
                LabeledContent(label) { field }
            }
        }
    }
}
