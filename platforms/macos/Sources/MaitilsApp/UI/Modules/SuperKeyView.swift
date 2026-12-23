import MaitilsBridge
import SwiftUI

/// Grouped configuration view for the `Super Key` module.
struct SuperKeyView: View {
    @ObservedObject var controller: SuperKeyController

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
        Form {
            statusSection
            keyMappingSection
            configFileSection
            actionsSection
        }
        .formStyle(.grouped)
        .navigationTitle("Super Key")
        .onAppear {
            controller.refreshPermissionStatus()
        }
    }

    /// Module enable switch, Accessibility permission controls, and live event tap status.
    private var statusSection: some View {
        Section("Status & Permissions") {
            Toggle("Enable Super Key", isOn: $controller.isEnabled)

            LabeledContent("Event Tap") {
                statusPill(
                    text: controller.statusBadgeText,
                    color: statusColor
                )
            }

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
                    }
                }
            }

            LabeledContent("Last Event") {
                Text(controller.lastEventNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            HStack {
                Spacer()
                Button("Refresh Status") {
                    controller.refreshPermissionStatus()
                }
                .controlSize(.small)
            }
        }
    }

    /// Trigger key, modifier chord, quick-tap action, and press threshold settings.
    private var keyMappingSection: some View {
        Section {
            Picker("Trigger Key", selection: $controller.triggerKey) {
                Text("Right Option (⌥)").tag("right_option")
                Text("Right Command (⌘)").tag("right_command")
                Text("Right Control (⌃)").tag("right_control")
                Text("Left Control (⌃)").tag("left_control")
                Text("Caps Lock (via hidutil → F18)").tag("caps_lock")
            }

            Toggle("Include Shift (Hyper ⌃⌥⇧⌘)", isOn: $controller.includeShift)

            LabeledContent("Active Chord") {
                Text(modifierPreview)
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(Capsule())
            }

            Picker("Quick Tap Action", selection: $controller.tapAction) {
                Text("Escape (Esc)").tag("escape")
                Text("Caps Lock").tag("caps_lock")
                Text("None").tag("none")
            }

            LabeledContent("Tap Threshold (ms)") {
                TextField("250", value: $controller.tapTimeoutMs, formatter: Self.timeoutFormatter)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .onSubmit {
                        controller.commitPendingEditsImmediately()
                    }
            }
        } header: {
            Text("Key Mapping")
        } footer: {
            Text("Right Option keeps Caps Lock free for EN/TH input switching. Leaving Shift off lets you combine Super+Shift+<key> (for example, FIFO paste).")
        }
    }

    /// Per-module TOML config path and quick-open actions with live auto-reload note.
    private var configFileSection: some View {
        Section {
            Text(controller.configPath)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let error = controller.lastConfigError,
               error.contains("superkey.toml") {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Open superkey.toml") {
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

    /// Utility reset controls for restoring module defaults.
    private var actionsSection: some View {
        Section {
            HStack {
                Text("Restore default trigger key, modifiers, and tap action for Super Key.")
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

    private var statusColor: Color {
        if !controller.isEnabled {
            return .secondary
        }
        return controller.statusBadgeText == "Running" ? .green : .orange
    }

    /// Renders a compact capsule badge for live status values.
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
