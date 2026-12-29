import MaitilsBridge
import SwiftUI

/// Apple Terminal Profiles-inspired master-detail settings UI for `URL Hook` (`kuranne/url-hook`).
struct UrlHookSettingsView: View {
    private enum RuleSubTab: String, CaseIterable, Identifiable {
        case triggerAndConditions
        case thenLinks
        case elseLinks

        var id: String { rawValue }
    }

    @ObservedObject var capability: UrlHookCapability
    @ObservedObject private var pluginBus = PluginBus.shared
    let openShortcuts: @MainActor () -> Void
    let toggleSummary: @MainActor () -> String?
    let onUninstall: @MainActor () -> Void

    private var maitilsLinkExamples: [String] {
        Array(pluginBus.allUrlActions.prefix(3).map(\.spec.example))
    }

    private func missingTriggerPluginID(_ trigger: String) -> String? {
        guard !trigger.hasPrefix("system.") else { return nil }
        guard !pluginBus.allTriggers.contains(where: { $0.id == trigger }) else { return nil }
        return pluginBus.ownerPluginID(for: trigger) ?? trigger
    }

    @State private var selectedRuleID: String?
    @State private var hoveredRuleID: String?
    @State private var showingSettings: Bool = false
    @State private var ruleTab: RuleSubTab = .triggerAndConditions
    @State private var showCreateSheet: Bool = false
    @State private var draftRuleName: String = ""
    @State private var draftRuleTrigger: String = UrlHookSystemIDs.mediaPlay

    private var isTH: Bool { AppLocale.effectiveLanguageCode() == "th" }

    var body: some View {
        let rules = capability.config.rules

        VStack(spacing: 0) {
            headerBar

            Divider()

            HStack(spacing: 12) {
                sidebar(rules: rules)
                    .frame(width: 220)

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
            SettingsIconBadge(systemImage: "link.badge.plus", tint: .orange, size: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text("URL Hook")
                    .font(.headline)
                SettingsStatusText(text: capability.lastActionNote, isWarning: capability.statusIsWarning)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            settingsToolbarButton

            Toggle("Enable URL Hook", isOn: $capability.isEnabled)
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
                showingSettings.toggle()
            } label: {
                label
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                showingSettings.toggle()
            } label: {
                label
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
    }

    private func sidebar(rules: [UrlHookRuleDTO]) -> some View {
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
                            Button {
                                showingSettings = false
                                selectedRuleID = rule.id
                            } label: {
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

                                    if !rule.enabled {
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
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering {
                                    hoveredRuleID = rule.id
                                } else if hoveredRuleID == rule.id {
                                    hoveredRuleID = nil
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
                    draftRuleTrigger = UrlHookSystemIDs.mediaPlay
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
                    Button(isTH ? "เปิดไฟล์ url-hook.toml" : "Open url-hook.toml") {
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
                    Button(isTH ? "ทดสอบ" : "Test") {
                        capability.testRule(id: id)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
        .settingsPaneCard()
    }

    @ViewBuilder
    private func detailPane(rules: [UrlHookRuleDTO]) -> some View {
        Group {
            if showingSettings {
                settingsDetailView
            } else if let id = selectedRuleID, let rule = rules.first(where: { $0.id == id }) {
                ruleDetailView(rule: rule)
            } else {
                ContentUnavailableView(
                    isTH ? "ยังไม่ได้เลือกกฎ" : "No Rule Selected",
                    systemImage: "link.badge.plus",
                    description: Text(
                        isTH
                            ? "กด + เพื่อสร้างกฎ WHEN / IF / THEN-ELSE ตัวแรกของคุณ"
                            : "Click + in the sidebar to create a WHEN / IF / THEN-ELSE rule."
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
                Text(isTH ? "การทำงาน" : "Execution & Safety")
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

                LabeledContent("url-hook.toml") {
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

    private func ruleDetailView(rule: UrlHookRuleDTO) -> some View {
        VStack(spacing: 0) {
            Picker("Tab", selection: $ruleTab) {
                Text(isTH ? "เงื่อนไข" : "Trigger & Conditions").tag(RuleSubTab.triggerAndConditions)
                Text("\(isTH ? "Then" : "Then Links") (\(rule.thenLinks.count))").tag(RuleSubTab.thenLinks)
                Text("\(isTH ? "Else" : "Else Links") (\(rule.elseLinks.count))").tag(RuleSubTab.elseLinks)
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
            case .thenLinks:
                linksTab(rule: rule, isElse: false)
            case .elseLinks:
                linksTab(rule: rule, isElse: true)
            }
        }
    }

    private func triggerAndConditionsTab(rule: UrlHookRuleDTO) -> some View {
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
            }

            Section {
                Picker(
                    isTH ? "เหตุการณ์" : "Trigger",
                    selection: Binding(
                        get: { rule.trigger },
                        set: { next in capability.updateRule(id: rule.id) { $0.trigger = next } }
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

                if triggerSupportsTarget(rule.trigger) {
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
                    let exprError = RustRuntime.validateUrlHookConditionExpr(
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
                        $0.conditions.append(UrlHookConditionDTO(kind: UrlHookSystemIDs.appRunning, value: "", negate: false))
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
                        : "Leave empty to always run THEN links."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func conditionRow(rule: UrlHookRuleDTO, index: Int, cond: UrlHookConditionDTO) -> some View {
        let locale = AppLocale.effectiveLanguageCode()
        let isKnownSystem = cond.kind.hasPrefix("system.")
        let isPluginInstalled = pluginBus.allConditions.contains { $0.id == cond.kind }
        return HStack(spacing: 6) {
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
                Text(isTH ? "แอพเปิดอยู่" : "App Running").tag(UrlHookSystemIDs.appRunning)
                Text(isTH ? "แอพด้านหน้า" : "Frontmost App").tag(UrlHookSystemIDs.appFrontmost)
                Text(isTH ? "เพลงกำลังเล่น" : "Media Playing").tag(UrlHookSystemIDs.mediaPlaying)
                Text(isTH ? "โดเมนเบราว์เซอร์" : "Browser Domain").tag(UrlHookSystemIDs.browserDomain)
                Text(isTH ? "เสียบชาร์จ (AC)" : "On AC Power").tag(UrlHookSystemIDs.onACPower)
                ForEach(pluginBus.allConditions) { spec in
                    Text(spec.localizedLabel(for: locale)).tag(spec.id)
                }
                if !isKnownSystem && !isPluginInstalled {
                    Text("\(cond.kind) (\(isTH ? "ไม่ได้ติดตั้ง" : "Not Installed"))").tag(cond.kind)
                }
            }
            .labelsHidden()
            .frame(width: 148)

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

            if conditionNeedsValue(cond.kind) {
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

                if cond.kind == UrlHookSystemIDs.appRunning || cond.kind == UrlHookSystemIDs.appFrontmost {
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
    }

    private func linksTab(rule: UrlHookRuleDTO, isElse: Bool) -> some View {
        let links = isElse ? rule.elseLinks : rule.thenLinks
        let formatted = links.map(\.formattedEntry)
        return Form {
            if !isElse {
                Section {
                    LabeledContent(isTH ? "ดีเลย์ฐานก่อนยิงทุกลิงก์ (วินาที)" : "Base Delay (seconds)") {
                        SettingsDoubleField(
                            value: Binding(
                                get: { rule.delay },
                                set: { next in capability.updateRule(id: rule.id) { $0.delay = max(0, next) } }
                            ),
                            defaultValue: 0.0,
                            minimum: 0.0,
                            onCommit: {}
                        )
                        .frame(width: 90)
                    }
                }
            }

            Section {
                SettingsEditableListBox(
                    items: formatted,
                    emptyPlaceholder: isElse
                        ? (isTH ? "ไม่มีลิงก์ฝั่ง ELSE" : "No ELSE links configured")
                        : {
                            let sample = maitilsLinkExamples.first ?? "https://example.com"
                            return isTH
                                ? "เพิ่มลิงก์เช่น \(sample) | 1.5s"
                                : "Add links like \(sample) | 1.5s"
                        }(),
                    iconName: "link",
                    addPrompt: isTH ? "URL หรือ URL | วินาที (เช่น https://… | 1.5s)" : "URL or URL | delay (e.g. https://… | 1.5s)",
                    onAdd: { raw in
                        guard let parsed = HookLinkDTO.parseEntry(raw) else { return }
                        capability.updateRule(id: rule.id) {
                            if isElse {
                                $0.elseLinks.append(parsed)
                            } else {
                                $0.thenLinks.append(parsed)
                            }
                        }
                    },
                    onEdit: { oldEntry, newRaw in
                        guard let parsed = HookLinkDTO.parseEntry(newRaw) else { return }
                        capability.updateRule(id: rule.id) {
                            if isElse {
                                if let idx = $0.elseLinks.firstIndex(where: { $0.formattedEntry == oldEntry }) {
                                    $0.elseLinks[idx] = parsed
                                }
                            } else {
                                if let idx = $0.thenLinks.firstIndex(where: { $0.formattedEntry == oldEntry }) {
                                    $0.thenLinks[idx] = parsed
                                }
                            }
                        }
                    },
                    onRemove: { entry in
                        capability.updateRule(id: rule.id) {
                            if isElse {
                                $0.elseLinks.removeAll { $0.formattedEntry == entry }
                            } else {
                                $0.thenLinks.removeAll { $0.formattedEntry == entry }
                            }
                        }
                    }
                )
            } header: {
                HStack {
                    Text(isElse ? (isTH ? "ลิงก์ฝั่ง ELSE" : "ELSE Links") : (isTH ? "ลิงก์ฝั่ง THEN" : "THEN Links"))
                    Spacer()
                    if !pluginBus.allUrlActions.isEmpty {
                        PluginActionPickerMenu { exampleURL in
                            let link = HookLinkDTO(url: exampleURL, delay: 0.0)
                            capability.updateRule(id: rule.id) {
                                if isElse {
                                    $0.elseLinks.append(link)
                                } else {
                                    $0.thenLinks.append(link)
                                }
                            }
                        }
                    }
                }
                .textCase(nil)
            } footer: {
                if isElse {
                    Text(
                        isTH
                            ? "ลิงก์ฝั่งนี้จะทำงานเมื่อเงื่อนไขในแท็บ Trigger & Conditions เป็นเท็จ"
                            : "These links run when the rule's IF conditions evaluate to false."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func footerBar(ruleCount: Int) -> some View {
        HStack(spacing: 10) {
            SettingsHelpButton(
                text: {
                    let extras = maitilsLinkExamples
                    if extras.isEmpty {
                        return isTH
                            ? "สร้างกฎแบบ WHEN → IF → THEN / ELSE เพื่อเปิดลิงก์ภายนอก (https://, shortcuts://) แบบหน่วงเวลาได้"
                            : "Create WHEN → IF → THEN / ELSE rules launching external URLs (https://, shortcuts://) with staggered delays."
                    }
                    let joined = extras.joined(separator: ", ")
                    return isTH
                        ? "สร้างกฎแบบ WHEN → IF → THEN / ELSE โดยรองรับทั้งลิงก์ภายนอก (https://, shortcuts://) และลิงก์ภายใน (\(joined))"
                        : "Create WHEN → IF → THEN / ELSE rules launching external URLs (https://, shortcuts://) or in-process Maitils actions (\(joined))."
                }(),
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
                Text(isTH ? "สร้างกฎใหม่" : "New URL Hook Rule")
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
        Section(isTH ? "สื่อ (Media)" : "Media") {
            Text(triggerLabel(UrlHookSystemIDs.mediaPlay)).tag(UrlHookSystemIDs.mediaPlay)
            Text(triggerLabel(UrlHookSystemIDs.mediaPause)).tag(UrlHookSystemIDs.mediaPause)
        }
        Section(isTH ? "แอพ (App Lifecycle)" : "App Lifecycle") {
            Text(triggerLabel(UrlHookSystemIDs.appLaunch)).tag(UrlHookSystemIDs.appLaunch)
            Text(triggerLabel(UrlHookSystemIDs.appQuit)).tag(UrlHookSystemIDs.appQuit)
            Text(triggerLabel(UrlHookSystemIDs.appFocus)).tag(UrlHookSystemIDs.appFocus)
        }
        Section(isTH ? "พลังงาน (Power)" : "Power") {
            Text(triggerLabel(UrlHookSystemIDs.powerAC)).tag(UrlHookSystemIDs.powerAC)
            Text(triggerLabel(UrlHookSystemIDs.powerBattery)).tag(UrlHookSystemIDs.powerBattery)
            Text(triggerLabel(UrlHookSystemIDs.powerWake)).tag(UrlHookSystemIDs.powerWake)
        }
        ForEach(groupedTriggers.keys.sorted(), id: \.self) { groupName in
            Section(groupName) {
                ForEach(groupedTriggers[groupName] ?? []) { spec in
                    Text(spec.localizedLabel(for: locale)).tag(spec.id)
                }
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

    private func ensureValidSelection(rules: [UrlHookRuleDTO]) {
        if let selectedRuleID, rules.contains(where: { $0.id == selectedRuleID }) {
            return
        }
        selectedRuleID = rules.first?.id
    }

    private func triggerSymbol(_ trigger: String) -> String {
        switch trigger {
        case UrlHookSystemIDs.mediaPlay, UrlHookSystemIDs.mediaPause: return "music.note"
        case UrlHookSystemIDs.appLaunch, UrlHookSystemIDs.appQuit, UrlHookSystemIDs.appFocus: return "app.badge"
        case UrlHookSystemIDs.powerAC, UrlHookSystemIDs.powerBattery, UrlHookSystemIDs.powerWake: return "bolt.fill"
        default:
            if let spec = pluginBus.allTriggers.first(where: { $0.id == trigger }), !spec.systemImage.isEmpty {
                return spec.systemImage
            }
            return "link"
        }
    }

    private func triggerLabel(_ trigger: String) -> String {
        switch trigger {
        case UrlHookSystemIDs.mediaPlay: return isTH ? "เพลงเริ่มเล่น (Play)" : "Media Play"
        case UrlHookSystemIDs.mediaPause: return isTH ? "เพลงหยุด (Pause)" : "Media Pause"
        case UrlHookSystemIDs.appLaunch: return isTH ? "เปิดแอพ" : "App Launched"
        case UrlHookSystemIDs.appQuit: return isTH ? "ปิดแอพ" : "App Quit"
        case UrlHookSystemIDs.appFocus: return isTH ? "สลับโฟกัสแอพ" : "App Focused"
        case UrlHookSystemIDs.powerAC: return isTH ? "เสียบสายชาร์จ (AC)" : "AC Power Connected"
        case UrlHookSystemIDs.powerBattery: return isTH ? "ถอดสายชาร์จ (แบต)" : "Switched to Battery"
        case UrlHookSystemIDs.powerWake: return isTH ? "เครื่องตื่นจาก Sleep" : "System Wake"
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
        case UrlHookSystemIDs.appRunning, UrlHookSystemIDs.appFrontmost, UrlHookSystemIDs.browserDomain:
            return true
        case UrlHookSystemIDs.mediaPlaying, UrlHookSystemIDs.onACPower:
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
        case UrlHookSystemIDs.browserDomain: return "youtube.com"
        case UrlHookSystemIDs.appRunning, UrlHookSystemIDs.appFrontmost: return "com.microsoft.VSCode"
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
