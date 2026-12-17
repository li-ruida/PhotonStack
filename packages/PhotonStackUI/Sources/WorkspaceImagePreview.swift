import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
import AppKit
import SwiftUI

struct PhotonStackPreview: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let externallyComparing: Bool
    let onComparisonAvailabilityChanged: (Bool) -> Void

    init(model: PhotonStackWorkspaceModel, externallyComparing: Bool = false,
         onComparisonAvailabilityChanged: @escaping (Bool) -> Void = { _ in }) {
        self.model = model
        self.externallyComparing = externallyComparing
        self.onComparisonAvailabilityChanged = onComparisonAvailabilityChanged
    }
    private var scientificPreviews: DeepSkyReviewPreviewStore { model.canvas.reviews }
    @StateObject private var interaction = CanvasInteractionController()
    @State private var magnification = 1.0
    @State private var fitToWindow = true
    @State private var showArtifactMarkedPreview = false
    // Keep alignment checks on the planning preview. The full mosaic starts
    // unobstructed and retains any explicit overlay in both comparison modes.
    @State private var showPreviewStars = true
    @State private var showResultStars = false
    @State private var comparing = false
    @State private var heldComparison = false
    @State private var hasDraft = false
    @State private var hasCurve = false
    @State private var showResultComparison = false
    @State private var reload = 0
    @State private var comparisonLookup: ComparisonLookup?
    private var chinese: Bool { model.language == .simplifiedChinese }

    private struct ComparisonLookupKey: Equatable {
        let projectID: UUID
        let selectedAssetID: UUID?
        let currentURL: URL?
        let inputURL: URL?
        let operations: [EditOperation]
    }

    private struct ComparisonLookup {
        let key: ComparisonLookupKey
        let url: URL?
        let image: CGImage?
    }

    private struct Selection {
        let key: ComparisonLookupKey
        let reference: URL?
        let comparisonMode: FITSPreviewMode?
        let matchedImage: CGImage?
        let comparing: Bool
        var displayedURL: URL? { comparing ? reference : key.currentURL }
    }

    var body: some View {
        let selection = canvasSelection
        let currentURL = selection.key.currentURL
        let displayedURL = selection.displayedURL
        let isComparing = selection.comparing
        let canCompare = selection.reference != nil
        let commands = commands(canCompare: canCompare)
        let requestedInfo = requestedInfo(for: selection)
        let stars = model.visibleMosaicReport?.placements.flatMap(\.alignmentStars) ?? []
        let showStars = model.isShowingMosaicResult ? $showResultStars : $showPreviewStars
        let preserveOverlay = !isComparing || selection.comparisonMode != nil
        CanvasHUD(info: info(requested: requestedInfo), chinese: chinese, zoomPercent: magnification * 100, isFitting: fitToWindow,
                  isActualSize: !fitToWindow && abs(magnification - 1) < 0.001,
                  isComparing: Binding(get: { isComparing }, set: { comparing = $0 }),
                  background: Binding(get: { model.canvasBackground }, set: { model.setCanvasBackground($0) }),
                  onFit: fit, onActualSize: actualSize, onZoomOut: zoomOut, onZoomIn: zoomIn,
                  canCompare: canCompare,
                  comparisonTitle: selection.comparisonMode?.title(chinese: chinese),
                  sourceMenu: AnyView(sourceMenu(source: displayedURL)),
                  onCompareResults: model.isProcessing ? nil : {
                      interaction.releaseTemporaryActions()
                      showResultComparison = true
                  },
                  provenanceIdentifier: isScientific(displayedURL) ? "workspace.single-frame-preview" : nil,
                  pixelReadout: AnyView(CanvasPixelReadout(pixels: interaction.pixels, chinese: chinese)),
                  loadingLabel: loadingLabel, progress: model.progressFraction) {
            overlayMenu(stars: stars.count, visible: showStars)
        } content: {
            ZStack {
                Color.clear.photonStackCanvas()
                if let url = displayedURL {
                    // Keep the scroll view mounted when a scientific preview becomes an applied TIFF.
                    WorkspaceFITSPreview(model: model, previews: scientificPreviews, curves: model.interactiveCurve, input: url,
                                         mode: (isComparing ? selection.comparisonMode : nil) ?? model.fitsReviewMode(for: url),
                                         allowsCurve: !showArtifactMarkedPreview && !isComparing,
                                         matchedReference: isComparing ? selection.matchedImage : nil,
                                         alignmentStars: showStars.wrappedValue && preserveOverlay ? stars : [],
                                         magnification: $magnification, fitToWindow: $fitToWindow)
                        .padding(16)
                } else {
                    ContentUnavailableView(model.localized(.noImage), systemImage: "photo")
                        .environment(\.colorScheme, .dark)
                }
                if let failure = interaction.loadFailure {
                    WorkspaceLoadFailure(model: model, input: displayedURL, reason: failure,
                                         retryIdentifier: "workspace.image.retry") {
                        if let url = displayedURL, isScientific(url) {
                            scientificPreviews.invalidate(url.path, model: model)
                        }
                        interaction.loadFailure = nil
                        reload += 1
                    }
                }
            }
            .id(contentIdentity + ":" + String(reload))
            .environment(\.canvasInteraction, interaction)
            .environment(\.canvasProvenance, requestedInfo)
        }
        .background(CanvasKeyboardBridge(controller: interaction, actions: commands, hasImage: currentURL != nil,
                                         isShowingComparison: isComparing,
                                         setComparison: { heldComparison = $0 }))
        .focusedSceneValue(\.canvasActions, commands)
        .sheet(isPresented: $showResultComparison) {
            let reference = previousResult(for: currentURL)
            ResultComparisonView(currentURL: currentURL, referenceURL: selection.comparisonMode == nil ? reference : currentURL,
                                 chinese: chinese, historySources: comparisonHistorySources(current: currentURL, reference: reference),
                                 review: isScientific(currentURL) ? .init(model: model, mode: model.fitsReviewMode(for: currentURL)) : nil,
                                 excludesDraft: model.pendingTool != nil)
        }
        .task(id: selection.key) {
            let key = selection.key
            // The history lookup validates source files. Run it only when the
            // editing context changes, not for every pointer/pixel update.
            let service = model.processingService
            let task = Task.detached(priority: .userInitiated) {
                if let input = ResultComparisonHistory.finishingInput(current: key.currentURL, operations: key.operations) {
                    return ComparisonLookup(key: key, url: input, image: nil)
                }
                let pair = await ResultComparisonHistory.curvePreviewReference(
                    current: key.currentURL, operations: key.operations, service: service)
                return ComparisonLookup(key: key, url: pair?.0, image: pair?.1)
            }
            let reference = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled else { return }
            comparisonLookup = reference
        }
        .onChange(of: canCompare, initial: true) { _, available in
            onComparisonAvailabilityChanged(available)
        }
        .onReceive(interaction.$displayedInfo) { model.canvas.displayedFITSReview = $0?.fitsReview }
        .onReceive(model.photoDraft.$picking) { if $0 { showArtifactMarkedPreview = false } }
        .onReceive(model.photoPreview.$frame) { hasDraft = $0 != nil && $0?.input == model.currentInputURL }
        .onReceive(model.interactiveCurve.$frame) { hasCurve = $0 != nil && $0?.input == model.currentInputURL }
        .onChange(of: contentIdentity) { _, _ in
            interaction.releaseTemporaryActions()
            magnification = 1
            fitToWindow = true
            showArtifactMarkedPreview = false
            comparing = false
            interaction.pixel = nil
            interaction.displayedInfo = nil
            interaction.imageSize = .zero
        }
        .onChange(of: model.fitsMode) { _, _ in comparing = false }
        .onChange(of: model.spectralMode) { _, _ in comparing = false }
        .onChange(of: currentURL) { _, _ in
            comparing = false
            interaction.pixel = nil
        }
        .onChange(of: model.artifactMarkedPreviewURL) { _, url in showArtifactMarkedPreview = url != nil }
        .onDisappear {
            interaction.releaseTemporaryActions()
            model.canvas.displayedFITSReview = nil
            onComparisonAvailabilityChanged(false)
        }
        .accessibilityIdentifier("workspace.canvas")
    }

    private var contentIdentity: String { model.project.id.uuidString + ":" + (model.selectedAssetID?.uuidString ?? "none") }
    // Resolve filesystem-backed master availability once per canvas update.
    // A draft or edit has its own Before image. An unedited FITS can be
    // compared with another transfer, including a master reopened from disk.
    private var canvasSelection: Selection {
        let master = model.visibleScientificMaster
        let marked = showArtifactMarkedPreview ? model.artifactMarkedPreviewURL : nil
        let showMaster = !hasDraft && (!hasCurve || model.liveTone.active)
        let currentURL = marked ?? (showMaster ? master : nil) ?? model.previewURL ?? model.selectedAsset?.originalURL
        let key = ComparisonLookupKey(projectID: model.project.id, selectedAssetID: model.selectedAssetID,
                                      currentURL: currentURL, inputURL: model.currentInputURL,
                                      operations: model.project.editGraph.operations)
        let reference: URL?
        var comparisonMode: FITSPreviewMode?
        var matchedImage: CGImage?
        if marked == nil, validDraft || validCurve {
            reference = model.liveTone.active ? master ?? key.inputURL : key.inputURL
        } else if let source = model.fitsReviewSource, currentURL == source,
                  model.hasAlternateFITSReview(source) {
            reference = source
            comparisonMode = model.fitsReviewMode(for: source).comparison
        } else {
            // Reject stale history before the asynchronous lookup catches up.
            reference = comparisonLookup?.key == key ? comparisonLookup?.url : nil
            if reference != nil { matchedImage = comparisonLookup?.image }
        }
        // AppKit may defer releasing the inspector hold until the next event.
        let temporary = !showResultComparison && (heldComparison || externallyComparing)
        return Selection(key: key, reference: reference, comparisonMode: comparisonMode, matchedImage: matchedImage,
                         comparing: (comparing || temporary) && reference != nil)
    }
    private func isScientific(_ url: URL?) -> Bool { ["fit", "fits", "fts"].contains(url?.pathExtension.lowercased() ?? "") }

    private var validDraft: Bool { hasDraft && model.photoPreview.frame?.input == model.currentInputURL }
    private var validCurve: Bool { hasCurve && model.interactiveCurve.frame?.input == model.currentInputURL }

    private func info(requested: CanvasHUDInfo) -> CanvasHUDInfo {
        var result = interaction.displayedInfo ?? requested
        let dimensions = interaction.imageSize
        result.dimensions = dimensions.width > 0 && dimensions.height > 0 ? "\(Int(dimensions.width)) × \(Int(dimensions.height))" : ""
        return result
    }

    private func requestedInfo(for selection: Selection) -> CanvasHUDInfo {
        let source: String
        if selection.comparing && selection.comparisonMode != nil { source = chinese ? "临时对照" : "Comparison" }
        else if selection.comparing && selection.matchedImage != nil { source = chinese ? "调整前 · 同尺寸预览" : "Before · matched preview" }
        else if selection.comparing { source = chinese ? "调整前" : "Before" }
        else if showArtifactMarkedPreview { source = model.localized(.markedPreview) }
        else if validDraft || validCurve { source = chinese ? "调整预览" : "Adjustment preview" }
        else if model.isShowingMosaicResult { source = chinese ? "拼接成片" : "Mosaic result" }
        else if model.isShowingMosaicPreview { source = chinese ? "拼接预览" : "Mosaic preview" }
        else if model.isShowingCurrentResult { source = chinese ? "当前成片" : "Current result" }
        else if model.isShowingLatestDeepSkyResult { source = chinese ? "堆栈成片" : "Stack result" }
        else if model.isShowingSelectedOriginal || selection.key.currentURL == model.selectedAsset?.originalURL { source = model.selectedSourceTitle }
        else { source = chinese ? "预览" : "Preview" }
        // Native/FITS canvases render display pixels. No linear sample claim is
        // made from an extension or a display TIFF's bit depth.
        return CanvasHUDInfo(fileName: selection.displayedURL?.lastPathComponent ?? model.localized(.noImage),
                             dimensions: "", source: source, domain: chinese ? "显示域" : "Display")
    }

    private var loadingLabel: String? {
        if model.isProcessing { return model.progressMessage ?? (chinese ? "处理中…" : "Processing…") }
        if model.isRawPreviewUpdating || interaction.loading { return chinese ? "更新预览…" : "Updating preview…" }
        return nil
    }

    @ViewBuilder private func sourceMenu(source: URL?) -> some View {
        if isScientific(source) {
            let selected = model.fitsReviewMode(for: source)
            if selected.requiresSpectralRecipe, let key = model.canvas.displayedFITSReview,
               key.input == source?.path, let evidence = scientificPreviews.calibration(for: key) {
                Text(evidence.label(chinese: chinese))
                Text(chinese ? "拟合 \(evidence.training) 颗 · 独立验证 \(evidence.validation) 颗"
                    : "\(evidence.training) fitted · \(evidence.validation) held out")
                Divider()
            }
            Picker(chinese ? "FITS 预览" : "FITS Preview", selection: Binding(get: { selected }, set: { mode in
                if mode.requiresSpectralRecipe { model.spectralMode = mode }
                else { model.fitsMode = mode }
            })) {
                ForEach(selected.availableModes, id: \.self) { mode in
                    Text(mode.title(chinese: chinese)).tag(mode)
                        .help(mode.detail(chinese: chinese))
                }
            }
            .pickerStyle(.inline)
            .disabled(!model.canModifyProcessingConfiguration)
            .accessibilityIdentifier("workspace.fits-mode")
            Divider()
        }
        if model.currentResultURL != nil {
            Button(chinese ? "当前成片" : "Current result") { model.showCurrentResult() }
                .disabled(!model.canModifyProcessingConfiguration)
                .help(chinese ? "返回最近的编辑结果" : "Return to the latest edited result")
                .accessibilityIdentifier("workspace.preview-source.current")
        }
        if model.latestDeepSkyResultURL != nil {
            Button(chinese ? "堆栈成片" : "Stack result") { model.showLatestDeepSkyResult() }
                .disabled(!model.canModifyProcessingConfiguration)
                .help(!model.canModifyProcessingConfiguration ? (chinese ? "处理结束后可切换来源" : "Switch sources after processing finishes") : (chinese ? "返回最近的堆栈成片" : "Return to the latest stack result"))
                .accessibilityIdentifier("workspace.preview-source.stack")
            Button(model.selectedSourceTitle) { model.showSelectedOriginal() }
                .disabled(!model.canModifyProcessingConfiguration || !model.canResetPreviewToOriginal)
                .help(!model.canModifyProcessingConfiguration ? (chinese ? "处理结束后可切换来源" : "Switch sources after processing finishes") : (model.canResetPreviewToOriginal ? (model.selectedAsset?.displayName ?? "") : (chinese ? "请先选择可读取的原片" : "Select an available source frame first")))
                .accessibilityIdentifier("workspace.preview-source.original")
        } else {
            Button(model.localized(.sourcePreviewAction)) { model.startBuildPreview() }
                .disabled(model.selectedAsset == nil || model.selectedAssetIsMissing || model.isProcessing)
                .help(sourceActionHelp)
        }
        Button(model.localized(.inspectAction)) { model.startInspectSelectedAsset() }
            .disabled(model.selectedAsset == nil || model.selectedAssetIsMissing || model.isProcessing)
            .help(sourceActionHelp)
        if model.artifactMarkedPreviewURL != nil {
            Divider()
            Picker(model.localized(.artifactMarkedPreview), selection: $showArtifactMarkedPreview) {
                Text(model.localized(.originalPreview)).tag(false)
                Text(model.localized(.markedPreview)).tag(true)
            }
        }
    }

    @ViewBuilder private func overlayMenu(stars: Int, visible: Binding<Bool>) -> some View {
        if model.isShowingMosaicPreview || model.isShowingMosaicResult {
            Toggle(chinese ? "配准星点（\(stars)）" : "Alignment stars (\(stars))", isOn: visible)
                .disabled(stars == 0)
                .help(stars == 0 ? (chinese ? "当前结果没有配准星点" : "This result contains no alignment stars") : (chinese ? "显示配准星点位置" : "Show alignment star positions"))
                .accessibilityIdentifier("mosaic.overlay")
        }
        if model.artifactMarkedPreviewURL != nil {
            Toggle(model.localized(.markedPreview), isOn: $showArtifactMarkedPreview)
        }
        if stars == 0 && model.artifactMarkedPreviewURL == nil {
            Text(chinese ? "没有可用叠加" : "No overlays available")
        }
    }

    private var sourceActionHelp: String {
        if model.isProcessing { return chinese ? "处理结束后可用" : "Available when processing finishes" }
        if model.selectedAsset == nil { return chinese ? "请先选择素材" : "Select an asset first" }
        if model.selectedAssetIsMissing { return chinese ? "请先重新关联缺失的原文件" : "Relink the missing source file first" }
        return model.selectedAsset?.displayName ?? ""
    }

    private func fit() { fitToWindow = true }
    private func actualSize() { fitToWindow = false; magnification = 1 }
    private func zoomOut() {
        guard !fitToWindow || magnification > 0.1 else { return }
        fitToWindow = false
        magnification /= 1.25
    }
    private func zoomIn() { fitToWindow = false; magnification = min(8, magnification * 1.25) }
    private func toggleZoom() { if fitToWindow { actualSize() } else { fit() } }
    private func commands(canCompare: Bool) -> CanvasCommandActions {
        CanvasCommandActions(canPerform: { interaction.acceptsCommands },
                             fit: { if interaction.acceptsCommands { fit() } },
                             actualSize: { if interaction.acceptsCommands { actualSize() } },
                             zoomIn: { if interaction.acceptsCommands { zoomIn() } },
                             zoomOut: { if interaction.acceptsCommands { zoomOut() } },
                             toggleZoom: { if interaction.acceptsCommands { toggleZoom() } },
                             toggleComparison: { if interaction.acceptsCommands, canCompare { comparing.toggle() } },
                             moveHistory: { redo in interaction.acceptsCommands && model.changeWorkspaceHistory(redo: redo) })
    }

    private func previousResult(for currentURL: URL?) -> URL? {
        if let input = ResultComparisonHistory.finishingInput(current: currentURL, operations: model.project.editGraph.operations) { return input }
        guard currentURL == model.latestDeepSkyResultURL else { return nil }
        return model.project.editGraph.operations.reversed().compactMap { operation -> URL? in
            guard operation.isEnabled, operation.parameters["mode"] == "deepSkyRecipe",
                  let path = operation.parameters["output"], !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            return url != currentURL && FileManager.default.fileExists(atPath: path) ? url : nil
        }.first
    }
    private func comparisonHistorySources(current: URL?, reference: URL?) -> ResultComparisonSources? {
        guard let current, let reference else { return nil }
        func report(_ output: URL) -> URL? {
            guard let operation = model.project.editGraph.operations.last(where: {
                $0.isEnabled && $0.parameters["mode"] == "deepSkyRecipe" && $0.parameters["output"] == output.path
            }), let path = operation.parameters["report"] else { return nil }
            return URL(fileURLWithPath: path)
        }
        guard let a = report(current), let b = report(reference) else { return nil }
        return ResultComparisonSources(currentReport: a, referenceReport: b)
    }
}

private struct CanvasPixelReadout: View {
    @ObservedObject var pixels: CanvasPixelState
    let chinese: Bool

    var body: some View {
        if let pixel = pixels.reading {
            Text("x \(pixel.x)  y \(pixel.y)  \(chinese ? "显示 RGB" : "Display RGB") \(pixel.red) / \(pixel.green) / \(pixel.blue)")
                .font(.system(.caption2, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 4).photonStackHUDSurface()
                .accessibilityIdentifier("workspace.pixel-reading")
                .allowsHitTesting(false)
        }
    }
}

/// One native view survives before/after switches, preserving the viewport.
struct WorkspaceDisplayImage: View {
    let url: URL
    @ObservedObject var preview: PhotoAdjustmentPreview
    @ObservedObject var curves: InteractiveCurvePreview
    @ObservedObject var edits: PhotoAdjustmentDraft
    let input: URL?
    let allowsDraft: Bool
    var matchedReference: CGImage? = nil
    let alignmentStars: [CGPoint]
    @Binding var magnification: Double
    @Binding var fitToWindow: Bool
    private var curve: InteractiveCurvePreview.Frame? { allowsDraft && curves.frame?.input == input ? curves.frame : nil }
    private var draft: PhotoAdjustmentPreview.Frame? { allowsDraft && preview.frame?.input == input ? preview.frame : nil }
    private var samplePoint: ((CGPoint) -> Void)? {
        guard edits.picking, let draft, draft.settings == edits.settings else { return nil }
        return { point in edits.sample(input: draft.input, point: point, displayed: draft.settings) }
    }
    var body: some View {
        NativeImagePreview(url: curve?.file ?? url, magnification: $magnification, fitToWindow: $fitToWindow,
                           decodedImage: matchedReference ?? curve?.image ?? (curve == nil ? draft?.image : nil),
                           decodedSize: curve == nil ? draft?.sourceSize : curve?.sourceSize,
                           isLiveTone: curve?.sourceSize != nil, samplePoint: samplePoint, alignmentStars: alignmentStars)
    }
}
