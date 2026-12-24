import Combine
import Foundation
import MaitilsBridge
import SwiftUI

/// Principal factory class loaded dynamically from `music-action.maitilsplugin`.
@objc(MusicActionPluginEntry)
@MainActor
public final class MusicActionPluginEntry: MaitilsPluginFactory {
    public override func createPlugin(context: MaitilsPluginHostContext) -> any MaitilsLoadedPlugin {
        MusicActionPluginInstance(context: context)
    }
}

/// Live `Music Action` plugin wrapping `MuactlnController` and its modal settings sheet.
@MainActor
private final class MusicActionPluginInstance: MaitilsLoadedPlugin {
    let id = "music-action"
    private let controller: MuactlnController
    private let changeSubject = PassthroughSubject<Void, Never>()
    private var cancellables: Set<AnyCancellable> = []

    var isEnabled: Bool {
        get { controller.isEnabled }
        set { controller.isEnabled = newValue }
    }

    var needsAttention: Bool { false }

    var stateChangedPublisher: AnyPublisher<Void, Never> {
        changeSubject.eraseToAnyPublisher()
    }

    init(context: MaitilsPluginHostContext) {
        self.controller = MuactlnController(
            runtime: context.runtime,
            autoStartStream: true,
            watchConfigFiles: false
        )
        controller.$isEnabled
            .dropFirst()
            .sink { [weak self] _ in self?.changeSubject.send() }
            .store(in: &cancellables)
    }

    func makeSettingsSheetView(onUninstall: @escaping @MainActor () -> Void) -> AnyView {
        AnyView(MuactlnView(controller: controller, onUninstall: onUninstall))
    }

    func makeShortcutsSectionView() -> AnyView? { nil }

    func makeToolbarActionView() -> AnyView? { nil }

    func applyExternalReload(_ result: OperationResultDTO) {
        controller.applyExternalReload(result)
    }

    func refreshPermissionStatus() {
        controller.refreshStatus()
    }

    func shutdown() {
        controller.shutdown()
    }
}
