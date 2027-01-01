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

/// Thread-safe token registry keeping `NativeUIEventBridge` references alive across the C ABI
/// without passing dangling unmanaged pointers (`MAC-03`).
private final class NativeUIEventBridgeRegistry: @unchecked Sendable {
    static let shared = NativeUIEventBridgeRegistry()

    private let lock = NSLock()
    private var nextToken: UInt = 1
    private var bridges: [UInt: NativeUIEventBridge] = [:]

    private init() {}

    func register(_ bridge: NativeUIEventBridge) -> UInt {
        lock.lock()
        defer { lock.unlock() }
        let token = nextToken
        nextToken &+= 1
        if nextToken == 0 { nextToken = 1 }
        bridges[token] = bridge
        return token
    }

    func unregister(_ token: UInt) {
        guard token != 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        bridges.removeValue(forKey: token)
    }

    func forward(token: UInt, json: String) {
        guard token != 0 else { return }
        lock.lock()
        let bridge = bridges[token]
        lock.unlock()
        bridge?.forward(json)
    }
}

private func nativeUIEventTrampoline(
    eventJSON: UnsafePointer<CChar>?,
    userData: UnsafeMutableRawPointer?
) {
    guard let eventJSON, let userData else { return }
    let text = String(cString: eventJSON)
    let token = UInt(bitPattern: userData)
    NativeUIEventBridgeRegistry.shared.forward(token: token, json: text)
}

/// Live handle owning a dynamically loaded optional macOS native UI library and its `NSViewController`.
@MainActor
final class LoadedNativePluginUI {
    let viewController: NSViewController
    private let dlHandle: UnsafeMutableRawPointer
    private let vcPointer: UnsafeMutableRawPointer
    private let updateFn: NativeUIUpdateContextFn?
    private let destroyFn: NativeUIDestroyFn?
    private let bridgeToken: UInt
    private var isDestroyed = false

    fileprivate init(
        viewController: NSViewController,
        dlHandle: UnsafeMutableRawPointer,
        vcPointer: UnsafeMutableRawPointer,
        updateFn: NativeUIUpdateContextFn?,
        destroyFn: NativeUIDestroyFn?,
        bridgeToken: UInt
    ) {
        self.viewController = viewController
        self.dlHandle = dlHandle
        self.vcPointer = vcPointer
        self.updateFn = updateFn
        self.destroyFn = destroyFn
        self.bridgeToken = bridgeToken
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
        // Unregister event bridge first so any late async callback becomes a safe no-op.
        NativeUIEventBridgeRegistry.shared.unregister(bridgeToken)
        viewController.view.removeFromSuperview()
        destroyFn?(vcPointer)
        // Intentionally do NOT call `dlclose(dlHandle)` after Swift/ObjC classes from the dylib
        // have been instantiated (Apple Mach-O/ObjC runtime safety prevents unloading active classes).
        _ = dlHandle
    }

    isolated deinit {
        destroy()
    }
}

/// Loads optional per-OS Swift/AppKit native UI `.dylib` bundles guarded by Rust's crash sentinel.
@MainActor
enum NativePluginUILoader {
    /// Resolves `<bundlePath>/Contents/MacOS/<libraryName>` or `<bundlePath>/<libraryName>`
    /// with strict single-filename validation and canonical symlink containment.
    static func resolveLibraryPath(bundlePath: String, libraryName: String) -> String? {
        MaitilsSecurityValidators.resolveCanonicalBundleLibrary(
            bundlePath: bundlePath,
            libraryName: libraryName
        )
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
        let bridgeToken = NativeUIEventBridgeRegistry.shared.register(bridge)
        let userData = UnsafeMutableRawPointer(bitPattern: bridgeToken)
        let vcPtr: UnsafeMutableRawPointer? = contextJSON.withCString { ctxPtr in
            createFn(ctxPtr, nativeUIEventTrampoline, userData)
        }
        guard let vcPtr else {
            NativeUIEventBridgeRegistry.shared.unregister(bridgeToken)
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
            bridgeToken: bridgeToken
        )
    }
}

/// Hosts an optional plugin-supplied `NSViewController` inside SwiftUI with live context updates.
struct NativePluginUIContainer: NSViewControllerRepresentable {
    let loadedUI: LoadedNativePluginUI
    let stateProxy: PluginStateProxy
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
                contextProvider: { plugin.enrichedContextJSON() }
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
