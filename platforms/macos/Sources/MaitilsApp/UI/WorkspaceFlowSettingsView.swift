import AppKit
import MaitilsBridge
import SwiftUI

/// Apple Terminal Profiles-inspired master-detail settings UI for `Workspace Flow`.
///
/// Single left sidebar groups **Workspaces** and **Dock Profiles** with minimal SF Symbols
/// and a bottom `+ | − | ••• | Apply` bar; the right pane switches cleanly between
/// Workspace sub-tabs (`General` | `Environment` | `Apps & Hooks`), Dock Profile inspection,
/// and a dedicated top-bar **Settings** view.
struct WorkspaceFlowSettingsView: View {
    private enum SidebarSelection: Hashable {
        case workspace(String)
        case dock(String)
    }

    private enum WorkspaceSubTab: String, CaseIterable, Identifiable {
        case general
        case environment
        case appsAndHooks

        var id: String { rawValue }
    }

    private enum CreateModalMode: String, Identifiable {
        case workspace
        case dock

        var id: String { rawValue }
    }

    @Bindable var capability: WorkspaceFlowCapability
    private let pluginBus = PluginBus.shared
    let openShortcuts: @MainActor () -> Void
    let toggleSummary: @MainActor () -> String?
    let onUninstall: @MainActor () -> Void

    private var urlActionExamples: [String] {
        Array(pluginBus.allUrlActions.prefix(2).map(\.spec.example))
    }

    private var onEnterURLPrompt: String {
        (urlActionExamples + ["https://…"]).joined(separator: ", ")
    }

    private var onExitURLPrompt: String {
        (urlActionExamples + ["https://…"]).joined(separator: ", ")
    }

    @State private var selection: SidebarSelection?
    @State private var hoveredSidebarItem: SidebarSelection?
    @State private var showingSettings: Bool = false
    @State private var workspaceTab: WorkspaceSubTab = .general
    @State private var createModalMode: CreateModalMode?
    @State private var createDraftName: String = ""
    @State private var editingSidebarItem: SidebarSelection?
    @State private var editingSidebarDraft: String = ""
    @FocusState private var isSidebarEditFocused: Bool

    private var isTH: Bool { AppLocale.effectiveLanguageCode() == "th" }

    var body: some View {
        let workspaces = capability.listWorkspaces()
        let dockProfiles = capability.listDockProfileIDs()

        VStack(spacing: 0) {
            headerBar

            Divider()

            HStack(spacing: 12) {
                sidebar(workspaces: workspaces, dockProfiles: dockProfiles)
                    .frame(width: 220)

                detailPane(workspaces: workspaces, dockProfiles: dockProfiles)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            footerBar
        }
        .background(SettingsCanvasBackground())
        .onAppear {
            ensureValidSelection(workspaces: workspaces, dockProfiles: dockProfiles)
        }
        .onChange(of: workspaces.map(\.id)) { _, _ in
            ensureValidSelection(workspaces: capability.listWorkspaces(), dockProfiles: capability.listDockProfileIDs())
        }
        .onChange(of: dockProfiles) { _, _ in
            ensureValidSelection(workspaces: capability.listWorkspaces(), dockProfiles: capability.listDockProfileIDs())
        }
        .sheet(item: $createModalMode) { mode in
            createSheet(mode: mode)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            SettingsIconBadge(systemImage: "rectangle.3.group", tint: .blue, size: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text(isTH ? "Workspace Flow" : "Workspace Flow")
                    .font(.headline)
                SettingsStatusText(text: capability.lastActionNote, isWarning: capability.statusIsWarning)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button {
                capability.showSwitcher()
            } label: {
                Label(isTH ? "ตัวสลับ…" : "Switcher…", systemImage: "magnifyingglass")
            }
            .controlSize(.small)

            settingsToolbarButton

            Toggle("Enable Workspace Flow", isOn: $capability.isEnabled)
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

    private func sidebar(workspaces: [WorkspaceProfileDTO], dockProfiles: [String]) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    sidebarSectionHeader(isTH ? "Workspaces" : "WORKSPACES")
                    if workspaces.isEmpty {
                        Text(isTH ? "ยังไม่มี Workspace" : "No workspaces yet")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(workspaces.map { (key: "workspace:\($0.id)", ws: $0) }, id: \.key) { entry in
                            let ws = entry.ws
                            let item = SidebarSelection.workspace(ws.id)
                            let isActive = (ws.id == capability.activeWorkspaceID)
                            let isSelected = (!showingSettings && selection == item)
                            let scheme = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "maitils-dev" : "maitils"
                            let wsURL = "\(scheme)://kuranne/workspace-flow/enter/\(ws.id)"
                            if editingSidebarItem == item {
                                sidebarEditRow(systemImage: "rectangle.3.group")
                            } else {
                                sidebarRow(
                                    item: item,
                                    title: ws.name,
                                    subtitle: isActive ? (isTH ? "กำลังใช้งาน" : "Active") : (ws.dockProfile.isEmpty ? nil : ws.dockProfile),
                                    systemImage: "rectangle.3.group",
                                    isActive: isActive,
                                    isSelected: isSelected,
                                    onDoubleClick: {
                                        startSidebarRename(item: item, initialName: ws.name)
                                    }
                                ) {
                                    NSApp.keyWindow?.makeFirstResponder(nil)
                                    showingSettings = false
                                    selection = item
                                }
                                .contextMenu {
                                    Button(isTH ? "แก้ไข" : "Edit") {
                                        startSidebarRename(item: item, initialName: ws.name)
                                    }
                                    Button(isTH ? "สลับไป Workspace นี้" : "Switch to Workspace") {
                                        capability.activateWorkspace(id: ws.id, toggleIfActive: false)
                                    }
                                    Button(isTH ? "คัดลอก URL" : "Copy URL") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(wsURL, forType: .string)
                                    }
                                    Button(isTH ? "เปิดไฟล์ TOML" : "Open TOML") {
                                        if let url = capability.workspaceStore.fileURL(for: ws.id) {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                    Divider()
                                    Button(isTH ? "ลบ" : "Delete", role: .destructive) {
                                        capability.deleteWorkspace(id: ws.id)
                                        if selection == item {
                                            selection = nil
                                        }
                                    }
                                }
                                .accessibilityAction(named: Text(isTH ? "แก้ไข" : "Edit")) {
                                    startSidebarRename(item: item, initialName: ws.name)
                                }
                                .accessibilityAction(named: Text(isTH ? "ลบ" : "Delete")) {
                                    capability.deleteWorkspace(id: ws.id)
                                    if selection == item {
                                        selection = nil
                                    }
                                }
                            }
                        }
                    }

                    sidebarSectionHeader(isTH ? "Dock Profiles" : "DOCK PROFILES")
                        .padding(.top, 8)
                    if dockProfiles.isEmpty {
                        Text(isTH ? "ยังไม่มี Dock Profile" : "No Dock profiles yet")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(dockProfiles.map { (key: "dock:\($0)", id: $0) }, id: \.key) { entry in
                            let profileID = entry.id
                            let item = SidebarSelection.dock(profileID)
                            let isActive = (profileID == capability.activeDockProfile)
                            let isSelected = (!showingSettings && selection == item)
                            let isOriginal = (profileID == DockManager.originalProfileID)
                            let scheme = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "maitils-dev" : "maitils"
                            let dockURL = "\(scheme)://kuranne/workspace-flow/dock/\(profileID)"
                            if editingSidebarItem == item {
                                sidebarEditRow(systemImage: "dock.rectangle")
                            } else {
                                sidebarRow(
                                    item: item,
                                    title: profileID,
                                    subtitle: isActive ? (isTH ? "กำลังใช้งาน" : "Active") : nil,
                                    systemImage: "dock.rectangle",
                                    isActive: isActive,
                                    isSelected: isSelected,
                                    onDoubleClick: isOriginal ? nil : {
                                        startSidebarRename(item: item, initialName: profileID)
                                    }
                                ) {
                                    NSApp.keyWindow?.makeFirstResponder(nil)
                                    showingSettings = false
                                    selection = item
                                }
                                .contextMenu {
                                    if !isOriginal {
                                        Button(isTH ? "แก้ไข" : "Edit") {
                                            startSidebarRename(item: item, initialName: profileID)
                                        }
                                    }
                                    Button(isTH ? "ใช้งาน" : "Apply") {
                                        capability.applyDockProfile(id: profileID)
                                    }
                                    if !isOriginal {
                                        Button(isTH ? "อัปเดตจาก Dock ปัจจุบัน" : "Update from Current Dock") {
                                            capability.updateDockProfile(id: profileID)
                                        }
                                    }
                                    Button(isTH ? "คัดลอก URL" : "Copy URL") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(dockURL, forType: .string)
                                    }
                                    if !isOriginal {
                                        Divider()
                                        Button(isTH ? "ลบ" : "Delete", role: .destructive) {
                                            capability.deleteDockProfile(id: profileID)
                                            if selection == item {
                                                selection = nil
                                            }
                                        }
                                    }
                                }
                                .accessibilityAction(named: Text(isTH ? "ใช้งาน" : "Apply")) {
                                    capability.applyDockProfile(id: profileID)
                                }
                            }
                        }
                    }
                }
                .padding(6)
            }
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])

            Divider()

            sidebarBottomBar
        }
        .settingsPaneCard()
        .onChange(of: isSidebarEditFocused) { _, focused in
            if editingSidebarItem != nil && !focused {
                commitSidebarRename()
            }
        }
    }

    private func sidebarEditRow(systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 20)
            TextField("", text: $editingSidebarDraft)
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($isSidebarEditFocused)
                .onSubmit(commitSidebarRename)
                .onExitCommand(perform: cancelSidebarRename)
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
    }

    private func startSidebarRename(item: SidebarSelection, initialName: String) {
        showingSettings = false
        selection = item
        editingSidebarItem = item
        editingSidebarDraft = initialName
        Task { @MainActor in
            isSidebarEditFocused = true
        }
    }

    private func cancelSidebarRename() {
        editingSidebarItem = nil
        editingSidebarDraft = ""
        isSidebarEditFocused = false
    }

    private func commitSidebarRename() {
        guard let item = editingSidebarItem else { return }
        let trimmed = editingSidebarDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingSidebarItem = nil
        editingSidebarDraft = ""
        isSidebarEditFocused = false
        guard !trimmed.isEmpty else { return }
        switch item {
        case .workspace(let oldID):
            if let newID = capability.renameWorkspace(oldID: oldID, to: trimmed) {
                selection = .workspace(newID)
            }
        case .dock(let oldID):
            if let newID = capability.renameDockProfile(oldID: oldID, to: trimmed) {
                selection = .dock(newID)
            }
        }
    }

    private func sidebarSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }

    private func sidebarRow(
        item: SidebarSelection,
        title: String,
        subtitle: String?,
        systemImage: String,
        isActive: Bool,
        isSelected: Bool,
        onDoubleClick: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = (!isSelected && hoveredSidebarItem == item)
        return HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? .white : (isActive ? Color.accentColor : .secondary))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(isSelected ? .bold : (isActive ? .semibold : .regular)))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 2)

            if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? .white : Color.accentColor)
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
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2, let onDoubleClick {
                onDoubleClick()
            } else {
                action()
            }
        }
        .onHover { hovering in
            if hovering {
                hoveredSidebarItem = item
            } else if hoveredSidebarItem == item {
                hoveredSidebarItem = nil
            }
        }
    }

    private var sidebarBottomBar: some View {
        HStack(spacing: 2) {
            Menu {
                Button(isTH ? "สร้าง Workspace ใหม่…" : "New Workspace…") {
                    createDraftName = ""
                    createModalMode = .workspace
                }
                Button(isTH ? "บันทึก Dock ปัจจุบัน…" : "Capture Current Dock…") {
                    createDraftName = ""
                    createModalMode = .dock
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button {
                deleteSelected()
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selection == nil)
            .opacity(selection == nil ? 0.35 : 1)
            .help(isTH ? "ลบรายการที่เลือก" : "Delete selected item")

            Menu {
                switch selection {
                case .workspace(let id):
                    Button(isTH ? "อัปเดตจากค่าปัจจุบัน" : "Update from Current") {
                        capability.updateWorkspaceFromCurrent(id: id)
                    }
                    Button(isTH ? "แก้ไฟล์ TOML…" : "Edit TOML…") {
                        capability.openWorkspaceTOML(id: id)
                    }
                    Divider()
                    Button(isTH ? "เปิดโฟลเดอร์ Workspaces" : "Reveal Workspaces Folder") {
                        capability.revealWorkspacesDir()
                    }
                case .dock(let id):
                    Button(isTH ? "อัปเดตจาก Dock ปัจจุบัน" : "Update from Current Dock") {
                        capability.updateDockProfile(id: id)
                    }
                    Button(isTH ? "เพิ่มตัวคั่นใน Dock" : "Add Spacer to Live Dock") {
                        capability.addSpacerToDock()
                    }
                    Divider()
                    Button(isTH ? "คืนค่า Dock เดิม" : "Restore Original Dock") {
                        capability.restoreOriginalDock()
                    }
                    .disabled(!capability.dockManager.hasOriginalBackup)
                    Button(isTH ? "เปิดโฟลเดอร์ Dock Profiles" : "Reveal Profiles Folder") {
                        capability.revealDockProfilesDir()
                    }
                case nil:
                    Button(isTH ? "เปิดโฟลเดอร์ Workspaces" : "Reveal Workspaces Folder") {
                        capability.revealWorkspacesDir()
                    }
                    Button(isTH ? "เปิดโฟลเดอร์ Dock Profiles" : "Reveal Profiles Folder") {
                        capability.revealDockProfilesDir()
                    }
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

            primarySidebarActionButton
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var primarySidebarActionButton: some View {
        switch selection {
        case .workspace(let id):
            let isActive = (id == capability.activeWorkspaceID)
            Button(isActive ? (isTH ? "ปิด" : "Close") : (isTH ? "ใช้งาน" : "Apply")) {
                if isActive {
                    capability.closeActiveWorkspace()
                } else {
                    capability.activateWorkspace(id: id, toggleIfActive: false)
                }
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled(!capability.isEnabled)
        case .dock(let id):
            Button(isTH ? "ใช้งาน" : "Apply") {
                capability.applyDockProfile(id: id)
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled(!capability.isEnabled)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private func detailPane(workspaces: [WorkspaceProfileDTO], dockProfiles: [String]) -> some View {
        Group {
            if showingSettings {
                settingsDetailView
            } else if case .workspace(let wsID) = selection,
                      let ws = workspaces.first(where: { $0.id == wsID }) ?? capability.loadWorkspace(id: wsID) {
                workspaceDetailView(ws: ws, dockProfiles: dockProfiles)
                    .id(ws.id)
            } else if case .dock(let dockID) = selection {
                dockDetailView(dockID: dockID)
                    .id(dockID)
            } else {
                ContentUnavailableView(
                    isTH ? "ยังไม่ได้เลือกรายการ" : "No Selection",
                    systemImage: "rectangle.3.group",
                    description: Text(
                        isTH
                            ? "กด + ด้านล่างซ้ายเพื่อสร้าง Workspace หรือบันทึก Dock Profile"
                            : "Click + in the sidebar to create a Workspace or capture a Dock Profile."
                    )
                )
            }
        }
        .settingsPaneCard()
    }

    private var settingsDetailView: some View {
        Form {
            Section {
                Toggle(
                    isTH ? "แสดงแถบแจ้งเตือนเหนือ Dock" : "Show HUD Above Dock",
                    isOn: $capability.showSwitchHud
                )

                Toggle(isOn: $capability.allowUrlTriggers) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isTH ? "อนุญาตการสั่งงานผ่านลิงก์ URL" : "Allow URL Scheme Triggers")
                        SettingsInlineDescription(
                            text: isTH
                                ? "อนุญาตให้แอพหรือลิงก์ภายนอกเรียกใช้ maitils://kuranne/workspace-flow/enter|toggle|dock|switcher ได้ (ปิดไว้เป็นค่าเริ่มต้น และไม่รัน shell hooks จาก URL)"
                                : "Allows external apps and links to trigger maitils://kuranne/workspace-flow/enter|toggle|dock|switcher. Disabled by default; shell hooks never run from URL triggers."
                        )
                    }
                }

                Toggle(isOn: $capability.allowShellHooks) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isTH ? "อนุญาตการรัน Shell Hooks" : "Allow Shell Hooks")
                        SettingsInlineDescription(
                            text: isTH
                                ? "เมื่อเปิดไว้ คำสั่ง on_enter_shell และ on_exit_shell ในไฟล์ TOML ของ Workspace จะทำงานผ่าน /bin/zsh -lc"
                                : "When enabled, on_enter_shell and on_exit_shell commands in workspace TOML files run via /bin/zsh -lc."
                        )
                    }
                }
            } header: {
                Text(isTH ? "การตั้งค่าทั่วไป" : "Workspace Flow Settings")
            }

            Section {
                LabeledContent(isTH ? "สำรอง Dock เดิม" : "Original Dock Backup") {
                    HStack(spacing: 8) {
                        SettingsStatusText(
                            text: capability.dockManager.hasOriginalBackup
                                ? (isTH ? "พร้อมคืนค่า" : "Saved")
                                : (isTH ? "ยังไม่ได้บันทึก" : "None yet"),
                            isWarning: false
                        )
                        Button(isTH ? "คืนค่า Dock เดิม" : "Restore Original") {
                            capability.restoreOriginalDock()
                        }
                        .controlSize(.small)
                        .disabled(!capability.dockManager.hasOriginalBackup)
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
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func workspaceDetailView(ws: WorkspaceProfileDTO, dockProfiles: [String]) -> some View {
        VStack(spacing: 0) {
            Picker("Tab", selection: $workspaceTab) {
                Text(isTH ? "ทั่วไป" : "General").tag(WorkspaceSubTab.general)
                Text(isTH ? "สภาพแวดล้อม" : "Environment").tag(WorkspaceSubTab.environment)
                Text(isTH ? "แอพ & Hooks" : "Apps & Hooks").tag(WorkspaceSubTab.appsAndHooks)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            switch workspaceTab {
            case .general:
                workspaceGeneralTab(ws: ws, dockProfiles: dockProfiles)
            case .environment:
                workspaceEnvironmentTab(ws: ws)
            case .appsAndHooks:
                workspaceAppsAndHooksTab(ws: ws)
            }
        }
    }

    private func workspaceGeneralTab(ws: WorkspaceProfileDTO, dockProfiles: [String]) -> some View {
        let isActive = (ws.id == capability.activeWorkspaceID)
        return Form {
            Section {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ws.name)
                            .font(.title3.weight(.semibold))
                        Text("\(ws.id).toml")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SettingsStatusText(
                        text: isActive ? (isTH ? "กำลังใช้งาน" : "Active") : (isTH ? "ไม่ได้ใช้งาน" : "Inactive"),
                        isWarning: false
                    )
                }

                HStack(spacing: 8) {
                    Button(isActive ? (isTH ? "ปิด Workspace" : "Close") : (isTH ? "ใช้งาน" : "Apply")) {
                        if isActive {
                            capability.closeActiveWorkspace()
                        } else {
                            capability.activateWorkspace(id: ws.id, toggleIfActive: false)
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!capability.isEnabled)

                    Button(isTH ? "อัปเดตจากค่าปัจจุบัน" : "Update from Current") {
                        capability.updateWorkspaceFromCurrent(id: ws.id)
                    }
                    .controlSize(.small)

                    Button(isTH ? "แก้ไฟล์ TOML…" : "Edit TOML…") {
                        capability.openWorkspaceTOML(id: ws.id)
                    }
                    .controlSize(.small)

                    Spacer()
                }
            }

            Section {
                Picker(
                    isTH ? "Dock Profile" : "Dock Profile",
                    selection: Binding(
                        get: { ws.dockProfile },
                        set: { next in capability.updateWorkspace(id: ws.id) { $0.dockProfile = next } }
                    )
                ) {
                    Text(isTH ? "คง Dock ปัจจุบัน" : "Keep Current Dock").tag("")
                    ForEach(dockProfiles, id: \.self) { profileID in
                        Text(profileID).tag(profileID)
                    }
                }

                Toggle(
                    isOn: Binding(
                        get: { ws.toggleMode },
                        set: { next in capability.updateWorkspace(id: ws.id) { $0.toggleMode = next } }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isTH ? "โหมดสลับ (Toggle Mode)" : "Toggle Mode")
                        SettingsInlineDescription(
                            text: isTH
                                ? "เมื่อเปิดไว้ การเรียก Workspace ที่กำลังใช้งานซ้ำจะปิดแอพใน open_apps ที่เปิดโดย Workspace นี้ รัน exit hooks และคืนค่าก่อนหน้า"
                                : "Re-triggering the active workspace gently quits apps it launched, runs exit hooks, and restores the previous Dock, Menu Bar, and Keep Awake state."
                        )
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func workspaceEnvironmentTab(ws: WorkspaceProfileDTO) -> some View {
        Form {
            Section {
                Picker(
                    isTH ? "ธีมสีระบบ" : "Appearance",
                    selection: Binding(
                        get: { ws.environment.darkMode },
                        set: { next in capability.updateWorkspace(id: ws.id) { $0.environment.darkMode = next } }
                    )
                ) {
                    Text(isTH ? "คงเดิม" : "Keep").tag("keep")
                    Text(isTH ? "สว่าง" : "Light").tag("light")
                    Text(isTH ? "มืด" : "Dark").tag("dark")
                }
                .pickerStyle(.segmented)

                Picker(
                    isTH ? "ไอคอน Desktop" : "Desktop Icons",
                    selection: Binding(
                        get: { ws.environment.hideDesktopIcons },
                        set: { next in capability.updateWorkspace(id: ws.id) { $0.environment.hideDesktopIcons = next } }
                    )
                ) {
                    Text(isTH ? "คงเดิม" : "Keep").tag("keep")
                    Text(isTH ? "แสดง" : "Show").tag("show")
                    Text(isTH ? "ซ่อน" : "Hide").tag("hide")
                }
                .pickerStyle(.segmented)

                Picker(
                    isTH ? "ซ่อน Dock อัตโนมัติ" : "Dock Autohide",
                    selection: Binding(
                        get: { ws.environment.dockAutohide },
                        set: { next in capability.updateWorkspace(id: ws.id) { $0.environment.dockAutohide = next } }
                    )
                ) {
                    Text(isTH ? "คงเดิม" : "Keep").tag("keep")
                    Text(isTH ? "เปิด" : "On").tag("on")
                    Text(isTH ? "ปิด" : "Off").tag("off")
                }
                .pickerStyle(.segmented)
            } header: {
                Text(isTH ? "หน้าจอและ Dock" : "Display & Dock")
            }

            Section {
                Picker(
                    isTH ? "แถบเมนู (Menu Bar)" : "Menu Bar",
                    selection: Binding(
                        get: { ws.environment.menubarAutohide },
                        set: { next in capability.updateWorkspace(id: ws.id) { $0.environment.menubarAutohide = next } }
                    )
                ) {
                    Text(isTH ? "คงเดิม" : "Keep").tag("keep")
                    Text(isTH ? "ไม่ซ่อน" : "Never Hide").tag("never")
                    Text(isTH ? "ซ่อนตลอด" : "Always Hide").tag("always")
                    Text(isTH ? "ซ่อนตอนเต็มจอ" : "Hide in Full Screen").tag("fullscreen_only")
                    Text(isTH ? "ซ่อนบนเดสก์ท็อป" : "Hide on Desktop").tag("desktop_only")
                }
            } header: {
                Text(isTH ? "แถบเมนู" : "Menu Bar")
            }

            let locale = AppLocale.effectiveLanguageCode()
            let groupedOverrides = Dictionary(grouping: pluginBus.allWorkspaceOverrides) { $0.localizedGroup(for: locale) }
            ForEach(groupedOverrides.keys.sorted(), id: \.self) { groupName in
                let specs = groupedOverrides[groupName] ?? []
                let hasTemporary = specs.contains { $0.restoreMode == "temporary" }
                Section {
                    ForEach(specs) { spec in
                        let binding = Binding<String>(
                            get: { ws.pluginOverrides[spec.id] ?? spec.defaultValue },
                            set: { next in
                                capability.updateWorkspace(id: ws.id) {
                                    if next == spec.defaultValue {
                                        $0.pluginOverrides.removeValue(forKey: spec.id)
                                    } else {
                                        $0.pluginOverrides[spec.id] = next
                                    }
                                }
                            }
                        )
                        if let source = spec.dynamicSource {
                            let dynamicOpts = pluginBus.dynamicOptions(for: source)
                            let combinedOptions: [LocalizedOptionDTO] = {
                                var seen = Set<String>()
                                var merged: [LocalizedOptionDTO] = []
                                for opt in spec.options + dynamicOpts where seen.insert(opt.value).inserted {
                                    merged.append(opt)
                                }
                                return merged
                            }()
                            let currentValue = binding.wrappedValue
                            let hasMissingCurrent = !currentValue.isEmpty
                                && !combinedOptions.contains(where: { $0.value == currentValue })

                            Picker(spec.localizedLabel(for: locale), selection: binding) {
                                ForEach(combinedOptions) { opt in
                                    Text(opt.localizedLabel(for: locale)).tag(opt.value)
                                }
                                if hasMissingCurrent {
                                    Text("\(currentValue) (\(isTH ? "ไม่ได้เชื่อมต่อ" : "Disconnected"))")
                                        .tag(currentValue)
                                }
                            }
                        } else if spec.options.count <= 3 {
                            Picker(spec.localizedLabel(for: locale), selection: binding) {
                                ForEach(spec.options) { opt in
                                    Text(opt.localizedLabel(for: locale)).tag(opt.value)
                                }
                            }
                            .pickerStyle(.segmented)
                        } else {
                            Picker(spec.localizedLabel(for: locale), selection: binding) {
                                ForEach(spec.options) { opt in
                                    Text(opt.localizedLabel(for: locale)).tag(opt.value)
                                }
                            }
                        }
                    }

                    if hasTemporary {
                        Text(
                            isTH
                                ? "เป็นการพัก/ปิดเสียงชั่วคราวในหน่วยความจำเท่านั้น และจะคืนค่าเดิมอัตโนมัติเมื่อออกจาก Workspace"
                                : "Temporary in-memory override only; restores automatically when you exit or switch away from this workspace."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(groupName)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func workspaceAppsAndHooksTab(ws: WorkspaceProfileDTO) -> some View {
        Form {
            Section {
                editableListCard(
                    title: isTH ? "เปิดแอพ (open_apps)" : "Open Apps",
                    items: ws.openApps,
                    empty: isTH ? "ไม่มีแอพที่จะเปิด" : "No apps to launch",
                    icon: "app.fill",
                    prompt: isTH ? "Bundle ID หรือชื่อแอพ" : "App bundle ID or name",
                    extraButtonTitle: isTH ? "เลือกแอพ…" : "Pick App…",
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.openApps.contains(item) { $0.openApps.append(item) }
                        }
                    },
                    onExtraAction: {
                        if let picked = capability.pickAppBundleID() {
                            capability.updateWorkspace(id: ws.id) {
                                if !$0.openApps.contains(picked) { $0.openApps.append(picked) }
                            }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.openApps, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.openApps, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.openApps.removeAll { $0 == item } }
                    }
                )

                editableListCard(
                    title: isTH ? "ปิดแอพ (quit_apps)" : "Quit Apps",
                    items: ws.quitApps,
                    empty: isTH ? "ไม่มีแอพที่จะปิด" : "No apps to quit",
                    icon: "xmark.app",
                    prompt: isTH ? "Bundle ID หรือชื่อแอพ" : "App bundle ID or name",
                    extraButtonTitle: isTH ? "เลือกแอพ…" : "Pick App…",
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.quitApps.contains(item) { $0.quitApps.append(item) }
                        }
                    },
                    onExtraAction: {
                        if let picked = capability.pickAppBundleID() {
                            capability.updateWorkspace(id: ws.id) {
                                if !$0.quitApps.contains(picked) { $0.quitApps.append(picked) }
                            }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.quitApps, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.quitApps, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.quitApps.removeAll { $0 == item } }
                    }
                )
            } header: {
                Text(isTH ? "แอปพลิเคชัน" : "Applications")
            }

            Section {
                editableListCard(
                    title: isTH ? "เปิด URLs (open_urls)" : "Open URLs",
                    items: ws.openURLs,
                    empty: isTH ? "ไม่มีลิงก์ URL" : "No URLs configured",
                    icon: "link",
                    prompt: "https://…",
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.openURLs.contains(item) { $0.openURLs.append(item) }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.openURLs, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.openURLs, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.openURLs.removeAll { $0 == item } }
                    }
                )

                editableListCard(
                    title: isTH ? "เปิดไฟล์/โฟลเดอร์ (open_paths)" : "Open Paths",
                    items: ws.openPaths,
                    empty: isTH ? "ไม่มี path" : "No paths configured",
                    icon: "folder.fill",
                    prompt: "~/Projects/…",
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.openPaths.contains(item) { $0.openPaths.append(item) }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.openPaths, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.openPaths, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.openPaths.removeAll { $0 == item } }
                    }
                )
            } header: {
                Text(isTH ? "เปิดลิงก์และไฟล์" : "Open Targets")
            }

            Section {
                editableListCard(
                    title: isTH ? "URL ตอนเข้า (on_enter_urls)" : "On Enter URLs",
                    items: ws.onEnterURLs,
                    empty: isTH ? "ไม่มี URL hook" : "No enter URL hooks",
                    icon: "arrow.right.circle",
                    prompt: onEnterURLPrompt,
                    showPluginActionPicker: true,
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.onEnterURLs.contains(item) { $0.onEnterURLs.append(item) }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.onEnterURLs, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.onEnterURLs, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.onEnterURLs.removeAll { $0 == item } }
                    }
                )

                editableListCard(
                    title: isTH ? "URL ตอนออก (on_exit_urls)" : "On Exit URLs",
                    items: ws.onExitURLs,
                    empty: isTH ? "ไม่มี URL hook" : "No exit URL hooks",
                    icon: "arrow.left.circle",
                    prompt: onExitURLPrompt,
                    showPluginActionPicker: true,
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.onExitURLs.contains(item) { $0.onExitURLs.append(item) }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.onExitURLs, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.onExitURLs, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.onExitURLs.removeAll { $0 == item } }
                    }
                )
            } header: {
                Text("URL Hooks")
            }

            Section {
                editableListCard(
                    title: isTH ? "คำสั่งตอนเข้า (on_enter_shell)" : "On Enter Shell",
                    items: ws.onEnterShell,
                    empty: isTH ? "ไม่มีคำสั่ง shell" : "No enter shell commands",
                    icon: "terminal",
                    prompt: "echo enter",
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.onEnterShell.contains(item) { $0.onEnterShell.append(item) }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.onEnterShell, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.onEnterShell, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.onEnterShell.removeAll { $0 == item } }
                    }
                )

                editableListCard(
                    title: isTH ? "คำสั่งตอนออก (on_exit_shell)" : "On Exit Shell",
                    items: ws.onExitShell,
                    empty: isTH ? "ไม่มีคำสั่ง shell" : "No exit shell commands",
                    icon: "terminal",
                    prompt: "echo exit",
                    onAdd: { item in
                        capability.updateWorkspace(id: ws.id) {
                            if !$0.onExitShell.contains(item) { $0.onExitShell.append(item) }
                        }
                    },
                    onEdit: { old, new in
                        capability.updateWorkspace(id: ws.id) { replaceItem(in: &$0.onExitShell, old: old, new: new) }
                    },
                    onMove: { from, to in
                        capability.updateWorkspace(id: ws.id) { moveItem(in: &$0.onExitShell, from: from, to: to) }
                    },
                    onRemove: { item in
                        capability.updateWorkspace(id: ws.id) { $0.onExitShell.removeAll { $0 == item } }
                    }
                )
            } header: {
                Text(isTH ? "คำสั่ง Shell" : "Shell Hooks")
            } footer: {
                if !capability.allowShellHooks {
                    Text(
                        isTH
                            ? "หมายเหตุ: Shell Hooks ถูกปิดอยู่ใน Settings (จะยังไม่รันจนกว่าจะเปิด)"
                            : "Note: Shell Hooks are disabled in Settings and will not execute until enabled."
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func replaceItem(in list: inout [String], old: String, new: String) {
        guard let idx = list.firstIndex(of: old) else { return }
        if list.enumerated().contains(where: { $0.offset != idx && $0.element == new }) {
            return
        }
        list[idx] = new
    }

    private func moveItem(in list: inout [String], from: Int, to: Int) {
        guard list.indices.contains(from), list.indices.contains(to), from != to else { return }
        let item = list.remove(at: from)
        list.insert(item, at: to)
    }

    private func editableListCard(
        title: String,
        items: [String],
        empty: String,
        icon: String,
        prompt: String,
        extraButtonTitle: String? = nil,
        showPluginActionPicker: Bool = false,
        asciiOnly: Bool = true,
        onAdd: @escaping (String) -> Void,
        onExtraAction: (() -> Void)? = nil,
        onEdit: ((String, String) -> Void)? = nil,
        onMove: ((Int, Int) -> Void)? = nil,
        onRemove: @escaping (String) -> Void
    ) -> some View {
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if showPluginActionPicker {
                    PluginActionPickerMenu(onSelect: onAdd)
                }
            }
            SettingsEditableListBox(
                items: items,
                emptyPlaceholder: empty,
                iconName: icon,
                addPrompt: prompt,
                extraButtonTitle: extraButtonTitle,
                asciiOnly: asciiOnly,
                onAdd: onAdd,
                onExtraAction: onExtraAction,
                onEdit: onEdit,
                onMove: onMove,
                onRemove: onRemove
            )
        }
    }

    private func dockDetailView(dockID: String) -> some View {
        let summary = capability.dockProfileSummary(id: dockID)
        let isActive = (dockID == capability.activeDockProfile)

        return Form {
            Section {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dockID)
                            .font(.title3.weight(.semibold))
                        Text("\(dockID).plist")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SettingsStatusText(
                        text: isActive ? (isTH ? "กำลังใช้งาน" : "Active") : (isTH ? "บันทึกไว้" : "Saved"),
                        isWarning: false
                    )
                }

                HStack(spacing: 8) {
                    Button(isTH ? "ใช้งาน" : "Apply") {
                        capability.applyDockProfile(id: dockID)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!capability.isEnabled)

                    Button(isTH ? "อัปเดตจาก Dock ปัจจุบัน" : "Update from Current Dock") {
                        capability.updateDockProfile(id: dockID)
                    }
                    .controlSize(.small)

                    Button(isTH ? "เพิ่มตัวคั่นใน Dock" : "Add Spacer to Live Dock") {
                        capability.addSpacerToDock()
                    }
                    .controlSize(.small)

                    Button(isTH ? "คืนค่า Dock เดิม" : "Restore Original") {
                        capability.restoreOriginalDock()
                    }
                    .controlSize(.small)
                    .disabled(!capability.dockManager.hasOriginalBackup)

                    Spacer()

                    Button(isTH ? "เปิดโฟลเดอร์" : "Reveal") {
                        capability.revealDockProfilesDir()
                    }
                    .controlSize(.small)
                }
            }

            if let summary {
                Section {
                    HStack(spacing: 20) {
                        metadataStat(isTH ? "Autohide" : "Autohide", value: summary.autohide.map { $0 ? (isTH ? "เปิด" : "On") : (isTH ? "ปิด" : "Off") } ?? "—")
                        metadataStat(isTH ? "ขนาดไอคอน" : "Tile Size", value: summary.tileSize.map { "\($0) px" } ?? "—")
                        metadataStat(isTH ? "ตำแหน่ง" : "Position", value: summary.orientation?.capitalized ?? "—")
                        metadataStat(isTH ? "ตัวคั่น" : "Spacers", value: "\(summary.spacerCount)")
                        Spacer()
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text(isTH ? "ค่าตั้งค่า Dock" : "Dock Settings")
                }

                Section {
                    if summary.appNames.isEmpty {
                        Text(isTH ? "ไม่มีแอพในโปรไฟล์นี้" : "No pinned apps in this profile.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(Array(summary.appNames.enumerated()), id: \.offset) { _, name in
                            HStack(spacing: 8) {
                                Image(systemName: "app.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(name)
                                    .font(.callout)
                                Spacer()
                            }
                        }
                    }
                } header: {
                    Text("\(isTH ? "แอพใน Dock" : "Apps") (\(summary.appNames.count))")
                }

                if !summary.otherNames.isEmpty {
                    Section {
                        ForEach(Array(summary.otherNames.enumerated()), id: \.offset) { _, name in
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(name)
                                    .font(.callout)
                                Spacer()
                            }
                        }
                    } header: {
                        Text("\(isTH ? "โฟลเดอร์และอื่นๆ" : "Folders & Others") (\(summary.otherNames.count))")
                    }
                }
            } else {
                Section {
                    Text(isTH ? "ไม่สามารถอ่านไฟล์โปรไฟล์ได้" : "Could not read profile plist.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func metadataStat(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            SettingsHelpButton(
                text: isTH
                    ? "จัดการ Workspace (Bunch-style TOML) และ Dock Profiles ในหน้าเดียว เลือกรายการทางซ้ายเพื่อแก้ไข หรือกด + เพื่อสร้างใหม่"
                    : "Manage Bunch-style TOML Workspaces and Dock Profiles in one place. Select an item on the left to inspect or edit, or click + to create a new one.",
                arrowEdge: .top,
                iconSize: 17
            )

            Button(isTH ? "รีเซ็ตค่าเริ่มต้น" : "Reset Defaults") {
                capability.resetSettingsDefaults()
            }
            .controlSize(.small)

            Button(isTH ? "ถอนการติดตั้ง" : "Uninstall", role: .destructive, action: onUninstall)
                .controlSize(.small)
                .foregroundStyle(.red)

            Spacer()

            if !capability.activeWorkspaceID.isEmpty || !capability.activeDockProfile.isEmpty {
                let parts = [
                    capability.activeWorkspaceID.isEmpty ? nil : "WS: \(capability.activeWorkspaceID)",
                    capability.activeDockProfile.isEmpty ? nil : "Dock: \(capability.activeDockProfile)",
                ].compactMap { $0 }
                Text(parts.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func createSheet(mode: CreateModalMode) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    mode == .workspace
                        ? (isTH ? "สร้าง Workspace ใหม่" : "New Workspace")
                        : (isTH ? "บันทึก Dock ปัจจุบัน" : "Capture Current Dock")
                )
                .font(.headline)

                TextField(
                    mode == .workspace
                        ? (isTH ? "เช่น Coding, Meeting" : "e.g. Coding, Meeting")
                        : (isTH ? "เช่น dev, default" : "e.g. dev, default"),
                    text: $createDraftName
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    commitCreate(mode: mode)
                }
            }
            .padding(20)

            Divider()

            HStack {
                Spacer()
                Button(isTH ? "ยกเลิก" : "Cancel") {
                    createModalMode = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(mode == .workspace ? (isTH ? "สร้าง" : "Create") : (isTH ? "บันทึก" : "Capture")) {
                    commitCreate(mode: mode)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(createDraftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 340)
        .background(SettingsCanvasBackground())
    }

    private func commitCreate(mode: CreateModalMode) {
        let name = createDraftName
        createModalMode = nil
        showingSettings = false
        switch mode {
        case .workspace:
            if let slug = capability.createWorkspace(named: name) {
                selection = .workspace(slug)
            }
        case .dock:
            if let slug = capability.captureDockProfile(named: name) {
                selection = .dock(slug)
            }
        }
    }

    private func deleteSelected() {
        switch selection {
        case .workspace(let id):
            capability.deleteWorkspace(id: id)
            selection = nil
            ensureValidSelection(workspaces: capability.listWorkspaces(), dockProfiles: capability.listDockProfileIDs())
        case .dock(let id):
            capability.deleteDockProfile(id: id)
            selection = nil
            ensureValidSelection(workspaces: capability.listWorkspaces(), dockProfiles: capability.listDockProfileIDs())
        case nil:
            break
        }
    }

    private func ensureValidSelection(workspaces: [WorkspaceProfileDTO], dockProfiles: [String]) {
        if let selection {
            switch selection {
            case .workspace(let id) where workspaces.contains(where: { $0.id == id }):
                return
            case .dock(let id) where dockProfiles.contains(id):
                return
            default:
                break
            }
        }
        if let firstWS = workspaces.first {
            selection = .workspace(firstWS.id)
        } else if let firstDock = dockProfiles.first {
            selection = .dock(firstDock)
        } else {
            selection = nil
        }
    }
}
