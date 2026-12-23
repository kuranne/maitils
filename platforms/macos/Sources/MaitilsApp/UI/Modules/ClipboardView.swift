import MaitilsBridge
import SwiftUI

/// Modal System Settings-style configuration sheet for the `Clipboard` module.
struct ClipboardView: View {
    @ObservedObject var controller: ClipboardController
    let onOpenPopup: () -> Void
    @Environment(\.dismiss) private var dismiss

    private static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        return formatter
    }()

    var body: some View {
        SettingsSheetContainer(
            title: "Clipboard",
            subtitle: "Maccy-style searchable history with Always-on FIFO/LIFO sequential paste and Command-hold reordering.",
            systemImage: "doc.on.clipboard",
            tint: .cyan,
            helpText: "Shortcuts are configured in Keyboard Shortcuts. Inside the history popup, hold ⌘ to drag, press ⌘↑↓, or click rows to pick #1, #2… order. Press ⌘M to toggle FIFO/LIFO.",
            isEnabled: $controller.isEnabled,
            onResetDefaults: { controller.resetDefaults() },
            onDone: {
                controller.commitPendingEditsImmediately()
                dismiss()
            }
        ) {
            statusSection
            storageSection
            ignoredAppsSection
            configSection
        }
        .onAppear {
            controller.refreshPermissionStatus()
        }
    }

    private var statusSection: some View {
        Section("Status & Queue") {
            LabeledContent("Accessibility") {
                if controller.hasAccessibilityPermission {
                    SettingsStatusPill(text: "Granted", color: .green)
                } else {
                    HStack(spacing: 6) {
                        SettingsStatusPill(text: "Required", color: .orange)
                        Button("Grant…") { controller.requestAccessibilityPermission() }
                            .controlSize(.small)
                        Button("Settings") { controller.openAccessibilitySettings() }
                            .controlSize(.small)
                    }
                }
            }

            Picker("Sequential Order", selection: $controller.sequentialMode) {
                Text("FIFO (Oldest First)").tag("fifo")
                Text("LIFO (Newest First)").tag("lifo")
            }
            .pickerStyle(.segmented)

            LabeledContent("\(controller.sequentialModeLabel) Queue") {
                HStack(spacing: 8) {
                    Text("\(controller.itemCount) saved")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SettingsStatusPill(
                        text: controller.fifoCount > 0 ? "\(controller.fifoCount) queued" : "Empty",
                        color: controller.fifoCount > 0 ? .accentColor : .secondary
                    )
                }
            }

            HStack(spacing: 8) {
                Button("Open Popup") {
                    dismiss()
                    onOpenPopup()
                }
                Button("Paste Next") {
                    dismiss()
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
            SettingsSectionHeader(
                title: "Storage & Limits",
                infoText: "Copied files store path references only (zero file copying). Images above Max Image Size are skipped to protect disk space."
            )
        }
    }

    private var ignoredAppsSection: some View {
        Section {
            SettingsEditableListBox(
                items: controller.ignoredApps,
                emptyPlaceholder: "No ignored apps",
                iconName: "eye.slash",
                addPrompt: "e.g. com.1password.1password",
                onAdd: { controller.addIgnoredApp($0) },
                onRemove: { controller.removeIgnoredApp($0) }
            )
        } header: {
            SettingsSectionHeader(
                title: "Ignored Apps",
                infoText: "Concealed and transient password-manager items are always skipped automatically."
            )
        }
    }

    private var configSection: some View {
        Section("Configuration") {
            SettingsCompactDetailRows(
                title: "clipboard.toml",
                value: controller.configPath,
                caption: "Edits on disk reload automatically.",
                secondaryButtonTitle: "Reveal",
                onSecondaryAction: { controller.revealConfigInFinder() },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { controller.openConfigFile() }
            )

            if let error = controller.lastConfigError, error.contains("clipboard.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
