import Foundation
import CryptoKit
import CoreImage
import ImageIO
import OSLog
import Observation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import UniformTypeIdentifiers

private let curveTelemetryLogger = Logger(subsystem: "dev.photonstack.app", category: "curves")

public enum MaskBrushMode: String, Codable, CaseIterable, Equatable, Sendable {
    case hide
    case reveal
}

public struct MaskBrushPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x.isFinite ? min(max(x, 0), 1) : 0
        self.y = y.isFinite ? min(max(y, 0), 1) : 0
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            x: try container.decode(Double.self, forKey: .x),
            y: try container.decode(Double.self, forKey: .y)
        )
    }
}

public struct MaskBrushStroke: Codable, Equatable, Sendable {
    public var mode: MaskBrushMode
    public var points: [MaskBrushPoint]
    public var diameterFraction: Double
    public var opacity: Double

    public init(
        mode: MaskBrushMode,
        points: [MaskBrushPoint],
        diameterFraction: Double,
        opacity: Double = 1
    ) {
        self.mode = mode
        self.points = points
        self.diameterFraction = diameterFraction.isFinite
            ? min(max(diameterFraction, 0.0001), 1)
            : 0.0001
        self.opacity = opacity.isFinite ? min(max(opacity, 0), 1) : 1
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case points
        case diameterFraction
        case opacity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decode(MaskBrushMode.self, forKey: .mode),
            points: try container.decode([MaskBrushPoint].self, forKey: .points),
            diameterFraction: try container.decode(Double.self, forKey: .diameterFraction),
            opacity: try container.decodeIfPresent(Double.self, forKey: .opacity) ?? 1
        )
    }
}

public enum PendingProjectTransition: Equatable, Sendable {
    case blankWorkspace
    case create(template: ProjectTemplate, name: String?, importAfterCreate: Bool)
    case createUsingCurrentAssets(template: ProjectTemplate, name: String?)
    case open(directory: URL)
    case closeWindow
    case terminateApplication
}

public enum PendingProcessingInterruption: Equatable, Sendable {
    case closeWindow
    case terminateApplication
}

public struct PreviewCacheCleanupPlan: Equatable, Sendable {
    public var fileCount: Int { versions.count }
    public let totalBytes: Int64
    let versions: [URL: FileVersionStamp]
}

struct PreviewCacheReceipt: Codable {
    var schema: String
    var buildIdentity: String
    var outputPath: String
    var outputSignature: String
    var rawDecodeStatus: RawDecodeStatus?
}

private final class NotificationObserverToken: @unchecked Sendable {
    let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

enum EditOperationParameterEditor: Equatable {
    case decimal(ClosedRange<Double>)
    case integer(ClosedRange<Int>)
    case toggle
    case options([String])
    case text
}

struct EditableEditOperationParameter: Identifiable, Equatable {
    var id: String { key }

    let key: String
    let value: String
    let editor: EditOperationParameterEditor
}

enum EditOperationParameterRule {
    case decimal(ClosedRange<Double>)
    case integer(ClosedRange<Int>)
    case toggle
    case options([String])
    case aspectRatio
    case curvePoints

    var editor: EditOperationParameterEditor {
        switch self {
        case let .decimal(range):
            return .decimal(range)
        case let .integer(range):
            return .integer(range)
        case .toggle:
            return .toggle
        case let .options(values):
            return .options(values)
        case .aspectRatio, .curvePoints:
            return .text
        }
    }

    func normalizedValue(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case let .decimal(range):
            guard let number = Double(trimmed), number.isFinite, range.contains(number) else {
                return nil
            }
            return String(number)
        case let .integer(range):
            guard let number = Int(trimmed), range.contains(number) else {
                return nil
            }
            return String(number)
        case .toggle:
            switch trimmed.lowercased() {
            case "true", "1", "yes", "on":
                return "true"
            case "false", "0", "no", "off":
                return "false"
            default:
                return nil
            }
        case let .options(values):
            return values.contains(trimmed) ? trimmed : nil
        case .aspectRatio:
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let width = Double(parts[0]), width.isFinite, width > 0,
                  let height = Double(parts[1]), height.isFinite, height > 0
            else {
                return nil
            }
            return trimmed
        case .curvePoints:
            let rawPoints = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            guard rawPoints.count >= 2 else {
                return nil
            }
            var previousInput = -Double.infinity
            for rawPoint in rawPoints {
                let parts = rawPoint.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2,
                      let input = Double(parts[0]), input.isFinite, (0...1).contains(input),
                      let output = Double(parts[1]), output.isFinite, (0...1).contains(output),
                      input > previousInput
                else {
                    return nil
                }
                previousInput = input
            }
            return trimmed
        }
    }
}

@MainActor
public final class PhotonStackWorkspaceModel: ObservableObject {
    let scene = WorkspaceSceneCoordinator()
    var library: WorkspaceLibraryStore { scene.library }
    var canvas: WorkspaceCanvasStore { scene.canvas }
    var jobStore: WorkspaceJobStore { scene.jobs }
    var cachedSidebarAssetGroups: SidebarAssetGroups? {
        get { library.groups }
        set { library.groups = newValue }
    }

    @Published public internal(set) var project: PhotonStackProject {
        didSet {
            // Selecting a photo, updating a histogram or recording a job does
            // not change a recipe. Avoid resolving every light's path again
            // when those unrelated changes redraw the toolbar and tool sheets.
            let before = oldValue.deepSkySettings
            let after = project.deepSkySettings
            let assetsChanged = oldValue.id != project.id || oldValue.assets != project.assets
            if assetsChanged {
                library.invalidateAssets()
                invalidateAssetAvailability()
            }
            if assetsChanged || oldValue.mosaicWorkflow != project.mosaicWorkflow ||
                oldValue.template != project.template || oldValue.mosaicPanelOrder != project.mosaicPanelOrder {
                library.invalidatePanels()
            }
            if assetsChanged ||
                before?.version != after?.version || before?.values != after?.values ||
                before?.overrides != after?.overrides {
                invalidateDeepSkyPresentation()
            }
        }
    }
    public internal(set) var selectedAssetID: PhotonStackAsset.ID? {
        get { library.selectedAssetID }
        set { library.selectedAssetID = newValue }
    }
    @Published public internal(set) var parameters: ProcessingParameters
    @Published var fitsMode: FITSPreviewMode = .neutral
    @Published var spectralMode: FITSPreviewMode = .spectral
    @Published public var language: AppLanguage
    @Published public var selectedTemplate: ProjectTemplate
    @Published public var autosaveEnabled: Bool
    @Published public private(set) var promptToSaveOnExit: Bool
    @Published public private(set) var appearance: PhotonStackAppearance
    @Published public private(set) var canvasBackground: PhotonStackCanvasBackground
    @Published public private(set) var analysisWorkerCount: Int
    @Published public private(set) var stackWorkerCount: Int
    @Published public private(set) var computeBackend: DeepSkyComputeBackend
    @Published public internal(set) var lastPerformance: DeepSkyRunPerformance?
    public var gpuAccelerationEnabled: Bool { computeBackend != .cpu }
    @Published public private(set) var exportOptions: ExportOptions
    @Published public private(set) var recentProjects: [RecentProject]
    @Published public private(set) var customCurvePresets: [CustomCurvePreset]
    @Published public internal(set) var currentProjectDirectory: URL?
    public internal(set) var previewURL: URL? {
        get { canvas.previewURL }
        set { canvas.previewURL = newValue }
    }
    public internal(set) var previewOperationID: EditOperation.ID? {
        get { canvas.previewOperationID }
        set { canvas.previewOperationID = newValue }
    }
    @Published var currentResultBookmark: WorkspaceResultBookmark?
    public internal(set) var editGraphNeedsReplay: Bool {
        get { canvas.editGraphNeedsReplay }
        set { canvas.editGraphNeedsReplay = newValue }
    }
    public internal(set) var canvasMode: WorkspaceCanvasMode {
        get { canvas.canvasMode }
        set { canvas.canvasMode = newValue }
    }
    public internal(set) var histogram: HistogramSnapshot? {
        get { canvas.histogram }
        set { canvas.histogram = newValue }
    }
    public internal(set) var curveReferenceHistogram: HistogramSnapshot? {
        get { canvas.curveReferenceHistogram }
        set { canvas.curveReferenceHistogram = newValue }
    }
    public private(set) var jobs: [ProcessingJob] {
        get { jobStore.jobs }
        set { jobStore.jobs = newValue }
    }
    @Published public internal(set) var batchQueue: [BatchQueueItem] = []
    public internal(set) var batchRegistrationSelection: Set<PhotonStackAsset.ID> {
        get { library.batchRegistrationSelection }
        set { library.batchRegistrationSelection = newValue }
    }
    public internal(set) var pendingAssetImportCount: Int {
        get { library.pendingAssetImportCount }
        set { library.pendingAssetImportCount = newValue }
    }
    public internal(set) var activeLayerID: ProcessingLayer.ID? {
        get { canvas.activeLayerID }
        set { canvas.activeLayerID = newValue }
    }
    public private(set) var isBatchRunning: Bool {
        get { jobStore.isBatchRunning }
        set { jobStore.isBatchRunning = newValue }
    }
    public internal(set) var isBatchPaused: Bool {
        get { jobStore.isBatchPaused }
        set { jobStore.isBatchPaused = newValue }
    }
    public internal(set) var commandOutput: String {
        get { jobStore.output }
        set { jobStore.output = newValue }
    }
    public private(set) var isProcessing: Bool {
        get { jobStore.isProcessing }
        set { jobStore.isProcessing = newValue }
    }
    public private(set) var progressFraction: Double? {
        get { jobStore.fraction }
        set { jobStore.fraction = newValue }
    }
    @Published var stackingMosaicPanel: String?
    public private(set) var progressMessage: String? {
        get { jobStore.message }
        set { jobStore.message = newValue }
    }
    @Published public internal(set) var errorMessage: String?
    public private(set) var canCancel: Bool {
        get { jobStore.canCancel }
        set { jobStore.canCancel = newValue }
    }
    public var canStepBack: Bool { history.canStepBack }
    public var canUndoEditGraph: Bool { history.canUndo }
    public var canRedoEditGraph: Bool { history.canRedo }
    public internal(set) var isRawPreviewUpdating: Bool {
        get { canvas.isRawPreviewUpdating }
        set { canvas.isRawPreviewUpdating = newValue }
    }
    public private(set) var rawDecodeStatus: RawDecodeStatus? {
        get { canvas.rawDecodeStatus }
        set { canvas.rawDecodeStatus = newValue }
    }
    @Published public internal(set) var mosaicQualityReport: MosaicQualityReport?
    @Published public internal(set) var registrationReport: RegistrationReport?
    @Published public internal(set) var artifactTrailReport: ArtifactTrailReport?
    @Published public private(set) var artifactMarkedPreviewURL: URL?
    @Published public internal(set) var cloudRegionReport: CloudRegionReport?
    public internal(set) var detectedStarCount: Int? {
        get { canvas.detectedStarCount }
        set { canvas.detectedStarCount = newValue }
    }
    @Published public internal(set) var pendingAssetRemovalIDs: [PhotonStackAsset.ID] = []
    @Published public internal(set) var pendingArtifactRemovalID: ProcessingArtifact.ID?
    @Published public internal(set) var pendingPreviewCacheCleanupPlan: PreviewCacheCleanupPlan?
    @Published public private(set) var pendingProcessingInterruption: PendingProcessingInterruption?
    @Published var pendingProjectDeletion: RecentProject?
    @Published public private(set) var pendingProjectTransition: PendingProjectTransition?
    @Published public internal(set) var hasUnsavedChanges = false
    @Published public private(set) var hasPendingUserSettingsPersistence = false

    let processingService: any ProcessingService
    let calibrationLibrary: CalibrationLibrary
    let projectRepository: ProjectRepository
    private let settingsRepository: any AppSettingsStoring
    var previewDirectory: URL
    let usesManagedPreviewDirectory: Bool
    var activeTask: Task<Void, Never>? { scene.foreground }
    var batchTask: Task<Void, Never>? { scene.batch }
    var rawPreviewTask: Task<Void, Never>?
    private var curvePreviewTask: Task<Void, Never>?
    private var histogramRefreshTask: Task<Void, Never>?
    var metadataRefreshTask: Task<Void, Never>?
    var autosaveDelay: Task<Void, Never>?
    var autosaveTask: Task<Void, Never>?
    private var settingsPersistenceTask: Task<Void, Never>?
    private var initialUserSettingsSnapshot: AppSettings?
    private var settingsPersistenceErrorMessage: String?
    var editParameterValidationErrorMessage: String?
    private var hasLoadedUserSettings = false
    var rawPreviewGeneration = 0
    private var histogramRefreshGeneration = 0
    var metadataRefreshGeneration = 0
    var batchGeneration: Int { scene.batchGeneration }
    var autosaveGeneration = 0
    private var settingsPersistenceGeneration = 0
    private var appearanceRevision = 0
    private var canvasBackgroundRevision = 0
    var projectChangeGeneration = 0
    public private(set) var foregroundTaskRequested: Bool {
        get { jobStore.foregroundTaskRequested }
        set { jobStore.foregroundTaskRequested = newValue }
    }
    var history: WorkspaceHistoryStore { scene.history }
    var pendingLayerOpacityAdjustment: LayerAdjustmentSession?
    var pendingLayerMaskAdjustment: LayerAdjustmentSession?
    var pendingAssetImportURLs: [URL] = []
    var pendingExternalSelection: URL?
    var batchRegistrationCandidateIDs: Set<PhotonStackAsset.ID> = []
    private var progressObserver: NotificationObserverToken?
    var workerControls: WorkspaceWorkerControls { scene.controls }
    var activeProgressJobID: UUID? { jobStore.activeJobID }
    var activeBatchItemIDs: Set<BatchQueueItem.ID> = []
    var batchProgressJobItems: [UUID: BatchQueueItem.ID] = [:]
    var batchItemProgress: [BatchQueueItem.ID: Double] = [:]
    var replayStackSourceInputs: [URL]?
    var replayRegisteredSequence: ReplayRegisteredSequence?
    var replayNeedsMeteorSequenceSources = false
    var replayTemporaryDirectories: Set<URL> = []
    var mosaicQualityReportSourceURL: URL?
    let photoPreview = PhotoAdjustmentPreview()
    let photoDraft = PhotoAdjustmentDraft()
    let adjustments = AdjustmentWorkspace()
    @Published var pendingTool: AdjustmentTool?
    @Published var committedExportChoice: PendingAdjustment?
    var pendingFITSExportChoice: FITSExportChoice?
    var lastFolderExport: (jobID: UUID, files: [URL])?

    func resetPhotoDraft() {
        photoDraft.cancelPicker()
        photoPreview.clear(releaseSource: true)
        if !photoDraft.settings.isNeutral { photoDraft.settings = PhotoAdjustments() }
        markPhotoDraft(for: nil)
    }
    @Published private(set) var pendingPhotoInput: URL?

    func markPhotoDraft(for input: URL?) {
        if let input {
            guard input == currentInputURL, !photoDraft.settings.isNeutral,
                  stageAdjustment(.photo(photoDraft.settings), source: input) else { return }
        } else {
            clearPendingValues(for: .photo)
        }
        if pendingPhotoInput != input { pendingPhotoInput = input }
    }

    var hasPendingPhotoEdit: Bool {
        pendingPhotoInput != nil && pendingPhotoInput == currentInputURL
    }

    let interactiveCurve = InteractiveCurvePreview()
    let liveTone = LiveTonePreview()
    var interactiveCurveURL: URL? { interactiveCurve.frame?.file }
    private var curvePreviewBaseInputURL: URL?
    private var curvePreviewReferenceHistogram: HistogramSnapshot?
    private var pendingCurvePreviewPoints: [CurveEditorPoint]?
    private var curvePreviewLoopID: UUID?
    let cacheBuildIdentity: String
    let previewCacheSchemaVersion = "preview-cache-v5"
    let previewCacheReceiptSchemaVersion = "preview-cache-receipt-v3"
    let artifactRemovalCacheRevision = "artifact-trails-v22-chromatic-beacon-foreground"
    static let maximumCurvePresetImportBytes: UInt64 = 4 * 1_024 * 1_024
    static let maximumImportedCurvePresetCount = 1_000

    public init(
        project: PhotonStackProject = PhotonStackProject(name: "PhotonStack"),
        parameters: ProcessingParameters = ProcessingParameters(),
        language: AppLanguage = .systemDefault,
        selectedTemplate: ProjectTemplate = .deepSky,
        autosaveEnabled: Bool = true,
        promptToSaveOnExit: Bool = false,
        appearance: PhotonStackAppearance = .darkroom,
        canvasBackground: PhotonStackCanvasBackground = .nearBlack,
        analysisWorkerCount: Int = 0,
        stackWorkerCount: Int = 0,
        gpuAccelerationEnabled: Bool? = nil,
        computeBackend: DeepSkyComputeBackend? = nil,
        exportOptions: ExportOptions = ExportOptions(),
        recentProjects: [RecentProject] = [],
        customCurvePresets: [CustomCurvePreset] = [],
        processingService: any ProcessingService,
        projectRepository: ProjectRepository = ProjectRepository(),
        settingsRepository: any AppSettingsStoring = AppSettingsRepository(),
        previewDirectory: URL? = nil,
        cacheBuildIdentity: String? = nil
    ) {
        var project = project
        if project.mosaicWorkflow ?? (project.template == .mosaic) { project.regroupMosaicLightSequences() }
        self.project = project
        self.scene.canvas.canvasMode = project.workspaceState?.canvasMode
            ?? (project.layers.contains(where: { $0.kind != .mask }) ? .layerComposite : .sourcePreview)
        self.parameters = ProcessingLimits.normalizedProcessingParameters(parameters)
        self.language = language
        self.selectedTemplate = selectedTemplate
        self.autosaveEnabled = autosaveEnabled
        self.promptToSaveOnExit = promptToSaveOnExit
        self.appearance = appearance
        self.canvasBackground = canvasBackground
        self.analysisWorkerCount = AppSettings.normalizedAnalysisWorkerCount(analysisWorkerCount)
        self.stackWorkerCount = AppSettings.normalizedStackWorkerCount(stackWorkerCount)
        self.computeBackend = computeBackend ?? DeepSkyComputeBackend(gpuAcceleration: gpuAccelerationEnabled)
        self.lastPerformance = project.deepSkySettings?.lastReport?.performance
        self.exportOptions = exportOptions
        self.recentProjects = AppSettings(recentProjects: recentProjects).recentProjects
        self.customCurvePresets = AppSettings(customCurvePresets: customCurvePresets).customCurvePresets
        self.batchQueue = Self.restoredBatchQueue(from: project.batchQueue)
        self.batchRegistrationCandidateIDs = Self.batchRegistrationCandidateIDs(in: project)
        self.scene.library.batchRegistrationSelection = self.batchRegistrationCandidateIDs
        self.processingService = processingService
        self.calibrationLibrary = CalibrationLibrary(service: processingService)
        self.projectRepository = projectRepository
        self.settingsRepository = settingsRepository
        self.usesManagedPreviewDirectory = previewDirectory == nil
        self.previewDirectory = previewDirectory ?? Self.managedPreviewDirectory(for: project.id)
        self.cacheBuildIdentity = cacheBuildIdentity
            ?? PhotonStackBuildIdentity.current.cacheIdentity
        self.initialUserSettingsSnapshot = currentUserSettingsSnapshot()
        let progressObserver = NotificationCenter.default.addObserver(
            forName: .photonStackProcessingProgress,
            object: nil,
            // Pipe readers must not wait for SwiftUI layout on the main queue.
            // The bounded progress stream hops to the main actor below.
            queue: nil
        ) { [weak self] notification in
            guard let event = notification.object as? ProcessingProgressEvent else {
                return
            }
            Task { @MainActor in
                self?.handleProcessingProgress(event)
            }
        }
        self.progressObserver = NotificationObserverToken(progressObserver)
        restoreWorkspaceState(from: project)
        if synchronizeOperationLayerVisibilityWithEditGraph() {
            editGraphNeedsReplay = true
        }
        restorePersistedRawOptions(for: selectedAsset)
    }

    static func restoredBatchQueue(from queue: [BatchQueueItem]) -> [BatchQueueItem] {
        queue.map { item in
            guard item.status == .running else {
                return item
            }

            var restored = item
            restored.status = .queued
            restored.message = ""
            return restored
        }
    }

    public var selectedAsset: PhotonStackAsset? {
        guard let selectedAssetID else {
            return project.assets.first
        }
        return asset(withID: selectedAssetID)
    }

    func asset(withID id: UUID) -> PhotonStackAsset? {
        library.asset(withID: id, in: project)
    }

    public var currentInputURL: URL? {
        // Until the queued composite is ready, do not feed the previous layer
        // state into a new edit. The canvas can keep displaying previewURL.
        guard layerPreviewTask == nil else { return nil }
        switch canvasMode {
        case .sourcePreview:
            return previewURL ?? selectedAsset?.originalURL
        case .layerComposite:
            return activeLayerURL
        }
    }

    private var currentInputIsMaskLayer: Bool {
        guard activeLayer?.kind == .mask,
              let activeLayerURL,
              let currentInputURL
        else {
            return false
        }
        return Self.urlsReferenceSameFile(activeLayerURL, currentInputURL)
    }

    public func isAssetMissing(_ asset: PhotonStackAsset) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: asset.originalURL.path, isDirectory: &isDirectory) == false
            || isDirectory.boolValue
    }

    public var selectedAssetIsMissing: Bool {
        selectedAsset.map(isAssetMissing) ?? false
    }

    public var canResetPreviewToOriginal: Bool {
        selectedAsset.map { firstMissingAsset(in: [$0]) == nil } == true
    }

    public var currentInputIsMissing: Bool {
        guard let currentInputURL else {
            return false
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: currentInputURL.path, isDirectory: &isDirectory) == false
            || isDirectory.boolValue
    }

    public var missingAssetCount: Int {
        project.assets.lazy.filter(isAssetMissing).count
    }

    public var canRunStackWorkflow: Bool {
        lightAssets.isEmpty == false &&
            firstMissingAsset(in: lightAssets + darkAssets + biasAssets + flatAssets) == nil &&
            calibrationConfigurationWarning == nil
    }

    public var calibrationConfigurationWarning: String? {
        if flatAssets.isEmpty == false,
           biasAssets.isEmpty,
           parameters.workflowFlatBiasState == .included {
            return localized(.flatBiasMissingWarning)
        }
        return nil
    }

    public func canRegister(reference: PhotonStackAsset?, moving: PhotonStackAsset?) -> Bool {
        guard let reference,
              let moving,
              reference.id != moving.id,
              project.assets.contains(where: { $0.id == reference.id }),
              project.assets.contains(where: { $0.id == moving.id })
        else {
            return false
        }
        return firstMissingAsset(in: [reference, moving]) == nil
    }

    public func canRegisterBatch(reference: PhotonStackAsset?) -> Bool {
        guard let reference,
              project.assets.contains(where: { $0.id == reference.id }),
              isAssetMissing(reference) == false
        else {
            return false
        }
        let movingFrames = selectedBatchRegistrationMovingFrames(reference: reference)
        return movingFrames.isEmpty == false && firstMissingAsset(in: movingFrames) == nil
    }

    var missingMosaicPanelHint: String? {
        guard parameters.mosaicAlignment == .auto, mosaicAssets.count == 1, let panel = mosaicAssets.first else { return nil }
        return language == .simplifiedChinese
            ? "当前只有一个天区（\(panel.displayName)）。请添加另一个有重叠星点的天区文件夹或母片。"
            : "Only one sky panel (\(panel.displayName)). Add another overlapping panel folder or master."
    }

    public var canRunMosaic: Bool {
        mosaicAssets.count >= (parameters.mosaicAlignment == .auto ? 2 : 1) && firstMissingAsset(in: mosaicAssets) == nil
    }

    public var canRunDrizzle: Bool {
        lightAssets.isEmpty == false && firstMissingAsset(in: lightAssets) == nil
    }

    public var canCleanTimelapseArtifactSequence: Bool {
        timelapseArtifactSequenceFrames.isEmpty == false &&
            firstMissingAsset(in: timelapseArtifactSequenceFrames) == nil
    }

    public var canProcessCurrentInput: Bool {
        guard let currentInputURL else {
            return false
        }
        guard currentInputIsMaskLayer == false else {
            return false
        }
        guard inputFileExists(currentInputURL) else {
            return false
        }
        guard canvasMode == .layerComposite else {
            return true
        }
        guard let activeLayer else {
            return false
        }
        return isLayerInputAvailable(activeLayer) && isLayerMaskInputAvailable(activeLayer)
    }

    public var canRestoreMeteorsFromSelectedAsset: Bool {
        canProcessCurrentInput && selectedAsset.map { firstMissingAsset(in: [$0]) == nil } == true
    }

    public var canEnqueueCurrentBatchItem: Bool {
        canProcessCurrentInput
    }

    public var canEnqueueAllAssets: Bool {
        project.assets.isEmpty == false && firstMissingAsset(in: project.assets) == nil
    }

    public var canModifyProcessingConfiguration: Bool {
        scene.available
    }

    public var canModifyWorkspaceProducts: Bool {
        canModifyProcessingConfiguration &&
            rawPreviewTask == nil &&
            isRawPreviewUpdating == false
    }

    public var hasActiveProcessing: Bool {
        activeTask != nil ||
            batchTask != nil ||
            rawPreviewTask != nil ||
            foregroundTaskRequested ||
            isProcessing ||
            isBatchRunning ||
            isRawPreviewUpdating
    }

    public func setProcessingParameters(_ updatedParameters: ProcessingParameters) {
        guard canModifyProcessingConfiguration else {
            return
        }
        let normalized = ProcessingLimits.normalizedProcessingParameters(updatedParameters)
        if parameters != normalized { parameters = normalized }
    }

    public var batchQueueInputsAvailable: Bool {
        let queuedItems = batchQueue.filter { $0.status == .queued }
        return queuedItems.isEmpty == false && queuedItems.allSatisfy { item in
            inputFileExists(item.inputURL)
        }
    }

    private func firstMissingAsset(in assets: [PhotonStackAsset]) -> PhotonStackAsset? {
        guard processingService.requiresExistingInputFiles else {
            return nil
        }
        return assets.first(where: isAssetMissing)
    }

    func inputFileExists(_ url: URL) -> Bool {
        guard processingService.requiresExistingInputFiles else {
            return true
        }
        return workspaceFileExists(url)
    }

    func workspaceFileExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) &&
            isDirectory.boolValue == false
    }

    func rejectMissingAsset(in assets: [PhotonStackAsset]) -> Bool {
        guard let missingAsset = firstMissingAsset(in: assets) else {
            return false
        }
        errorMessage = "\(localized(.missingAssetProcessingError)): \(missingAsset.displayName)"
        return true
    }

    func validatedCurrentInputURL() -> URL? {
        guard let currentInputURL else {
            if canvasMode == .layerComposite {
                errorMessage = localized(.missingWorkspaceSourceError)
            }
            return nil
        }
        guard currentInputIsMaskLayer == false else {
            errorMessage = localized(.imageProcessingRequiresImageLayer)
            return nil
        }
        guard inputFileExists(currentInputURL) else {
            errorMessage = "\(localized(.missingAssetProcessingError)): \(currentInputURL.lastPathComponent)"
            return nil
        }
        if canvasMode == .layerComposite, let activeLayer,
           (isLayerInputAvailable(activeLayer) == false || isLayerMaskInputAvailable(activeLayer) == false) {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(activeLayer.name)"
            return nil
        }
        return currentInputURL
    }

    var timelapseArtifactSequenceFrames: [PhotonStackAsset] {
        lightAssets.isEmpty ? project.assets : lightAssets
    }

    public var canExportCurrentImage: Bool {
        canRequestImageExport && ((pendingTool == nil && !hasPendingPhotoEdit && !liveTone.active &&
                                   interactiveCurve.frame == nil) ||
                                  (committedExportChoice != nil && committedExportChoice == adjustments.current))
    }

    var canRequestImageExport: Bool {
        // exportCanvasInputsAvailable already checks every visible layer,
        // mask and replay source. Only compute diagnostic names on export.
        !isProcessing && !editGraphNeedsReplay &&
            !hasAmbiguousEditGraphProvenance && exportCanvasInputsAvailable &&
            exportBlockingMissingAsset == nil
    }

    public var canReplayEditGraph: Bool {
        isProcessing == false &&
            project.editGraph.operations.isEmpty == false &&
            (previewEditGraphReplayPlan() != nil || selectedAsset != nil)
    }

    public var activeLayer: ProcessingLayer? {
        guard let activeLayerID else {
            return nil
        }
        return project.layers.first { $0.id == activeLayerID }
    }

    private var activeLayerURL: URL? {
        activeLayer?.inputURL
    }

    var emptyLayerStackSourceLayer: ProcessingLayer? {
        project.layers.first { layer in
            layer.kind != .mask && isLayerInputAvailable(layer)
        }
    }

    var exportCanvasInputsAvailable: Bool {
        switch canvasMode {
        case .sourcePreview:
            if let currentInputURL, inputFileExists(currentInputURL) { return true }
            guard canReplayFullResolutionForExport, let plan = fullResolutionExportReplayPlan() else { return false }
            return inputFileExists(plan.input)
        case .layerComposite:
            let visibleLayers = visiblePreviewLayers
            if visibleLayers.isEmpty {
                guard let sourceLayer = emptyLayerStackSourceLayer else {
                    return false
                }
                return isLayerReplaySourceAvailable(sourceLayer)
            }
            return visibleLayers.allSatisfy { layer in
                isLayerInputAvailable(layer) &&
                    isLayerMaskInputAvailable(layer) &&
                    isLayerReplaySourceAvailable(layer)
            }
        }
    }

    var exportBlockingWorkspaceSourceName: String? {
        switch canvasMode {
        case .sourcePreview:
            if canReplayFullResolutionForExport,
               let replayPlan = fullResolutionExportReplayPlan(),
               inputFileExists(replayPlan.input) {
                return nil
            }
            guard let currentInputURL, inputFileExists(currentInputURL) == false else {
                return nil
            }
            return currentInputURL.lastPathComponent
        case .layerComposite:
            if visiblePreviewLayers.isEmpty,
               let sourceLayer = emptyLayerStackSourceLayer,
               isLayerReplaySourceAvailable(sourceLayer) == false {
                return sourceLayer.name
            }
            for layer in visiblePreviewLayers {
                if isLayerInputAvailable(layer) == false {
                    return layer.name
                }
                if isLayerMaskInputAvailable(layer) == false {
                    return layer.maskArtifactID.flatMap { maskID in
                        project.artifacts.first(where: { $0.id == maskID })?.name
                    } ?? layer.name
                }
                if isLayerReplaySourceAvailable(layer) == false {
                    return layer.name
                }
            }
            return nil
        }
    }

    // Large libraries get a background snapshot for UI availability only.
    // The export action always performs the authoritative dependency check.
    var availabilityTask: Task<Void, Never>?
    var availabilityGeneration = 0
    var availabilityDate: ContinuousClock.Instant?
    var allAssetsOnline: Bool?

    var exportBlockingMissingAsset: PhotonStackAsset? {
        if project.assets.count >= 32 {
            if availabilityDate.map({ $0.duration(to: .now) > .seconds(3) }) ?? true {
                scheduleAssetAvailability()
            }
            if allAssetsOnline == true { return nil }
        }
        return verifiedExportBlockingAsset
    }

    var verifiedExportBlockingAsset: PhotonStackAsset? {
        // Completed stacks usually depend on the whole sequence. When every
        // original exists, no subset can contain a missing input. Recheck the
        // filesystem on every query. Missing files require exact ancestry so
        // an unrelated offline asset never blocks a valid export.
        if let previewOperationID,
           let operation = project.editGraph.operations.last(where: { $0.id == previewOperationID }),
           operation.kind == .stack, operation.parameters["mode"] == "deepSkyRecipe",
           !project.assets.contains(where: isAssetMissing) {
            return nil
        }
        let requiredAssetIDs = exportRequiredAssetIDs()
        return project.assets.first { asset in
            requiredAssetIDs.contains(asset.id) && isAssetMissing(asset)
        }
    }

    private func exportRequiredAssetIDs() -> Set<PhotonStackAsset.ID> {
        var traversal = ExportDependencyTraversal()
        let visibleLayers = visiblePreviewLayers
        if canvasMode == .layerComposite {
            if visibleLayers.isEmpty {
                if let sourceLayer = emptyLayerStackSourceLayer {
                    collectExportDependencies(from: sourceLayer, traversal: &traversal)
                }
            } else {
                for layer in visibleLayers {
                    collectExportDependencies(from: layer, traversal: &traversal)
                }
            }
        } else if let plan = fullResolutionExportReplayPlan() {
            collectExportDependency(at: plan.input, traversal: &traversal)
            for operation in plan.operations {
                collectExportDependencies(from: operation, traversal: &traversal)
            }
        } else if let currentInputURL {
            collectExportDependency(at: currentInputURL, traversal: &traversal)
        } else if let selectedAsset {
            traversal.assetIDs.insert(selectedAsset.id)
        }
        return traversal.assetIDs
    }

    private func collectExportDependencies(
        from layer: ProcessingLayer,
        traversal: inout ExportDependencyTraversal
    ) {
        guard traversal.layerIDs.insert(layer.id).inserted else {
            return
        }
        if let inputURL = layer.inputURL {
            collectExportDependency(at: inputURL, traversal: &traversal)
        }
        collectExportDependencies(from: layer.parameters, traversal: &traversal)
        if let sourceArtifactID = layer.sourceArtifactID {
            collectExportDependencies(fromArtifactID: sourceArtifactID, traversal: &traversal)
        }
        if let maskArtifactID = layer.maskArtifactID {
            collectExportDependencies(fromArtifactID: maskArtifactID, traversal: &traversal)
        }
        guard let operation = editOperation(for: layer) else {
            return
        }
        collectExportDependencies(from: operation, traversal: &traversal)
        if let plan = editGraphReplayPlan(
            finalOperationID: operation.id,
            finalOperationIsEligible: { _ in true }
        ) {
            collectExportDependency(at: plan.input, traversal: &traversal)
            for operation in plan.operations {
                collectExportDependencies(from: operation, traversal: &traversal)
            }
        }
    }

    private func collectExportDependencies(
        from operation: EditOperation,
        traversal: inout ExportDependencyTraversal
    ) {
        guard traversal.operationIDs.insert(operation.id).inserted else {
            return
        }
        collectExportDependencies(from: operation.parameters, traversal: &traversal)
    }

    private func collectExportDependencies(
        fromArtifactID artifactID: ProcessingArtifact.ID,
        traversal: inout ExportDependencyTraversal
    ) {
        guard traversal.artifactIDs.insert(artifactID).inserted,
              let artifact = project.artifacts.first(where: { $0.id == artifactID })
        else {
            return
        }
        for sourceArtifactID in artifact.sourceArtifactIDs {
            collectExportDependencies(fromArtifactID: sourceArtifactID, traversal: &traversal)
        }
        collectExportDependencies(from: artifact.parameters, traversal: &traversal)
        collectExportDependencies(from: artifact.metrics, traversal: &traversal)
        for outputURL in artifact.outputURLs {
            collectExportDependency(at: outputURL, traversal: &traversal)
        }
        for frame in artifact.frames {
            collectExportDependencies(from: frame.metrics, traversal: &traversal)
            if let sourceURL = frame.sourceURL {
                collectExportDependency(at: sourceURL, traversal: &traversal)
            }
            if let outputURL = frame.outputURL {
                collectExportDependency(at: outputURL, traversal: &traversal)
            }
        }
    }

    private func collectExportDependencies(
        from parameters: [String: String],
        traversal: inout ExportDependencyTraversal
    ) {
        let singleAssetIDKeys = ["assetID", "referenceID", "movingID", "sourceAssetID"]
        let assetIDListKeys = [
            "calibrationBiasIDs",
            "calibrationDarkIDs",
            "calibrationFlatIDs",
            "calibrationLightIDs",
            "lightIDs",
            "movingFrameIDs",
            "panelIDs",
            "selectedMovingFrameIDs",
            "sourceFrameIDs",
            "sourceLightIDs",
        ]
        for key in singleAssetIDKeys {
            if let assetID = parameters[key].flatMap(UUID.init(uuidString:)) {
                traversal.assetIDs.insert(assetID)
            }
        }
        for key in assetIDListKeys {
            guard let value = parameters[key] else {
                continue
            }
            for token in value.split(separator: ",") {
                if let assetID = UUID(uuidString: token.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    traversal.assetIDs.insert(assetID)
                }
            }
        }

        for key in ["artifactID", "sourceArtifactID", "sourceMaskID"] {
            if let artifactID = parameters[key].flatMap(UUID.init(uuidString:)) {
                collectExportDependencies(fromArtifactID: artifactID, traversal: &traversal)
            }
        }
        for key in ["layerID", "sourceLayerID"] {
            if let layerID = parameters[key].flatMap(UUID.init(uuidString:)),
               let layer = project.layers.first(where: { $0.id == layerID }) {
                collectExportDependencies(from: layer, traversal: &traversal)
            }
        }
        if let operationID = parameters["operationID"].flatMap(UUID.init(uuidString:)),
           let operation = project.editGraph.operations.first(where: { $0.id == operationID }) {
            collectExportDependencies(from: operation, traversal: &traversal)
        }

        for path in parameters.values {
            collectExportDependency(at: URL(fileURLWithPath: path), traversal: &traversal)
        }
    }

    private func collectExportDependency(
        at url: URL,
        traversal: inout ExportDependencyTraversal
    ) {
        // A stack records one source path per exposure. Looking up each path
        // by resolving every asset again made toolbar availability quadratic.
        // Scope this index to one traversal so the next check still observes
        // missing files, relinks and changed symlink targets.
        if traversal.assetIdentityIndex == nil {
            var index: [String: PhotonStackAsset.ID] = [:]
            for asset in project.assets {
                let path = asset.originalURL.standardizedFileURL.path
                let identity = Self.workspaceFileIdentityPath(for: asset.originalURL)
                traversal.pathIdentities[path] = identity
                if index[identity] == nil { index[identity] = asset.id }
            }
            traversal.assetIdentityIndex = index
        }
        let path = url.standardizedFileURL.path
        let identityPath: String
        if let cached = traversal.pathIdentities[path] { identityPath = cached }
        else {
            identityPath = Self.workspaceFileIdentityPath(for: url)
            traversal.pathIdentities[path] = identityPath
        }
        if let assetID = traversal.assetIdentityIndex?[identityPath] {
            traversal.assetIDs.insert(assetID)
        }
    }

    public var latestJob: ProcessingJob? {
        jobs.last
    }

    public func localized(_ key: LocalizedTextKey) -> String {
        language.text(key)
    }

    public func localizedMessage(_ message: String) -> String {
        if let detail = ProcessingFailureSummary.diagnostic(in: message),
           detail.code == "MosaicInsufficientOverlap" {
            let description = detail.message
            if let number = description.split(separator: " ").dropFirst().first.flatMap({ Int($0) }),
           number > 0, let panel = mosaicAssets.dropFirst(number - 1).first {
            return language == .simplifiedChinese
                ? "未能从「\(panel.displayName)」找到与其他天区相连的共同星点。请检查该天区的原片分组和拍摄重叠区域。"
                : "No verified star overlap connects \(panel.displayName) to the other panels. Check its frame group and sky coverage."
            }
        }
        return language.localizedMessage(message)
    }

    public func roleName(_ role: CalibrationFrameRole) -> String {
        language.roleName(role)
    }

    public func calibrationBiasStateName(_ state: CalibrationBiasState) -> String {
        language.calibrationBiasStateName(state)
    }

    public func stackMethodName(_ method: StackMethod) -> String {
        language.stackMethodName(method)
    }

    public func alignmentMethodName(_ method: AlignmentMethod) -> String {
        language.alignmentMethodName(method)
    }

    public func artifactKindName(_ kind: ProcessingArtifactKind) -> String {
        language.artifactKindName(kind)
    }

    public func layerKindName(_ kind: ProcessingLayerKind) -> String {
        language.layerKindName(kind)
    }

    public func layerBlendModeName(_ mode: ProcessingLayerBlendMode) -> String {
        language.layerBlendModeName(mode)
    }

    public func projectTemplateName(_ template: ProjectTemplate) -> String {
        language.projectTemplateName(template)
    }

    public func curvePresetName(_ preset: CurvePreset) -> String {
        language.curvePresetName(preset)
    }

    public func curveChannelName(_ channel: CurveChannel) -> String {
        language.curveChannelName(channel)
    }

    public func batchOutputFormatName(_ format: BatchOutputFormat) -> String {
        language.batchOutputFormatName(format)
    }

    public func exportBitDepthName(_ bitDepth: ExportBitDepth) -> String {
        language.exportBitDepthName(bitDepth)
    }

    public func exportColorSpaceName(_ colorSpace: ExportColorSpace) -> String {
        language.exportColorSpaceName(colorSpace)
    }

    public func fitsValueModeName(_ mode: FITSValueMode) -> String {
        language.fitsValueModeName(mode)
    }

    public func rawWhiteBalanceModeName(_ mode: RawWhiteBalanceMode) -> String {
        language.rawWhiteBalanceModeName(mode)
    }

    public func rawBlackLevelModeName(_ mode: RawBlackLevelMode) -> String {
        language.rawBlackLevelModeName(mode)
    }

    public func rawDemosaicQualityName(_ quality: RawDemosaicQuality) -> String {
        language.rawDemosaicQualityName(quality)
    }

    public func mosaicProjectionName(_ projection: MosaicProjection) -> String {
        language.mosaicProjectionName(projection)
    }

    public func mosaicLayoutName(_ layout: MosaicLayoutMode) -> String {
        language.mosaicLayoutName(layout)
    }

    public func mosaicAlignmentName(_ alignment: MosaicAlignmentMode) -> String {
        language.mosaicAlignmentName(alignment)
    }

    public func mosaicBlendModeName(_ blendMode: MosaicBlendMode) -> String {
        language.mosaicBlendModeName(blendMode)
    }

    public func curveParameters(for operation: EditOperation) -> ProcessingParameters? {
        guard operation.kind == .curves else {
            return nil
        }

        var curveParameters = parameters
        curveParameters.curveBlackPoint = doubleParameter("black", in: operation, defaultValue: curveParameters.curveBlackPoint)
        curveParameters.curveMidInput = doubleParameter("midInput", in: operation, defaultValue: curveParameters.curveMidInput)
        curveParameters.curveMidOutput = doubleParameter("midOutput", in: operation, defaultValue: curveParameters.curveMidOutput)
        curveParameters.curveWhitePoint = doubleParameter("white", in: operation, defaultValue: curveParameters.curveWhitePoint)
        curveParameters.curveChannel = CurveChannel(rawValue: operation.parameters["channel"] ?? "") ?? .rgb
        if let points = curvePointsParameter(in: operation) {
            curveParameters.curvePoints = points
        }
        return curveParameters
    }

    public func matchingCustomCurvePreset(for parameters: ProcessingParameters) -> CustomCurvePreset? {
        customCurvePresets.first { $0.matches(parameters) }
    }

    public func editOperationPresetName(_ operation: EditOperation) -> String? {
        guard let rawValue = operation.parameters["preset"] else {
            return nil
        }
        if let preset = CurvePreset(rawValue: rawValue) {
            return curvePresetName(preset)
        }
        let customPrefix = "custom:"
        if rawValue.hasPrefix(customPrefix) {
            return String(rawValue.dropFirst(customPrefix.count))
        }
        return rawValue
    }

    public var lightAssets: [PhotonStackAsset] {
        assets(with: .light)
    }

    public var batchRegistrationAssets: [PhotonStackAsset] {
        library.batchAssets(in: project)
    }

    public var hasVisiblePreviewLayers: Bool {
        visiblePreviewLayers.isEmpty == false
    }

    public var canPreviewVisibleLayerStack: Bool {
        let layers = visiblePreviewLayers
        return layers.isEmpty == false && layers.allSatisfy { layer in
            isLayerInputAvailable(layer) && isLayerMaskInputAvailable(layer)
        }
    }

    public var applicationCommandSnapshot: PhotonStackApplicationCommandSnapshot {
        let reference = batchRegistrationAssets.first
        return PhotonStackApplicationCommandSnapshot(
            language: language,
            analysisWorkerCount: analysisWorkerCount,
            stackWorkerCount: stackWorkerCount,
            computeBackend: computeBackend,
            performance: lastPerformance,
            promptToSaveOnExit: promptToSaveOnExit,
            appearance: appearance,
            canvasBackground: canvasBackground,
            isWorkspaceActive: true,
            canRunBatchRegistration: isProcessing == false && canRegisterBatch(reference: reference),
            canPreviewLayerStack: isProcessing == false && canPreviewVisibleLayerStack
        )
    }

    public var hasAvailableLayerSource: Bool {
        project.assets.contains { firstMissingAsset(in: [$0]) == nil } ||
            project.artifacts.contains(where: isArtifactPreviewAvailable)
    }

    public func isArtifactPreviewAvailable(_ artifact: ProcessingArtifact) -> Bool {
        artifact.previewURL.map(inputFileExists) ?? false
    }

    public func isLayerInputAvailable(_ layer: ProcessingLayer) -> Bool {
        layer.inputURL.map(inputFileExists) ?? false
    }

    func isLayerReplaySourceAvailable(_ layer: ProcessingLayer) -> Bool {
        var resolvingLayerIDs: Set<ProcessingLayer.ID> = []
        var resolvingOperationIDs: Set<EditOperation.ID> = []
        return isLayerReplaySourceAvailable(
            layer,
            resolvingLayerIDs: &resolvingLayerIDs,
            resolvingOperationIDs: &resolvingOperationIDs
        )
    }

    func isLayerReplaySourceAvailable(
        _ layer: ProcessingLayer,
        resolvingLayerIDs: inout Set<ProcessingLayer.ID>,
        resolvingOperationIDs: inout Set<EditOperation.ID>
    ) -> Bool {
        guard resolvingLayerIDs.insert(layer.id).inserted else {
            return false
        }
        defer {
            resolvingLayerIDs.remove(layer.id)
        }

        let operation = editOperation(for: layer)
        switch layer.parameters["source"] {
        case "operation":
            guard operation != nil else {
                return false
            }
        case "asset":
            guard let assetID = layer.parameters["assetID"].flatMap(UUID.init(uuidString:)),
                  project.assets.contains(where: { $0.id == assetID })
            else {
                return false
            }
        case "artifact":
            guard let artifactID = layer.sourceArtifactID,
                  project.artifacts.contains(where: { $0.id == artifactID })
            else {
                return false
            }
        default:
            break
        }

        if let operation {
            return isOperationReplaySourceAvailable(
                operation,
                sourceLayerID: layer.parameters["sourceLayerID"].flatMap(UUID.init(uuidString:)),
                resolvingLayerIDs: &resolvingLayerIDs,
                resolvingOperationIDs: &resolvingOperationIDs
            )
        }
        if let assetID = layer.parameters["assetID"].flatMap(UUID.init(uuidString:)) {
            return project.assets.contains { $0.id == assetID }
        }
        return layer.inputURL.map(inputFileExists) ?? (selectedAsset != nil)
    }

    private func isOperationReplaySourceAvailable(
        _ operation: EditOperation,
        sourceLayerID: ProcessingLayer.ID?,
        resolvingLayerIDs: inout Set<ProcessingLayer.ID>,
        resolvingOperationIDs: inout Set<EditOperation.ID>
    ) -> Bool {
        guard resolvingOperationIDs.insert(operation.id).inserted else {
            return false
        }
        defer {
            resolvingOperationIDs.remove(operation.id)
        }

        if operation.kind == .rawDecode {
            if let rawAssetID = operation.parameters["assetID"] {
                guard let assetID = UUID(uuidString: rawAssetID) else {
                    return false
                }
                return project.assets.contains { $0.id == assetID && $0.kind == .raw }
            }
            return project.assets.filter { $0.kind == .raw }.count == 1
        }

        if let sourceLayerID {
            guard let sourceLayer = project.layers.first(where: { $0.id == sourceLayerID }) else {
                return false
            }
            return isLayerReplaySourceAvailable(
                sourceLayer,
                resolvingLayerIDs: &resolvingLayerIDs,
                resolvingOperationIDs: &resolvingOperationIDs
            )
        }

        if let inputPath = operation.parameters["input"] {
            return isReplaySourceAvailable(
                matching: URL(fileURLWithPath: inputPath),
                resolvingLayerIDs: &resolvingLayerIDs,
                resolvingOperationIDs: &resolvingOperationIDs
            )
        }
        return selectedAsset != nil
    }

    private func isReplaySourceAvailable(
        matching sourceURL: URL,
        resolvingLayerIDs: inout Set<ProcessingLayer.ID>,
        resolvingOperationIDs: inout Set<EditOperation.ID>
    ) -> Bool {
        let sourceIdentity = Self.workspaceFileIdentityPath(for: sourceURL)
        if project.assets.contains(where: {
            Self.workspaceFileIdentityPath(for: $0.originalURL) == sourceIdentity
        }) {
            return true
        }

        let sourceLayers = project.layers.filter {
            $0.kind != .mask && $0.inputURL.map {
                Self.workspaceFileIdentityPath(for: $0) == sourceIdentity
            } == true
        }
        guard sourceLayers.count <= 1 else {
            return false
        }
        if let sourceLayer = sourceLayers.first {
            return isLayerReplaySourceAvailable(
                sourceLayer,
                resolvingLayerIDs: &resolvingLayerIDs,
                resolvingOperationIDs: &resolvingOperationIDs
            )
        }

        let sourceOperations = project.editGraph.operations.filter {
            $0.parameters["output"].map {
                Self.workspaceFileIdentityPath(for: URL(fileURLWithPath: $0)) == sourceIdentity
            } ?? false
        }
        guard sourceOperations.count <= 1 else {
            return false
        }
        if let sourceOperation = sourceOperations.first {
            return isOperationReplaySourceAvailable(
                sourceOperation,
                sourceLayerID: nil,
                resolvingLayerIDs: &resolvingLayerIDs,
                resolvingOperationIDs: &resolvingOperationIDs
            )
        }
        return inputFileExists(sourceURL)
    }

    public func canCreateLayer(from artifact: ProcessingArtifact) -> Bool {
        guard let previewURL = artifact.previewURL,
              isArtifactPreviewAvailable(artifact)
        else {
            return false
        }
        guard artifact.kind == .mask else {
            return true
        }
        return project.layers.contains(where: { layer in
            layer.kind == .mask &&
                (layer.sourceArtifactID == artifact.id || layer.inputURL.map {
                    Self.urlsReferenceSameFile($0, previewURL)
                } == true)
        }) == false
    }

    var visiblePreviewLayers: [ProcessingLayer] {
        project.layers.filter { $0.isVisible && $0.kind != .mask }
    }

    public var availableMaskArtifacts: [ProcessingArtifact] {
        project.artifacts.filter { $0.kind == .mask && isArtifactPreviewAvailable($0) }
    }

    public func isLayerMaskInputAvailable(_ layer: ProcessingLayer) -> Bool {
        guard let maskArtifactID = layer.maskArtifactID else {
            return true
        }
        guard let artifact = project.artifacts.first(where: { $0.id == maskArtifactID }) else {
            return false
        }
        return isArtifactPreviewAvailable(artifact)
    }

    func rejectUnavailableWorkspaceURL(_ url: URL?, name: String) -> Bool {
        guard let url, inputFileExists(url) else {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(name)"
            return true
        }
        return false
    }

    public var darkAssets: [PhotonStackAsset] {
        assets(with: .dark)
    }

    public var biasAssets: [PhotonStackAsset] {
        assets(with: .bias)
    }

    public var flatAssets: [PhotonStackAsset] {
        assets(with: .flat)
    }

    public var usesMosaicWorkflow: Bool {
        project.mosaicWorkflow ?? (project.template == .mosaic)
    }

    public func chooseMosaicWorkflow(_ enabled: Bool, adoptExistingLights: Bool = true) {
        guard canModifyProcessingConfiguration, enabled != usesMosaicWorkflow else { return }
        if enabled && adoptExistingLights && mosaicAssets.isEmpty {
            // Adopt already imported lights as panels without changing their original roles.
            project.mosaicPanelOrder = lightAssets.map(\.id)
        }
        project.mosaicWorkflow = enabled
        if enabled {
            project.regroupMosaicLightSequences()
            if parameters.mosaicAlignment == .manual { parameters.mosaicAlignment = .auto }
        } else if isShowingMosaicPreview || isShowingMosaicResult ||
                    (canvasMode == .sourcePreview && previewURL.map { selectedAsset?.mosaicFolder?.frames.contains($0) == true } == true) {
            showSelectedOriginal()
        }
        project.updatedAt = Date()
        triggerAutosave()
    }

    var latestMosaicOperation: EditOperation? {
        project.editGraph.operations.last { operation in
            guard operation.isEnabled, operation.kind == .mosaic,
                  let path = operation.parameters["output"] else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
    }

    var isShowingMosaicResult: Bool {
        guard canvasMode == .sourcePreview, let operation = latestMosaicOperation, let path = previewURL?.path else { return false }
        return path == operation.parameters["previewOutput"] || path == operation.parameters["output"]
    }

    var isShowingMosaicPreview: Bool {
        canvasMode == .sourcePreview && previewURL != nil && previewURL?.standardizedFileURL == mosaicQualityReportSourceURL && !isShowingMosaicResult
    }

    private var cachedMosaicReport: (String, MosaicQualityReport?)?

    var visibleMosaicReport: MosaicQualityReport? {
        guard canvasMode == .sourcePreview else { return nil }
        if previewURL?.standardizedFileURL == mosaicQualityReportSourceURL { return mosaicQualityReport }
        guard isShowingMosaicResult, let json = latestMosaicOperation?.parameters["alignmentReport"] else { return nil }
        if let cachedMosaicReport, cachedMosaicReport.0 == json { return cachedMosaicReport.1 }
        let report = try? JSONDecoder().decode(MosaicQualityReport.self, from: Data(json.utf8))
        cachedMosaicReport = (json, report)
        return report
    }

    /// Trace explicit image inputs. A panel preview recorded after the mosaic can
    /// be adjacent in history without being an edit of the mosaic.
    var isWorkingOnLatestMosaic: Bool {
        guard let mosaic = latestMosaicOperation else { return false }
        func derivesFromMosaic(_ url: URL) -> Bool {
            var input = url.standardizedFileURL.path
            for operation in project.editGraph.operations.reversed() where operation.isEnabled {
                guard operation.parameters["output"] == input || operation.parameters["previewOutput"] == input else { continue }
                if operation.id == mosaic.id { return true }
                guard let parent = operation.parameters["input"] else { return false }
                input = parent
            }
            return false
        }
        if canvasMode == .layerComposite {
            return visiblePreviewLayers.compactMap(\.inputURL).contains(where: derivesFromMosaic)
        }
        return currentInputURL.map(derivesFromMosaic) ?? false
    }

    func showLatestMosaicResult() {
        guard canModifyProcessingConfiguration, let operation = latestMosaicOperation,
              let path = operation.parameters["output"] else { return }
        let proxy = operation.parameters["previewOutput"].flatMap {
            FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil
        }
        history.beginBrowsing(from: currentPreviewHistoryState())
        cancelRawPreviewUpdate()
        activeLayerID = nil
        setPreview(proxy ?? URL(fileURLWithPath: path), trackHistory: false, operationID: operation.id)
        errorMessage = nil
        synchronizeAdjustmentTarget()
        triggerAutosave()
    }

    public var mosaicAssets: [PhotonStackAsset] {
        library.panels(in: project, mosaic: usesMosaicWorkflow)
    }

    public var mosaicPlan: MosaicPlanSummary {
        MosaicPlanSummary(
            assets: mosaicAssets,
            overlapPixels: parameters.mosaicOverlapPixels,
            layout: parameters.mosaicLayout,
            columns: parameters.mosaicColumns
        )
    }

    public func startSaveProject(to directory: URL) {
        guard hasActiveProcessing == false else {
            return
        }
        launch { await self.saveProject(to: directory) }
    }

    public func startLoadProject(from directory: URL) {
        guard hasActiveProcessing == false else {
            return
        }
        clearPendingAssetImports()
        launch { await self.loadProject(from: directory) }
    }

    public func startInspectSelectedAsset() {
        launch { await self.inspectSelectedAsset() }
    }

    public func startBuildPreview() {
        launch { await self.buildPreview() }
    }

    public func startAutoStretchPreview() {
        if pendingTool == .stretch { applyPendingAdjustment(); return }
        launch { await self.autoStretchPreview() }
    }

    public func startLocalContrastPreview() {
        launch { await self.localContrastPreview() }
    }

    public func startDenoisePreview() {
        launch { await self.denoisePreview() }
    }

    public func startSharpenPreview() {
        launch { await self.sharpenPreview() }
    }

    public func startReduceStarsPreview() {
        launch { await self.reduceStarsPreview() }
    }

    public func startReduceComaPreview() {
        launch { await self.reduceComaPreview() }
    }

    public func startDetectStars(sigmaThreshold: Double, minPeak: Double, maxStars: Int = 50_000) {
        launch { await self.detectStars(sigmaThreshold: sigmaThreshold, minPeak: minPeak, maxStars: maxStars) }
    }

    public func startCreateStarMask(
        radius: Int,
        largeRadius: Int,
        layered: Bool,
        sigmaThreshold: Double,
        minPeak: Double
    ) {
        launch {
            await self.createStarMask(
                radius: radius,
                largeRadius: largeRadius,
                layered: layered,
                sigmaThreshold: sigmaThreshold,
                minPeak: minPeak
            )
        }
    }

    public func startDetectArtifactTrails() {
        launch { await self.detectArtifactTrails() }
    }

    public func startRemoveArtifactTrails(selectedIndices: [Int]? = nil, removeMeteors: Bool = false) {
        launch { await self.removeArtifactTrails(selectedIndices: selectedIndices, removeMeteors: removeMeteors) }
    }

    public func startCleanTimelapseArtifactSequence() {
        launch { await self.cleanTimelapseArtifactSequence() }
    }

    public func startExtractMeteorLayer() {
        launch { await self.extractMeteorLayer() }
    }

    public func startRestoreMeteorsFromSelectedAsset() {
        launch { await self.restoreMeteorsFromSelectedAsset() }
    }

    public func startBackgroundPreview(
        model: String,
        mode: String,
        strength: Double,
        preserveBrightness: Bool = true,
        protectBrightTargets: Bool = true
    ) {
        if pendingTool == .background { applyPendingAdjustment(); return }
        launch {
            await self.backgroundPreview(
                model: model,
                mode: mode,
                strength: strength,
                preserveBrightness: preserveBrightness,
                protectBrightTargets: protectBrightTargets
            )
        }
    }

    public func startDetectClouds() {
        launch { await self.detectClouds() }
    }

    public func startDetectCloudsTemporally() {
        launch { await self.detectCloudsTemporally() }
    }

    public var temporalCloudReferenceCount: Int {
        guard let input = selectedAsset?.originalURL else {
            return 0
        }
        return temporalCloudReferenceURLs(for: input).count
    }

    public func startRemoveClouds(selectedIndices: [Int]? = nil, strength: Double? = nil) {
        launch { await self.removeClouds(selectedIndices: selectedIndices, strength: strength ?? self.parameters.cloudRemovalStrength) }
    }

    public func startNormalizePreview(targetBackground: Double, targetScale: Double) {
        if pendingTool == .normalize { applyPendingAdjustment(); return }
        launch { await self.normalizePreview(targetBackground: targetBackground, targetScale: targetScale) }
    }

    public func startColorNeutralizePreview(strength: Double) {
        launch { await self.colorNeutralizePreview(strength: strength) }
    }

    public func startColorSaturatePreview(amount: Double) {
        launch { await self.colorSaturatePreview(amount: amount) }
    }

    public func startDeconvolvePreview(iterations: Int, radius: Int, sigma: Double) {
        launch { await self.deconvolvePreview(iterations: iterations, radius: radius, sigma: sigma) }
    }

    public func startRunDrizzle(scale: Int, pixfrac: Double = 1.0, alignment: AlignmentMethod) {
        launch { await self.runDrizzle(scale: scale, pixfrac: pixfrac, alignment: alignment) }
    }

    public func startExportCurrentImage(to output: URL) {
        let target = WorkspaceExportTarget(output: output, choice: pendingFITSExportChoice)
        pendingFITSExportChoice = nil
        startImageExport([target])
    }

    func startImageExport(_ targets: [WorkspaceExportTarget]) {
        guard validateExportVersion(), scene.available else { return }
        guard editGraphNeedsReplay == false else {
            errorMessage = localized(.editGraphNeedsReplay)
            return
        }
        guard hasAmbiguousEditGraphProvenance == false else {
            errorMessage = localized(.editGraphAmbiguousProvenance)
            return
        }
        launch(preservingPreview: true) {
            defer { self.endExportChoice() }
            await self.exportImages(targets)
        }
    }

    public func startExportProductManifestToDesktop() {
        launch { await self.exportProductManifest(to: self.defaultProductManifestURL()) }
    }

    public func startPreviewLayerStack() {
        launch { await self.previewLayerStack() }
    }

    public func startRunConsoleCommand(_ text: String) {
        launch { await self.runConsoleCommand(text) }
    }

    public func startRegister(reference: PhotonStackAsset, moving: PhotonStackAsset, alignment: AlignmentMethod) {
        launch { await self.register(reference: reference, moving: moving, alignment: alignment) }
    }

    public func startRegisterBatch(reference: PhotonStackAsset, alignment: AlignmentMethod) {
        launch { await self.registerBatch(reference: reference, alignment: alignment) }
    }

    public func isBatchRegistrationFrameSelected(_ asset: PhotonStackAsset) -> Bool {
        batchRegistrationSelection.contains(asset.id)
    }

    public func setBatchRegistrationFrame(_ asset: PhotonStackAsset, isSelected: Bool) {
        guard canModifyProcessingConfiguration,
              batchRegistrationCandidateIDs.contains(asset.id)
        else {
            return
        }
        if isSelected {
            batchRegistrationSelection.insert(asset.id)
        } else {
            batchRegistrationSelection.remove(asset.id)
        }
    }

    public func selectAllBatchRegistrationFrames() {
        guard canModifyProcessingConfiguration else {
            return
        }
        batchRegistrationSelection = batchRegistrationCandidateIDs
    }

    public func clearBatchRegistrationFrames() {
        guard canModifyProcessingConfiguration else {
            return
        }
        batchRegistrationSelection.removeAll()
    }

    public func selectOnlyBatchRegistrationFrame(_ asset: PhotonStackAsset) {
        guard canModifyProcessingConfiguration,
              batchRegistrationCandidateIDs.contains(asset.id)
        else {
            return
        }
        batchRegistrationSelection = [asset.id]
    }

    public func batchRegistrationSelectedMovingCount(reference: PhotonStackAsset?) -> Int {
        selectedBatchRegistrationMovingFrames(reference: reference).count
    }

    public func startRefreshHistogram() {
        launch { await self.refreshHistogram() }
    }

    public func startApplyCurve() {
        guard canModifyProcessingConfiguration, !editGraphNeedsReplay else { return }
        if pendingTool == .curve { applyPendingAdjustment(); return }
        cancelCurvePreviewTask()
        let inputOverride = currentInputURL == curvePreviewBaseInputURL ? curvePreviewBaseInputURL : nil
        let referenceHistogramOverride = curvePreviewReferenceHistogram
        curvePreviewBaseInputURL = nil
        curvePreviewReferenceHistogram = nil
        launch { await self.applyCurvePreview(inputOverride: inputOverride, referenceHistogramOverride: referenceHistogramOverride) }
    }

    public func startCurvePreview() {
        scheduleCurvePreview(points: parameters.curveEditorPoints)
    }

    public func scheduleCurvePreview(points: [CurveEditorPoint]) {
        guard canProcessCurrentInput, !editGraphNeedsReplay,
              activeTask == nil,
              batchTask == nil,
              isBatchRunning == false,
              activeProgressJobID == nil
        else {
            return
        }
        if curvePreviewBaseInputURL != currentInputURL { cancelCurvePreview() }
        guard let input = validatedDisplayInputURL() else {
            return
        }
        guard stageAdjustment(.curve(points, parameters.curveChannel), source: input) else { return }
        if curvePreviewBaseInputURL == nil {
            curvePreviewBaseInputURL = input
            curvePreviewReferenceHistogram = curveReferenceHistogram ?? histogram
        }

        pendingCurvePreviewPoints = points
        guard curvePreviewTask == nil else {
            return
        }
        let loopID = UUID()
        curvePreviewLoopID = loopID
        curvePreviewTask = Task { @MainActor in
            defer {
                if self.curvePreviewLoopID == loopID {
                    self.curvePreviewLoopID = nil
                    self.curvePreviewTask = nil
                }
            }
            await self.runInteractiveCurvePreviewLoop(input: input)
        }
    }

    private func runInteractiveCurvePreviewLoop(input: URL) async {
        let clock = ContinuousClock()
        var nextFrame = clock.now
        while !Task.isCancelled, pendingCurvePreviewPoints != nil {
            do {
                try await clock.sleep(until: nextFrame)
                nextFrame = clock.now.advanced(by: .milliseconds(32))
                try Task.checkCancellation()
                guard let normalizedPoints = pendingCurvePreviewPoints else {
                    return
                }
                pendingCurvePreviewPoints = nil

                let startedAt = Date()
                let rawOptions = parameters.rawProcessingOptions
                let channel = parameters.curveChannel
                let interactiveWidth = interactiveCurvePreviewWidth(for: parameters.previewWidth)
                let pointPairs = normalizedPoints.map { ($0.input, $0.output) }
                let image = try await EngineCurvePreview.interactiveImage(using: processingService, input: input,
                    width: interactiveWidth, rawOptions: rawOptions, points: pointPairs, channel: channel)
                var fallbackFile: URL?
                defer {
                    if let fallbackFile, interactiveCurveURL != fallbackFile { try? FileManager.default.removeItem(at: fallbackFile) }
                }
                if image == nil {
                    try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
                    let output = previewDirectory.appendingPathComponent("curves-interactive-\(UUID().uuidString).png")
                    fallbackFile = output
                    _ = try await processingService.makeCurvePreview(input: input, output: output, width: interactiveWidth,
                        rawOptions: rawOptions, points: pointPairs, channel: channel)
                }
                try Task.checkCancellation()
                guard channel == parameters.curveChannel,
                      curvePreviewBaseInputURL.map({ Self.urlsReferenceSameFile($0, input) }) == true
                else {
                    continue
                }
                logCurveTelemetry(
                    event: "interactive-preview-complete",
                    startedAt: startedAt,
                    source: image == nil ? "processing-service" : "engine-bridge",
                    width: interactiveWidth,
                    points: normalizedPoints.count
                )
                guard currentInputURL == input, validatePendingAdjustment() else { return }
                let previous = interactiveCurveURL
                interactiveCurve.frame = .init(input: input, image: image, file: fallbackFile)
                if let previous { try? FileManager.default.removeItem(at: previous) }
                if commandOutput != "Curve preview" { commandOutput = "Curve preview" }
                if errorMessage != nil { errorMessage = nil }
            } catch is CancellationError {
                return
            } catch {
                guard Task.isCancelled == false else {
                    return
                }
                errorMessage = processingErrorMessage(error)
            }
        }
    }

    @discardableResult
    public func cancelCurvePreview(restoreBasePreview: Bool = false) -> Bool {
        if liveTone.active {
            liveTone.cancel(self)
            return true
        }
        let baseInput = curvePreviewBaseInputURL
        guard baseInput != nil || curvePreviewTask != nil else { return false }
        clearPendingValues(for: .curve)
        cancelCurvePreviewTask()
        curvePreviewBaseInputURL = nil
        curvePreviewReferenceHistogram = nil
        Task { await EngineCurvePreview.clearCachedSourceAsync() }
        return baseInput != nil
    }

    /// The inspector's reset only edits control points. Explicit history
    /// navigation remains the way to remove previously applied curves.
    func resetCurveControlPoints() {
        guard canModifyWorkspaceProducts else { return }
        if pendingTool == .curve { cancelCurvePreview() }
        parameters.resetCurve()
    }

    public func resetCurveEditor() {
        guard canModifyWorkspaceProducts else {
            return
        }
        let restoredInteractivePreview = cancelCurvePreview(restoreBasePreview: true)
        parameters.resetCurve()
        if !restoredInteractivePreview, restoreConsecutiveAppliedCurves(command: "Curve reset") {
            return
        }
        commandOutput = "Curve reset"
        errorMessage = nil
    }

    /// Restores the state before a run of curve operations produced by the old
    /// drag-to-apply behavior. Each history state must be the exact graph prefix
    /// of the current state so unrelated edits are never unwound.
    private func restoreConsecutiveAppliedCurves(command: String) -> Bool {
        var restored = false
        while project.editGraph.operations.last?.kind == .curves,
              let previous = history.previews.last,
              isSingleCurveHistoryTransition(from: previous.editGraph, to: project.editGraph) {
            guard restorePreviousPreviewState(command: command) else {
                break
            }
            restored = true
        }
        return restored
    }

    private func isSingleCurveHistoryTransition(from previous: EditGraph, to current: EditGraph) -> Bool {
        guard current.operations.count == previous.operations.count + 1,
              current.operations.last?.kind == .curves
        else {
            return false
        }
        return zip(previous.operations, current.operations).allSatisfy { prior, latest in
            prior.id == latest.id
        }
    }

    public func startReplayEditGraph() {
        launch { await self.replayEditGraph() }
    }

    public func startRunMosaic() {
        launch { await self.runMosaic() }
    }

    public func startRunMosaicPreview() {
        launch { await self.runMosaicPreview() }
    }

    public func loadUserSettings() async {
        do {
            let baseline = hasLoadedUserSettings
                ? currentUserSettingsSnapshot()
                : initialUserSettingsSnapshot ?? currentUserSettingsSnapshot()
            // A choice that returns to the initial value is still an explicit
            // change. Preserve it while the first settings load is in flight.
            let appearanceRevisionAtLoad = hasLoadedUserSettings ? appearanceRevision : 0
            let canvasBackgroundRevisionAtLoad = hasLoadedUserSettings ? canvasBackgroundRevision : 0
            let settings = try await settingsRepository.load()
            let current = currentUserSettingsSnapshot()

            if current.recentProjects == baseline.recentProjects {
                recentProjects = settings.recentProjects
            } else {
                recentProjects = AppSettings(
                    recentProjects: current.recentProjects + settings.recentProjects
                ).recentProjects
            }
            customCurvePresets = current.customCurvePresets == baseline.customCurvePresets
                ? settings.customCurvePresets
                : current.customCurvePresets
            autosaveEnabled = current.autosaveEnabled == baseline.autosaveEnabled
                ? settings.autosaveEnabled
                : current.autosaveEnabled
            promptToSaveOnExit = current.promptToSaveOnExit == baseline.promptToSaveOnExit
                ? settings.promptToSaveOnExit
                : current.promptToSaveOnExit
            appearance = appearanceRevision == appearanceRevisionAtLoad ? settings.appearance : current.appearance
            canvasBackground = canvasBackgroundRevision == canvasBackgroundRevisionAtLoad
                ? settings.canvasBackground : current.canvasBackground
            selectedTemplate = current.selectedTemplate == baseline.selectedTemplate
                ? settings.selectedTemplate
                : current.selectedTemplate
            analysisWorkerCount = current.analysisWorkerCount == baseline.analysisWorkerCount
                ? settings.analysisWorkerCount
                : current.analysisWorkerCount
            stackWorkerCount = current.stackWorkerCount == baseline.stackWorkerCount
                ? settings.stackWorkerCount
                : current.stackWorkerCount
            computeBackend = current.computeBackend == baseline.computeBackend
                ? settings.computeBackend
                : current.computeBackend

            var mergedExportOptions = settings.exportOptions
            if current.exportOptions.bitDepth != baseline.exportOptions.bitDepth {
                mergedExportOptions.bitDepth = current.exportOptions.bitDepth
            }
            if current.exportOptions.colorSpace != baseline.exportOptions.colorSpace {
                mergedExportOptions.colorSpace = current.exportOptions.colorSpace
            }
            if current.exportOptions.fitsValueMode != baseline.exportOptions.fitsValueMode {
                mergedExportOptions.fitsValueMode = current.exportOptions.fitsValueMode
            }
            if current.exportOptions.jpegQuality != baseline.exportOptions.jpegQuality {
                mergedExportOptions.jpegQuality = current.exportOptions.jpegQuality
            }
            exportOptions = mergedExportOptions

            if current.language != baseline.language {
                language = current.language ?? language
            } else if let savedLanguage = settings.language {
                language = savedLanguage
            }

            hasLoadedUserSettings = true
            let mergedSettings = currentUserSettingsSnapshot()
            initialUserSettingsSnapshot = mergedSettings
            scheduleUserSettingsPersistence(mergedSettings)
        } catch {
            errorMessage = processingErrorMessage(error)
        }
    }

    public func setAppearance(_ appearance: PhotonStackAppearance) {
        guard self.appearance != appearance else { return }
        appearanceRevision += 1
        self.appearance = appearance
        persistUserSettings()
    }

    public func setCanvasBackground(_ background: PhotonStackCanvasBackground) {
        guard canvasBackground != background else { return }
        canvasBackgroundRevision += 1
        canvasBackground = background
        persistUserSettings()
    }

    public func setPromptToSaveOnExit(_ enabled: Bool) {
        guard promptToSaveOnExit != enabled else { return }
        promptToSaveOnExit = enabled
        persistUserSettings()
    }

    public func persistUserSettings() {
        scheduleUserSettingsPersistence(currentUserSettingsSnapshot())
    }

    func waitForPendingUserSettingsPersistence() async {
        while hasPendingUserSettingsPersistence, let task = settingsPersistenceTask {
            await task.value
        }
    }

    private func currentUserSettingsSnapshot() -> AppSettings {
        AppSettings(
            recentProjects: recentProjects,
            autosaveEnabled: autosaveEnabled,
            promptToSaveOnExit: promptToSaveOnExit,
            appearance: appearance,
            canvasBackground: canvasBackground,
            selectedTemplate: selectedTemplate,
            language: language,
            analysisWorkerCount: analysisWorkerCount,
            stackWorkerCount: stackWorkerCount,
            computeBackend: computeBackend,
            customCurvePresets: customCurvePresets,
            exportOptions: exportOptions
        )
    }

    private func scheduleUserSettingsPersistence(_ settings: AppSettings) {
        settingsPersistenceGeneration += 1
        let generation = settingsPersistenceGeneration
        let previousTask = settingsPersistenceTask
        let repository = settingsRepository
        hasPendingUserSettingsPersistence = true
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            let persistenceError: (any Error)?
            do {
                try await repository.save(settings)
                persistenceError = nil
            } catch {
                persistenceError = error
            }
            guard let self, self.settingsPersistenceGeneration == generation else {
                return
            }
            if let persistenceError {
                let message = "\(self.localized(.settingsSaveFailed)): \(persistenceError.localizedDescription)"
                self.settingsPersistenceErrorMessage = message
                self.errorMessage = message
            } else {
                if self.errorMessage == self.settingsPersistenceErrorMessage {
                    self.errorMessage = nil
                }
                self.settingsPersistenceErrorMessage = nil
            }
            self.hasPendingUserSettingsPersistence = false
        }
        settingsPersistenceTask = task
        PhotonStackApplicationActivity.trackSettingsPersistence(task)
    }

    public func setAutosaveEnabled(_ isEnabled: Bool) {
        autosaveEnabled = isEnabled
        persistUserSettings()
        if isEnabled {
            scheduleAutosaveIfNeeded()
        } else {
            autosaveDelay?.cancel()
            autosaveDelay = nil
        }
    }

    public func setAnalysisWorkerCount(_ count: Int) {
        let count = AppSettings.normalizedAnalysisWorkerCount(count)
        guard analysisWorkerCount != count else { return }
        analysisWorkerCount = count
        persistUserSettings()
    }

    public func setStackWorkerCount(_ count: Int) {
        let count = AppSettings.normalizedStackWorkerCount(count)
        guard stackWorkerCount != count else { return }
        stackWorkerCount = count
        persistUserSettings()
    }

    public func setGPUAccelerationEnabled(_ isEnabled: Bool) {
        setComputeBackend(isEnabled ? .metal : .cpu)
    }

    public func setComputeBackend(_ backend: DeepSkyComputeBackend) {
        guard computeBackend != backend else { return }
        computeBackend = backend
        persistUserSettings()
    }

    public func setExportBitDepth(_ bitDepth: ExportBitDepth) {
        guard canModifyProcessingConfiguration else {
            return
        }
        exportOptions.bitDepth = bitDepth
        persistUserSettings()
    }

    public func setExportColorSpace(_ colorSpace: ExportColorSpace) {
        guard canModifyProcessingConfiguration else {
            return
        }
        exportOptions.colorSpace = colorSpace
        persistUserSettings()
    }

    public func setFITSValueMode(_ mode: FITSValueMode) {
        guard canModifyProcessingConfiguration else {
            return
        }
        exportOptions.fitsValueMode = mode
        persistUserSettings()
    }

    public func setExportJPEGQuality(_ quality: Double) {
        guard canModifyProcessingConfiguration else {
            return
        }
        exportOptions.jpegQuality = ProcessingLimits.normalizedFinite(
            quality,
            in: 0...1,
            fallback: exportOptions.jpegQuality
        )
        persistUserSettings()
    }

    func requestBlankWorkspace() {
        guard !hasActiveProcessing else { return }
        if hasUnsavedChanges || hasWorkspaceDrafts {
            pendingProjectTransition = .blankWorkspace
        } else {
            startBlankWorkspace()
        }
    }

    private func startBlankWorkspace() {
        createProject(template: .deepSky)
        // A pristine welcome screen has nothing to save.
        hasUnsavedChanges = false
    }

    func forgetRecentProject(_ directory: URL) {
        recentProjects.removeAll { Self.urlsReferenceSameFile($0.directory, directory) }
        persistUserSettings()
    }

    func trashProject(_ item: RecentProject) {
        guard !hasActiveProcessing, scene.available else { return }
        let current = currentProjectDirectory.map { Self.urlsReferenceSameFile($0, item.directory) } == true
        let owner = current ? project.id : nil
        let protectedAssets = project.assets
        if current {
            cancelMetadataRefresh()
            autosaveDelay?.cancel()
            autosaveDelay = nil
        }
        var removed = false
        scene.launch({
            await self.autosaveTask?.value
            do {
                try Task.checkCancellation()
                try await self.projectRepository.moveProjectToTrash(
                    at: item.directory, expectedID: owner, protecting: protectedAssets)
                removed = true
                self.forgetRecentProject(item.directory)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }, onIdle: {
            if current {
                if removed { self.startBlankWorkspace() }
                else { self.scheduleAutosaveIfNeeded() }
            }
            self.importPendingAssetsIfPossible()
        })
    }

    public func createProjectFromSelectedTemplate() {
        _ = requestCreateProject(template: selectedTemplate)
    }

    @discardableResult
    public func requestCreateProject(
        template: ProjectTemplate,
        name: String? = nil,
        importAfterCreate: Bool = false,
        reuseCurrentAssets: Bool = false
    ) -> Bool {
        guard hasActiveProcessing == false else {
            return false
        }
        guard hasUnsavedChanges || hasWorkspaceDrafts else {
            createProject(template: template, name: name, reuseCurrentAssets: reuseCurrentAssets)
            return true
        }
        pendingProjectTransition = reuseCurrentAssets
            ? .createUsingCurrentAssets(template: template, name: name)
            : .create(template: template, name: name, importAfterCreate: importAfterCreate)
        return false
    }

    public func requestOpenProject(from directory: URL) {
        guard hasActiveProcessing == false else {
            return
        }
        guard hasUnsavedChanges || hasWorkspaceDrafts else {
            startLoadProject(from: directory)
            return
        }
        pendingProjectTransition = .open(directory: directory)
    }

    @discardableResult
    public func requestApplicationTermination() -> Bool {
        if hasActiveProcessing {
            pendingProcessingInterruption = .terminateApplication
            return false
        }
        guard (promptToSaveOnExit && hasUnsavedChanges) || hasWorkspaceDrafts else {
            return true
        }
        pendingProjectTransition = .terminateApplication
        return false
    }

    @discardableResult
    public func requestWindowClose() -> Bool {
        if hasActiveProcessing {
            pendingProcessingInterruption = .closeWindow
            return false
        }
        guard (promptToSaveOnExit && hasUnsavedChanges) || hasWorkspaceDrafts else {
            return true
        }
        pendingProjectTransition = .closeWindow
        return false
    }

    public func cancelPendingProcessingInterruption() {
        pendingProcessingInterruption = nil
    }

    @discardableResult
    public func confirmPendingProcessingInterruption(
        _ interruption: PendingProcessingInterruption
    ) -> PendingProjectTransition? {
        guard pendingProcessingInterruption == interruption else {
            return nil
        }
        pendingProcessingInterruption = nil
        interruptActiveTaskIfNeeded()
        let transition: PendingProjectTransition = switch interruption {
        case .closeWindow:
            .closeWindow
        case .terminateApplication:
            .terminateApplication
        }
        guard (promptToSaveOnExit && hasUnsavedChanges) || hasWorkspaceDrafts else {
            return transition
        }
        pendingProjectTransition = transition
        return nil
    }

    public func cancelPendingProjectTransition() {
        pendingProjectTransition = nil
        importPendingAssetsIfPossible()
    }

    @discardableResult
    public func discardChangesAndPerformPendingProjectTransition() -> PendingProjectTransition? {
        guard hasActiveProcessing == false, let transition = pendingProjectTransition else {
            return nil
        }
        pendingProjectTransition = nil
        performPendingProjectTransitionWithoutSaving(transition)
        return transition
    }

    @discardableResult
    public func saveChangesAndPerformPendingProjectTransition(
        to directory: URL
    ) async -> PendingProjectTransition? {
        guard let transition = beginSavingPendingProjectTransition() else {
            return nil
        }
        return await saveChangesAndPerformProjectTransition(transition, to: directory)
    }

    public func beginSavingPendingProjectTransition() -> PendingProjectTransition? {
        guard hasActiveProcessing == false, let transition = pendingProjectTransition else {
            return nil
        }
        pendingProjectTransition = nil
        return transition
    }

    @discardableResult
    public func saveChangesAndPerformProjectTransition(
        _ transition: PendingProjectTransition,
        to directory: URL
    ) async -> PendingProjectTransition? {
        guard hasActiveProcessing == false else {
            return nil
        }
        await saveProject(to: directory)
        guard hasUnsavedChanges == false else {
            return nil
        }
        switch transition {
        case .blankWorkspace:
            startBlankWorkspace()
        case let .create(template, name, _):
            createProject(template: template, name: name)
        case let .createUsingCurrentAssets(template, name):
            createProject(template: template, name: name, reuseCurrentAssets: true)
        case let .open(directory):
            await loadProject(from: directory)
        case .closeWindow:
            break
        case .terminateApplication:
            break
        }
        return transition
    }

    private func performPendingProjectTransitionWithoutSaving(_ transition: PendingProjectTransition) {
        autosaveDelay?.cancel()
        autosaveDelay = nil
        switch transition {
        case .blankWorkspace:
            startBlankWorkspace()
        case let .create(template, name, _):
            createProject(template: template, name: name)
        case let .createUsingCurrentAssets(template, name):
            createProject(template: template, name: name, reuseCurrentAssets: true)
        case let .open(directory):
            startLoadProject(from: directory)
        case .closeWindow:
            break
        case .terminateApplication:
            break
        }
    }

    public func createProject(
        template: ProjectTemplate,
        name: String? = nil,
        reuseCurrentAssets: Bool = false
    ) {
        guard hasActiveProcessing == false else {
            return
        }
        cancelMetadataRefresh()
        clearPendingAssetImports()
        // A new workspace may reference the same originals, but never inherits
        // asset identity, result provenance or a saved destination from its source.
        flushScheduledAutosave()
        let initialAssets = reuseCurrentAssets ? project.assets.map { asset in
            PhotonStackAsset(originalURL: asset.originalURL, kind: asset.kind,
                role: asset.role, metadata: asset.metadata)
        } : []
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        clearProjectTransientState()
        project = template.makeProject(name: trimmedName?.isEmpty == false ? trimmedName : nil)
        project.assets = initialAssets
        parameters = ProcessingParameters()
        if usesManagedPreviewDirectory {
            previewDirectory = Self.managedPreviewDirectory(for: project.id)
        }
        selectedTemplate = template
        selectedAssetID = initialAssets.first?.id
        activeLayerID = nil
        currentProjectDirectory = nil
        previewURL = initialAssets.first?.originalURL
        previewOperationID = nil
        editGraphNeedsReplay = false
        canvasMode = .sourcePreview
        jobs.removeAll()
        batchQueue.removeAll()
        isBatchPaused = false
        project.replaceBatchQueue([])
        resetBatchRegistrationSelection(selectAll: true)
        commandOutput = ""
        clearPreviewHistory()
        clearEditGraphHistory()
        projectChangeGeneration += 1
        hasUnsavedChanges = true
        persistUserSettings()
    }

    public func openRecentProject(_ recentProject: RecentProject) {
        requestOpenProject(from: recentProject.directory)
    }

    public func saveCurrentCurvePreset() {
        let preset = CustomCurvePreset(
            name: nextCustomCurvePresetName(),
            parameters: CurvePresetParameters(parameters: parameters)
        )
        customCurvePresets.insert(preset, at: 0)
        persistUserSettings()
    }

    public func renameCustomCurvePreset(_ presetID: CustomCurvePreset.ID, name: String) {
        guard let index = customCurvePresets.firstIndex(where: { $0.id == presetID }) else {
            return
        }

        let uniqueName = uniqueCustomCurvePresetName(preferred: name, excluding: presetID)
        customCurvePresets[index].name = uniqueName
        persistUserSettings()
    }

    public func applyCustomCurvePreset(_ preset: CustomCurvePreset) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.curveBlackPoint = preset.parameters.black
        parameters.curveMidInput = preset.parameters.midInput
        parameters.curveMidOutput = preset.parameters.midOutput
        parameters.curveWhitePoint = preset.parameters.white
    }

    public func deleteCustomCurvePreset(_ presetID: CustomCurvePreset.ID) {
        customCurvePresets.removeAll { $0.id == presetID }
        persistUserSettings()
    }

    public func importCustomCurvePresets(from url: URL) {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let fileSize = (attributes[.size] as? NSNumber)?.uint64Value,
               fileSize > Self.maximumCurvePresetImportBytes {
                errorMessage = localized(.curvePresetImportTooLarge)
                return
            }
            let data = try Data(contentsOf: url)
            guard UInt64(data.count) <= Self.maximumCurvePresetImportBytes else {
                errorMessage = localized(.curvePresetImportTooLarge)
                return
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let library = try decoder.decode(CustomCurvePresetLibrary.self, from: data)
            guard library.presets.count <= Self.maximumImportedCurvePresetCount else {
                errorMessage = localized(.curvePresetImportTooMany)
                return
            }
            var existingNames = Set(customCurvePresets.map(\.name))
            let importedPresets = library.presets.map { preset in
                let name = uniqueCustomCurvePresetName(preferred: preset.name, existingNames: existingNames)
                existingNames.insert(name)
                return CustomCurvePreset(
                    id: UUID(),
                    name: name,
                    parameters: preset.parameters,
                    createdAt: Date()
                )
            }
            customCurvePresets.insert(contentsOf: importedPresets, at: 0)
            persistUserSettings()
            errorMessage = nil
            commandOutput = "Imported \(importedPresets.count) curve preset(s)."
        } catch {
            errorMessage = processingErrorMessage(error)
        }
    }

    public func exportCustomCurvePresets(to url: URL) {
        do {
            try validateExportDestination(url)
            let library = CustomCurvePresetLibrary(presets: customCurvePresets)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(library)
            try data.write(to: url, options: .atomic)
            commandOutput = "Exported \(customCurvePresets.count) curve preset(s)."
        } catch {
            errorMessage = processingErrorMessage(error)
        }
    }

    public func setRawWhiteBalanceMode(_ mode: RawWhiteBalanceMode) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.whiteBalanceMode = mode
        scheduleRawPreviewUpdate()
    }

    public func setRawManualWhiteBalanceTemperature(_ temperature: Double) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.manualWhiteBalanceTemperature = ProcessingLimits.normalizedFinite(
            temperature,
            in: 2000...50000,
            fallback: parameters.rawProcessingOptions.manualWhiteBalanceTemperature
        )
        scheduleRawPreviewUpdate()
    }

    public func setRawManualWhiteBalanceTint(_ tint: Double) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.manualWhiteBalanceTint = ProcessingLimits.normalizedFinite(
            tint,
            in: -150...150,
            fallback: parameters.rawProcessingOptions.manualWhiteBalanceTint
        )
        scheduleRawPreviewUpdate()
    }

    public func setRawExposureBias(_ bias: Double) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.exposureBias = ProcessingLimits.normalizedFinite(
            bias,
            in: -2...2,
            fallback: parameters.rawProcessingOptions.exposureBias
        )
        scheduleRawPreviewUpdate()
    }

    public func setRawBlackLevelMode(_ mode: RawBlackLevelMode) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.blackLevelMode = mode
        scheduleRawPreviewUpdate()
    }

    public func setRawManualBlackLevel(_ level: Double) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.manualBlackLevel = ProcessingLimits.normalizedFinite(
            level,
            in: 0...1,
            fallback: parameters.rawProcessingOptions.manualBlackLevel
        )
        scheduleRawPreviewUpdate()
    }

    public func setRawDemosaicQuality(_ quality: RawDemosaicQuality) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.demosaicQuality = quality
        scheduleRawPreviewUpdate()
    }

    public func setRawLinearOutput(_ enabled: Bool) {
        guard canModifyProcessingConfiguration else {
            return
        }
        parameters.rawProcessingOptions.linearOutput = enabled
        scheduleRawPreviewUpdate()
    }

    public func cancelCurrentTask() {
        scene.cancel()
        cancelRawPreviewUpdate()
        commandOutput = localized(.cancelledTask)
    }

    private func interruptActiveTaskIfNeeded() {
        guard activeTask != nil || batchTask != nil || rawPreviewTask != nil ||
                isProcessing || isBatchRunning || isRawPreviewUpdating
        else {
            return
        }

        if isBatchRunning || batchTask != nil { markRunningBatchItemsCancelled() }
        scene.interrupt()
        cancelRawPreviewUpdate()
        activeBatchItemIDs.removeAll()
        batchProgressJobItems.removeAll()
        batchItemProgress.removeAll()
        commandOutput = localized(.cancelledTask)
    }

    public func inspectSelectedAsset() async {
        guard let selectedAsset else {
            return
        }
        guard rejectMissingAsset(in: [selectedAsset]) == false else {
            return
        }

        await runProcessingJob(title: "Inspect \(selectedAsset.displayName)", kind: .inspect) {
            let result = try await self.processingService.inspect(selectedAsset)
            try Task.checkCancellation()
            let metadata = try WorkspaceReportDecoder.parseInspectMetadata(result)
            self.project.updateMetadata(for: selectedAsset.id, metadata: metadata)
            self.triggerAutosave()
            return result
        }
    }

    func clearProjectTransientState() {
        discardPendingAdjustment()
        adjustments.parked.removeAll()
        currentResultBookmark = nil
        lastPerformance = nil
        // Interactive previews do not count as foreground processing. Invalidate
        // their tasks and base inputs before replacing either project or cache root.
        cancelCurvePreview(restoreBasePreview: false)
        cancelHistogramRefresh()
        rawDecodeStatus = nil
        pendingAssetRemovalIDs.removeAll()
        pendingArtifactRemovalID = nil
        pendingProjectDeletion = nil
        pendingPreviewCacheCleanupPlan = nil
        pendingProcessingInterruption = nil
        pendingProjectTransition = nil
        histogram = nil
        curveReferenceHistogram = nil
        mosaicQualityReport = nil
        mosaicQualityReportSourceURL = nil
        registrationReport = nil
        artifactTrailReport = nil
        replaceMarkedPreview(nil)
        cloudRegionReport = nil
        detectedStarCount = nil
        errorMessage = nil
    }

    public func buildPreview() async {
        guard let selectedAsset else {
            return
        }
        guard rejectMissingAsset(in: [selectedAsset]) == false else {
            return
        }

        let operationParameters = ["width": String(parameters.previewWidth)]
            .merging(rawDecodeParameters(), uniquingKeysWith: { _, new in new })
        let output = makeCachedPreviewOutput(prefix: "preview", input: selectedAsset.originalURL, parameters: operationParameters)
        await runProcessingJob(title: "Build Preview", kind: .preview, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "preview") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.preview, parameters: operationParameters, outputURL: output)
                return cached
            }
            let result = try await self.processingService.makePreview(
                input: selectedAsset.originalURL,
                output: output,
                width: self.parameters.previewWidth,
                rawOptions: self.parameters.rawProcessingOptions
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.preview, parameters: operationParameters, outputURL: output)
            return result
        }
    }

    func prepareRawForFinishing() {
        guard canModifyWorkspaceProducts, currentInputURL == selectedAsset?.originalURL else { return }
        scheduleRawPreviewUpdate()
    }

    private func scheduleRawPreviewUpdate() {
        guard let selectedAsset, selectedAsset.kind == .raw else {
            return
        }
        guard firstMissingAsset(in: [selectedAsset]) == nil else {
            return
        }
        let asset = selectedAsset
        let rawOptions = parameters.rawProcessingOptions
        upsertRawDecodeOperation(for: asset, options: rawOptions, outputURL: nil)
        guard activeTask == nil, batchTask == nil, isBatchRunning == false else {
            return
        }

        rawPreviewGeneration += 1
        let generation = rawPreviewGeneration
        let previewOptions = visualRawPreviewOptions(from: rawOptions)
        let width = min(max(parameters.previewWidth, 320), 1200)
        let operationParameters = rawDecodeParameters(from: rawOptions)
            .merging(["width": String(width)], uniquingKeysWith: { _, new in new })
        let output = makeCachedPreviewOutput(prefix: "raw-preview", input: asset.originalURL, parameters: operationParameters)

        rawPreviewTask?.cancel()
        isRawPreviewUpdating = true

        rawPreviewTask = Task { @MainActor in
            defer {
                if generation == self.rawPreviewGeneration {
                    self.isRawPreviewUpdating = false
                    self.rawPreviewTask = nil
                }
            }

            do {
                try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()

                try FileManager.default.createDirectory(at: self.previewDirectory, withIntermediateDirectories: true)
                let baseOptions = RawProcessingOptions(
                    whiteBalanceMode: .camera,
                    manualWhiteBalanceTemperature: rawOptions.manualWhiteBalanceTemperature,
                    manualWhiteBalanceTint: rawOptions.manualWhiteBalanceTint,
                    exposureBias: 0,
                    blackLevelMode: .camera,
                    manualBlackLevel: rawOptions.manualBlackLevel,
                    demosaicQuality: rawOptions.demosaicQuality,
                    linearOutput: false
                )
                let baseOutput = self.makeCachedPreviewOutput(
                    prefix: "raw-decode-base",
                    input: asset.originalURL,
                    parameters: [
                        "width": String(width),
                        "rawDemosaic": rawOptions.demosaicQuality.rawValue,
                    ],
                    includeEditGraph: false
                )
                var decodeStatus = self.cachedRawDecodeStatus(for: baseOutput)
                if self.cachedResultIfAvailable(output: output, command: "raw preview") == nil {
                    if self.cachedResultIfAvailable(output: baseOutput, command: "raw decode base") == nil {
                        let baseResult = try await self.processingService.makePreview(
                            input: asset.originalURL,
                            output: baseOutput,
                            width: width,
                            rawOptions: baseOptions
                        )
                        decodeStatus = try WorkspaceReportDecoder.parseRawDecodeStatus(baseResult)
                        self.recordValidatedCacheOutput(baseOutput, rawDecodeStatus: decodeStatus)
                    }
                    try Task.checkCancellation()
                    guard self.foregroundTaskRequested == false else {
                        return
                    }
                    _ = try await self.runValidatedCachedStep(output: output, command: "raw preview") {
                        try await self.processingService.adjustRawPreview(
                            input: baseOutput,
                            output: output,
                            rawOptions: previewOptions
                        )
                    }
                }
                try Task.checkCancellation()
                guard generation == self.rawPreviewGeneration,
                      self.project.assets.contains(where: {
                          $0.id == asset.id &&
                              Self.urlsReferenceSameFile($0.originalURL, asset.originalURL)
                      }),
                      self.selectedAsset?.id == asset.id
                else {
                    return
                }

                try await self.commitPreviewAfterHistogramRefresh(output, trackHistory: false)
                self.rawDecodeStatus = decodeStatus
                self.upsertRawDecodeOperation(for: asset, options: rawOptions, outputURL: output)
                self.commandOutput = self.localized(.rawAutoPreview)
            } catch is CancellationError {
                // A newer RAW parameter edit superseded this preview.
            } catch {
                guard generation == self.rawPreviewGeneration else {
                    return
                }
                self.errorMessage = self.processingErrorMessage(error)
            }
        }
    }

    func cancelRawPreviewUpdate() {
        rawPreviewGeneration += 1
        rawPreviewTask?.cancel()
        rawPreviewTask = nil
        isRawPreviewUpdating = false
        rawDecodeStatus = nil
    }

    private func visualRawPreviewOptions(from options: RawProcessingOptions) -> RawProcessingOptions {
        RawProcessingOptions(
            whiteBalanceMode: options.whiteBalanceMode,
            manualWhiteBalanceTemperature: options.manualWhiteBalanceTemperature,
            manualWhiteBalanceTint: options.manualWhiteBalanceTint,
            exposureBias: options.exposureBias,
            blackLevelMode: options.blackLevelMode,
            manualBlackLevel: options.manualBlackLevel,
            demosaicQuality: options.demosaicQuality,
            linearOutput: false
        )
    }

    public func startAstroDevelop(settings: AstroDevelopSettings) {
        if pendingTool == .develop { applyPendingAdjustment(); return }
        launch { await self.astroDevelopPreview(settings: settings) }
    }

    @Published public internal(set) var deepSkySchema: DeepSkySchema? {
        didSet { invalidateDeepSkyPresentation() }
    }
    var displayRecipe: String?
    var displayRecipePrepared = false
    var displaySettings: DeepSkySettings?
    var displayRecipeMatch: (current: String?, previous: String, value: DeepSkyRecipeMatch)?

    var deepSkyRecipeImportGeneration = 0

    /// Presentation reads never probe the filesystem; navigation validates it.
    public var currentResultURL: URL? {
        guard let result = currentResultBookmark else { return nil }
        if let owner = result.selectedAssetID, !project.assets.contains(where: { $0.id == owner }) { return nil }
        if let layer = result.activeLayerID, !project.layers.contains(where: { $0.id == layer }) { return nil }
        if let operationID = result.operationID {
            guard project.editGraph.operations.contains(where: { $0.id == operationID && $0.isEnabled }) else { return nil }
        } else {
            guard result.canvasMode == .layerComposite, project.layers.contains(where: { $0.kind != .mask }) else { return nil }
        }
        return result.previewURL
    }

    public var isShowingCurrentResult: Bool {
        guard let result = currentResultBookmark, currentResultURL != nil else { return false }
        return previewURL == result.previewURL && canvasMode == result.canvasMode
    }

    public func showCurrentResult() {
        guard canModifyProcessingConfiguration, let result = currentResultBookmark,
              currentResultURL != nil,
              !rejectUnavailableWorkspaceURL(result.previewURL, name: language == .simplifiedChinese ? "当前成片" : "Current result") else { return }
        history.beginBrowsing(from: currentPreviewHistoryState())
        cancelRawPreviewUpdate()
        cancelMetadataRefresh()
        if let asset = project.assets.first(where: { $0.id == result.selectedAssetID }) {
            selectedAssetID = asset.id
            restorePersistedRawOptions(for: asset)
        }
        activeLayerID = result.activeLayerID.flatMap { id in project.layers.contains(where: { $0.id == id }) ? id : nil }
        let needsReplay = result.needsReplay || result.graphFingerprint != currentResultGraphFingerprint()
        setPreview(result.previewURL, trackHistory: false, operationID: result.operationID, canvasMode: result.canvasMode)
        editGraphNeedsReplay = needsReplay
        rememberCurrentResult()
        errorMessage = nil
        synchronizeAdjustmentTarget()
        triggerAutosave()
    }

    private func currentResultGraphFingerprint() -> String {
        project.resultGraphFingerprint()
    }

    func rememberCurrentResult() {
        // While a new composite is rendering, the displayed pixels still
        // belong to the previous layer state. Keep that completed bookmark.
        guard layerPreviewTask == nil else { return }
        guard let previewURL else { return }
        guard !project.assets.contains(where: { $0.originalURL.standardizedFileURL == previewURL.standardizedFileURL }) else { return }
        let operation = previewOperationID.flatMap { id in project.editGraph.operations.first { $0.id == id } }
        let isEditedImage = operation.map {
            $0.isEnabled && isFullResolutionExportOperation($0) && ![.rawDecode, .stack, .mosaic].contains($0.kind)
        } == true
        let isComposite = canvasMode == .layerComposite && project.layers.contains { $0.kind != .mask }
        guard isEditedImage || isComposite else { return }
        let next = WorkspaceResultBookmark(previewURL: previewURL, operationID: previewOperationID,
            selectedAssetID: selectedAssetID, activeLayerID: activeLayerID, canvasMode: canvasMode,
            graphFingerprint: currentResultGraphFingerprint(), needsReplay: editGraphNeedsReplay)
        if currentResultBookmark != next { currentResultBookmark = next }
    }

    let layerPreviewWorker = LayerPreviewWorker()
    var layerPreviewTask: Task<Void, Never>?
    var layerPreviewGeneration = 0

    public func resetPreviewToOriginal() {
        guard canModifyWorkspaceProducts,
              let selectedAsset
        else {
            return
        }
        guard rejectMissingAsset(in: [selectedAsset]) == false else {
            return
        }
        let originalURL = selectedAsset.originalURL
        rememberCurrentResult()
        appendPreviewHistoryState()
        previewURL = originalURL
        previewOperationID = nil
        editGraphNeedsReplay = false
        for index in project.layers.indices {
            project.layers[index].isVisible = false
        }
        if let sourceIndex = project.layers.lastIndex(where: {
            $0.kind == .baseImage &&
                $0.inputURL.map { Self.urlsReferenceSameFile($0, originalURL) } == true &&
                $0.maskArtifactID == nil &&
                $0.blendMode == .normal &&
                $0.opacity >= 0.999
        }) {
            project.layers[sourceIndex].isVisible = true
            activeLayerID = project.layers[sourceIndex].id
        } else {
            activeLayerID = nil
        }
        canvasMode = activeLayerID == nil ? .sourcePreview : .layerComposite
        project.updatedAt = Date()
        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
        errorMessage = nil
        commandOutput = ""
        triggerAutosave()
    }

    func launch(preservingPreview: Bool = false, _ operation: @escaping @MainActor () async -> Void) {
        guard scene.available else { return }
        if !preservingPreview {
            if adjustments.current != nil { parkAdjustment() }
            else { cancelCurvePreview() }
        }
        rawPreviewGeneration += 1
        rawPreviewTask?.cancel()
        rawPreviewTask = nil
        isRawPreviewUpdating = false
        scene.launch(operation) { [weak self] in
            self?.importPendingAssetsIfPossible()
            self?.synchronizeAdjustmentTarget()
        }
    }

    func setPreview(
        _ url: URL,
        trackHistory: Bool = true,
        resetCurveReferenceHistogram: Bool = true,
        resetDetectedStarCount: Bool = true,
        operationID: EditOperation.ID? = nil,
        canvasMode: WorkspaceCanvasMode = .sourcePreview
    ) {
        layerPreviewGeneration += 1
        layerPreviewTask?.cancel()
        layerPreviewTask = nil
        if adjustments.current != nil { parkAdjustment() }
        else { cancelCurvePreview() }
        if trackHistory {
            appendPreviewHistoryState()
        }
        cancelHistogramRefresh()
        previewURL = url
        histogram = nil
        artifactTrailReport = nil
        cloudRegionReport = nil
        self.canvasMode = canvasMode
        previewOperationID = operationID ?? Self.uniqueEditOperationID(
            for: url,
            in: project.editGraph.operations
        )
        replaceMarkedPreview(nil)
        if resetDetectedStarCount {
            detectedStarCount = nil
        }
        if resetCurveReferenceHistogram {
            curveReferenceHistogram = nil
        }
        rememberCurrentResult()
    }

    func cancelHistogramRefresh() {
        histogramRefreshGeneration += 1
        histogramRefreshTask?.cancel()
        histogramRefreshTask = nil
    }

    private func cancelCurvePreviewTask() {
        pendingCurvePreviewPoints = nil
        if let interactiveCurveURL { try? FileManager.default.removeItem(at: interactiveCurveURL) }
        if interactiveCurve.frame != nil { interactiveCurve.frame = nil }
        curvePreviewLoopID = nil
        curvePreviewTask?.cancel()
        curvePreviewTask = nil
    }

    func commitPreviewAfterHistogramRefresh(
        _ url: URL,
        bins: Int = 64,
        trackHistory: Bool = true,
        resetCurveReferenceHistogram: Bool = true,
        resetDetectedStarCount: Bool = true,
        operationID: EditOperation.ID? = nil,
        canvasMode: WorkspaceCanvasMode = .sourcePreview
    ) async throws {
        let snapshot = try await bestEffortHistogram(for: url, bins: bins)
        try Task.checkCancellation()
        setPreview(
            url,
            trackHistory: trackHistory,
            resetCurveReferenceHistogram: resetCurveReferenceHistogram,
            resetDetectedStarCount: resetDetectedStarCount,
            operationID: operationID,
            canvasMode: canvasMode
        )
        histogram = snapshot
    }

    func commitPreviewWithDeferredHistogramRefresh(
        _ url: URL,
        bins: Int = 64,
        trackHistory: Bool = true,
        resetCurveReferenceHistogram: Bool = true,
        resetDetectedStarCount: Bool = true,
        operationID: EditOperation.ID? = nil,
        canvasMode: WorkspaceCanvasMode = .sourcePreview,
        delay: Duration = .milliseconds(300)
    ) {
        setPreview(
            url,
            trackHistory: trackHistory,
            resetCurveReferenceHistogram: resetCurveReferenceHistogram,
            resetDetectedStarCount: resetDetectedStarCount,
            operationID: operationID,
            canvasMode: canvasMode
        )

        let generation = histogramRefreshGeneration
        let previewIdentity = Self.workspaceFileIdentityPath(for: url)
        let startedAt = Date()
        logCurveTelemetry(
            event: "histogram-refresh-scheduled",
            startedAt: startedAt,
            source: "deferred",
            width: imagePixelWidth(at: url),
            points: parameters.curveEditorPoints.count,
            note: "delayMs=\(Int(delay.components.seconds * 1000) + Int(delay.components.attoseconds / 1_000_000_000_000_000)) bins=\(bins)"
        )
        histogramRefreshTask = Task { @MainActor in
            defer {
                if generation == self.histogramRefreshGeneration {
                    self.histogramRefreshTask = nil
                }
            }

            do {
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                let snapshot = try await self.bestEffortHistogram(for: url, bins: bins)
                try Task.checkCancellation()
                guard generation == self.histogramRefreshGeneration,
                      self.previewURL.map({ Self.workspaceFileIdentityPath(for: $0) }) == previewIdentity
                else {
                    return
                }
                self.histogram = snapshot
                self.logCurveTelemetry(
                    event: "histogram-refresh-complete",
                    startedAt: startedAt,
                    source: snapshot == nil ? "best-effort-miss" : "best-effort-hit",
                    width: self.imagePixelWidth(at: url),
                    points: self.parameters.curveEditorPoints.count,
                    note: "bins=\(bins)"
                )
            } catch is CancellationError {
                self.logCurveTelemetry(
                    event: "histogram-refresh-cancelled",
                    startedAt: startedAt,
                    source: "cancelled",
                    width: self.imagePixelWidth(at: url),
                    points: self.parameters.curveEditorPoints.count,
                    note: "bins=\(bins)"
                )
                // A newer preview superseded this histogram refresh.
            } catch {
                guard generation == self.histogramRefreshGeneration else {
                    return
                }
                self.logCurveTelemetry(
                    event: "histogram-refresh-failed",
                    startedAt: startedAt,
                    source: "failed",
                    width: self.imagePixelWidth(at: url),
                    points: self.parameters.curveEditorPoints.count,
                    note: error.localizedDescription
                )
            }
        }
    }

    func bestEffortHistogram(for input: URL, bins: Int = 64) async throws -> HistogramSnapshot? {
        do {
            let result = try await processingService.histogram(input: input, bins: bins)
            try Task.checkCancellation()
            return try WorkspaceReportDecoder.parseHistogram(result, expectedBins: bins)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    func clearPreviewHistory() {
        history.previews.removeAll()
        history.forward.removeAll()
        pendingLayerOpacityAdjustment = nil
        pendingLayerMaskAdjustment = nil
    }

    func appendPreviewHistoryState() {
        appendPreviewHistoryState(currentPreviewHistoryState())
    }

    func currentPreviewHistoryState() -> PreviewHistoryState {
        PreviewHistoryState(
            selectedAssetID: selectedAssetID,
            previewURL: previewURL ?? selectedAsset?.originalURL,
            previewOperationID: previewOperationID,
            editGraphNeedsReplay: editGraphNeedsReplay,
            canvasMode: canvasMode,
            activeLayerID: activeLayerID,
            layers: project.layers,
            editGraph: project.editGraph
        )
    }

    func appendPreviewHistoryState(_ state: PreviewHistoryState) {
        history.appendPreview(state)
    }

    @discardableResult
    func restorePreviousPreviewState(command: String, movingGraph: Bool = true, redo: Bool = false) -> Bool {
        let state = movingGraph ? history.movePreview(redo: redo, current: currentPreviewHistoryState())
                                : history.previews.popLast()
        guard let previous = state else { return false }

        pendingLayerOpacityAdjustment = nil
        pendingLayerMaskAdjustment = nil
        if let id = previous.selectedAssetID, selectedAssetID != id, let asset = asset(withID: id) {
            selectedAssetID = id
            restorePersistedRawOptions(for: asset)
        }
        project.layers = previous.layers
        project.editGraph = previous.editGraph
        canvasMode = previous.canvasMode
        let restoredPreviewURL = previous.previewURL.flatMap { inputFileExists($0) ? $0 : nil }
        previewOperationID = previous.previewOperationID.flatMap { operationID in
            project.editGraph.operations.contains(where: { $0.id == operationID }) ? operationID : nil
        }
        activeLayerID = previous.activeLayerID.flatMap { layerID in
            project.layers.first(where: {
                $0.id == layerID && isLayerInputAvailable($0)
            })?.id
        }
        previewURL = restoredPreviewURL
            ?? activeLayer?.inputURL.flatMap { inputFileExists($0) ? $0 : nil }
            ?? (selectedAsset?.originalURL).flatMap { inputFileExists($0) ? $0 : nil }
            ?? project.layers.last(where: isLayerInputAvailable)?.inputURL
        let historyPreviewIsMissing = previous.previewURL != nil && restoredPreviewURL == nil
        editGraphNeedsReplay = previous.editGraphNeedsReplay ||
            (historyPreviewIsMissing && previewOperationID != nil)
        project.updatedAt = Date()
        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
        rememberCurrentResult()
        errorMessage = historyPreviewIsMissing ? localized(.missingWorkspaceSourceError) : nil
        commandOutput = command
        synchronizeAdjustmentTarget()
        triggerAutosave()
        return true
    }

    func clearEditGraphHistory() {
        history.clearEdits()
    }

    func recordEditGraphUndoSnapshot(includePreview: Bool = false) {
        if includePreview { appendPreviewHistoryState() }
        history.record(currentEditGraphHistoryState())
    }

    func currentEditGraphHistoryState() -> EditGraphHistoryState {
        EditGraphHistoryState(
            editGraph: project.editGraph,
            previewOperationID: previewOperationID,
            layers: project.layers,
            activeLayerID: activeLayerID
        )
    }

    func restoreEditGraphHistoryState(_ state: EditGraphHistoryState) {
        pendingLayerOpacityAdjustment = nil
        pendingLayerMaskAdjustment = nil
        project.editGraph = state.editGraph
        project.layers = state.layers
        previewOperationID = state.previewOperationID.flatMap { operationID in
            state.editGraph.operations.contains(where: { $0.id == operationID }) ? operationID : nil
        }
        activeLayerID = state.activeLayerID.flatMap { layerID in
            state.layers.contains(where: { $0.id == layerID }) ? layerID : nil
        }
    }

    func recordOperation(
        _ kind: ProcessingOperationKind,
        parameters: [String: String] = [:],
        outputURL: URL?,
        promoteToLayer: Bool = false,
        sourceURL: URL? = nil,
        previewProxyURL: URL? = nil
    ) {
        var operationParameters = parameters
        if let outputURL {
            operationParameters["output"] = outputURL.path
        }
        if let previewProxyURL {
            operationParameters["previewOutput"] = previewProxyURL.path
        }
        if let sourceURL {
            operationParameters["input"] = sourceURL.path
        }
        let operation = EditOperation(kind: kind, parameters: operationParameters)
        recordEditGraphUndoSnapshot()
        if let placeholderIndex = project.editGraph.operations.firstIndex(where: {
            isTemplatePlaceholder($0, for: kind)
        }) {
            project.editGraph.operations.remove(at: placeholderIndex)
        }
        project.appendOperation(operation)
        if previewURL.map({ preview in
            outputURL.map { Self.urlsReferenceSameFile($0, preview) } == true ||
                previewProxyURL.map { Self.urlsReferenceSameFile($0, preview) } == true
        }) == true {
            previewOperationID = operation.id
            editGraphNeedsReplay = false
            // A newly generated base result supersedes edits of the previous
            // stack. Source navigation itself never clears this bookmark.
            if kind == .stack || kind == .mosaic { currentResultBookmark = nil }
        }
        if promoteToLayer {
            promoteOperationOutputToLayer(
                kind,
                operationID: operation.id,
                sourceURL: sourceURL,
                outputURL: outputURL
            )
        }
        rememberCurrentResult()
        triggerAutosave()
    }

    private func isTemplatePlaceholder(
        _ operation: EditOperation,
        for kind: ProcessingOperationKind
    ) -> Bool {
        guard operation.kind == kind,
              operation.parameters["output"] == nil
        else {
            return false
        }

        switch kind {
        case .calibrate, .stack, .stretch, .preview, .mosaic, .sharpen:
            return true
        default:
            return false
        }
    }

    private func promoteOperationOutputToLayer(
        _ kind: ProcessingOperationKind,
        operationID: EditOperation.ID,
        sourceURL: URL?,
        outputURL: URL?
    ) {
        guard let outputURL else {
            return
        }

        let sourceLayer: ProcessingLayer
        if let activeLayer,
           activeLayer.kind != .mask,
           let activeLayerInput = activeLayer.inputURL,
           let sourceURL,
           Self.urlsReferenceSameFile(activeLayerInput, sourceURL) {
            sourceLayer = activeLayer
        } else if let sourceURL {
            let sourceIdentity = Self.workspaceFileIdentityPath(for: sourceURL)
            let pristineSourceLayers = project.layers.filter {
                $0.kind != .mask &&
                    $0.inputURL.map {
                        Self.workspaceFileIdentityPath(for: $0) == sourceIdentity
                    } == true &&
                    $0.maskArtifactID == nil &&
                    $0.blendMode == .normal &&
                    $0.opacity >= 0.999
            }
            if pristineSourceLayers.count == 1, let pristineSourceLayer = pristineSourceLayers.first {
                sourceLayer = pristineSourceLayer
            } else {
                let sourceAsset = project.assets.first {
                    Self.workspaceFileIdentityPath(for: $0.originalURL) == sourceIdentity
                } ?? Self.uniqueEditOperationID(
                    for: sourceURL,
                    in: project.editGraph.operations
                )
                .flatMap { operationID in
                    project.editGraph.operations.first(where: { $0.id == operationID })?
                        .parameters["assetID"]
                        .flatMap(UUID.init(uuidString:))
                }
                .flatMap { assetID in
                    project.assets.first { $0.id == assetID }
                }
                let matchingArtifacts = project.artifacts.filter {
                    $0.previewURL.map {
                        Self.workspaceFileIdentityPath(for: $0) == sourceIdentity
                    } == true
                }
                let sourceArtifact = matchingArtifacts.count == 1 ? matchingArtifacts.first : nil
                sourceLayer = ProcessingLayer(
                    name: sourceAsset?.displayName ?? sourceArtifact?.name ?? sourceURL.lastPathComponent,
                    kind: .baseImage,
                    sourceArtifactID: sourceArtifact?.id,
                    inputURL: sourceURL,
                    parameters: [
                        "source": "automatic",
                        "assetID": sourceAsset?.id.uuidString ?? "",
                    ]
                )
                project.appendLayer(sourceLayer)
            }
        } else {
            return
        }

        let layer = ProcessingLayer(
            name: "\(sourceLayer.name) · \(kind.rawValue)",
            kind: outputLayerKind(for: kind),
            sourceArtifactID: sourceLayer.sourceArtifactID,
            inputURL: outputURL,
            maskArtifactID: sourceLayer.maskArtifactID,
            blendMode: .normal,
            opacity: 1.0,
            parameters: [
                "source": "operation",
                "sourceLayerID": sourceLayer.id.uuidString,
                "operation": kind.rawValue,
                "operationID": operationID.uuidString,
            ]
        )
        project.appendLayer(layer)
        activeLayerID = layer.id
        canvasMode = .layerComposite
        if layer.maskArtifactID != nil {
            refreshVisibleLayerStackPreview(allowWhileProcessing: true)
        }
    }

    private func outputLayerKind(for operationKind: ProcessingOperationKind) -> ProcessingLayerKind {
        switch operationKind {
        case .starReduce:
            return .stars
        case .meteorRestore:
            return .meteors
        case .cloudRemove, .artifactRemove:
            return .adjustment
        case .background:
            return .background
        case .stretch, .curves, .localContrast, .denoise, .sharpen, .deconvolve, .colorNeutralize, .colorSaturate, .normalize, .comaReduce, .drizzle:
            return .adjustment
        default:
            return .adjustment
        }
    }

    func recordRawSequenceArtifact(for assets: [PhotonStackAsset]) {
        let supportedAssets = assets.filter { [.raw, .fits, .tiff, .jpeg, .heif, .png].contains($0.kind) }
        guard supportedAssets.isEmpty == false else {
            return
        }

        let roles = Set(supportedAssets.map(\.role))
        let recordedRole = roles.count == 1 ? roles.first?.rawValue ?? "mixed" : "mixed"

        let frames = supportedAssets.map { asset in
            ProcessingArtifactFrame(
                sourceURL: asset.originalURL,
                outputURL: asset.originalURL,
                metrics: [
                    "assetID": asset.id.uuidString,
                    "kind": asset.kind.rawValue,
                    "role": asset.role.rawValue,
                ]
            )
        }
        project.appendArtifact(
            ProcessingArtifact(
                kind: .rawSequence,
                name: supportedAssets.count == 1 ? supportedAssets[0].displayName : artifactKindName(.rawSequence),
                outputURLs: supportedAssets.map(\.originalURL),
                frames: frames,
                parameters: ["role": recordedRole, "source": "import"],
                metrics: ["frames": String(supportedAssets.count)]
            )
        )
    }

    func sourceArtifactIDs(for assets: [PhotonStackAsset]) -> [UUID] {
        let assetIDs = Set(assets.map { $0.id.uuidString })
        let paths = Set(assets.map {
            PhotonStackProject.assetIdentityPath(for: $0.originalURL)
        })
        guard assetIDs.isEmpty == false else {
            return []
        }

        return project.artifacts.compactMap { artifact in
            guard artifact.kind == .rawSequence else {
                return nil
            }
            let matchesFrame = artifact.frames.contains { frame in
                if let assetID = frame.metrics["assetID"], assetIDs.contains(assetID) {
                    return true
                }
                return [frame.sourceURL, frame.outputURL].compactMap { $0 }.contains { url in
                    paths.contains(PhotonStackProject.assetIdentityPath(for: url))
                }
            }
            let matchesOutput = artifact.outputURLs.contains { url in
                paths.contains(PhotonStackProject.assetIdentityPath(for: url))
            }
            return matchesFrame || matchesOutput ? artifact.id : nil
        }
    }

    func synchronizeSourceArtifactRole(for assetID: UUID, role: CalibrationFrameRole) {
        let assetIDText = assetID.uuidString
        for artifactIndex in project.artifacts.indices
            where project.artifacts[artifactIndex].kind == .rawSequence {
            var changed = false
            for frameIndex in project.artifacts[artifactIndex].frames.indices
                where project.artifacts[artifactIndex].frames[frameIndex].metrics["assetID"] == assetIDText {
                project.artifacts[artifactIndex].frames[frameIndex].metrics["role"] = role.rawValue
                changed = true
            }
            guard changed else {
                continue
            }
            let artifact = project.artifacts[artifactIndex]
            let frameRoles = Set(artifact.frames.compactMap { $0.metrics["role"] })
            project.artifacts[artifactIndex].parameters["role"] =
                frameRoles.count == 1 && frameRoles.count == artifact.frames.count
                ? frameRoles.first
                : "mixed"
            project.artifacts[artifactIndex].updatedAt = Date()
        }
    }

    func latestArtifact(kind: ProcessingArtifactKind, minimumFrameCount: Int = 1) -> ProcessingArtifact? {
        project.artifacts
            .filter { $0.kind == kind && $0.frameCount >= minimumFrameCount }
            .sorted { $0.createdAt < $1.createdAt }
            .last
    }

    private func appendProcessingArtifact(_ artifact: ProcessingArtifact) {
        project.appendArtifact(artifact)
        triggerAutosave()
    }

    private func appendProcessingLayer(_ layer: ProcessingLayer) {
        project.appendLayer(layer)
        triggerAutosave()
    }

    @discardableResult
    func appendDerivedArtifactAndLayer(
        kind: ProcessingArtifactKind,
        name: String,
        operationKind: ProcessingOperationKind,
        sourceArtifactIDs: [UUID] = [],
        outputDirectory: URL? = nil,
        outputURLs: [URL],
        parameters: [String: String] = [:],
        metrics: [String: String] = [:],
        layerKind: ProcessingLayerKind,
        blendMode: ProcessingLayerBlendMode = .normal,
        isVisible: Bool = true,
        makeActive: Bool = true
    ) -> ProcessingArtifact {
        let artifact = ProcessingArtifact(
            kind: kind,
            name: name,
            operationKind: operationKind,
            sourceArtifactIDs: sourceArtifactIDs,
            outputDirectory: outputDirectory,
            outputURLs: outputURLs,
            parameters: parameters,
            metrics: metrics
        )
        project.appendArtifact(artifact)

        if let previewURL = artifact.previewURL {
            let layer = ProcessingLayer(
                name: name,
                kind: layerKind,
                sourceArtifactID: artifact.id,
                inputURL: previewURL,
                blendMode: blendMode,
                isVisible: isVisible,
                parameters: [
                    "source": "artifact",
                    "artifactKind": kind.rawValue,
                    "operation": operationKind.rawValue,
                ]
            )
            project.appendLayer(layer)
            if makeActive {
                activeLayerID = layer.id
                canvasMode = .layerComposite
            }
        }

        return artifact
    }

    func upsertRawDecodeOperation(
        for asset: PhotonStackAsset,
        options: RawProcessingOptions,
        outputURL: URL?
    ) {
        guard asset.kind == .raw else {
            return
        }

        var operationParameters = rawDecodeParameters(from: options)
        operationParameters["width"] = String(min(max(parameters.previewWidth, 320), 1200))
        operationParameters["assetID"] = asset.id.uuidString
        if let outputURL {
            operationParameters["output"] = outputURL.path
        }

        var updatedOperations = project.editGraph.operations
        let rawParameterNames = [
            "rawWhiteBalance",
            "rawExposureBias",
            "rawBlackLevel",
            "rawDemosaic",
            "rawLinear",
            "width",
        ]
        let rawIndices = updatedOperations.indices.filter {
            updatedOperations[$0].kind == .rawDecode
        }
        let settingsChanged = rawIndices.contains { index in
            rawParameterNames.contains { name in
                updatedOperations[index].parameters[name] != operationParameters[name]
            }
        }
        if settingsChanged {
            for index in rawIndices {
                for name in rawParameterNames {
                    updatedOperations[index].parameters[name] = operationParameters[name]
                }
                updatedOperations[index].parameters.removeValue(forKey: "output")
                updatedOperations[index].isEnabled = true
            }
        }

        let existingIndex = updatedOperations.lastIndex(where: { operation in
            guard operation.kind == .rawDecode else {
                return false
            }
            if operation.parameters["assetID"] == asset.id.uuidString {
                return true
            }
            return operation.parameters["assetID"] == nil && project.assets.count == 1
        })
        if let index = existingIndex {
            for name in rawParameterNames {
                updatedOperations[index].parameters[name] = operationParameters[name]
            }
            updatedOperations[index].parameters["assetID"] = asset.id.uuidString
            if let outputURL {
                updatedOperations[index].parameters["output"] = outputURL.path
            }
            updatedOperations[index].isEnabled = true
        } else {
            updatedOperations.insert(
                EditOperation(kind: .rawDecode, parameters: operationParameters),
                at: 0
            )
        }
        guard updatedOperations != project.editGraph.operations else {
            return
        }

        recordEditGraphUndoSnapshot()
        project.editGraph.operations = updatedOperations
        project.updatedAt = Date()
        triggerAutosave()
    }

    private func rawDecodeOperation(for asset: PhotonStackAsset) -> EditOperation? {
        if let scopedOperation = project.editGraph.operations.last(where: {
            $0.kind == .rawDecode && $0.parameters["assetID"] == asset.id.uuidString
        }) {
            return scopedOperation
        }
        return project.editGraph.operations.last(where: { $0.kind == .rawDecode })
    }

    func persistedRawOptions(for asset: PhotonStackAsset) -> RawProcessingOptions? {
        rawDecodeOperation(for: asset).map(rawOptionsParameter(in:))
    }

    func restorePersistedRawOptions(for asset: PhotonStackAsset?) {
        guard let asset,
              asset.kind == .raw,
              let options = persistedRawOptions(for: asset)
        else {
            return
        }
        parameters.rawProcessingOptions = options
    }

    func markRecentProject(directory: URL) {
        var settings = AppSettings(
            recentProjects: recentProjects,
            autosaveEnabled: autosaveEnabled,
            promptToSaveOnExit: promptToSaveOnExit,
            appearance: appearance,
            canvasBackground: canvasBackground,
            selectedTemplate: selectedTemplate,
            language: language,
            analysisWorkerCount: analysisWorkerCount,
            stackWorkerCount: stackWorkerCount,
            computeBackend: computeBackend,
            customCurvePresets: customCurvePresets,
            exportOptions: exportOptions
        )
        settings.markRecentProject(name: project.name, directory: directory)
        recentProjects = settings.recentProjects
        persistUserSettings()
    }

    private func nextCustomCurvePresetName() -> String {
        uniqueCustomCurvePresetName(preferred: "Curve \(customCurvePresets.count + 1)")
    }

    private func uniqueCustomCurvePresetName(preferred: String, excluding presetID: CustomCurvePreset.ID? = nil) -> String {
        let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? "Curve" : trimmed
        let existingNames = Set(customCurvePresets.compactMap { preset in
            preset.id == presetID ? nil : preset.name
        })
        return uniqueCustomCurvePresetName(preferred: baseName, existingNames: existingNames)
    }

    private func uniqueCustomCurvePresetName(preferred: String, existingNames: Set<String>) -> String {
        let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? "Curve" : trimmed
        guard existingNames.contains(baseName) else {
            return baseName
        }

        var index = 2
        var candidate = "\(baseName) \(index)"
        while existingNames.contains(candidate) {
            index += 1
            candidate = "\(baseName) \(index)"
        }
        return candidate
    }

    // Temporal cloud confirmation only makes sense for compatible light frames.
    // Excluding calibration frames avoids a dimension mismatch.  When a project
    // has many lights, sample the whole sequence rather than only its nearest
    // neighbors: a weak bank can become obvious only later in the session.
    func temporalCloudReferenceURLs(for input: URL) -> [URL] {
        guard let source = project.assets.first(where: {
            Self.urlsReferenceSameFile($0.originalURL, input)
        }) else {
            return []
        }
        let sourceWidth = source.metadata?.width
        let sourceHeight = source.metadata?.height
        let candidateRoles: Set<CalibrationFrameRole> = [.light, .reference]
        let candidates = project.assets
            .filter { asset in
                guard asset.id != source.id,
                      asset.originalURL.standardizedFileURL != input.standardizedFileURL,
                      candidateRoles.contains(asset.role),
                      asset.kind == source.kind
                else {
                    return false
                }
                guard let sourceWidth, let sourceHeight,
                      let width = asset.metadata?.width,
                      let height = asset.metadata?.height
                else {
                    return true
                }
                return width == sourceWidth && height == sourceHeight
            }
            .sorted { lhs, rhs in
                let lhsCapture = lhs.metadata?.captureDate ?? ""
                let rhsCapture = rhs.metadata?.captureDate ?? ""
                if lhsCapture != rhsCapture {
                    return lhsCapture < rhsCapture
                }
                if lhs.importedAt != rhs.importedAt {
                    return lhs.importedAt < rhs.importedAt
                }
                return lhs.originalURL.path < rhs.originalURL.path
            }
        let maximumReferences = 4
        guard candidates.count > maximumReferences else {
            return candidates.map(\.originalURL)
        }
        let samples = maximumReferences
        return (0..<samples).map { sample in
            let index = sample * (candidates.count - 1) / (samples - 1)
            return candidates[index].originalURL
        }
    }

    private func metadataPixelSize(at url: URL) -> (width: Double, height: Double)? {
        guard let asset = project.assets.first(where: {
            Self.urlsReferenceSameFile($0.originalURL, url)
        }),
        let width = asset.metadata?.width,
        let height = asset.metadata?.height,
        width > 0,
        height > 0
        else {
            return nil
        }
        return (Double(width), Double(height))
    }

    func resolvedPixelWidthForCurveProcessing(at url: URL) -> Int? {
        let pixelSize = metadataPixelSize(at: url) ?? imagePixelSize(at: url)
        guard let pixelSize else {
            return nil
        }
        return max(Int(pixelSize.width.rounded()), 1)
    }

    func imagePixelWidth(at url: URL) -> Int? {
        resolvedPixelWidthForCurveProcessing(at: url)
    }

    func runEngineCurveApplyIfAvailable(
        input: URL,
        output: URL,
        points: [(Double, Double)],
        channel: CurveChannel,
        rawOptions: RawProcessingOptions = RawProcessingOptions(),
        widthOverride: Int? = nil,
        retainDecodedSource: Bool = false
    ) async throws -> ProcessingCommandResult? {
        guard let width = widthOverride ?? resolvedPixelWidthForCurveProcessing(at: input) else {
            return nil
        }
        return try await EngineCurvePreview.runIfAvailableAsync(
            using: processingService,
            input: input,
            output: output,
            width: width,
            rawOptions: rawOptions,
            points: points,
            channel: channel,
            retainDecodedSource: retainDecodedSource
        )
    }

    func annotatedCurveApplyResult(
        _ result: ProcessingCommandResult,
        executionSource: String
    ) -> ProcessingCommandResult {
        let note = "[curve apply source: \(executionSource)]"
        let annotatedJSON = annotatedCurveApplyJSON(result.standardOutput, executionSource: executionSource)
        let output: String
        if annotatedJSON.isEmpty {
            output = note
        } else {
            output = "\(annotatedJSON)\n\(note)"
        }
        return ProcessingCommandResult(
            command: result.command,
            exitCode: result.exitCode,
            standardOutput: output,
            standardError: result.standardError,
            durationMilliseconds: result.durationMilliseconds
        )
    }

    private func annotatedCurveApplyJSON(_ output: String, executionSource: String) -> String {
        guard output.isEmpty == false,
              let data = output.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return output
        }
        object["executionSource"] = executionSource
        guard let annotatedData = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]),
              let annotatedOutput = String(data: annotatedData, encoding: .utf8)
        else {
            return output
        }
        return annotatedOutput
    }

    func logCurveTelemetry(
        event: String,
        startedAt: Date,
        source: String,
        width: Int?,
        points: Int,
        note: String? = nil
    ) {
        let durationMilliseconds = Date().timeIntervalSince(startedAt) * 1000.0
        let widthText = width.map(String.init) ?? "unknown"
        let noteText = note ?? "-"
        curveTelemetryLogger.info(
            "\(event, privacy: .public) durationMs=\(durationMilliseconds, format: .fixed(precision: 1)) source=\(source, privacy: .public) width=\(widthText, privacy: .public) points=\(points) note=\(noteText, privacy: .public)"
        )
    }

    func rawDecodeParameters() -> [String: String] {
        rawDecodeParameters(from: parameters.rawProcessingOptions)
    }

    func rawDecodeParameters(from options: RawProcessingOptions) -> [String: String] {
        [
            "rawWhiteBalance": options.whiteBalanceMode.rawValue,
            "rawTemperature": String(options.manualWhiteBalanceTemperature),
            "rawTint": String(options.manualWhiteBalanceTint),
            "rawExposureBias": String(options.exposureBias),
            "rawBlackLevel": options.blackLevelMode.rawValue,
            "rawBlackValue": String(options.manualBlackLevel),
            "rawDemosaic": options.demosaicQuality.rawValue,
            "rawLinear": String(options.linearOutput),
        ]
    }

    func curveOperationParameters(
        points: [CurveEditorPoint],
        channel: CurveChannel,
        previewWidth: Int? = nil
    ) -> [String: String] {
        let controlPoints = parameters.curveControlPoints
        var operationParameters = [
            "black": String(controlPoints[0].input),
            "midInput": String(controlPoints[1].input),
            "midOutput": String(controlPoints[1].output),
            "white": String(controlPoints[2].input),
            "channel": channel.rawValue,
            "points": encodedCurvePoints(points),
        ]
        let curvePreset = parameters.matchingCurvePreset
        if curvePreset != .custom {
            operationParameters["preset"] = curvePreset.rawValue
        } else if let customPreset = matchingCustomCurvePreset(for: parameters) {
            operationParameters["preset"] = "custom:\(customPreset.name)"
        }
        if let previewWidth {
            operationParameters["previewWidth"] = String(previewWidth)
        }
        return operationParameters
    }

    func interactiveCurvePreviewWidth(for previewWidth: Int) -> Int {
        let clampedPreviewWidth = min(max(previewWidth, 320), 4096)
        return min(max(clampedPreviewWidth / 2, 512), 1600)
    }

    func assets(with role: CalibrationFrameRole) -> [PhotonStackAsset] {
        library.assets(with: role, in: project)
    }

    static func batchRegistrationCandidateIDs(in project: PhotonStackProject) -> Set<PhotonStackAsset.ID> {
        Set(WorkspaceLibraryStore.batchRegistrationAssets(in: project).map(\.id))
    }

    func resetBatchRegistrationSelection(selectAll: Bool) {
        batchRegistrationCandidateIDs = Self.batchRegistrationCandidateIDs(in: project)
        batchRegistrationSelection = selectAll ? batchRegistrationCandidateIDs : []
    }

    func syncBatchRegistrationSelection(selectNewCandidates: Bool) {
        let candidateIDs = Self.batchRegistrationCandidateIDs(in: project)
        let newCandidateIDs = candidateIDs.subtracting(batchRegistrationCandidateIDs)
        batchRegistrationCandidateIDs = candidateIDs
        batchRegistrationSelection.formIntersection(candidateIDs)
        if selectNewCandidates {
            batchRegistrationSelection.formUnion(newCandidateIDs)
        }
    }

    func selectedBatchRegistrationMovingFrames(reference: PhotonStackAsset?) -> [PhotonStackAsset] {
        let selectedIDs = batchRegistrationSelection
        return batchRegistrationAssets.filter { asset in
            asset.id != reference?.id && selectedIDs.contains(asset.id)
        }
    }

    func message(for result: ProcessingCommandResult) -> String {
        if result.standardOutput.isEmpty == false {
            return result.standardOutput
        }
        if result.standardError.isEmpty == false {
            return result.standardError
        }
        return result.command.joined(separator: " ")
    }

    func parseConsoleCommand(_ text: String) throws -> [String] {
        var arguments: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        for character in text {
            if escaping {
                current.append(character)
                escaping = false
                continue
            }

            if character == "\\" {
                escaping = true
                continue
            }

            if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
                continue
            }

            if character == "\"" || character == "'" {
                quote = character
                continue
            }

            if character.isWhitespace {
                if current.isEmpty == false {
                    arguments.append(current)
                    current = ""
                }
                continue
            }

            current.append(character)
        }

        if escaping {
            current.append("\\")
        }
        guard quote == nil else {
            throw ConsoleCommandError.unclosedQuote
        }
        if current.isEmpty == false {
            arguments.append(current)
        }

        if let first = arguments.first,
           first == "photonstack" || first.hasSuffix("/photonstack") {
            arguments.removeFirst()
        }
        if arguments.isEmpty {
            throw ConsoleCommandError.empty
        }
        return arguments
    }

    private let markedPreviewWorker = MarkedPreviewWorker()
    var markedPreviewTask: Task<Void, Never>?
    private var markedPreviewGeneration = 0

    func updateArtifactMarkedPreview(input: URL, report: ArtifactTrailReport, selectedIndices: Set<Int>) {
        updateMarkedPreview(.artifact(input, report, selectedIndices))
    }

    func updateCloudMarkedPreview(input: URL, report: CloudRegionReport, selectedIndices: Set<Int>) {
        updateMarkedPreview(.cloud(input, report, selectedIndices))
    }

    private func updateMarkedPreview(_ request: MarkedPreviewRequest) {
        markedPreviewGeneration += 1
        let revision = markedPreviewGeneration
        markedPreviewTask?.cancel()
        let directory = previewDirectory
        let renderFailureMessage = localized(.markedPreviewRenderFailed)
        markedPreviewTask = Task {
            do {
                // Coalesce toggles before serial background decode/drawing/encoding.
                try await Task.sleep(for: .milliseconds(32))
                let output = try await markedPreviewWorker.render(request, directory: directory)
                guard !Task.isCancelled, revision == markedPreviewGeneration else {
                    if let output { try? FileManager.default.removeItem(at: output) }
                    return
                }
                replaceMarkedPreview(output)
                if errorMessage == renderFailureMessage { errorMessage = nil }
            } catch {
                guard !Task.isCancelled, revision == markedPreviewGeneration else { return }
                replaceMarkedPreview(nil)
                errorMessage = renderFailureMessage
            }
        }
    }

    func replaceMarkedPreview(_ url: URL?) {
        // Any preview/source replacement also invalidates queued marker work.
        markedPreviewGeneration += 1
        markedPreviewTask?.cancel()
        markedPreviewTask = nil
        let previous = artifactMarkedPreviewURL
        artifactMarkedPreviewURL = url
        guard previous?.standardizedFileURL != url?.standardizedFileURL,
              let previous,
              previous.deletingLastPathComponent().standardizedFileURL == previewDirectory.standardizedFileURL,
              previous.lastPathComponent.hasPrefix("artifact-marked-") ||
                previous.lastPathComponent.hasPrefix("cloud-marked-")
        else {
            return
        }
        try? FileManager.default.removeItem(at: previous)
    }

    func createArtifactMarkedPreview(input: URL, report: ArtifactTrailReport, selectedIndices: Set<Int>) throws -> URL? {
        try MarkedPreviewRenderer(directory: previewDirectory).createArtifactMarkedPreview(input: input, report: report, selectedIndices: selectedIndices)
    }

    func createCloudMarkedPreview(input: URL, report: CloudRegionReport, selectedIndices: Set<Int>) throws -> URL? {
        try MarkedPreviewRenderer(directory: previewDirectory).createCloudMarkedPreview(input: input, report: report, selectedIndices: selectedIndices)
    }

    func artifactMarkerLabelPlacements(for items: [ArtifactTrailItem], selectedIndices: Set<Int>, imageSize: CGSize) -> [Int: ArtifactMarkerLabelPlacement] {
        MarkedPreviewRenderer(directory: previewDirectory).artifactMarkerLabelPlacements(for: items, selectedIndices: selectedIndices, imageSize: imageSize)
    }

    func artifactMarkerLabelLayout(for items: [ArtifactTrailItem], selectedIndices: Set<Int>, imageSize: CGSize) -> MarkerLabelLayout {
        MarkedPreviewRenderer(directory: previewDirectory).artifactMarkerLabelLayout(for: items, selectedIndices: selectedIndices, imageSize: imageSize)
    }

    func cloudMarkerLabelPlacements(for items: [CloudRegionItem], selectedIndices: Set<Int>, imageSize: CGSize) -> [Int: ArtifactMarkerLabelPlacement] {
        MarkedPreviewRenderer(directory: previewDirectory).cloudMarkerLabelPlacements(for: items, selectedIndices: selectedIndices, imageSize: imageSize)
    }

    func cloudMarkerLabelLayout(for items: [CloudRegionItem], selectedIndices: Set<Int>, imageSize: CGSize) -> MarkerLabelLayout {
        MarkedPreviewRenderer(directory: previewDirectory).cloudMarkerLabelLayout(for: items, selectedIndices: selectedIndices, imageSize: imageSize)
    }

    func makeArtifactLabelImage(_ text: String, color: CGColor, selected: Bool) -> CGImage? {
        MarkedPreviewRenderer(directory: previewDirectory).makeArtifactLabelImage(text, color: color, selected: selected)
    }

    func runProcessingJob(
        title: String,
        kind: ProcessingOperationKind,
        outputURL: URL? = nil,
        operation: @escaping @MainActor () async throws -> ProcessingCommandResult
    ) async {
        await runJob(title: title, kind: kind, outputURL: outputURL) {
            try FileManager.default.createDirectory(at: self.previewDirectory, withIntermediateDirectories: true)
            let result = try await operation()
            if title == "Console", let executable = result.command.first {
                let output = result.standardOutput.isEmpty ? result.command.joined(separator: " ") : result.standardOutput
                return "CLI: \(executable)\n\(output)"
            }
            return result.standardOutput.isEmpty ? result.command.joined(separator: " ") : result.standardOutput
        }
    }

    func runLocalJob(
        title: String,
        kind: ProcessingOperationKind,
        operation: @escaping @MainActor () async throws -> String
    ) async {
        await runJob(title: title, kind: kind, operation: operation)
    }

    func runJob(
        title: String,
        kind: ProcessingOperationKind,
        outputURL: URL? = nil,
        operation: @escaping @MainActor () async throws -> String
    ) async {
        guard activeProgressJobID == nil, isBatchRunning == false else {
            return
        }

        let jobID = UUID()
        let startedAt = Date()
        jobStore.begin(ProcessingJob(id: jobID, title: title, kind: kind, status: .running, outputURL: outputURL))
        updateProgress(0, message: language.processingJobTitle(title))
        errorMessage = nil

        do {
            try Task.checkCancellation()
            let progressScope = ProcessingProgressScope()
            let message = try await ProcessingProgressContext.$jobID.withValue(jobID) {
                try await ProcessingProgressContext.$progressScope.withValue(progressScope) {
                    try await operation()
                }
            }
            await layerPreviewTask?.value
            try Task.checkCancellation()
            guard activeProgressJobID == jobID else {
                throw CancellationError()
            }
            if let outputURL, kind != .export {
                recordValidatedCacheOutput(outputURL)
            }
            updateProgress(1, message: language.processingJobTitle(title))
            let duration = Date().timeIntervalSince(startedAt) * 1000.0
            let cacheHit = isCacheHitMessage(message)
            let displayMessage = appendPerformanceSummary(to: message, durationMilliseconds: duration, cacheHit: cacheHit)
            commandOutput = displayMessage
            finishJob(
                id: jobID,
                status: .succeeded,
                message: displayMessage,
                outputURL: outputURL,
                durationMilliseconds: duration,
                cacheHit: cacheHit
            )
        } catch is CancellationError {
            // Export destinations are not preview-cache products. In
            // particular, a rejected source destination must retain its receipt.
            if kind != .export { invalidateCacheReceipt(for: outputURL) }
            let message = localized(.cancelledTask)
            if activeProgressJobID == jobID {
                commandOutput = message
            }
            finishJob(id: jobID, status: .cancelled, message: message, outputURL: outputURL, durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000.0)
        } catch {
            if kind != .export { invalidateCacheReceipt(for: outputURL) }
            let message = error.localizedDescription
            if activeProgressJobID == jobID {
                errorMessage = processingErrorMessage(error)
            }
            finishJob(id: jobID, status: .failed, message: message, outputURL: outputURL, durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000.0)
        }

        jobStore.finish(id: jobID)
    }

    func updateProgress(_ fraction: Double, message: String? = nil) {
        jobStore.update(fraction, message: message)
    }

    private func handleProcessingProgress(_ event: ProcessingProgressEvent) {
        guard event.progress.isFinite else {
            return
        }
        if isBatchRunning,
           let jobID = event.jobID,
           let itemID = batchProgressJobItems[jobID],
           activeBatchItemIDs.contains(itemID)
        {
            let incomingProgress = min(max(event.progress, 0), 1)
            if incomingProgress < batchItemProgress[itemID, default: 0] {
                return
            }
            batchItemProgress[itemID] = incomingProgress
            updateBatchAggregateProgress(message: processingProgressDetail(for: event))
            return
        }

        guard isProcessing,
              isBatchRunning == false,
              let activeProgressJobID,
              event.jobID == activeProgressJobID
        else {
            return
        }

        let incomingProgress = min(max(event.progress, 0), 1)
        if incomingProgress < progressFraction ?? 0 {
            return
        }

        updateProgress(incomingProgress, message: processingProgressDetail(for: event))
    }

    private func processingProgressDetail(for event: ProcessingProgressEvent) -> String {
        if event.command == "deep-sky" {
            if event.stage == "stack-combine", let detail = DeepSkyProcessingPresentation.combinationDetail(
                step: event.step, total: event.total, overall: event.progress, chinese: language == .simplifiedChinese) {
                return detail
            }
            let stage = language.progressStage(event.stage) ?? event.stage
            let percent = Int((min(max(event.progress, 0), 1) * 100).rounded())
            if let step = event.step, let total = event.total, step > 0, total > 0 {
                return "\(stage) \(step)/\(total) · \(percent)%"
            }
            return "\(stage) · \(percent)%"
        }
        let stage = language.progressStage(event.stage) ?? "\(event.command) \(event.stage)"
        if let step = event.step, let total = event.total {
            return "\(stage) \(step)/\(total)"
        }
        return stage
    }

    func updateBatchAggregateProgress(message: String? = nil) {
        let total = activeBatchItemIDs.count
        guard total > 0 else {
            updateProgress(0, message: localized(.batchQueueSection))
            return
        }

        let progress = activeBatchItemIDs.reduce(0.0) { partial, itemID in
            partial + (batchItemProgress[itemID] ?? 0)
        } / Double(total)
        let completed = activeBatchItemIDs.reduce(0) { partial, itemID in
            partial + ((batchItemProgress[itemID] ?? 0) >= 1 ? 1 : 0)
        }
        let summary = "\(localized(.batchQueueSection)) \(completed)/\(total)"
        updateProgress(progress, message: message.map { "\(summary) · \($0)" } ?? summary)
    }

    private func isCacheHitMessage(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("Using cached")
    }

    private func appendPerformanceSummary(to message: String, durationMilliseconds: Double, cacheHit: Bool) -> String {
        let seconds = durationMilliseconds / 1000.0
        let source = cacheHit ? "cache hit" : "executed"
        let summary = String(format: "[%@, %.2fs]", source, seconds)
        return message.isEmpty ? summary : "\(message)\n\(summary)"
    }

    private func finishJob(
        id: UUID,
        status: ProcessingJobStatus,
        message: String,
        outputURL: URL?,
        durationMilliseconds: Double? = nil,
        cacheHit: Bool = false
    ) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            return
        }

        if status == .succeeded, jobs[index].title == "Export Image", let outputURL {
            let directory = lastFolderExport?.jobID == id ? outputURL : outputURL.deletingLastPathComponent()
            UserDefaults.standard.set(directory.path, forKey: WorkspaceExportRequest.directoryKey)
        }
        jobs[index].status = status
        jobs[index].finishedAt = Date()
        jobs[index].message = message
        jobs[index].outputURL = outputURL
        jobs[index].durationMilliseconds = durationMilliseconds
        jobs[index].cacheHit = cacheHit
    }
}

struct EditGraphReplayError: LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}

enum BatchQueueError: LocalizedError {
    case unsupportedOperation

    var errorDescription: String? {
        "批处理队列不支持此操作 / Unsupported batch queue operation"
    }
}

enum ConsoleCommandError: Error {
    case empty
    case unclosedQuote
}

struct LayerAdjustmentSession {
    var layerID: ProcessingLayer.ID
    var historyState: PreviewHistoryState
}

struct ReplayRegisteredSequence {
    let artifactID: UUID?
    let outputs: [URL]
}

private struct ExportDependencyTraversal {
    var assetIdentityIndex: [String: PhotonStackAsset.ID]?
    var pathIdentities: [String: String] = [:]
    var assetIDs: Set<PhotonStackAsset.ID> = []
    var layerIDs: Set<ProcessingLayer.ID> = []
    var artifactIDs: Set<ProcessingArtifact.ID> = []
    var operationIDs: Set<EditOperation.ID> = []
}

struct EditOperationBranch {
    var operationIDs: [EditOperation.ID]
    var rootInputPath: String?
}

final class FullResolutionLayerReplayContext {
    var assetOutputs: [PhotonStackAsset.ID: URL] = [:]
    var layerOutputs: [ProcessingLayer.ID: URL] = [:]
    var operationOutputs: [EditOperation.ID: URL] = [:]
    var maskOutputs: [String: URL] = [:]
    var compositingOutputs: [String: URL] = [:]
    var resolvingLayerIDs: Set<ProcessingLayer.ID> = []
    var resolvingOperationIDs: Set<EditOperation.ID> = []
}

enum EditGraphReplayMode {
    case preview
    case fullResolutionExport

    var cacheKey: String {
        switch self {
        case .preview:
            return "preview"
        case .fullResolutionExport:
            return "fullResolutionExport"
        }
    }

    var outputExtension: String {
        switch self {
        case .preview:
            return "png"
        case .fullResolutionExport:
            return "tiff"
        }
    }

    var scientificOutputExtension: String {
        switch self {
        case .preview:
            return "png"
        case .fullResolutionExport:
            return "fits"
        }
    }

    func outputExtension(preservingScientificValuesFrom input: URL) -> String {
        guard self == .fullResolutionExport,
              AssetKind.detect(from: input) == .fits
        else {
            return outputExtension
        }
        return scientificOutputExtension
    }
}

public enum EditOperationMoveDirection: Sendable {
    case up
    case down
}
