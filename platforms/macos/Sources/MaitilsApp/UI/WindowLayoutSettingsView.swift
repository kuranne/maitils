import AppKit
import MaitilsBridge
import SwiftUI

/// Apple Terminal Profiles-inspired master-detail settings UI for `Window Layout` (`kuranne/window-layout`).
struct WindowLayoutSettingsView: View {
    @Bindable var capability: WindowLayoutCapability
    let openShortcuts: @MainActor () -> Void
    let toggleSummary: @MainActor () -> String?
    let onUninstall: @MainActor () -> Void

    @State private var selectedLayoutID: String?
    @State private var hoveredLayoutID: String?
    @State private var showingSettings: Bool = false
    @State private var showCaptureSheet: Bool = false
    @State private var draftLayoutName: String = ""
    @State private var editingLayoutID: String?
    @State private var editingLayoutDraft: String = ""
    @FocusState private var focusedLayoutEditID: String?

    @Environment(\.colorScheme) private var colorScheme

    private var isTH: Bool { AppLocale.effectiveLanguageCode() == "th" }

    private var selectedLayout: SavedWindowLayout? {
        capability.layouts.first { $0.id == selectedLayoutID }
    }

    var body: some View {
        let layouts = capability.layouts

        VStack(spacing: 0) {
            headerBar

            Divider()

            HStack(spacing: 12) {
                sidebar(layouts: layouts)
                    .frame(width: 224)

                detailPane(layouts: layouts)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            footerBar(layoutCount: layouts.count)
        }
        .background(SettingsCanvasBackground())
        .onAppear {
            ensureValidSelection(layouts: layouts)
            if layouts.isEmpty {
                showingSettings = true
            }
        }
        .onChange(of: layouts.map(\.id)) { _, _ in
            ensureValidSelection(layouts: capability.layouts)
        }
        .sheet(isPresented: $showCaptureSheet) {
            captureSheet
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            SettingsIconBadge(systemImage: "macwindow.on.rectangle", tint: .blue, size: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text("Window Layout")
                    .font(.headline)
                SettingsStatusText(text: capability.lastActionNote, isWarning: capability.statusIsWarning)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button {
                NSApp.keyWindow?.makeFirstResponder(nil)
                showingSettings.toggle()
            } label: {
                Label(
                    isTH ? "ตั้งค่า" : "Settings",
                    systemImage: showingSettings ? "gearshape.fill" : "gearshape"
                )
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .tint(showingSettings ? .accentColor : nil)

            Toggle("Enable Window Layout", isOn: $capability.isEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Sidebar

    private func sidebar(layouts: [SavedWindowLayout]) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    if layouts.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "macwindow.on.rectangle")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(isTH ? "ยังไม่มีเลย์เอาต์" : "No Saved Layouts")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(isTH ? "กด Capture ด้านล่างเพื่อบันทึกตำแหน่งหน้าต่างปัจจุบัน" : "Click Capture below to snapshot open windows.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 28)
                        .frame(maxWidth: .infinity)
                    } else {
                        ForEach(layouts) { layout in
                            sidebarRow(layout)
                        }
                    }
                }
                .padding(6)
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    draftLayoutName = "Layout \(layouts.count + 1)"
                    showCaptureSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help(isTH ? "บันทึกเลย์เอาต์หน้าต่างปัจจุบัน" : "Capture current window layout")

                Button {
                    guard let id = selectedLayoutID else { return }
                    capability.deleteLayout(id: id)
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless)
                .disabled(selectedLayoutID == nil)
                .help(isTH ? "ลบเลย์เอาต์ที่เลือก" : "Delete selected layout")

                Spacer(minLength: 4)

                Button(isTH ? "Apply" : "Apply") {
                    guard let id = selectedLayoutID else { return }
                    _ = capability.applyLayout(query: id, showToast: true)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(selectedLayoutID == nil || !capability.hasAccessibility)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10), lineWidth: 1)
        )
    }

    private func sidebarRow(_ layout: SavedWindowLayout) -> some View {
        let isSelected = !showingSettings && selectedLayoutID == layout.id
        let isHovered = !isSelected && hoveredLayoutID == layout.id
        let isEditing = editingLayoutID == layout.id

        return HStack(spacing: 8) {
            Image(systemName: layout.autoApplyOnDisplayMatch ? "display.2" : "macwindow")
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? .white : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                if isEditing {
                    TextField("", text: $editingLayoutDraft)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .focused($focusedLayoutEditID, equals: layout.id)
                        .onSubmit { commitRename(layout.id) }
                        .onExitCommand { editingLayoutID = nil }
                } else {
                    Text(layout.name)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? .white : .primary)
                        .lineLimit(1)
                }

                let subtitleParts: [String] = [
                    "\(layout.windows.count) \(isTH ? "หน้าต่าง" : "win")",
                    layout.autoApplyOnDisplayMatch ? (isTH ? "Auto" : "Auto") : "",
                ].filter { !$0.isEmpty }
                Text(subtitleParts.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(isSelected ? Color.white.opacity(0.8) : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            beginRename(layout)
        }
        .onTapGesture(count: 1) {
            showingSettings = false
            selectedLayoutID = layout.id
        }
        .onHover { hovering in
            if hovering {
                hoveredLayoutID = layout.id
            } else if hoveredLayoutID == layout.id {
                hoveredLayoutID = nil
            }
        }
        .contextMenu {
            Button(isTH ? "ใช้งานทันที" : "Apply Layout") {
                _ = capability.applyLayout(query: layout.id, showToast: true)
            }
            Button(isTH ? "บันทึกหน้าต่างทับ" : "Re-capture Windows") {
                _ = capability.captureLayout(name: layout.name, existingID: layout.id)
            }
            Divider()
            Button(isTH ? "แก้ไขชื่อ" : "Edit") {
                beginRename(layout)
            }
            Button(isTH ? "ลบ" : "Delete", role: .destructive) {
                capability.deleteLayout(id: layout.id)
            }
        }
    }

    // MARK: - Detail Pane

    @ViewBuilder
    private func detailPane(layouts: [SavedWindowLayout]) -> some View {
        Group {
            if showingSettings || selectedLayout == nil {
                globalSettingsPane
            } else if let layout = selectedLayout {
                layoutDetailPane(layout)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.45 : 0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func layoutDetailPane(_ layout: SavedWindowLayout) -> some View {
        Form {
            Section {
                TextField(
                    isTH ? "ชื่อเลย์เอาต์" : "Name",
                    text: Binding(
                        get: { layout.name },
                        set: { next in
                            capability.updateLayout(id: layout.id) { $0.name = next }
                        }
                    )
                )

                HStack(spacing: 8) {
                    Button {
                        _ = capability.applyLayout(query: layout.id, showToast: true)
                    } label: {
                        Label(isTH ? "ใช้งานทันที" : "Apply Now", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!capability.hasAccessibility)

                    Button {
                        _ = capability.captureLayout(name: layout.name, existingID: layout.id)
                    } label: {
                        Label(isTH ? "จับภาพหน้าต่างใหม่" : "Re-capture Windows", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .controlSize(.small)
                    .disabled(!capability.hasAccessibility)

                    Spacer()

                    Button(isTH ? "ตั้งคีย์ลัด…" : "Shortcut…") {
                        openShortcuts()
                    }
                    .controlSize(.small)
                }

                Toggle(
                    isTH ? "ใช้งานอัตโนมัติเมื่อชุดหน้าจอตรงกัน" : "Auto-Apply for this Display Setup",
                    isOn: Binding(
                        get: { layout.autoApplyOnDisplayMatch },
                        set: { next in
                            capability.updateLayout(id: layout.id) { $0.autoApplyOnDisplayMatch = next }
                        }
                    )
                )

                LabeledContent(isTH ? "ชุดหน้าจอที่ผูกไว้" : "Bound Displays") {
                    HStack(spacing: 8) {
                        Text(layout.displaySummary.isEmpty ? "—" : layout.displaySummary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button(isTH ? "ผูกจอปัจจุบัน" : "Bind Current") {
                            capability.bindLayoutToCurrentDisplays(id: layout.id)
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text(isTH ? "ข้อมูลทั่วไป" : "General")
            }

            Section {
                if layout.windows.isEmpty {
                    Text(isTH ? "ไม่มีหน้าต่างในเลย์เอาต์นี้ กด Re-capture เพื่อบันทึกหน้าต่างที่เปิดอยู่" : "No windows captured. Click Re-capture Windows to snapshot your open apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(layout.windows) { entry in
                        windowEntryRow(layoutID: layout.id, entry: entry)
                    }
                }
            } header: {
                Text("\(isTH ? "หน้าต่างที่บันทึกไว้" : "Captured Windows") (\(layout.windows.count))")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    private func windowEntryRow(layoutID: String, entry: CapturedWindowEntry) -> some View {
        HStack(spacing: 10) {
            appIcon(for: entry.bundleID)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.appName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                let sub = [entry.displayName, entry.titleHint].filter { !$0.isEmpty }.joined(separator: " · ")
                if !sub.isEmpty {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Text(String(
                format: "%d%%,%d%% · %d×%d%%",
                Int((entry.x * 100).rounded()),
                Int((entry.y * 100).rounded()),
                Int((entry.width * 100).rounded()),
                Int((entry.height * 100).rounded())
            ))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            Button {
                capability.removeWindowEntry(layoutID: layoutID, entryID: entry.id)
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(isTH ? "ลบหน้าต่างนี้ออกจากเลย์เอาต์" : "Remove window from layout")
        }
        .padding(.vertical, 2)
    }

    private var globalSettingsPane: some View {
        Form {
            Section {
                LabeledContent(isTH ? "การช่วยการเข้าถึง (Accessibility)" : "Accessibility") {
                    HStack(spacing: 8) {
                        SettingsStatusText(
                            text: capability.hasAccessibility
                                ? (isTH ? "อนุญาตแล้ว" : "Granted")
                                : (isTH ? "จำเป็นต้องอนุญาต" : "Required"),
                            isWarning: !capability.hasAccessibility
                        )
                        if !capability.hasAccessibility {
                            Button(isTH ? "ขอสิทธิ์…" : "Grant…") {
                                capability.requestAccessibilityPermission()
                            }
                            .controlSize(.small)
                            Button(isTH ? "เปิดการตั้งค่า" : "Open Settings") {
                                capability.openAccessibilitySettings()
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                Text(isTH ? "สิทธิ์การเข้าถึง" : "Permissions")
            }

            Section {
                Toggle(
                    isTH ? "กดซ้ำวนขนาด 50% → 66% → 33%" : "Cycle Left / Right Halves (50% → 66% → 33%)",
                    isOn: $capability.cycleHalves
                )

                LabeledContent(isTH ? "ช่องว่างระหว่างหน้าต่าง (px)" : "Window Gap (px)") {
                    SettingsIntField(
                        value: $capability.gapPx,
                        defaultValue: 0,
                        range: 0...32,
                        onCommit: {}
                    )
                    .frame(width: 72)
                }

                LabeledContent(isTH ? "ระยะห่างขอบจอ (px)" : "Screen Padding (px)") {
                    SettingsIntField(
                        value: $capability.paddingPx,
                        defaultValue: 0,
                        range: 0...48,
                        onCommit: {}
                    )
                    .frame(width: 72)
                }

                Toggle(
                    isTH ? "ใช้เลย์เอาต์อัตโนมัติเมื่อเสียบ/ถอดจอ" : "Auto-Apply Layouts on Display Change",
                    isOn: $capability.autoApplyOnDisplayChange
                )
            } header: {
                Text(isTH ? "การจัดตำแหน่งหน้าต่าง" : "Snapping & Displays")
            } footer: {
                Text(
                    isTH
                        ? "แก้ไขปัญหา Electron/Browser (VS Code, Zen, Chrome) อัตโนมัติด้วยการพัก AXEnhancedUserInterface ชั่วคราวระหว่างย้ายหน้าต่าง"
                        : "Automatically suspends AXEnhancedUserInterface during moves for fast, accurate positioning on Electron, Chromium, and Gecko apps."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                Toggle(
                    isTH ? "แสดง Toast แจ้งเตือน" : "Show HUD Toast",
                    isOn: $capability.showToast
                )

                Picker(
                    isTH ? "ตำแหน่ง Toast" : "Toast Position",
                    selection: $capability.toastPosition
                ) {
                    Text(isTH ? "ใต้ Notch" : "Notch").tag(DockToastPosition.notch)
                    Text(isTH ? "เหนือ Dock" : "Dock").tag(DockToastPosition.dock)
                }
                .pickerStyle(.segmented)

                Toggle(
                    isTH ? "อนุญาตคำสั่งจาก URL ภายนอก" : "Allow External URL Triggers",
                    isOn: $capability.allowUrlTriggers
                )

                LabeledContent(isTH ? "ไฟล์ตั้งค่า" : "Configuration File") {
                    HStack(spacing: 6) {
                        Text(capability.configFilePath.isEmpty ? "—" : URL(fileURLWithPath: capability.configFilePath).lastPathComponent)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button(isTH ? "แสดงใน Finder" : "Reveal") {
                            capability.revealConfigFile()
                        }
                        .controlSize(.small)
                        .disabled(capability.configFilePath.isEmpty)
                        Button(isTH ? "เปิดไฟล์" : "Open…") {
                            capability.openConfigFile()
                        }
                        .controlSize(.small)
                        .disabled(capability.configFilePath.isEmpty)
                    }
                }
            } header: {
                Text(isTH ? "การแจ้งเตือนและการเชื่อมต่อ" : "Feedback & Integrations")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }

    // MARK: - Footer

    private func footerBar(layoutCount: Int) -> some View {
        HStack(spacing: 8) {
            SettingsHelpButton(
                text: isTH
                    ? "กด ⌥W เปิด Window Layout Palette · ใช้ ⌃⌥←/→/↑/↓ จัดครึ่งจอ (กดซ้ำวน 50%→66%→33%), ⌃⌥↩ เต็มจอ, ⌃⌥C กลางจอ, ⌃⌥Z ย้อนกลับ, ⌃⌥⌘←/→ ย้ายจอ"
                    : "Press ⌥W to open the palette. Default hotkeys: ⌃⌥←/→/↑/↓ (halves with 50→66→33% cycling), ⌃⌥↩ (maximize), ⌃⌥C (center), ⌃⌥Z (undo), ⌃⌥⌘←/→ (next/previous display)."
            )

            Button(isTH ? "รีเซ็ตค่าเริ่มต้น" : "Reset Defaults") {
                capability.resetSettingsDefaults()
            }
            .controlSize(.small)

            Button(isTH ? "ถอนการติดตั้ง" : "Uninstall", role: .destructive) {
                onUninstall()
            }
            .controlSize(.small)

            Spacer()

            Text("\(layoutCount) \(isTH ? "เลย์เอาต์" : "layouts") · \(capability.connectedDisplays.count) \(isTH ? "จอ" : "displays")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Sheets & Helpers

    private var captureSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isTH ? "บันทึกเลย์เอาต์หน้าต่างปัจจุบัน" : "Capture Current Window Layout")
                .font(.headline)

            TextField(isTH ? "ชื่อเลย์เอาต์ (เช่น Coding)" : "Layout name (e.g. Coding)", text: $draftLayoutName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { performCaptureFromSheet() }

            Text(
                isTH
                    ? "จะบันทึกตำแหน่งแบบสัดส่วนของทุกหน้าต่างที่เปิดอยู่ (ผูกกับ Display UUID ของจอปัจจุบัน)"
                    : "Captures proportional frames of all visible standard windows keyed to your current Display UUIDs."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(isTH ? "ยกเลิก" : "Cancel") {
                    showCaptureSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button(isTH ? "บันทึก" : "Capture") {
                    performCaptureFromSheet()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draftLayoutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 360)
    }

    private func performCaptureFromSheet() {
        let name = draftLayoutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let created = capability.captureLayout(name: name) {
            selectedLayoutID = created.id
            showingSettings = false
        }
        showCaptureSheet = false
    }

    private func beginRename(_ layout: SavedWindowLayout) {
        editingLayoutDraft = layout.name
        editingLayoutID = layout.id
        DispatchQueue.main.async {
            focusedLayoutEditID = layout.id
        }
    }

    private func commitRename(_ id: String) {
        let trimmed = editingLayoutDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            capability.updateLayout(id: id) { $0.name = trimmed }
        }
        editingLayoutID = nil
    }

    private func ensureValidSelection(layouts: [SavedWindowLayout]) {
        if let selectedLayoutID, layouts.contains(where: { $0.id == selectedLayoutID }) {
            return
        }
        selectedLayoutID = layouts.first?.id
    }

    private func appIcon(for bundleID: String) -> Image {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
        }
        return Image(systemName: "app")
    }
}
