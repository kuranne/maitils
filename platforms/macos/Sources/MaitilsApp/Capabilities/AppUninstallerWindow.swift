import AppKit
import MaitilsBridge
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Observable view model driving the 3-step Uninstall Wizard and Orphans Leftover Scanner.
@Observable
@MainActor
final class AppUninstallerViewModel {
    private let capability: AppUninstallerCapability
    private var activeTask: Task<Void, Never>?
    private var sizingTask: Task<Void, Never>?

    var activeTab: UninstallerTab = .uninstall
    var step: UninstallerWizardStep = .selectApp
    var mode: UninstallerOperationMode = .uninstall

    // Step 1
    var installedApps: [InstalledAppDTO] = []
    var isLoadingApps = false
    var uninstallSearchQuery = ""
    var orphanSearchQuery = ""
    var isSearchPresented = false
    var appFilter: UninstallerAppFilter = .all
    var isDropTargeted = false

    // Step 2
    var selectedApp: InstalledAppDTO?
    var scanDepth: UninstallerScanDepth
    var deleteMode: UninstallerDeleteMode
    var useHomebrewUninstall = true
    var quitRunningAndUnloadAgents: Bool
    var flushCfprefsd: Bool
    enum PendingPermanentTarget: Sendable {
        case uninstall
        case orphans
    }

    var residuals: [ResidualItemDTO] = []
    var isScanningResiduals = false
    var permissionLimitedPaths: [String] = []
    var pendingPermanentTarget: PendingPermanentTarget?

    // Step 3
    var isExecuting = false
    var progressMessages: [String] = []
    var latestReport: ReportOutputDTO?
    var latestOutcomes: [ExecutionItemOutcomeDTO] = []
    var latestCaskResult: String?

    // Orphans tab
    var orphanGroups: [OrphanGroupDTO] = []
    var isScanningOrphans = false
    var orphanPermissionLimitedPaths: [String] = []
    var orphanReport: ReportOutputDTO?
    var orphanOutcomes: [ExecutionItemOutcomeDTO] = []
    var hasScannedOrphans = false

    init(capability: AppUninstallerCapability) {
        self.capability = capability
        self.scanDepth = capability.defaultScanDepth
        self.deleteMode = capability.defaultDeleteMode
        self.quitRunningAndUnloadAgents = capability.quitRunningApp
        self.flushCfprefsd = capability.flushCfprefsd
    }

    var filteredApps: [InstalledAppDTO] {
        installedApps.filter { app in
            switch appFilter {
            case .all: break
            case .homebrew: if !app.isHomebrewManaged { return false }
            case .manual: if app.isHomebrewManaged { return false }
            }
            let q = uninstallSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            return app.name.localizedCaseInsensitiveContains(q)
                || app.bundleID.localizedCaseInsensitiveContains(q)
                || (app.cask?.token.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var filteredOrphanGroups: [OrphanGroupDTO] {
        let q = orphanSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return orphanGroups }
        return orphanGroups.compactMap { group in
            if group.displayName.localizedCaseInsensitiveContains(q)
                || group.key.localizedCaseInsensitiveContains(q) {
                return group
            }
            let matchingItems = group.items.filter { $0.path.localizedCaseInsensitiveContains(q) }
            guard !matchingItems.isEmpty else { return nil }
            var copy = group
            copy.items = matchingItems
            return copy
        }
    }

    func activateSearch() {
        isSearchPresented = true
    }

    var selectedResidualItems: [ResidualItemDTO] {
        residuals.filter(\.isSelected)
    }

    var selectedResidualBytes: UInt64 {
        selectedResidualItems.reduce(0) { $0 &+ $1.sizeBytes }
    }

    var selectedOrphanItems: [ResidualItemDTO] {
        orphanGroups.flatMap(\.items).filter(\.isSelected)
    }

    var selectedOrphanBytes: UInt64 {
        selectedOrphanItems.reduce(0) { $0 &+ $1.sizeBytes }
    }

    var groupedResiduals: [(category: ResidualCategoryDTO, items: [ResidualItemDTO])] {
        let q = uninstallSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: [ResidualItemDTO]
        if q.isEmpty || step != .scanAndReview {
            source = residuals
        } else {
            source = residuals.filter {
                $0.path.localizedCaseInsensitiveContains(q)
                    || $0.category.displayName.localizedCaseInsensitiveContains(q)
            }
        }
        let grouped = Dictionary(grouping: source, by: \.category)
        return ResidualCategoryDTO.allCases.compactMap { cat in
            guard let items = grouped[cat], !items.isEmpty else { return nil }
            return (cat, items)
        }
    }

    func cancelTasks() {
        activeTask?.cancel()
        activeTask = nil
        sizingTask?.cancel()
        sizingTask = nil
    }

    func loadAppsIfNeeded(force: Bool = false) {
        if !force && (!installedApps.isEmpty || isLoadingApps) { return }
        activeTask?.cancel()
        isLoadingApps = true
        let brewPath = capability.resolvedBrewPath
        let protected = capability.protectedApps
        let callRust = capability.makeRustCaller()

        activeTask = Task {
            // Phase 1: show local apps immediately (< 30 ms).
            let localApps = await AppUninstallerScanner.loadInstalledAppsFast(protectedApps: protected)
            guard !Task.isCancelled else { return }
            self.installedApps = localApps
            self.isLoadingApps = false

            // Phase 2: enrich with Homebrew Cask badges asynchronously (~0.5 s).
            let enriched = await AppUninstallerScanner.attachHomebrewCasks(
                to: localApps,
                brewPath: brewPath,
                callRust: callRust
            )
            guard !Task.isCancelled else { return }
            self.installedApps = enriched
        }
    }

    func inspectExternalApp(url: URL) {
        guard url.pathExtension.lowercased() == "app" else { return }
        let path = url.path
        if let existing = installedApps.first(where: { $0.path == path }) {
            beginWizard(for: existing, mode: .uninstall)
            return
        }
        guard let inspected = AppUninstallerScanner.inspectAppBundle(at: path) else { return }
        Task {
            let brewPath = capability.resolvedBrewPath
            let callRust = capability.makeRustCaller()
            let protection = await AppUninstallerScanner.classifyApp(
                appPath: inspected.path,
                bundleID: inspected.bundleID,
                protectedApps: capability.protectedApps,
                callRust: callRust
            )
            let casks = await AppUninstallerScanner.loadHomebrewCasks(brewPath: brewPath, callRust: callRust)
            let matchedCask = casks.first { cask in
                cask.appTargets.contains { $0.lowercased() == path.lowercased() }
                    || (!inspected.bundleID.isEmpty && (cask.quitIds + cask.pkgutilIds).contains { $0.caseInsensitiveCompare(inspected.bundleID) == .orderedSame })
            }
            let item = InstalledAppDTO(
                path: inspected.path,
                name: inspected.name,
                bundleID: inspected.bundleID,
                version: inspected.version,
                executableName: inspected.executableName,
                sizeBytes: nil,
                cask: matchedCask,
                protection: protection
            )
            beginWizard(for: item, mode: .uninstall)
        }
    }

    func beginWizard(for app: InstalledAppDTO, mode: UninstallerOperationMode) {
        guard !app.isProtected else { return }
        self.activeTab = .uninstall
        self.selectedApp = app
        self.mode = mode
        self.useHomebrewUninstall = app.isHomebrewManaged && mode == .uninstall
        self.latestReport = nil
        self.latestOutcomes = []
        self.latestCaskResult = nil
        self.progressMessages = []
        self.step = .scanAndReview
        rescanSelectedApp()
    }

    func rescanSelectedApp() {
        guard let app = selectedApp else { return }
        activeTask?.cancel()
        sizingTask?.cancel()
        isScanningResiduals = true
        residuals = []
        permissionLimitedPaths = []
        let depth = scanDepth
        let includeApp = mode == .uninstall
        let protected = capability.protectedApps
        let callRust = capability.makeRustCaller()

        activeTask = Task {
            let result = await AppUninstallerScanner.scanResiduals(
                for: app,
                depth: depth,
                includeAppBundle: includeApp,
                protectedApps: protected,
                callRust: callRust
            )
            guard !Task.isCancelled else { return }
            self.residuals = result.items
            self.permissionLimitedPaths = result.permissionLimitedPaths
            self.isScanningResiduals = false

            // Phase 2: compute disk sizes in background without blocking interaction.
            let paths = result.items.map(\.path)
            self.sizingTask = Task {
                let sizes = await AppUninstallerScanner.computeSizes(forPaths: paths)
                guard !Task.isCancelled else { return }
                for idx in self.residuals.indices {
                    if let sz = sizes[self.residuals[idx].path] {
                        self.residuals[idx].sizeBytes = sz
                    }
                }
            }
        }
    }

    func setResidualSelected(id: String, selected: Bool) {
        guard let idx = residuals.firstIndex(where: { $0.id == id }) else { return }
        residuals[idx].isSelected = selected
    }

    func setCategorySelected(_ category: ResidualCategoryDTO, selected: Bool) {
        for idx in residuals.indices where residuals[idx].category == category {
            residuals[idx].isSelected = selected
        }
    }

    func triggerExecute() {
        if deleteMode == .permanent {
            pendingPermanentTarget = .uninstall
        } else {
            runExecution()
        }
    }

    func triggerCleanOrphans() {
        guard !selectedOrphanItems.isEmpty, !isExecuting else { return }
        if deleteMode == .permanent {
            pendingPermanentTarget = .orphans
        } else {
            cleanSelectedOrphans()
        }
    }

    func confirmPendingPermanentDelete() {
        guard let target = pendingPermanentTarget else { return }
        pendingPermanentTarget = nil
        switch target {
        case .uninstall:
            runExecution()
        case .orphans:
            cleanSelectedOrphans()
        }
    }

    func runExecution() {
        guard let app = selectedApp, !isExecuting else { return }
        activeTask?.cancel()
        sizingTask?.cancel()
        isExecuting = true
        step = .summary
        progressMessages = []
        latestReport = nil
        latestOutcomes = []
        latestCaskResult = nil

        let req = AppUninstallerExecutor.ExecutionRequest(
            mode: mode,
            app: app,
            useHomebrewUninstall: useHomebrewUninstall,
            brewPath: capability.resolvedBrewPath,
            selectedItems: selectedResidualItems,
            deleteMode: deleteMode,
            quitRunningAndUnloadAgents: quitRunningAndUnloadAgents,
            flushCfprefsd: flushCfprefsd,
            protectedApps: capability.protectedApps
        )
        let callRust = capability.makeRustCaller()

        activeTask = Task {
            let result = await AppUninstallerExecutor.execute(
                request: req,
                callRust: callRust,
                onSuppressAppName: { [weak self] name in
                    Task { @MainActor [weak self] in
                        self?.capability.suppressTrashWatcher(appBundleName: name)
                    }
                },
                onUnsuppressAppName: { [weak self] name in
                    Task { @MainActor [weak self] in
                        self?.capability.unsuppressTrashWatcher(appBundleName: name)
                    }
                },
                onProgress: { [weak self] line in
                    Task { @MainActor [weak self] in
                        self?.progressMessages.append(line)
                    }
                }
            )
            self.latestOutcomes = result.outcomes
            self.latestCaskResult = result.caskResult
            self.latestReport = result.report
            self.isExecuting = false

            let removedPaths = Set(result.outcomes.filter { $0.status == .removed }.map(\.path))
            self.residuals = self.residuals.compactMap { item in
                if removedPaths.contains(item.path) || !AppUninstallerExecutor.itemExistsOnDisk(item.path) {
                    return nil
                }
                var copy = item
                copy.isSelected = false
                return copy
            }

            if self.mode == .uninstall {
                self.capability.emitTrigger(
                    id: "kuranne/app-uninstaller.app.uninstalled",
                    target: app.bundleID.isEmpty ? app.name : app.bundleID
                )
                if !AppUninstallerExecutor.itemExistsOnDisk(app.path) {
                    self.installedApps.removeAll { $0.path == app.path }
                }
            } else if self.mode == .resetData {
                self.capability.emitTrigger(
                    id: "kuranne/app-uninstaller.app.reset",
                    target: app.bundleID.isEmpty ? app.name : app.bundleID
                )
            }
        }
    }

    func resetToStep1() {
        cancelTasks()
        selectedApp = nil
        residuals = []
        latestReport = nil
        latestOutcomes = []
        progressMessages = []
        step = .selectApp
        loadAppsIfNeeded(force: true)
    }

    // MARK: - Orphans Tab

    func scanOrphans() {
        activeTask?.cancel()
        sizingTask?.cancel()
        isScanningOrphans = true
        orphanReport = nil
        orphanPermissionLimitedPaths = []
        hasScannedOrphans = true
        let protected = capability.protectedApps
        let callRust = capability.makeRustCaller()
        let cachedApps = installedApps

        activeTask = Task {
            // Orphan matching never needs Homebrew info; enumerate local apps directly (< 30 ms).
            let apps: [InstalledAppDTO]
            if cachedApps.isEmpty {
                apps = await AppUninstallerScanner.loadInstalledAppsFast(protectedApps: protected)
                guard !Task.isCancelled else { return }
                self.installedApps = apps
            } else {
                apps = cachedApps
            }
            let res = await AppUninstallerScanner.scanOrphans(
                installedApps: apps,
                protectedApps: protected,
                callRust: callRust
            )
            guard !Task.isCancelled else { return }
            self.orphanGroups = res.groups
            self.orphanPermissionLimitedPaths = res.permissionLimitedPaths
            self.isScanningOrphans = false

            // Phase 2: populate disk sizes in background and re-sort by reclaimed space.
            let paths = res.groups.flatMap { $0.items.map(\.path) }
            self.sizingTask = Task {
                let sizes = await AppUninstallerScanner.computeSizes(forPaths: paths)
                guard !Task.isCancelled else { return }
                for gIdx in self.orphanGroups.indices {
                    for iIdx in self.orphanGroups[gIdx].items.indices {
                        if let sz = sizes[self.orphanGroups[gIdx].items[iIdx].path] {
                            self.orphanGroups[gIdx].items[iIdx].sizeBytes = sz
                        }
                    }
                }
                self.orphanGroups.sort { $0.totalBytes > $1.totalBytes }
            }
        }
    }

    func setOrphanItemSelected(groupKey: String, itemID: String, selected: Bool) {
        guard let gIdx = orphanGroups.firstIndex(where: { $0.key == groupKey }),
              let iIdx = orphanGroups[gIdx].items.firstIndex(where: { $0.id == itemID }) else { return }
        orphanGroups[gIdx].items[iIdx].isSelected = selected
    }

    func setOrphanGroupSelected(groupKey: String, selected: Bool) {
        guard let gIdx = orphanGroups.firstIndex(where: { $0.key == groupKey }) else { return }
        for iIdx in orphanGroups[gIdx].items.indices {
            orphanGroups[gIdx].items[iIdx].isSelected = selected
        }
    }

    func cleanSelectedOrphans() {
        let items = selectedOrphanItems
        guard !items.isEmpty, !isExecuting else { return }
        sizingTask?.cancel()
        isExecuting = true
        orphanReport = nil
        orphanOutcomes = []
        let req = AppUninstallerExecutor.ExecutionRequest(
            mode: .orphanCleanup,
            app: nil,
            useHomebrewUninstall: false,
            brewPath: nil,
            selectedItems: items,
            deleteMode: deleteMode,
            quitRunningAndUnloadAgents: false,
            flushCfprefsd: flushCfprefsd,
            protectedApps: capability.protectedApps
        )
        let callRust = capability.makeRustCaller()

        Task {
            let result = await AppUninstallerExecutor.execute(
                request: req,
                callRust: callRust,
                onSuppressAppName: { _ in },
                onUnsuppressAppName: { _ in },
                onProgress: { _ in }
            )
            self.orphanOutcomes = result.outcomes
            self.orphanReport = result.report
            self.isExecuting = false
            self.capability.emitTrigger(id: "kuranne/app-uninstaller.orphans.cleaned")

            let removedPaths = Set(result.outcomes.filter { $0.status == .removed }.map(\.path))
            let untouchedOrFailedPaths = Set(result.outcomes.filter { $0.status != .removed }.map(\.path))
            self.orphanGroups = self.orphanGroups.compactMap { group in
                var g = group
                g.items = g.items.compactMap { item in
                    if removedPaths.contains(item.path) || !AppUninstallerExecutor.itemExistsOnDisk(item.path) {
                        return nil
                    }
                    var copy = item
                    if untouchedOrFailedPaths.contains(item.path) {
                        copy.isSelected = false
                    }
                    return copy
                }
                return g.items.isEmpty ? nil : g
            }
        }
    }

    // MARK: - Reports

    func copyReport(_ report: ReportOutputDTO) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(report.markdown, forType: .string)
    }

    func exportReport(_ report: ReportOutputDTO) {
        let panel = NSSavePanel()
        panel.title = L10n.tr("Export Uninstall Report")
        panel.nameFieldStringValue = "maitils-uninstall-report.md"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "md") ?? .plainText,
            .json,
        ]
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = url.pathExtension.lowercased() == "json" ? report.json : report.markdown
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Dedicated AppKit window controller hosting the App Uninstaller Wizard and Orphans tab.
@MainActor
final class AppUninstallerWindowController: NSWindowController, NSWindowDelegate {
    static let minimumContentSize = NSSize(width: 780, height: 540)
    static let initialContentSize = NSSize(width: 860, height: 620)
    static let frameAutosaveName: NSWindow.FrameAutosaveName = "MaitilsAppUninstallerWindow"
    static weak var active: AppUninstallerWindowController?

    private let capability: AppUninstallerCapability
    private let viewModel: AppUninstallerViewModel

    init(capability: AppUninstallerCapability) {
        self.capability = capability
        self.viewModel = AppUninstallerViewModel(capability: capability)
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(tab: UninstallerTab, inspectAppURL: URL?) {
        let target = window ?? buildWindow()
        Self.active = self
        viewModel.activeTab = tab
        if let inspectAppURL {
            viewModel.inspectExternalApp(url: inspectAppURL)
        } else if tab == .uninstall {
            viewModel.loadAppsIfNeeded()
        }
        target.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func activateSearch() {
        viewModel.activateSearch()
    }

    func closeAndTearDown() {
        if Self.active === self {
            Self.active = nil
        }
        viewModel.cancelTasks()
        guard let current = window else { return }
        current.saveFrame(usingName: Self.frameAutosaveName)
        current.delegate = nil
        current.orderOut(nil)
        current.toolbar = nil
        current.contentViewController = nil
        window = nil
    }

    private func buildWindow() -> NSWindow {
        let created = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.initialContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.title = L10n.tr("App Uninstaller")
        created.toolbarStyle = .unified
        created.isReleasedWhenClosed = false
        created.delegate = self

        let hosting = NSHostingController(rootView: AppUninstallerWindowView(viewModel: viewModel))
        hosting.sizingOptions = []
        hosting.sceneBridgingOptions = [.title, .toolbars]
        created.contentViewController = hosting
        created.toolbar?.allowsUserCustomization = false
        created.contentMinSize = Self.minimumContentSize

        if !created.setFrameUsingName(Self.frameAutosaveName) {
            created.setContentSize(Self.initialContentSize)
            created.center()
        }
        created.setFrameAutosaveName(Self.frameAutosaveName)

        window = created
        return created
    }

    func windowWillClose(_ notification: Notification) {
        closeAndTearDown()
    }
}

/// Root SwiftUI view inside `AppUninstallerWindowController`.
private struct AppUninstallerWindowView: View {
    @Bindable var viewModel: AppUninstallerViewModel

    private var activeSearchBinding: Binding<String> {
        Binding(
            get: {
                viewModel.activeTab == .uninstall
                    ? viewModel.uninstallSearchQuery
                    : viewModel.orphanSearchQuery
            },
            set: { newValue in
                if viewModel.activeTab == .uninstall {
                    viewModel.uninstallSearchQuery = newValue
                } else {
                    viewModel.orphanSearchQuery = newValue
                }
            }
        )
    }

    private var searchPrompt: String {
        switch viewModel.activeTab {
        case .uninstall:
            return viewModel.step == .selectApp
                ? L10n.tr("Search apps, bundle IDs, or Homebrew casks…")
                : L10n.tr("Filter residual paths…")
        case .orphans:
            return L10n.tr("Search orphaned apps or paths…")
        }
    }

    var body: some View {
        Group {
            switch viewModel.activeTab {
            case .uninstall:
                UninstallWizardContainer(viewModel: viewModel)
            case .orphans:
                OrphansTabView(viewModel: viewModel)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsCanvasBackground().ignoresSafeArea())
        .navigationTitle(L10n.tr("App Uninstaller"))
        .searchable(
            text: activeSearchBinding,
            isPresented: $viewModel.isSearchPresented,
            placement: .toolbar,
            prompt: searchPrompt
        )
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $viewModel.activeTab) {
                    Text(L10n.tr("Uninstall")).tag(UninstallerTab.uninstall)
                    Text(L10n.tr("Orphans")).tag(UninstallerTab.orphans)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if viewModel.activeTab == .uninstall {
                        if viewModel.step == .selectApp {
                            viewModel.loadAppsIfNeeded(force: true)
                        } else if viewModel.step == .scanAndReview {
                            viewModel.rescanSelectedApp()
                        }
                    } else {
                        viewModel.scanOrphans()
                    }
                } label: {
                    Label(L10n.tr("Refresh"), systemImage: "arrow.clockwise")
                }
                .help(L10n.tr("Refresh"))
                .disabled(viewModel.isLoadingApps || viewModel.isScanningResiduals || viewModel.isScanningOrphans || viewModel.isExecuting)
            }
        }
        .confirmationDialog(
            L10n.tr("Permanently delete selected items?"),
            isPresented: Binding(
                get: { viewModel.pendingPermanentTarget != nil },
                set: { if !$0 { viewModel.pendingPermanentTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.tr("Permanently Delete"), role: .destructive) {
                viewModel.confirmPendingPermanentDelete()
            }
            Button(L10n.tr("Cancel"), role: .cancel) {
                viewModel.pendingPermanentTarget = nil
            }
        } message: {
            Text(L10n.tr("Permanent Delete bypasses macOS Trash and cannot be undone."))
        }
    }
}

private struct UninstallWizardContainer: View {
    @Bindable var viewModel: AppUninstallerViewModel

    var body: some View {
        VStack(spacing: 0) {
            WizardStepHeader(currentStep: viewModel.step)
            Divider()
            switch viewModel.step {
            case .selectApp:
                WizardStep1SelectApp(viewModel: viewModel)
            case .scanAndReview:
                WizardStep2Review(viewModel: viewModel)
            case .summary:
                WizardStep3Summary(viewModel: viewModel)
            }
        }
    }
}

private struct WizardStepHeader: View {
    let currentStep: UninstallerWizardStep

    var body: some View {
        HStack(spacing: 18) {
            stepBadge(1, title: L10n.tr("Select App"), active: currentStep == .selectApp, done: currentStep.rawValue > 1)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
            stepBadge(2, title: L10n.tr("Scan & Review"), active: currentStep == .scanAndReview, done: currentStep.rawValue > 2)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
            stepBadge(3, title: L10n.tr("Summary"), active: currentStep == .summary, done: false)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func stepBadge(_ num: Int, title: String, active: Bool, done: Bool) -> some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(active ? Color.accentColor : (done ? Color.secondary.opacity(0.35) : Color.secondary.opacity(0.18)))
                    .frame(width: 20, height: 20)
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.primary)
                } else {
                    Text("\(num)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(active ? Color.white : Color.secondary)
                }
            }
            Text(title)
                .font(.subheadline.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary)
        }
    }
}

private struct WizardStep1SelectApp: View {
    @Bindable var viewModel: AppUninstallerViewModel

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Picker("", selection: $viewModel.appFilter) {
                    Text(L10n.tr("All")).tag(UninstallerAppFilter.all)
                    Text("Homebrew").tag(UninstallerAppFilter.homebrew)
                    Text(L10n.tr("Manual")).tag(UninstallerAppFilter.manual)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer()

                Text(String(format: L10n.tr("%d app(s)"), viewModel.filteredApps.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)

            // Drag & drop zone for any `.app` bundle
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.app")
                    .font(.title3)
                    .foregroundStyle(viewModel.isDropTargeted ? Color.accentColor : Color.secondary)
                Text(L10n.tr("Drop any .app bundle here to inspect leftovers immediately"))
                    .font(.subheadline)
                    .foregroundStyle(viewModel.isDropTargeted ? Color.accentColor : Color.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        viewModel.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            )
            .padding(.horizontal, 20)
            .onDrop(of: [.fileURL], isTargeted: $viewModel.isDropTargeted) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.pathExtension.lowercased() == "app" else { return }
                    Task { @MainActor in
                        viewModel.inspectExternalApp(url: url)
                    }
                }
                return true
            }

            if viewModel.isLoadingApps {
                Spacer()
                ProgressView(L10n.tr("Scanning installed applications and Homebrew casks…"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else if viewModel.filteredApps.isEmpty {
                Spacer()
                Text(L10n.tr("No matching applications found."))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.filteredApps) { app in
                            AppRowCard(app: app) {
                                viewModel.beginWizard(for: app, mode: .uninstall)
                            } onReset: {
                                viewModel.beginWizard(for: app, mode: .resetData)
                            }
                            if app.id != viewModel.filteredApps.last?.id {
                                Divider().padding(.leading, 62)
                            }
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 0.75)
                    )
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }
        }
    }
}

private struct AppRowCard: View {
    let app: InstalledAppDTO
    let onUninstall: () -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                .resizable()
                .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(app.name)
                        .font(.body.weight(.medium))
                    if !app.version.isEmpty {
                        Text(app.version)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    if !app.bundleID.isEmpty {
                        Text(app.bundleID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let cask = app.cask {
                        SettingsStatusText(text: "Homebrew Cask: \(cask.token)")
                            .font(.caption)
                    }
                    if let protectionLabel = app.protection.label {
                        SettingsStatusText(text: protectionLabel, isWarning: true)
                            .font(.caption)
                    }
                }
            }

            Spacer()

            Button(L10n.tr("Reset Data…"), action: onReset)
                .controlSize(.regular)
                .disabled(app.isProtected)

            Button(L10n.tr("Uninstall…"), action: onUninstall)
                .controlSize(.regular)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(app.isProtected)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct WizardStep2Review: View {
    @Bindable var viewModel: AppUninstallerViewModel

    var body: some View {
        VStack(spacing: 0) {
            // App header + scan depth picker
            if let app = viewModel.selectedApp {
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                        .resizable()
                        .frame(width: 40, height: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(app.name)
                                .font(.headline)
                            Text(viewModel.mode == .resetData ? L10n.tr("Reset App Data") : L10n.tr("Uninstall"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(app.bundleID.isEmpty ? app.path : app.bundleID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let cask = app.cask, viewModel.mode == .uninstall {
                            SettingsStatusText(
                                text: cask.hasZapScript
                                    ? "Homebrew Cask '\(cask.token)' — Two-Stage (zap.script skipped for safety)"
                                    : "Homebrew Cask '\(cask.token)' — Two-Stage (no --zap)"
                            )
                            .font(.caption)
                        }
                    }

                    Spacer()

                    Picker("", selection: $viewModel.scanDepth) {
                        ForEach(UninstallerScanDepth.allCases) { depth in
                            Text(depth.displayName).tag(depth)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: viewModel.scanDepth) { _, _ in
                        viewModel.rescanSelectedApp()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }

            if !viewModel.permissionLimitedPaths.isEmpty {
                PermissionNoticeBar(paths: viewModel.permissionLimitedPaths)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            // Residuals list
            if viewModel.isScanningResiduals {
                Spacer()
                ProgressView(L10n.tr("Scanning leftovers across Library, Homebrew zap, and receipts…"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else if viewModel.residuals.isEmpty {
                Spacer()
                Text(L10n.tr("No matching leftover files found at this scan depth."))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(viewModel.groupedResiduals, id: \.category) { group in
                            ResidualCategoryCard(
                                category: group.category,
                                items: group.items,
                                onToggleItem: { id, val in
                                    viewModel.setResidualSelected(id: id, selected: val)
                                },
                                onToggleGroup: { val in
                                    viewModel.setCategorySelected(group.category, selected: val)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                }
            }

            Divider()

            // Removal options strip
            HStack(spacing: 16) {
                Picker(L10n.tr("Mode"), selection: $viewModel.deleteMode) {
                    ForEach(UninstallerDeleteMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                if let app = viewModel.selectedApp, app.isHomebrewManaged, viewModel.mode == .uninstall {
                    Toggle(L10n.tr("Run brew uninstall"), isOn: $viewModel.useHomebrewUninstall)
                        .toggleStyle(.checkbox)
                }
                Toggle(L10n.tr("Quit & unload agents"), isOn: $viewModel.quitRunningAndUnloadAgents)
                    .toggleStyle(.checkbox)
                Toggle(L10n.tr("Flush cfprefsd"), isOn: $viewModel.flushCfprefsd)
                    .toggleStyle(.checkbox)
                Spacer()
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .padding(.top, 10)

            // Bottom action bar
            HStack {
                Button(L10n.tr("Back")) {
                    viewModel.resetToStep1()
                }
                .controlSize(.regular)

                Spacer()

                Text(
                    String(
                        format: L10n.tr("%d item(s) selected · %@"),
                        viewModel.selectedResidualItems.count,
                        formatUninstallerBytes(viewModel.selectedResidualBytes)
                    )
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Button(
                    viewModel.mode == .resetData
                        ? L10n.tr("Reset Data")
                        : L10n.tr("Uninstall")
                ) {
                    viewModel.triggerExecute()
                }
                .controlSize(.regular)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(viewModel.isScanningResiduals || (viewModel.selectedResidualItems.isEmpty && !viewModel.useHomebrewUninstall))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

private struct ResidualCategoryCard: View {
    let category: ResidualCategoryDTO
    let items: [ResidualItemDTO]
    let onToggleItem: (String, Bool) -> Void
    let onToggleGroup: (Bool) -> Void

    var body: some View {
        let allSelected = items.allSatisfy(\.isSelected)
        let totalBytes = items.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { allSelected }, set: { onToggleGroup($0) })) {
                    Text(category.displayName)
                        .font(.subheadline.weight(.semibold))
                }
                .toggleStyle(.checkbox)
                Spacer()
                Text(formatUninstallerBytes(totalBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ForEach(items) { item in
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(get: { item.isSelected }, set: { onToggleItem(item.id, $0) })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.path)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 8) {
                                SettingsStatusText(
                                    text: item.confidence.displayLabel,
                                    isWarning: item.confidence != .high
                                )
                                .font(.caption2)
                                if item.requiresAdmin {
                                    SettingsStatusText(text: L10n.tr("Admin"), isWarning: true)
                                        .font(.caption2)
                                }
                                if item.rmdirOnly {
                                    SettingsStatusText(text: L10n.tr("Empty dir only"))
                                        .font(.caption2)
                                }
                            }
                        }
                    }
                    .toggleStyle(.checkbox)

                    Spacer()

                    Text(formatUninstallerBytes(item.sizeBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.tr("Reveal in Finder"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                if item.id != items.last?.id {
                    Divider().padding(.leading, 32)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 0.75)
        )
    }
}

private struct WizardStep3Summary: View {
    @Bindable var viewModel: AppUninstallerViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if viewModel.isExecuting {
                ProgressView(L10n.tr("Uninstalling and cleaning selected leftovers…"))
                    .padding(.top, 16)
                    .padding(.horizontal, 20)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(viewModel.progressMessages.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 20)
                Spacer()
            } else if let report = viewModel.latestReport {
                ReportSummaryView(
                    report: report,
                    outcomes: viewModel.latestOutcomes,
                    caskResult: viewModel.latestCaskResult,
                    onCopy: { viewModel.copyReport(report) },
                    onExport: { viewModel.exportReport(report) }
                )
                .padding(.horizontal, 20)
                .padding(.top, 14)

                HStack {
                    Spacer()
                    Button(viewModel.mode == .resetData ? L10n.tr("Back to Apps") : L10n.tr("Uninstall Another")) {
                        viewModel.resetToStep1()
                    }
                    .controlSize(.regular)
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
            }
        }
    }
}

private struct OrphansTabView: View {
    @Bindable var viewModel: AppUninstallerViewModel

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("Orphan Leftover Scanner"))
                        .font(.headline)
                    Text(L10n.tr("Finds reverse-DNS leftovers in ~/Library and /Library with no matching installed app. Apple, Maitils, and system items are strictly excluded."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.tr("Scan Leftovers")) {
                    viewModel.scanOrphans()
                }
                .controlSize(.regular)
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isScanningOrphans || viewModel.isExecuting)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            if !viewModel.orphanPermissionLimitedPaths.isEmpty {
                PermissionNoticeBar(paths: viewModel.orphanPermissionLimitedPaths)
                    .padding(.horizontal, 20)
            }

            if viewModel.isExecuting {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.tr("Cleaning selected leftovers…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20)
            }

            if let report = viewModel.orphanReport {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        SettingsStatusText(
                            text: String(
                                format: L10n.tr("Cleaned %d item(s) · Reclaimed %@"),
                                report.removedCount,
                                report.formattedReclaimed
                            )
                        )
                        if report.skippedCount > 0 || report.failedCount > 0 {
                            SettingsStatusText(
                                text: String(
                                    format: L10n.tr("%d skipped, %d failed"),
                                    report.skippedCount,
                                    report.failedCount
                                ),
                                isWarning: true
                            )
                        }
                        Spacer()
                        Button(L10n.tr("Copy Report")) { viewModel.copyReport(report) }
                            .controlSize(.regular)
                        Button(L10n.tr("Export Report…")) { viewModel.exportReport(report) }
                            .controlSize(.regular)
                    }
                    if let firstIssue = viewModel.orphanOutcomes.first(where: { $0.status != .removed })?.note,
                       !firstIssue.isEmpty {
                        Text(firstIssue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 20)
            }

            if viewModel.isScanningOrphans {
                Spacer()
                ProgressView(L10n.tr("Scanning ~/Library and /Library for orphaned leftovers…"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else if !viewModel.hasScannedOrphans {
                Spacer()
                Text(L10n.tr("Click Scan Leftovers to run an on-demand check."))
                    .foregroundStyle(.secondary)
                Spacer()
            } else if viewModel.orphanGroups.isEmpty {
                Spacer()
                Text(L10n.tr("No orphaned leftovers detected."))
                    .foregroundStyle(.secondary)
                Spacer()
            } else if viewModel.filteredOrphanGroups.isEmpty {
                Spacer()
                Text(L10n.tr("No matching orphaned leftovers."))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(viewModel.filteredOrphanGroups) { group in
                            OrphanGroupCard(
                                group: group,
                                onToggleGroup: { selected in
                                    viewModel.setOrphanGroupSelected(groupKey: group.key, selected: selected)
                                },
                                onToggleItem: { itemID, selected in
                                    viewModel.setOrphanItemSelected(groupKey: group.key, itemID: itemID, selected: selected)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                }
            }

            Divider()

            HStack {
                Picker(L10n.tr("Mode"), selection: $viewModel.deleteMode) {
                    ForEach(UninstallerDeleteMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer()

                Text(
                    String(
                        format: L10n.tr("%d item(s) selected · %@"),
                        viewModel.selectedOrphanItems.count,
                        formatUninstallerBytes(viewModel.selectedOrphanBytes)
                    )
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Button(L10n.tr("Clean Selected")) {
                    viewModel.triggerCleanOrphans()
                }
                .controlSize(.regular)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(viewModel.selectedOrphanItems.isEmpty || viewModel.isExecuting)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

private struct OrphanGroupCard: View {
    let group: OrphanGroupDTO
    let onToggleGroup: (Bool) -> Void
    let onToggleItem: (String, Bool) -> Void

    var body: some View {
        let allSelected = group.items.allSatisfy(\.isSelected)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Toggle(isOn: Binding(get: { allSelected }, set: { onToggleGroup($0) })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.displayName)
                            .font(.subheadline.weight(.semibold))
                        Text(group.key)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
                Spacer()
                Text(formatUninstallerBytes(group.totalBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ForEach(group.items) { item in
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(get: { item.isSelected }, set: { onToggleItem(item.id, $0) })) {
                        Text(item.path)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .toggleStyle(.checkbox)
                    Spacer()
                    Text(formatUninstallerBytes(item.sizeBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 0.75)
        )
    }
}

private struct ReportSummaryView: View {
    let report: ReportOutputDTO
    let outcomes: [ExecutionItemOutcomeDTO]
    let caskResult: String?
    let onCopy: () -> Void
    let onExport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 20) {
                summaryMetric(label: L10n.tr("Removed"), value: "\(report.removedCount)", warning: false)
                summaryMetric(label: L10n.tr("Skipped"), value: "\(report.skippedCount)", warning: report.skippedCount > 0)
                summaryMetric(label: L10n.tr("Failed"), value: "\(report.failedCount)", warning: report.failedCount > 0)
                summaryMetric(label: L10n.tr("Reclaimed"), value: report.formattedReclaimed, warning: false)
                Spacer()
                Button(L10n.tr("Copy Report"), action: onCopy)
                    .controlSize(.regular)
                Button(L10n.tr("Export Report…"), action: onExport)
                    .controlSize(.regular)
            }
            if let caskResult {
                SettingsStatusText(text: "Homebrew: \(caskResult)", isWarning: caskResult.hasPrefix("Failed"))
                    .font(.caption)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(outcomes) { outcome in
                        HStack(spacing: 10) {
                            SettingsStatusText(
                                text: outcome.status.rawValue.capitalized,
                                isWarning: outcome.status != .removed
                            )
                            .font(.caption.weight(.medium))
                            .frame(width: 64, alignment: .leading)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(outcome.path)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let note = outcome.note, !note.isEmpty {
                                    Text(note)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(formatUninstallerBytes(outcome.sizeBytes))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        if outcome.id != outcomes.last?.id {
                            Divider()
                        }
                    }
                }
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 0.75)
                )
            }
        }
    }

    private func summaryMetric(label: String, value: String, warning: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold))
                .foregroundStyle(warning ? Color.orange : Color.primary)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PermissionNoticeBar: View {
    let paths: [String]

    var body: some View {
        HStack(spacing: 10) {
            SettingsStatusText(
                text: String(
                    format: L10n.tr("Skipped %d TCC-protected folder(s). Grant Full Disk Access to scan them."),
                    paths.count
                ),
                isWarning: true
            )
            .font(.caption)
            Spacer()
            Button(L10n.tr("Open Settings…")) {
                AppUninstallerCapability.openFullDiskAccessSettings()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}
