import AppKit
import MaitilsBridge
import SwiftUI

/// Grouped settings view for the `Clipboard` (Maccy + Always-on FIFO) module.
struct ClipboardView: View {
    @ObservedObject var controller: ClipboardController
    let onOpenPopup: () -> Void

    @State private var newIgnoredApp = ""

    private static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        return formatter
    }()

    var body: some View {
        Form {
            statusAndQueueSection
            hotkeysSection
            storageSection
            ignoredAppsSection
            configFileSection
            actionsSection
        }
        .formStyle(.grouped)
        .navigationTitle("Clipboard")
        .onAppear {
            controller.refreshPermissionStatus()
        }
    }

    /// Module toggle, Accessibility permission row, live history/FIFO counters, and quick queue actions.
    private var statusAndQueueSection: some View {
        Section("Status & Always-on FIFO") {
            Toggle("Enable Clipboard", isOn: $controller.isEnabled)

            LabeledContent("Accessibility") {
                if controller.hasAccessibilityPermission {
                    statusPill(text: "Granted", color: .green)
                } else {
                    HStack(spacing: 8) {
                        statusPill(text: "Required", color: .orange)
                        Button("Grant…") {
                            controller.requestAccessibilityPermission()
                        }
                        .controlSize(.small)
                        Button("Open Settings") {
                            controller.openAccessibilitySettings()
                        }
                        .controlSize(.small)
                        Button("Refresh") {
                            controller.refreshPermissionStatus()
                        }
                        .controlSize(.small)
                    }
                }
            }

            LabeledContent("History") {
                Text("\(controller.itemCount) items (\(controller.pinnedCount) pinned)")
                    .foregroundStyle(.secondary)
            }

            Picker("Sequential Order", selection: $controller.sequentialMode) {
                Text("FIFO (Oldest First)").tag("fifo")
                Text("LIFO (Newest First)").tag("lifo")
            }
            .pickerStyle(.segmented)

            LabeledContent("\(controller.sequentialModeLabel) Queue") {
                statusPill(
                    text: controller.fifoCount > 0 ? "\(controller.fifoCount) queued" : "Empty",
                    color: controller.fifoCount > 0 ? .accentColor : .secondary
                )
            }

            LabeledContent("Last Event") {
                Text(controller.lastEventNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }

            HStack(spacing: 8) {
                Button("Open Popup", action: onOpenPopup)
                Button("Paste Next \(controller.sequentialModeLabel)") {
                    controller.pasteNextFIFO()
                }
                .disabled(controller.fifoCount == 0)
                Button("Clear Queue") {
                    controller.clearFIFO()
                }
                .disabled(controller.fifoCount == 0)
                Spacer()
                Button("Clear History") {
                    controller.clearHistory(keepPinned: true)
                }
                .disabled(controller.itemCount == 0)
            }
            .controlSize(.small)
        }
    }

    /// Recordable global keyboard shortcuts (defaulting to Option, decoupled from Super Key).
    private var hotkeysSection: some View {
        Section {
            HotkeyRecorderRow(
                title: "History Popup",
                binding: $controller.popupHotkey
            )
            HotkeyRecorderRow(
                title: "Sequential Paste (FIFO)",
                binding: $controller.fifoPasteHotkey
            )
            HotkeyRecorderRow(
                title: "Clear FIFO Queue",
                binding: $controller.fifoClearHotkey
            )

            if let error = controller.hotkeyRegistrationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Keyboard Shortcuts")
        } footer: {
            Text("Click a shortcut button and press any key combination (works with Option, Command, Control, Shift, or Super Key ⌃⌥⌘). When Super Key uses Right Option (⌥), use Left Option (⌥) for Option-based shortcuts, or re-record them with Super Key. Press Esc to cancel.")
        }
    }

    /// Disk-safe storage caps and polling settings.
    private var storageSection: some View {
        Section {
            Toggle("Persist History to Disk", isOn: $controller.persistHistory)
            Toggle("Store Images (under size limit)", isOn: $controller.storeImages)

            LabeledContent("Max Image Size (MB)") {
                TextField("5", value: $controller.maxImageMB, formatter: Self.integerFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }

            LabeledContent("Max History Items") {
                TextField("200", value: $controller.maxHistory, formatter: Self.integerFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }

            LabeledContent("Max Text Size (KB)") {
                TextField("256", value: $controller.maxTextKB, formatter: Self.integerFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }

            LabeledContent("Check Interval (ms)") {
                TextField("400", value: $controller.pollIntervalMs, formatter: Self.integerFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }
        } header: {
            Text("Storage & Limits")
        } footer: {
            Text("Copied files of any type store only their path references (zero file copying). Images above Max Image Size are skipped to protect disk usage.")
        }
    }

    /// Ignored bundle identifiers (password managers by default).
    private var ignoredAppsSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Add ignored app", text: $newIgnoredApp, prompt: Text("e.g. com.1password.1password"))
                    .font(.system(.body, design: .monospaced))
                    .labelsHidden()
                    .onSubmit(submitIgnoredApp)
                Button("Add", action: submitIgnoredApp)
                    .controlSize(.small)
                    .disabled(newIgnoredApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if controller.ignoredApps.isEmpty {
                Text("None configured")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(controller.ignoredApps, id: \.self) { app in
                    HStack {
                        Text(app)
                            .font(.system(.caption, design: .monospaced))
                        Spacer()
                        Button {
                            controller.removeIgnoredApp(app)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text("Ignored Apps")
        } footer: {
            Text("Concealed and transient password-manager pasteboard items are always skipped automatically.")
        }
    }

    /// Per-module TOML config path and quick-open actions.
    private var configFileSection: some View {
        Section {
            Text(controller.configPath)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let error = controller.lastConfigError,
               error.contains("clipboard.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Open clipboard.toml") {
                    controller.openConfigFile()
                }
                Button("Reveal in Finder") {
                    controller.revealConfigInFinder()
                }
            }
            .controlSize(.small)
        } header: {
            Text("Configuration File")
        } footer: {
            Text("Changes saved to this file take effect immediately.")
        }
    }

    /// Utility reset controls.
    private var actionsSection: some View {
        Section {
            HStack {
                Text("Restore default shortcuts, storage caps, and ignored apps for Clipboard.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset to Defaults") {
                    controller.resetDefaults()
                }
                .controlSize(.small)
            }
        }
    }

    private func submitIgnoredApp() {
        controller.addIgnoredApp(newIgnoredApp)
        newIgnoredApp = ""
    }

    private func statusPill(text: String, color: Color) -> some View {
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
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }
}

/// Interactive row allowing the user to enable/disable or re-record a global shortcut.
private struct HotkeyRecorderRow: View {
    let title: String
    @Binding var binding: HotkeyBindingDTO

    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        HStack {
            Toggle(title, isOn: Binding(
                get: { binding.enabled },
                set: { newValue in
                    var updated = binding
                    updated.enabled = newValue
                    binding = updated
                }
            ))

            Spacer()

            Button(isRecording ? "Press Shortcut…" : binding.display) {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            }
            .controlSize(.small)
            .font(.system(.caption, design: .monospaced).weight(.medium))
            .tint(isRecording ? .accentColor : nil)
            .buttonStyle(.bordered)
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

            let keyLabel = Self.labelForKeyCode(event.keyCode, event: event)
            display += keyLabel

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

    /// Formats a virtual key code cleanly into a short display glyph or uppercased character.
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
