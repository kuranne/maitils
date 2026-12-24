import AppKit
import Darwin
import MaitilsBridge
import SwiftUI

/// C-ABI version for optional per-OS native UI libraries embedded inside `.maitilsplugin` bundles.
enum MaitilsNativeUIABI {
    static let currentVersion: UInt32 = 1
}

private typealias NativeUIAbiVersionFn = @convention(c) () -> UInt32
private typealias NativeUIEventCallback = @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void
private typealias NativeUICreateVCFn = @convention(c) (
    UnsafePointer<CChar>?,
    NativeUIEventCallback?,
    UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer?
private typealias NativeUIUpdateContextFn = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?
) -> Void
private typealias NativeUIDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

/// Context box passed across the C ABI so SwiftUI/AppKit plugin UIs can dispatch `PluginUiEventDTO` JSON.
final class NativeUIEventBridge: @unchecked Sendable {
    private let handler: @MainActor @Sendable (String) -> Void

    fileprivate init(handler: @escaping @MainActor @Sendable (String) -> Void) {
        self.handler = handler
    }

    func forward(_ json: String) {
        Task { @MainActor [weak self] in
            self?.handler(json)
        }
    }
}

private func nativeUIEventTrampoline(
    eventJSON: UnsafePointer<CChar>?,
    userData: UnsafeMutableRawPointer?
) {
    guard let eventJSON, let userData else { return }
    let text = String(cString: eventJSON)
    let bridge = Unmanaged<NativeUIEventBridge>.fromOpaque(userData).takeUnretainedValue()
    bridge.forward(text)
}

/// Live handle owning a dynamically loaded optional macOS native UI library and its `NSViewController`.
@MainActor
final class LoadedNativePluginUI {
    let viewController: NSViewController
    private let dlHandle: UnsafeMutableRawPointer
    private let vcPointer: UnsafeMutableRawPointer
    private let updateFn: NativeUIUpdateContextFn?
    private let destroyFn: NativeUIDestroyFn?
    private let eventBridge: NativeUIEventBridge
    private var isDestroyed = false

    fileprivate init(
        viewController: NSViewController,
        dlHandle: UnsafeMutableRawPointer,
        vcPointer: UnsafeMutableRawPointer,
        updateFn: NativeUIUpdateContextFn?,
        destroyFn: NativeUIDestroyFn?,
        eventBridge: NativeUIEventBridge
    ) {
        self.viewController = viewController
        self.dlHandle = dlHandle
        self.vcPointer = vcPointer
        self.updateFn = updateFn
        self.destroyFn = destroyFn
        self.eventBridge = eventBridge
    }

    func updateContext(_ contextJSON: String) {
        guard !isDestroyed, let updateFn else { return }
        contextJSON.withCString { ptr in
            updateFn(vcPointer, ptr)
        }
    }

    func destroy() {
        guard !isDestroyed else { return }
        isDestroyed = true
        destroyFn?(vcPointer)
        dlclose(dlHandle)
    }

    isolated deinit {
        destroy()
    }
}

/// Loads optional per-OS Swift/AppKit native UI `.dylib` bundles guarded by Rust's crash sentinel.
@MainActor
enum NativePluginUILoader {
    /// Resolves `<bundlePath>/Contents/MacOS/<libraryName>` or `<bundlePath>/<libraryName>`.
    static func resolveLibraryPath(bundlePath: String, libraryName: String) -> String? {
        let trimmed = libraryName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return nil }
        let base = URL(fileURLWithPath: bundlePath, isDirectory: true)
        let macosCandidate = base.appendingPathComponent("Contents/MacOS").appendingPathComponent(trimmed).path
        if FileManager.default.fileExists(atPath: macosCandidate) {
            return macosCandidate
        }
        let flatCandidate = base.appendingPathComponent(trimmed).path
        if FileManager.default.fileExists(atPath: flatCandidate) {
            return flatCandidate
        }
        return nil
    }

    /// Attempts to load and initialize a plugin's optional macOS native UI library.
    /// Returns `nil` cleanly on any error so the caller falls back to `DeclarativePluginView`.
    static func tryLoad(
        pluginID: String,
        bundlePath: String,
        libraryName: String,
        contextJSON: String,
        runtime: RustRuntime,
        onEventJSON: @escaping @MainActor @Sendable (String) -> Void
    ) -> LoadedNativePluginUI? {
        guard let libPath = resolveLibraryPath(bundlePath: bundlePath, libraryName: libraryName) else {
            return nil
        }

        runtime.beginPluginCrashGuard(id: pluginID, phase: "native_ui")
        defer { runtime.endPluginCrashGuard(id: pluginID) }

        guard let handle = dlopen(libPath, RTLD_NOW | RTLD_LOCAL) else {
            return nil
        }

        guard let abiSym = dlsym(handle, "maitils_native_ui_abi_version") else {
            dlclose(handle)
            return nil
        }
        let abiFn = unsafeBitCast(abiSym, to: NativeUIAbiVersionFn.self)
        guard abiFn() == MaitilsNativeUIABI.currentVersion else {
            dlclose(handle)
            return nil
        }

        guard let createSym = dlsym(handle, "maitils_native_ui_create_view_controller") else {
            dlclose(handle)
            return nil
        }
        let createFn = unsafeBitCast(createSym, to: NativeUICreateVCFn.self)
        let updateFn = dlsym(handle, "maitils_native_ui_update_context").map {
            unsafeBitCast($0, to: NativeUIUpdateContextFn.self)
        }
        let destroyFn = dlsym(handle, "maitils_native_ui_destroy").map {
            unsafeBitCast($0, to: NativeUIDestroyFn.self)
        }

        let bridge = NativeUIEventBridge(handler: onEventJSON)
        let userData = Unmanaged.passUnretained(bridge).toOpaque()
        let vcPtr: UnsafeMutableRawPointer? = contextJSON.withCString { ctxPtr in
            createFn(ctxPtr, nativeUIEventTrampoline, userData)
        }
        guard let vcPtr else {
            dlclose(handle)
            return nil
        }

        let vc = Unmanaged<NSViewController>.fromOpaque(vcPtr).takeUnretainedValue()
        return LoadedNativePluginUI(
            viewController: vc,
            dlHandle: handle,
            vcPointer: vcPtr,
            updateFn: updateFn,
            destroyFn: destroyFn,
            eventBridge: bridge
        )
    }
}

/// Hosts an optional plugin-supplied `NSViewController` inside SwiftUI with live context updates.
struct NativePluginUIContainer: NSViewControllerRepresentable {
    let loadedUI: LoadedNativePluginUI
    @ObservedObject var stateProxy: PluginStateProxy
    let contextProvider: @MainActor () -> String

    func makeNSViewController(context: Context) -> NSViewController {
        loadedUI.viewController
    }

    func updateNSViewController(_ nsViewController: NSViewController, context: Context) {
        _ = stateProxy.revision
        loadedUI.updateContext(contextProvider())
    }

    static func dismantleNSViewController(_ nsViewController: NSViewController, coordinator: ()) {
        // Lifecycle destruction is owned by `LoadedNativePluginUI`.
    }
}

/// Thin wrapper rendering a plugin's custom native UI alongside standard `Shortcuts` and `Uninstall` actions.
struct HybridNativePluginHostView: View {
    let plugin: NativeHostedPlugin
    let loadedUI: LoadedNativePluginUI
    let onUninstall: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            NativePluginUIContainer(
                loadedUI: loadedUI,
                stateProxy: plugin.stateProxy,
                contextProvider: { plugin.capability.contextJSON() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 12) {
                Button("Uninstall", role: .destructive, action: onUninstall)
                    .controlSize(.small)
                    .foregroundStyle(.red)
                Spacer()
                Button("Shortcuts") {
                    plugin.openShortcuts()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(SettingsCanvasBackground())
        }
    }
}
