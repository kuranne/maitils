import MaitilsBridge
import SwiftUI

/// Modal System Settings-style configuration sheet for the `Super Key` module.
struct SuperKeyView: View {
    @ObservedObject var controller: SuperKeyController
    @Environment(\.dismiss) private var dismiss

    private static let timeoutFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 50
        formatter.maximum = 1000
        return formatter
    }()

    private var modifierPreview: String {
        controller.includeShift ? "⌃ ⌥ ⇧ ⌘" : "⌃ ⌥ ⌘"
    }

    var body: some View {
        SettingsSheetContainer(
            title: "Super Key",
            subtitle: "Turns one physical key into a modifier chord (⌃⌥⌘) when held and an optional quick-tap key.",
            systemImage: "command",
            tint: .indigo,
            helpText: "Right Option keeps Caps Lock free for EN/TH switching. Leaving Shift off lets you combine Super+Shift+<key> shortcuts such as sequential paste.",
            isEnabled: $controller.isEnabled,
            onResetDefaults: { controller.resetDefaults() },
            onDone: {
                controller.commitPendingEditsImmediately()
                dismiss()
            }
        ) {
            statusSection
            keyMappingSection
            configSection
        }
        .onAppear {
            controller.refreshPermissionStatus()
        }
    }

    private var statusSection: some View {
        Section("Status & Permissions") {
            LabeledContent("Event Tap") {
                SettingsStatusText(
                    text: controller.statusBadgeText,
                    isWarning: controller.isEnabled && controller.statusBadgeText != "Running"
                )
            }

            LabeledContent("Accessibility") {
                if controller.hasAccessibilityPermission {
                    SettingsStatusText(text: "Granted")
                } else {
                    HStack(spacing: 6) {
                        SettingsStatusText(text: "Required", isWarning: true)
                        Button("Grant…") { controller.requestAccessibilityPermission() }
                            .controlSize(.small)
                        Button("Settings") { controller.openAccessibilitySettings() }
                            .controlSize(.small)
                    }
                }
            }

            LabeledContent("Last Event") {
                Text(controller.lastEventNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var keyMappingSection: some View {
        Section {
            Picker("Trigger Key", selection: $controller.triggerKey) {
                Text("Right Option (⌥)").tag("right_option")
                Text("Right Command (⌘)").tag("right_command")
                Text("Right Control (⌃)").tag("right_control")
                Text("Left Control (⌃)").tag("left_control")
                Text("Caps Lock (hidutil → F18)").tag("caps_lock")
            }

            Toggle("Include Shift (Hyper ⌃⌥⇧⌘)", isOn: $controller.includeShift)

            LabeledContent("Active Chord") {
                Text(modifierPreview)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Picker("Quick Tap Action", selection: $controller.tapAction) {
                Text("Escape (Esc)").tag("escape")
                Text("Caps Lock").tag("caps_lock")
                Text("None").tag("none")
            }

            LabeledContent("Tap Threshold (ms)") {
                TextField("", value: $controller.tapTimeoutMs, formatter: Self.timeoutFormatter, prompt: Text("250"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .onSubmit { controller.commitPendingEditsImmediately() }
            }
        } header: {
            SettingsSectionHeader(
                title: "Key Mapping",
                infoText: "Hold the trigger key with another key to send the active chord, or tap and release within Tap Threshold to send the quick-tap action."
            )
        }
    }

    private var configSection: some View {
        Section("Configuration") {
            SettingsCompactDetailRows(
                title: "superkey.toml",
                value: controller.configPath,
                caption: "Edits on disk reload automatically.",
                secondaryButtonTitle: "Reveal",
                onSecondaryAction: { controller.revealConfigInFinder() },
                primaryButtonTitle: "Open…",
                onPrimaryAction: { controller.openConfigFile() }
            )

            if let error = controller.lastConfigError, error.contains("superkey.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
