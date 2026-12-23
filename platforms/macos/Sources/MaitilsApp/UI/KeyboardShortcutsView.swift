import MaitilsBridge
import SwiftUI

/// Dedicated Keyboard Shortcuts pane modeled after macOS System Settings → Keyboard Shortcuts.
struct KeyboardShortcutsView: View {
    @ObservedObject var clipboard: ClipboardController
    @ObservedObject var superKey: SuperKeyController
    @ObservedObject var router: SettingsRouter

    private var triggerDisplayName: String {
        switch superKey.triggerKey {
        case "right_option": return "Right Option"
        case "right_command": return "Right Command"
        case "right_control": return "Right Control"
        case "left_control": return "Left Control"
        case "caps_lock": return "Caps Lock"
        default: return superKey.triggerKey
        }
    }

    private var tapActionName: String {
        switch superKey.tapAction {
        case "escape": return "Escape"
        case "caps_lock": return "Caps Lock"
        default: return "None"
        }
    }

    private var chordPreview: String {
        superKey.includeShift ? "⌃ ⌥ ⇧ ⌘" : "⌃ ⌥ ⌘"
    }

    var body: some View {
        Form {
            Section {
                ShortcutRecorderRow(
                    title: "History Popup",
                    infoText: "Opens the non-activating clipboard popup. Hold ⌘ inside the popup to drag, press ⌘↑↓, or click items to reorder. Press ⌘M to toggle FIFO/LIFO.",
                    binding: $clipboard.popupHotkey
                )

                ShortcutRecorderRow(
                    title: "Sequential Paste",
                    infoText: "Pastes the next queued item in FIFO or LIFO order. When Super Key uses Right Option (⌥), use Left Option (⌥) or re-record with Super Key.",
                    binding: $clipboard.fifoPasteHotkey
                )

                ShortcutRecorderRow(
                    title: "Clear Queue",
                    infoText: "Clears pending sequential paste badges without deleting saved clipboard history.",
                    binding: $clipboard.fifoClearHotkey
                )

                if let error = clipboard.hotkeyRegistrationError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SettingsSectionHeader(
                    title: "Clipboard",
                    infoText: "Click any keycap and press a new key combination. Press Esc to cancel."
                )
            }

            Section("Super Key") {
                SettingsCompactDetailRows(
                    title: "Trigger & Chord",
                    value: "\(triggerDisplayName) → \(chordPreview)",
                    caption: "Quick tap: \(tapActionName) (\(superKey.tapTimeoutMs) ms)",
                    primaryButtonTitle: "Edit…",
                    onPrimaryAction: {
                        router.openFeatureSheet("superkey")
                    }
                )
            }

            Section {
                HStack {
                    Text("Reset Clipboard shortcuts to their default bindings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore Defaults") {
                        clipboard.popupHotkey = .popupDefault
                        clipboard.fifoPasteHotkey = .fifoPasteDefault
                        clipboard.fifoClearHotkey = .fifoClearDefault
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(SettingsCanvasBackground())
        .navigationTitle("Keyboard Shortcuts")
    }
}
