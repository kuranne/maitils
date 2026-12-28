import MaitilsBridge
import SwiftUI

/// Apple Terminal Profiles-inspired master-detail settings UI for `URL Hook` (`url-hook`, `v0.2.0`).
struct UrlHookSettingsView: View {
    private enum RuleSubTab: String, CaseIterable, Identifiable {
        case triggerAndConditions
        case thenLinks
        case elseLinks

        var id: String { rawValue }
    }

    @ObservedObject var capability: UrlHookCapability
    @ObservedObject private var installedPlugins = InstalledPluginRegistry.shared
    let openShortcuts: @MainActor () -> Void
    let toggleSummary: @MainActor () -> String?
    let onUninstall: @MainActor () -> Void

    private var hasWorkspaceFlow: Bool { installedPlugins.isInstalled("workspace-flow") }
    private var hasAgentNoti: Bool { installedPlugins.isAnyInstalled(["agent-noti", "agent-meter"]) }
    private var hasKeepAwake: Bool { installedPlugins.isInstalled("keep-awake") }
    private var hasMusicSpotlight: Bool { installedPlugins.isInstalled("music-spotlight") }

    private var maitilsLinkExamples: [String] {
        var links: [String] = []
        if hasWorkspaceFlow { links.append("maitils://workspace/coding") }
        if hasKeepAwake { links.append("maitils://keep-awake/on") }
        if hasMusicSpotlight { links.append("maitils://music/pause") }
        return links
    }

    private func isWorkspaceTrigger(_ trigger: String) -> Bool {
        trigger == "workspace_enter" || trigger == "workspace_exit" || trigger == "dock_switch"
    }

    private func missingTriggerPluginName(_ trigger: String) -> String? {
        if isWorkspaceTrigger(trigger) && !hasWorkspaceFlow { return "Workspace Flow" }
        if trigger.hasPrefix("agent_") && !hasAgentNoti { return "Agent Noti" }
        return nil
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedRuleID: String?
    @State private var showingSettings: Bool = false
    @State private var ruleTab: RuleSubTab = .triggerAndConditions
    @State private var showCreateSheet: Bool = false
    @State private var draftRuleName: String = ""
    @State private var draftRuleTrigger: String = "media_play"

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

            Button {
                showingSettings.toggle()
            } label: {
                Label(isTH ? "ตั้งค่า" : "Settings", systemImage: showingSettings ? "gearshape.fill" : "gearshape")
            }
            .controlSize(.small)
            .tint(showingSettings ? .accentColor : nil)
            .buttonStyle(.bordered)

            Toggle("Enable URL Hook", isOn: $capability.isEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
                                            .font(.callout.weight(rule.enabled ? .regular : .light))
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
                                        .fill(isSelected ? Color.accentColor : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(6)
            }

            Divider()

            HStack(spacing: 2) {
                Button {
                    draftRuleName = ""
                    draftRuleTrigger = "media_play"
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.plain)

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
                }
                .buttonStyle(.plain)
                .disabled(selectedRuleID == nil)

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
        .background(paneSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(paneBorder, lineWidth: 1)
        )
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
        .background(paneSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(paneBorder, lineWidth: 1)
        )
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
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    TextField(
                        isTH ? "ชื่อกฎ" : "Rule name",
                        text: Binding(
                            get: { rule.name },
                            set: { next in capability.updateRule(id: rule.id) { $0.name = next } }
                        )
                    )
                    .textFieldStyle(.roundedBorder)

                    Toggle(
                        isTH ? "เปิดใช้งาน" : "Enabled",
                        isOn: Binding(
                            get: { rule.enabled },
                            set: { next in capability.updateRule(id: rule.id) { $0.enabled = next } }
                        )
                    )
                    .toggleStyle(.switch)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(isTH ? "WHEN — เหตุการณ์" : "WHEN — Trigger")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Picker(
                            "Trigger",
                            selection: Binding(
                                get: { rule.trigger },
                                set: { next in capability.updateRule(id: rule.id) { $0.trigger = next } }
                            )
                        ) {
                            Section(isTH ? "สื่อ (Media)" : "Media") {
                                Text(triggerLabel("media_play")).tag("media_play")
                                Text(triggerLabel("media_pause")).tag("media_pause")
                            }
                            Section(isTH ? "แอพ (App Lifecycle)" : "App Lifecycle") {
                                Text(triggerLabel("app_launch")).tag("app_launch")
                                Text(triggerLabel("app_quit")).tag("app_quit")
                                Text(triggerLabel("app_focus")).tag("app_focus")
                            }
                            if hasWorkspaceFlow {
                                Section("Workspace Flow") {
                                    Text(triggerLabel("workspace_enter")).tag("workspace_enter")
                                    Text(triggerLabel("workspace_exit")).tag("workspace_exit")
                                    Text(triggerLabel("dock_switch")).tag("dock_switch")
                                }
                            } else if isWorkspaceTrigger(rule.trigger) {
                                Section("Workspace Flow") {
                                    Text("\(triggerLabel(rule.trigger)) (\(isTH ? "ไม่ได้ติดตั้ง" : "Not Installed"))")
                                        .tag(rule.trigger)
                                }
                            }
                            Section(isTH ? "พลังงาน (Power)" : "Power") {
                                Text(triggerLabel("power_ac")).tag("power_ac")
                                Text(triggerLabel("power_battery")).tag("power_battery")
                                Text(triggerLabel("system_wake")).tag("system_wake")
                            }
                            if hasAgentNoti {
                                Section("AI Agents (Agent Noti)") {
                                    Text(triggerLabel("agent_active")).tag("agent_active")
                                    Text(triggerLabel("agent_completed")).tag("agent_completed")
                                    Text(triggerLabel("agent_needs_input")).tag("agent_needs_input")
                                    Text(triggerLabel("agent_error")).tag("agent_error")
                                }
                            } else if rule.trigger.hasPrefix("agent_") {
                                Section("AI Agents (Agent Noti)") {
                                    Text("\(triggerLabel(rule.trigger)) (\(isTH ? "ไม่ได้ติดตั้ง" : "Not Installed"))")
                                        .tag(rule.trigger)
                                }
                            }
                        }
                        .labelsHidden()
                    }

                    if let missingName = missingTriggerPluginName(rule.trigger) {
                        Text(
                            isTH
                                ? "ต้องติดตั้งปลั๊กอิน \(missingName) เพื่อให้กฎนี้ทำงาน"
                                : "Requires \(missingName) plugin to trigger."
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }

                    if triggerSupportsTarget(rule.trigger) {
                        HStack(spacing: 8) {
                            TextField(
                                triggerTargetPlaceholder(rule.trigger),
                                text: Binding(
                                    get: { rule.triggerTarget },
                                    set: { next in capability.updateRule(id: rule.id) { $0.triggerTarget = next } }
                                )
                            )
                            .textFieldStyle(.roundedBorder)

                            if rule.trigger.hasPrefix("app_") {
                                Button(isTH ? "เลือกแอพ…" : "Pick App…") {
                                    if let picked = capability.pickAppBundleID() {
                                        capability.updateRule(id: rule.id) { $0.triggerTarget = picked }
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(isTH ? "IF — เงื่อนไข (ว่าง = ทำงานฝั่ง THEN เสมอ)" : "IF — Conditions (empty = always run THEN)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker(
                            "Match",
                            selection: Binding(
                                get: { rule.matchMode },
                                set: { next in capability.updateRule(id: rule.id) { $0.matchMode = next } }
                            )
                        ) {
                            Text(isTH ? "ทั้งหมด (ALL)" : "All").tag("all")
                            Text(isTH ? "ข้อใดก็ได้ (ANY)" : "Any").tag("any")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 140)
                    }

                    ForEach(Array(rule.conditions.enumerated()), id: \.element.id) { idx, cond in
                        conditionRow(rule: rule, index: idx, cond: cond)
                    }

                    Button {
                        capability.updateRule(id: rule.id) {
                            $0.conditions.append(UrlHookConditionDTO(kind: "app_running", value: "", negate: false))
                        }
                    } label: {
                        Label(isTH ? "เพิ่มเงื่อนไข" : "Add Condition", systemImage: "plus.circle")
                    }
                    .controlSize(.small)
                }
            }
            .padding(16)
        }
    }

    private func conditionRow(rule: UrlHookRuleDTO, index: Int, cond: UrlHookConditionDTO) -> some View {
        HStack(spacing: 6) {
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
                Text(isTH ? "แอพเปิดอยู่" : "App Running").tag("app_running")
                Text(isTH ? "แอพด้านหน้า" : "Frontmost App").tag("frontmost_app")
                Text(isTH ? "เพลงกำลังเล่น" : "Media Playing").tag("media_playing")
                Text(isTH ? "โดเมนเบราว์เซอร์" : "Browser Domain").tag("browser_domain")
                if hasWorkspaceFlow {
                    Text("Active Workspace").tag("active_workspace")
                } else if cond.kind == "active_workspace" {
                    Text("Active Workspace (\(isTH ? "ไม่ได้ติดตั้ง" : "Not Installed"))").tag("active_workspace")
                }
                Text(isTH ? "เสียบชาร์จ (AC)" : "On AC Power").tag("on_ac_power")
                if hasAgentNoti {
                    Text(isTH ? "Agent กำลังทำงาน" : "Agent Active").tag("agent_active")
                } else if cond.kind == "agent_active" {
                    Text(isTH ? "Agent กำลังทำงาน (ไม่ได้ติดตั้ง)" : "Agent Active (Not Installed)").tag("agent_active")
                }
            }
            .labelsHidden()
            .frame(width: 140)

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
            .frame(width: 72)

            if conditionNeedsValue(cond.kind) {
                TextField(
                    conditionPlaceholder(cond.kind),
                    text: Binding(
                        get: { cond.value },
                        set: { next in
                            capability.updateRule(id: rule.id) {
                                guard $0.conditions.indices.contains(index) else { return }
                                $0.conditions[index].value = next
                            }
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)

                if cond.kind == "app_running" || cond.kind == "frontmost_app" {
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
            }
            .buttonStyle(.plain)
        }
    }

    private func linksTab(rule: UrlHookRuleDTO, isElse: Bool) -> some View {
        let links = isElse ? rule.elseLinks : rule.thenLinks
        let formatted = links.map(\.formattedEntry)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !isElse {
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
                } else {
                    Text(
                        isTH
                            ? "ลิงก์ฝั่งนี้จะทำงานเมื่อเงื่อนไขในแท็บ Trigger & Conditions เป็นเท็จ"
                            : "These links run when the rule's IF conditions evaluate to false."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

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
            }
            .padding(16)
        }
    }

    private func footerBar(ruleCount: Int) -> some View {
        HStack(spacing: 10) {
            HoverInfoButton(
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
                systemImage: "questionmark.circle",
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
        VStack(alignment: .leading, spacing: 12) {
            Text(isTH ? "สร้างกฎใหม่" : "New URL Hook Rule")
                .font(.headline)

            TextField(isTH ? "เช่น Coding Music, Meeting Focus" : "e.g. Coding Music, Meeting Focus", text: $draftRuleName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commitCreateRule() }

            Picker(isTH ? "เหตุการณ์เริ่มต้น" : "Trigger", selection: $draftRuleTrigger) {
                Text(triggerLabel("media_play")).tag("media_play")
                Text(triggerLabel("media_pause")).tag("media_pause")
                Text(triggerLabel("app_launch")).tag("app_launch")
                Text(triggerLabel("app_quit")).tag("app_quit")
                Text(triggerLabel("app_focus")).tag("app_focus")
                if hasWorkspaceFlow {
                    Text(triggerLabel("workspace_enter")).tag("workspace_enter")
                    Text(triggerLabel("workspace_exit")).tag("workspace_exit")
                    Text(triggerLabel("dock_switch")).tag("dock_switch")
                }
                Text(triggerLabel("power_ac")).tag("power_ac")
                Text(triggerLabel("power_battery")).tag("power_battery")
                Text(triggerLabel("system_wake")).tag("system_wake")
                if hasAgentNoti {
                    Text(triggerLabel("agent_active")).tag("agent_active")
                    Text(triggerLabel("agent_completed")).tag("agent_completed")
                    Text(triggerLabel("agent_needs_input")).tag("agent_needs_input")
                    Text(triggerLabel("agent_error")).tag("agent_error")
                }
            }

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
        }
        .padding(18)
        .frame(width: 340)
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
        case "media_play", "media_pause": return "music.note"
        case "app_launch", "app_quit", "app_focus": return "app.badge"
        case "workspace_enter", "workspace_exit", "dock_switch": return "rectangle.3.group"
        case "power_ac", "power_battery", "system_wake": return "bolt.fill"
        case "agent_active", "agent_completed", "agent_needs_input", "agent_error": return "bell.badge.waveform"
        default: return "link"
        }
    }

    private func triggerLabel(_ trigger: String) -> String {
        switch trigger {
        case "media_play": return isTH ? "เพลงเริ่มเล่น (Play)" : "Media Play"
        case "media_pause": return isTH ? "เพลงหยุด (Pause)" : "Media Pause"
        case "app_launch": return isTH ? "เปิดแอพ" : "App Launched"
        case "app_quit": return isTH ? "ปิดแอพ" : "App Quit"
        case "app_focus": return isTH ? "สลับโฟกัสแอพ" : "App Focused"
        case "workspace_enter": return isTH ? "เข้า Workspace" : "Workspace Entered"
        case "workspace_exit": return isTH ? "ออก Workspace" : "Workspace Exited"
        case "dock_switch": return isTH ? "เปลี่ยน Dock Profile" : "Dock Profile Switched"
        case "power_ac": return isTH ? "เสียบสายชาร์จ (AC)" : "AC Power Connected"
        case "power_battery": return isTH ? "ถอดสายชาร์จ (แบต)" : "Switched to Battery"
        case "system_wake": return isTH ? "เครื่องตื่นจาก Sleep" : "System Wake"
        case "agent_active": return isTH ? "Agent เริ่มทำงาน" : "Agent Active (Working)"
        case "agent_completed": return isTH ? "Agent ทำงานเสร็จ" : "Agent Completed"
        case "agent_needs_input": return isTH ? "Agent รอการยืนยัน / ถามคำถาม" : "Agent Needs Input / Approval"
        case "agent_error": return isTH ? "Agent เกิดข้อผิดพลาด" : "Agent Error"
        default: return trigger
        }
    }

    private func triggerSupportsTarget(_ trigger: String) -> Bool {
        trigger.hasPrefix("app_") || trigger.hasPrefix("workspace_") || trigger == "dock_switch" || trigger.hasPrefix("agent_")
    }

    private func triggerTargetPlaceholder(_ trigger: String) -> String {
        if trigger.hasPrefix("agent_") {
            return isTH
                ? "กรองตามชื่อ Agent (antigravity, claude, codex; ว่าง = ทุกตัว)"
                : "Optional agent source (antigravity, claude, codex; blank = any)"
        }
        if trigger.hasPrefix("app_") {
            return isTH ? "กรองตาม Bundle ID / ชื่อแอพ (ว่าง = ทุกแอพ)" : "Optional app bundle ID or name (blank = any)"
        }
        if trigger == "dock_switch" {
            return isTH ? "กรองตาม Dock Profile ID (ว่าง = ทุกอัน)" : "Optional Dock profile ID (blank = any)"
        }
        return isTH ? "กรองตาม Workspace ID (ว่าง = ทุกอัน)" : "Optional Workspace ID (blank = any)"
    }

    private func conditionNeedsValue(_ kind: String) -> Bool {
        kind != "media_playing" && kind != "on_ac_power" && kind != "agent_active"
    }

    private func conditionPlaceholder(_ kind: String) -> String {
        switch kind {
        case "browser_domain": return "youtube.com"
        case "active_workspace": return "coding"
        default: return "com.microsoft.VSCode"
        }
    }

    private var paneSurface: Color {
        colorScheme == .dark
            ? Color(nsColor: .controlBackgroundColor).opacity(0.45)
            : Color(nsColor: .controlBackgroundColor).opacity(0.8)
    }

    private var paneBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.08)
    }
}
