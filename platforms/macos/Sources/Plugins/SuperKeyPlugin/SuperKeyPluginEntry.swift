import Combine
import Foundation
import MaitilsBridge
import SwiftUI

/// Principal factory class loaded dynamically from `superkey.maitilsplugin`.
@objc(SuperKeyPluginEntry)
@MainActor
public final class SuperKeyPluginEntry: MaitilsPluginFactory {
    public override func createPlugin(context: MaitilsPluginHostContext) -> any MaitilsLoadedPlugin {
        SuperKeyPluginInstance(context: context)
    }
}

/// Live `Super Key` plugin wrapping `SuperKeyController`, sheet UI, and Shortcuts summary section.
@MainActor
private final class SuperKeyPluginInstance: MaitilsLoadedPlugin {
    let id = "superkey"
    private let controller: SuperKeyController
    private let openFeatureSheet: @MainActor (String) -> Void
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
        self.controller = SuperKeyController(runtime: context.runtime)
        self.openFeatureSheet = context.openFeatureSheet

        Publishers.Merge(
            controller.$isEnabled.dropFirst().map { _ in () },
            controller.$hasAccessibilityPermission.dropFirst().map { _ in () }
        )
        .sink { [weak self] _ in self?.changeSubject.send() }
        .store(in: &cancellables)
    }

    func makeSettingsSheetView(onUninstall: @escaping @MainActor () -> Void) -> AnyView {
        AnyView(SuperKeyView(controller: controller, onUninstall: onUninstall))
    }

    func makeShortcutsSectionView() -> AnyView? {
        AnyView(
            SuperKeyShortcutsSection(
                controller: controller,
                onEdit: { [weak self] in self?.openFeatureSheet("superkey") }
            )
        )
    }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshPermissionStatus()
    }

    func shutdown() {
        controller.shutdown()
    }
}

/// Summary section contributed by `Super Key` to the host `Shortcuts` tab.
private struct SuperKeyShortcutsSection: View {
    @ObservedObject var controller: SuperKeyController
    let onEdit: () -> Void

    private var triggerDisplayName: String {
        switch controller.triggerKey {
        case "right_option": return "Right Option"
        case "right_command": return "Right Command"
        case "right_control": return "Right Control"
        case "left_control": return "Left Control"
        case "caps_lock": return "Caps Lock"
        default: return controller.triggerKey
        }
    }

    private var tapActionName: String {
        switch controller.tapAction {
        case "escape": return "Escape"
        case "caps_lock": return "Caps Lock"
        default: return "None"
        }
    }

    private var chordPreview: String {
        controller.includeShift ? "⌃ ⌥ ⇧ ⌘" : "⌃ ⌥ ⌘"
    }

    var body: some View {
        Section("Super Key") {
            SettingsCompactDetailRows(
                title: "Trigger & Chord",
                value: "\(triggerDisplayName) → \(chordPreview)",
                caption: "Quick tap: \(tapActionName) (\(controller.tapTimeoutMs) ms)",
                primaryButtonTitle: "Edit…",
                onPrimaryAction: onEdit
            )
        }
    }
}
