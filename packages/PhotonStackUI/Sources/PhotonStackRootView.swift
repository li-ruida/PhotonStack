import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

private let photonStackUILogger = Logger(subsystem: "dev.photonstack.app", category: "ui")

@MainActor
func presentRelinkPanel(for asset: PhotonStackAsset, model: PhotonStackWorkspaceModel) {
    #if os(macOS)
    guard let replacementURL = NativeFilePanels.relinkAssetURL(
        message: model.localized(.relinkAssetMessage)
    ) else {
        return
    }
    model.relinkAsset(asset, to: replacementURL)
    #endif
}

public extension Notification.Name {
    static let photonStackImportAssetURLs = Notification.Name("dev.photonstack.importAssetURLs")
    static let photonStackOpenDeepSky = Notification.Name("dev.photonstack.openDeepSky")
    static let photonStackOpenFinishing = Notification.Name("dev.photonstack.openFinishing")
    static let photonStackRunBatchRegistration = Notification.Name("dev.photonstack.runBatchRegistration")
    static let photonStackExportProductManifest = Notification.Name("dev.photonstack.exportProductManifest")
    static let photonStackPreviewLayerStack = Notification.Name("dev.photonstack.previewLayerStack")
    static let photonStackSetApplicationLanguage = Notification.Name("dev.photonstack.setApplicationLanguage")
    static let photonStackSetAnalysisWorkerCount = Notification.Name("dev.photonstack.setAnalysisWorkerCount")
    static let photonStackSetPromptToSaveOnExit = Notification.Name("dev.photonstack.setPromptToSaveOnExit")
    static let photonStackSetStackWorkerCount = Notification.Name("dev.photonstack.setStackWorkerCount")
    static let photonStackSetGPUAccelerationEnabled = Notification.Name("dev.photonstack.setGPUAccelerationEnabled")
    static let photonStackRequestApplicationTermination = Notification.Name("dev.photonstack.requestApplicationTermination")
    static let photonStackCloseWindowWithoutPrompt = Notification.Name("dev.photonstack.closeWindowWithoutPrompt")
}

@MainActor
public enum PhotonStackApplicationActivity {
    public private(set) static var hasActiveProcessing = false
    private static var pendingSettingsPersistence: [UUID: Task<Void, Never>] = [:]
    private static var pendingExternalFileImports: [URL] = []

    public static var hasPendingSettingsPersistence: Bool {
        pendingSettingsPersistence.isEmpty == false
    }

    public static func update(hasActiveProcessing: Bool) {
        self.hasActiveProcessing = hasActiveProcessing
    }

    public static func trackSettingsPersistence(_ task: Task<Void, Never>) {
        let id = UUID()
        pendingSettingsPersistence[id] = task
        Task { @MainActor in
            await task.value
            pendingSettingsPersistence.removeValue(forKey: id)
        }
    }

    public static func waitForPendingSettingsPersistence() async {
        while pendingSettingsPersistence.isEmpty == false {
            let tasks = pendingSettingsPersistence
            for (id, task) in tasks {
                await task.value
                // An already-completed task need not suspend. Drain it here
                // instead of starving the separate MainActor cleanup task.
                pendingSettingsPersistence.removeValue(forKey: id)
            }
        }
    }

    public static func enqueueExternalFileImports(_ urls: [URL]) {
        guard urls.isEmpty == false else {
            return
        }
        for url in urls {
            let normalized = url.standardizedFileURL
            if pendingExternalFileImports.contains(normalized) == false {
                pendingExternalFileImports.append(normalized)
            }
        }
    }

    public static func drainPendingExternalFileImports() -> [URL] {
        let urls = pendingExternalFileImports
        pendingExternalFileImports.removeAll()
        return urls
    }
}

public struct PhotonStackRootView: View {
    @StateObject private var model: PhotonStackWorkspaceModel
    private let applicationCommandState: PhotonStackApplicationCommandState
    private let workflowRepository: WorkflowRepository
    @State private var isImporting = false
    @State private var isCreatingProject = false
    @State private var isDeepSkyPresented = false
    @State private var deepSkyReviewFilter: DeepSkyReviewFilter?
    @State private var isWorkflowLibraryPresented = false
    @State private var isCalibrationLibraryPresented = false
    @State private var pendingCalibrationStackProject: URL?
    @StateObject private var workflowBatch = WorkflowBatchRun()
    @State private var newProjectDraft = NewProjectDraft(name: "", template: .deepSky)
    @State private var pendingProjectCreation: NewProjectDraft?
    @State private var pendingProductManifestExport = false
    @State private var pendingLayerStackPreview = false
    @State private var inspectorPage: WorkspaceInspectorPage = .processing
    @State private var finishingRequested = false
    @State private var showStepTitles = false
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    @SceneStorage("workspace.inspector.visible") private var inspectorPresented = true
    @SceneStorage("workspace.inspector.width") private var storedInspectorWidth = 340.0
    @State private var consoleRequest: UUID?
    @State private var assetSearchRequested = false
    @State private var comparingFromInspector = false
    @State private var comparisonAvailable = false
    @State private var isExportSettingsPresented = false
    @State private var choosingExportVersion = false
    @State private var pendingExport: WorkspaceExportRequest?
    @State private var focusMode = false
    @State private var sidebarBeforeFocus: NavigationSplitViewVisibility = .all
    @State private var inspectorBeforeFocus = true
    @State private var exportToast: WorkspaceExportToast?
    #if os(macOS)
    @StateObject private var layoutKeyboard = WorkspaceLayoutKeyboardController()
    #endif

    public init(
        processingService: any ProcessingService,
        applicationCommandState: PhotonStackApplicationCommandState = PhotonStackApplicationCommandState()
    ) {
        _model = StateObject(wrappedValue: PhotonStackWorkspaceModel(processingService: processingService))
        self.applicationCommandState = applicationCommandState
        self.workflowRepository = .shared
    }

    /// Hosts the same workspace with explicitly isolated storage, for integration
    /// tests and embedded workspaces. Production initialization remains unchanged.
    public init(
        workspaceModel: PhotonStackWorkspaceModel,
        workflowRepository: WorkflowRepository,
        applicationCommandState: PhotonStackApplicationCommandState = PhotonStackApplicationCommandState()
    ) {
        _model = StateObject(wrappedValue: workspaceModel)
        self.workflowRepository = workflowRepository
        self.applicationCommandState = applicationCommandState
    }

    private var workspaceLayout: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            AssetSidebar(model: model, onImportFiles: startImportFiles, onImportFolder: startImportFolder,
                         searchRequested: $assetSearchRequested)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.errorMessage, !error.isEmpty {
                    StatusBanner(kind: .error, message: model.localizedMessage(error),
                                 chinese: model.language == .simplifiedChinese)
                        .accessibilityIdentifier("journey.error")
                        .padding(8)
                }
                if model.project.assets.isEmpty {
                    WorkspaceWelcomeView(
                        chinese: model.language == .simplifiedChinese,
                        recentProjects: model.recentProjects, busy: model.hasActiveProcessing,
                        onImport: { importWelcomeSelection(mosaic: false, folders: false) },
                        onImportFolder: { importWelcomeSelection(mosaic: false, folders: true) },
                        onImportMosaicFolders: { importWelcomeSelection(mosaic: true, folders: true) },
                        onImportMosaicMasters: { importWelcomeSelection(mosaic: true, folders: false) },
                        onEditMaster: startImportMaster,
                        onOpenProject: openProject,
                        onOpenRecentProject: { model.openRecentProject($0) },
                        onForget: { model.forgetRecentProject($0.directory) },
                        onDelete: { model.pendingProjectDeletion = $0 })
                } else {
                    HStack(spacing: 0) {
                        PhotonStackPreview(model: model, externallyComparing: comparingFromInspector,
                                           onComparisonAvailabilityChanged: { comparisonAvailable = $0 })
                        WorkspaceInspectorDivider(width: $storedInspectorWidth, chinese: model.language == .simplifiedChinese)
                            .frame(width: inspectorVisible ? 6 : 0)
                            .clipped().opacity(inspectorVisible ? 1 : 0)
                            .allowsHitTesting(inspectorVisible).accessibilityHidden(!inspectorVisible)
                            .zIndex(1)
                        // Stable identity preserves console drafts and detached-window
                        // ownership while focus mode temporarily hides this panel.
                        InspectorPanel(model: model, page: $inspectorPage,
                            isFinishing: finishingRequested || (!model.usesMosaicWorkflow && model.journeyResultIsCurrent),
                            consoleRequest: consoleRequest, comparisonAvailable: comparisonAvailable,
                            onComparisonHoldChanged: { comparingFromInspector = $0 })
                            .frame(width: inspectorWidth)
                            .frame(width: inspectorVisible ? inspectorWidth : 0, alignment: .trailing)
                            .contentShape(Rectangle())
                            .clipped().opacity(inspectorVisible ? 1 : 0)
                            .disabled(!inspectorVisible).allowsHitTesting(inspectorVisible)
                            .accessibilityHidden(!inspectorVisible)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let exportToast {
                    Toast(message: exportToast.message(chinese: model.language == .simplifiedChinese),
                          chinese: model.language == .simplifiedChinese,
                          actionTitle: model.language == .simplifiedChinese ? "在 Finder 中显示" : "Show in Finder",
                          action: {
                              #if os(macOS)
                              NSWorkspace.shared.activateFileViewerSelecting(exportToast.files)
                              #endif
                          }, onDismiss: { self.exportToast = nil })
                        .id(exportToast.id)
                        .accessibilityIdentifier("journey.export-success")
                        .padding(.horizontal, 16)
                        .padding(.bottom, 88)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .navigationTitle(model.project.name)
            .toolbar(removing: .sidebarToggle)
            .onChange(of: model.usesMosaicWorkflow ? model.mosaicAssets.map(\.id) : []) { _, panels in
                guard panels.count >= 2, model.canRunMosaic, !model.hasActiveProcessing else { return }
                // Folder stacks can take minutes. Let the user finish adding pointings before starting.
                if model.mosaicAssets.contains(where: { $0.mosaicFolder != nil }) { return }
                if model.latestMosaicOperation?.parameters["panelIDs"] == panels.map(\.uuidString).joined(separator: ",") {
                    model.showLatestMosaicResult()
                } else {
                    model.startRunMosaicPreview()
                }
            }
        }
        .background(PhotonStackTheme.chrome)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 1400 } action: { wide in
            showStepTitles = wide
        }
        .toolbarBackground(PhotonStackTheme.chrome, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .toolbar {
            WorkspaceToolbar(
                model: model, finishingRequested: finishingRequested, focusMode: focusMode, showStepTitles: showStepTitles,
                onNewProject: presentNewProjectSheet,
                onImportFiles: startImportFiles,
                onImportFolder: startImportFolder,
                onOpenProject: openProject,
                onSaveProject: saveProject,
                onExport: { navigateJourney(.export) },
                onOpenWorkflows: { isWorkflowLibraryPresented = true },
                onOpenCalibrationLibrary: { isCalibrationLibraryPresented = true },
                onSelectWorkflow: selectWorkflow,
                onSelectJourney: navigateJourney,
                onMosaicImport: startImportMosaicInputs,
                onMosaicInspect: { showProcessingInspector(finishing: false) },
                onMosaicFinish: { navigateJourney(.finish) },
                onMosaicExport: { navigateJourney(.export) }
            )
        }
        .onChange(of: model.project.assets.isEmpty, initial: true) { wasEmpty, isEmpty in
            if isEmpty {
                exitFocusMode()
                sidebarVisibility = .detailOnly
            } else if wasEmpty {
                sidebarVisibility = .all
            }
        }
        .onChange(of: model.jobs) { previous, jobs in
            // Reopening a project may restore historical exports. Only announce
            // an export observed completing in this workspace session.
            if let job = jobs.last(where: { $0.title == "Export Image" && $0.status == .succeeded }),
               let prior = previous.first(where: { $0.id == job.id }), prior.status != .succeeded,
               let output = job.outputURL {
                let batch = model.lastFolderExport
                let files = batch.flatMap { $0.jobID == job.id ? $0.files : nil } ?? [output]
                exportToast = WorkspaceExportToast(id: job.id, files: files)
            }
        }
        .onChange(of: inspectorVisible) { _, visible in
            if !visible { comparingFromInspector = false }
        }
        #if os(macOS)
        .focusedSceneValue(\.workspaceLayoutActions, layoutActions)
        .background(WorkspaceLayoutKeyboardBridge(controller: layoutKeyboard, actions: layoutActions))
        #endif
    }

    private func selectWorkflow(_ mosaic: Bool) {
        finishingRequested = false
        inspectorPage = .processing
        model.chooseMosaicWorkflow(mosaic)
    }

    private var inspectorVisible: Bool { inspectorPresented && !focusMode }
    private var inspectorWidth: Double { storedInspectorWidth.isFinite ? min(420, max(300, storedInspectorWidth)) : 340 }

    private func showConsole() {
        exitFocusMode()
        inspectorPresented = true
        inspectorPage = .history
        consoleRequest = UUID()
    }

    private func toggleFocusMode() {
        guard !model.project.assets.isEmpty else { return }
        if focusMode { exitFocusMode(); return }
        releaseInspectorFocus()
        sidebarBeforeFocus = sidebarVisibility
        inspectorBeforeFocus = inspectorPresented
        focusMode = true
        sidebarVisibility = .detailOnly
    }

    private func releaseInspectorFocus() {
        #if os(macOS)
        // Do this before SwiftUI propagates disabled to a focused native
        // button. AppKit otherwise searches SwiftUI's key loop mid-update.
        layoutKeyboard.view?.window?.makeFirstResponder(nil)
        #endif
        comparingFromInspector = false
    }

    private func exitFocusMode() {
        guard focusMode else { return }
        focusMode = false
        sidebarVisibility = sidebarBeforeFocus
        inspectorPresented = inspectorBeforeFocus
    }

    #if os(macOS)
    private var layoutActions: WorkspaceLayoutActions {
        WorkspaceLayoutActions(
            isEnabled: !model.project.assets.isEmpty && layoutKeyboard.windowAcceptsCommands,
            focusMode: focusMode,
            sidebarVisible: sidebarVisibility != .detailOnly,
            inspectorVisible: inspectorPresented && !focusMode,
            searchAssets: {
                guard layoutKeyboard.acceptsCommands, !model.project.assets.isEmpty else { return }
                exitFocusMode()
                sidebarVisibility = .all
                assetSearchRequested = true
            },
            toggleSidebar: {
                guard layoutKeyboard.acceptsCommands else { return }
                let showSidebar = sidebarVisibility == .detailOnly
                exitFocusMode()
                sidebarVisibility = showSidebar ? .all : .detailOnly
            },
            toggleInspector: {
                guard layoutKeyboard.acceptsCommands else { return }
                let showInspector = !inspectorPresented || focusMode
                exitFocusMode()
                if !showInspector { releaseInspectorFocus() }
                inspectorPresented = showInspector
            },
            toggleFocus: { if layoutKeyboard.acceptsCommands { toggleFocusMode() } },
            exitFocus: exitFocusMode,
            showConsole: { if layoutKeyboard.acceptsCommands { showConsole() } })
    }
    #endif

    private var workspaceSheets: some View {
        workspaceLayout
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result {
                model.importAssets(from: urls)
            }
        }
        .sheet(isPresented: $isDeepSkyPresented) {
            DeepSkyRecipeSheet(model: model, presented: $isDeepSkyPresented, reviewFilter: $deepSkyReviewFilter, onImport: {
                startImportFolder()
            })
        }
        .sheet(isPresented: $isExportSettingsPresented, onDismiss: chooseExportDestination) {
            WorkspaceExportSheet(model: model) { request in
                pendingExport = request
                isExportSettingsPresented = false
            }
        }
        .sheet(isPresented: $isWorkflowLibraryPresented) {
            WorkflowLibrarySheet(model: model, batch: workflowBatch, presented: $isWorkflowLibraryPresented,
                                 repository: workflowRepository)
        }
        .sheet(isPresented: $isCalibrationLibraryPresented, onDismiss: {
            if let directory = pendingCalibrationStackProject {
                pendingCalibrationStackProject = nil
                model.requestOpenProject(from: directory)
            }
        }) {
            CalibrationLibraryView(library: model.calibrationLibrary,
                lights: model.lightAssets.flatMap { $0.mosaicFolder?.frames ?? [$0.originalURL] },
                chinese: model.language == .simplifiedChinese, openProject: { directory in
                    pendingCalibrationStackProject = directory
                    isCalibrationLibraryPresented = false
                })
                .environment(\.calibrationWorkspace, model)
        }
        .sheet(isPresented: $isCreatingProject, onDismiss: createPendingProject) {
            NewProjectSheet(
                model: model,
                draft: $newProjectDraft,
                onCancel: {
                    pendingProjectCreation = nil
                    isCreatingProject = false
                },
                onCreate: {
                    guard newProjectDraft.canCreate, model.hasActiveProcessing == false else { return }
                    pendingProjectCreation = newProjectDraft
                    isCreatingProject = false
                }
            )
        }
    }

    private var workspaceDialogs: some View {
        workspaceSheets
        .modifier(AdjustmentExportDecision(model: model, presented: $choosingExportVersion,
                                           showSettings: showExportSettings))
        .confirmationDialog(
            model.localized(
                model.assetsPendingRemoval.count > 1
                    ? .removeAssetsConfirmationTitle
                    : .removeAssetConfirmationTitle
            ),
            isPresented: Binding(
                get: { model.assetsPendingRemoval.isEmpty == false },
                set: { isPresented in
                    if isPresented == false {
                        model.cancelAssetRemoval()
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: model.assetsPendingRemoval.isEmpty ? nil : model.assetsPendingRemoval
        ) { requestedAssets in
            Button(model.localized(.removeAssetAction), role: .destructive) {
                model.confirmAssetRemoval(requestedAssets)
            }
            Button(model.localized(.cancelAction), role: .cancel) {
                model.cancelAssetRemoval()
            }
        } message: { requestedAssets in
            Text(assetRemovalConfirmationMessage(for: requestedAssets))
        }
        .confirmationDialog(
            model.localized(.removeArtifactConfirmationTitle),
            isPresented: Binding(
                get: { model.artifactPendingRemoval != nil },
                set: { isPresented in
                    if isPresented == false {
                        model.cancelArtifactRemoval()
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: model.artifactPendingRemoval
        ) { artifact in
            Button(model.localized(.removeArtifactAction), role: .destructive) {
                model.confirmArtifactRemoval(artifact)
            }
            Button(model.localized(.cancelAction), role: .cancel) {
                model.cancelArtifactRemoval()
            }
        } message: { artifact in
            Text("\(artifact.name)\n\n\(model.localized(.removeArtifactConfirmationMessage))")
        }
        .confirmationDialog(
            model.localized(.unsavedChangesTitle),
            isPresented: Binding(
                get: { model.pendingProjectTransition != nil },
                set: { isPresented in
                    if isPresented == false, model.pendingProjectTransition != nil {
                        cancelPendingProjectTransition()
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: model.pendingProjectTransition
        ) { _ in
            Button(model.hasWorkspaceDrafts
                   ? (model.language == .simplifiedChinese ? "保存已应用步骤并放弃试调" : "Save applied edits and discard drafts")
                   : model.localized(.saveChangesAction)) {
                saveChangesAndPerformPendingProjectTransition()
            }
            Button(model.localized(.discardChangesAction), role: .destructive) {
                if let transition = model.discardChangesAndPerformPendingProjectTransition() {
                    completeProjectTransition(transition)
                }
            }
            Button(model.localized(.cancelAction), role: .cancel) {
                cancelPendingProjectTransition()
            }
        } message: { _ in
            Text(model.project.name + "\n\n" + model.localized(.unsavedChangesMessage) + model.unsavedDraftWarning)
        }
        .modifier(ProjectDeletionConfirmation(model: model))
        .modifier(PreviewCacheCleanupConfirmationModifier(model: model))
        .modifier(
            ProcessingInterruptionConfirmationModifier(
                model: model,
                onComplete: { completeProjectTransition($0) },
                onCancel: { cancelPendingProcessingInterruption($0) }
            )
        )
    }

    private var workspaceState: some View {
        workspaceDialogs
        .task {
            await model.loadUserSettings()
            let pendingURLs = PhotonStackApplicationActivity.drainPendingExternalFileImports()
            if pendingURLs.isEmpty == false {
                photonStackUILogger.notice(
                    "Importing \(pendingURLs.count, privacy: .public) queued asset URL(s) after UI startup"
                )
                model.openExternalAssets(pendingURLs)
            }
        }
        .modifier(
            ApplicationStateSynchronizationModifier(
                model: model,
                commandState: applicationCommandState
            )
        )
        .modifier(PerformanceSettingsNotificationModifier(model: model))
        .onReceive(NotificationCenter.default.publisher(for: .photonStackSetAppearance)) { notification in
            if let appearance = notification.object as? PhotonStackAppearance { model.setAppearance(appearance) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackSetCanvasBackground)) { notification in
            if let background = notification.object as? PhotonStackCanvasBackground { model.setCanvasBackground(background) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackSetApplicationLanguage)) { notification in
            guard let language = notification.object as? AppLanguage,
                  model.language != language
            else {
                return
            }
            model.language = language
            model.persistUserSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackImportAssetURLs)) { notification in
            guard let urls = notification.object as? [URL], urls.isEmpty == false else {
                return
            }
            photonStackUILogger.notice("Importing \(urls.count, privacy: .public) asset URL(s) from app-open event")
            // AppDelegate enqueues before posting. Startup may already have
            // drained this event, so never enqueue the same package twice.
            let pendingURLs = PhotonStackApplicationActivity.drainPendingExternalFileImports()
            guard pendingURLs.isEmpty == false else {
                return
            }
            model.openExternalAssets(pendingURLs)
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackOpenDeepSky)) { notification in
            deepSkyReviewFilter = notification.object as? DeepSkyReviewFilter
            isDeepSkyPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackOpenFinishing)) { _ in
            navigateJourney(.finish)
        }
        .onChange(of: model.adjustmentTarget) { _, _ in model.synchronizeAdjustmentTarget() }
        .onChange(of: model.project.id) { _, _ in
            model.resetPhotoDraft()
            finishingRequested = false
            inspectorPage = .processing
            isDeepSkyPresented = false
            isWorkflowLibraryPresented = false
            pendingProductManifestExport = false
            pendingLayerStackPreview = false
            pendingExport = nil
            choosingExportVersion = false
            isExportSettingsPresented = false
            comparingFromInspector = false
        }
    }

    public var body: some View {
        workspaceState
        .onReceive(NotificationCenter.default.publisher(for: .photonStackRunBatchRegistration)) { _ in
            guard model.applicationCommandSnapshot.canRunBatchRegistration,
                  let reference = model.batchRegistrationAssets.first
            else {
                return
            }
            photonStackUILogger.notice("Running batch registration from app menu")
            model.startRegisterBatch(reference: reference, alignment: .distortion)
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackExportProductManifest)) { _ in
            guard model.isProcessing == false else {
                pendingProductManifestExport = true
                photonStackUILogger.notice("Queued product manifest export until current processing completes")
                return
            }
            photonStackUILogger.notice("Exporting product manifest from app menu")
            model.startExportProductManifestToDesktop()
        }
        .onChange(of: model.isProcessing) { _, isProcessing in
            guard isProcessing == false else {
                return
            }
            if pendingLayerStackPreview {
                pendingLayerStackPreview = false
                if model.canPreviewVisibleLayerStack {
                    photonStackUILogger.notice("Previewing queued layer stack")
                    model.startPreviewLayerStack()
                    return
                }
            }
            if pendingProductManifestExport {
                pendingProductManifestExport = false
                photonStackUILogger.notice("Exporting queued product manifest")
                model.startExportProductManifestToDesktop()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackPreviewLayerStack)) { _ in
            guard model.isProcessing == false else {
                pendingLayerStackPreview = true
                photonStackUILogger.notice("Queued layer stack preview until current processing completes")
                return
            }
            guard model.canPreviewVisibleLayerStack else {
                return
            }
            photonStackUILogger.notice("Previewing layer stack from app menu")
            model.startPreviewLayerStack()
        }
        .onReceive(NotificationCenter.default.publisher(for: .photonStackRequestApplicationTermination)) { _ in
            #if os(macOS)
            if model.requestApplicationTermination() {
                completeApplicationTermination()
            }
            #endif
        }
        #if os(macOS)
        .background(
            WindowCloseGuard(
                hasUnsavedChanges: model.hasUnsavedChanges,
                hasActiveProcessing: model.hasActiveProcessing,
                onRequestClose: {
                    if model.requestWindowClose() {
                        NotificationCenter.default.post(
                            name: .photonStackCloseWindowWithoutPrompt,
                            object: nil
                        )
                    }
                }
            )
        )
        #endif
        // Window scenes own the minimum window size. The split view must
        // accept the actual content area after the toolbar's safe area.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .photonStackTheme(appearance: model.appearance, canvasBackground: model.canvasBackground)
    }

    private func showProcessingInspector(finishing: Bool) {
        exitFocusMode()
        finishingRequested = finishing
        inspectorPage = .processing
        inspectorPresented = true
    }

    private func navigateJourney(_ step: WorkspaceJourneyStep) {
        guard !model.hasActiveProcessing else { return }
        if model.usesMosaicWorkflow, step == .finish,
           !model.isWorkingOnLatestMosaic {
            model.showLatestMosaicResult()
        }
        switch step {
        case .importPhotos:
            startImportFiles()
        case .review, .stack:
            deepSkyReviewFilter = nil
            finishingRequested = false
            isDeepSkyPresented = true
        case .finish:
            // Returning to the editor must not reset a user's later adjustments.
            if !model.usesMosaicWorkflow, model.isShowingSelectedOriginal, model.journeyResultIsCurrent {
                model.showLatestDeepSkyResult()
            }
            showProcessingInspector(finishing: true)
        case .export:
            guard model.canRequestImageExport else { return }
            model.endExportChoice()
            if model.pendingTool != nil { choosingExportVersion = true }
            else { showExportSettings() }
        }
    }

    private func showExportSettings() {
        guard model.canExportCurrentImage, !model.hasActiveProcessing else { model.endExportChoice(); return }
        pendingExport = nil
        isExportSettingsPresented = true
    }

    private func chooseExportDestination() {
        let request = pendingExport
        pendingExport = nil
        guard model.canExportCurrentImage, let request, let first = request.selections.first else {
            model.endExportChoice()
            return
        }
        #if os(macOS)
        let selections = request.selections
        let preferred = request.writableDirectory
        let chinese = model.language == .simplifiedChinese
        let warning = request.preferredDirectory != nil && preferred == nil
            ? (chinese ? "上次的导出目录不可用，请重新选择。\n" : "The previous folder is unavailable. Choose another location.\n") : ""
        let targets: [WorkspaceExportTarget]
        if selections.count == 1, preferred == nil {
            guard let output = NativeFilePanels.exportImageURL(message: warning + model.localized(.exportImageMessage),
                format: first.format, baseName: model.exportBaseName(for: first.format)) else {
                model.endExportChoice()
                return
            }
            targets = [WorkspaceExportTarget(output: output, choice: first.choice)]
        } else {
            let names = selections.map { $0.format.title }.joined(separator: chinese ? "、" : ", ")
            let message = chinese
                ? "选择文件夹以导出 \(names)。同名文件将自动编号。"
                : "Choose a folder for \(names). Existing names get a numbered suffix."
            guard let directory = preferred ?? NativeFilePanels.openBatchOutputDirectory(message: warning + message) else {
                model.endExportChoice()
                return
            }
            targets = selections.map { item in
                let name = model.exportBaseName(for: item.format) + "." + item.format.filenameExtension
                return WorkspaceExportTarget(output: directory.appendingPathComponent(name), choice: item.choice,
                                             automaticallyNamed: true)
            }
        }
        if model.usesMosaicWorkflow {
            finishingRequested = true
            inspectorPage = .processing
        }
        model.startImageExport(targets)
        #endif
    }

    private func presentNewProjectSheet() {
        guard model.hasActiveProcessing == false else { return }
        pendingProjectCreation = nil
        newProjectDraft = NewProjectDraft(
            name: suggestedProjectName(for: model.selectedTemplate),
            template: model.selectedTemplate
        )
        isCreatingProject = true
    }

    private func assetRemovalConfirmationMessage(for assets: [PhotonStackAsset]) -> String {
        let names = assets.map(\.displayName).joined(separator: "\n")
        let consequence = model.localized(
            assets.count > 1
                ? .removeAssetsConfirmationMessage
                : .removeAssetConfirmationMessage
        )
        return names.isEmpty ? consequence : "\(names)\n\n\(consequence)"
    }

    private func suggestedProjectName(for template: ProjectTemplate) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "\(template.defaultProjectName) \(formatter.string(from: Date()))"
    }

    private func createPendingProject() {
        guard let draft = pendingProjectCreation else { return }
        pendingProjectCreation = nil
        // Present the unsaved-changes decision only after the creation sheet
        // has actually dismissed; two modal surfaces must not compete.
        _ = model.requestCreateProject(
            template: draft.template,
            name: draft.name,
            reuseCurrentAssets: draft.reuseCurrentAssets
        )
    }

    private func startImportMosaicInputs() {
        #if os(macOS)
        if let urls = NativeFilePanels.mosaicInputs(chinese: model.language == .simplifiedChinese) {
            model.importAssets(from: urls)
        }
        #else
        isImporting = true
        #endif
    }

    private func startImportFiles() {
        #if os(macOS)
        if let urls = NativeFilePanels.importAssetURLs(message: model.localized(.importFilesMessage)) {
            model.importAssets(from: urls)
        }
        #else
        isImporting = true
        #endif
    }

    private func importWelcomeSelection(mosaic: Bool, folders: Bool) {
        #if os(macOS)
        let urls: [URL]?
        if folders && mosaic {
            urls = NativeFilePanels.mosaicFolders(chinese: model.language == .simplifiedChinese)
        } else if folders {
            urls = NativeFilePanels.importAssetFolderURL(message: model.localized(.importFolderMessage)).map { [$0] }
        } else {
            urls = NativeFilePanels.importAssetURLs(message: model.localized(.importFilesMessage))
        }
        guard let urls, model.importWelcomeAssets(urls, mosaic: mosaic) else { return }
        showProcessingInspector(finishing: false)
        #else
        isImporting = true
        #endif
    }

    private func startImportMaster() {
        #if os(macOS)
        let message = model.language == .simplifiedChinese
            ? "选择已堆栈的 FITS / TIFF 或要调整的单张照片。" : "Choose a FITS / TIFF master or a single image to finish."
        if let urls = NativeFilePanels.importAssetURLs(message: message, multiple: false),
           model.importWelcomeAssets(urls, mosaic: false) {
            showProcessingInspector(finishing: true)
        }
        #else
        finishingRequested = true
        isImporting = true
        #endif
    }

    private func startImportFolder() {
        #if os(macOS)
        if model.usesMosaicWorkflow {
            if let urls = NativeFilePanels.mosaicFolders(chinese: model.language == .simplifiedChinese) {
                model.importAssets(from: urls)
            }
            return
        }
        if let url = NativeFilePanels.importAssetFolderURL(message: model.localized(.importFolderMessage)) {
            model.importAssets(from: [url])
        }
        #else
        isImporting = true
        #endif
    }

    private func openProject() {
        #if os(macOS)
        if let directory = NativeFilePanels.openProjectDirectory(
            message: model.localized(.openProjectMessage)
        ) {
            model.requestOpenProject(from: directory)
        }
        #endif
    }

    private func saveProject() {
        #if os(macOS)
        if let directory = model.currentProjectDirectory {
            model.startSaveProject(to: directory)
        } else if let directory = NativeFilePanels.saveProjectDirectory(
            message: model.localized(.saveProjectMessage)
        ) {
            model.startSaveProject(to: directory)
        }
        #endif
    }

    private func saveChangesAndPerformPendingProjectTransition() {
        #if os(macOS)
        guard let directory = model.currentProjectDirectory ?? NativeFilePanels.saveProjectDirectory(
            message: model.localized(.saveProjectMessage)
        ) else {
            cancelPendingProjectTransition()
            return
        }
        guard let transition = model.beginSavingPendingProjectTransition() else {
            return
        }
        let wasTermination = transition == .terminateApplication
        Task { @MainActor in
            guard let completedTransition = await model.saveChangesAndPerformProjectTransition(
                transition,
                to: directory
            ) else {
                if wasTermination {
                    NSApp.reply(toApplicationShouldTerminate: false)
                }
                return
            }
            completeProjectTransition(completedTransition)
        }
        #endif
    }

    private func cancelPendingProjectTransition() {
        #if os(macOS)
        let wasTermination = model.pendingProjectTransition == .terminateApplication
        model.cancelPendingProjectTransition()
        if wasTermination {
            NSApp.reply(toApplicationShouldTerminate: false)
        }
        #else
        model.cancelPendingProjectTransition()
        #endif
    }

    private func cancelPendingProcessingInterruption(_ interruption: PendingProcessingInterruption) {
        model.cancelPendingProcessingInterruption()
        #if os(macOS)
        if interruption == .terminateApplication {
            NSApp.reply(toApplicationShouldTerminate: false)
        }
        #endif
    }

    private func completeProjectTransition(_ transition: PendingProjectTransition) {
        switch transition {
        case let .create(_, _, importAfterCreate):
            if importAfterCreate {
                DispatchQueue.main.async {
                    startImportFiles()
                }
            }
        case .open, .createUsingCurrentAssets, .blankWorkspace:
            break
        case .closeWindow:
            #if os(macOS)
            NotificationCenter.default.post(name: .photonStackCloseWindowWithoutPrompt, object: nil)
            #endif
        case .terminateApplication:
            #if os(macOS)
            completeApplicationTermination()
            #endif
        }
    }

    private func completeApplicationTermination() {
        #if os(macOS)
        Task { @MainActor in
            await PhotonStackApplicationActivity.waitForPendingSettingsPersistence()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        #endif
    }

}
