import Combine
import Foundation
import MaitilsBridge
import SwiftUI

/// Principal factory class loaded dynamically from `clipboard.maitilsplugin`.
@objc(ClipboardPluginEntry)
@MainActor
public final class ClipboardPluginEntry: MaitilsPluginFactory {
    public override func createPlugin(context: MaitilsPluginHostContext) -> any MaitilsLoadedPlugin {
        ClipboardPluginInstance(context: context)
    }
}

/// Live `Clipboard` plugin wrapping `ClipboardController`, popup panel, shortcuts section, and toolbar trigger.
@MainActor
private final class ClipboardPluginInstance: MaitilsLoadedPlugin {
    let id = "clipboard"
    private let controller: ClipboardController
    private let popup: ClipboardPopupController
    private let changeSubject = PassthroughSubject<Void, Never>()
    private var cancellables: Set<AnyCancellable> = []

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool {
        controller.isEnabled && !controller.hasAccessibilityPermission
    }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        changeSubject.eraseToAnyPublisher()
    }

    init(context: MaitilsPluginHostContext) {
        let clip = ClipboardController(runtime: context.runtime)
        self.controller = clip
        self.popup = ClipboardPopupController(clipboard: clip)

        Publishers.Merge(
            clip.$isEnabled.dropFirst().map { _ in () },
            clip.$hasAccessibilityPermission.dropFirst().map { _ in () }
        )
        .sink { [weak self] _ in self?.changeSubject.send() }
        .store(in: &cancellables)
    }

    func makeSettingsSheetView(onUninstall: @escaping @MainActor () -> Void) -> AnyView {
        AnyView(
            ClipboardView(
                controller: controller,
                onOpenPopup: { [weak self] in
                    self?.popup.show(preferExternalApp: true)
                },
                onUninstall: onUninstall
            )
        )
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(ClipboardShortcutsSection(controller: controller))
    }

    func makeToolbarActionView() -> AnyView? {
        AnyView(
            Button { [weak self] in
                self?.popup.toggle(preferExternalApp: true)
            } label: {
                Image(systemName: "doc.on.clipboard")
            }
            .help("Open Clipboard History")
        )
    }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshPermissionStatus()
    }

    func shutdown() {
        popup.hide()
        controller.shutdown()
    }
}

/// Shortcut recorder section contributed by `Clipboard` to the host `Shortcuts` tab.
private struct ClipboardShortcutsSection: View {
    @ObservedObject var controller: ClipboardController

    var body: some View {
        Section {
            ShortcutRecorderRow(
                title: "History Popup",
                infoText: "Opens the non-activating clipboard popup. Hold ⌘ inside the popup to drag, press ⌘↑↓, or click items to reorder. Press ⌘M to toggle FIFO/LIFO.",
                binding: $controller.popupHotkey
            )

            ShortcutRecorderRow(
                title: "Sequential Paste",
                infoText: "Pastes the next queued item in FIFO or LIFO order. When Super Key uses Right Option (⌥), use Left Option (⌥) or re-record with Super Key.",
                binding: $controller.fifoPasteHotkey
            )

            ShortcutRecorderRow(
                title: "Clear Queue",
                infoText: "Clears pending sequential paste badges without deleting saved clipboard history.",
                binding: $controller.fifoClearHotkey
            )

            if let error = controller.hotkeyRegistrationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Reset Clipboard shortcuts to their default bindings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") {
                    controller.popupHotkey = .popupDefault
                    controller.fifoPasteHotkey = .fifoPasteDefault
                    controller.fifoClearHotkey = .fifoClearDefault
                }
                .controlSize(.small)
            }
        } header: {
            SettingsSectionHeader(
                title: "Clipboard",
                infoText: "Click any keycap and press a new key combination. Press Esc to cancel."
            )
        }
    }
}
