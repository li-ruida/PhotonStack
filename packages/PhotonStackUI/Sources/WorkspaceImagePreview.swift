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
    @StateObject private var scientificPreviews = DeepSkyReviewPreviewStore()
    @StateObject private var interaction = CanvasInteractionController()
    @State private var magnification = 1.0
    @State private var fitToWindow = true
    @State private var showArtifactMarkedPreview = false
    @State private var showAlignmentStars = true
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
    }

    var body: some View {
        CanvasHUD(info: info, chinese: chinese, zoomPercent: magnification * 100, isFitting: fitToWindow,
                  isActualSize: !fitToWindow && abs(magnification - 1) < 0.001,
                  isComparing: Binding(get: { isComparing }, set: { comparing = $0 }),
                  background: Binding(get: { model.canvasBackground }, set: { model.setCanvasBackground($0) }),
                  onFit: fit, onActualSize: actualSize, onZoomOut: zoomOut, onZoomIn: zoomIn,
                  canCompare: comparisonURL != nil,
                  sourceMenu: AnyView(sourceMenu),
                  onCompareResults: model.isProcessing ? nil : {
                      interaction.releaseTemporaryActions()
                      showResultComparison = true
                  },
                  provenanceIdentifier: isScientific(displayedURL) ? "workspace.single-frame-preview" : nil,
                  pixelReadout: AnyView(CanvasPixelReadout(pixels: interaction.pixels, chinese: chinese)),
                  loadingLabel: loadingLabel, progress: model.progressFraction) {
            overlayMenu
        } content: {
            ZStack {
                Color.clear.photonStackCanvas()
                if let url = displayedURL {
                    if isScientific(url) {
                        WorkspaceFITSPreview(model: model, previews: scientificPreviews, curves: model.interactiveCurve, input: url,
                                             allowsCurve: !showArtifactMarkedPreview && !isComparing,
                                             isMosaic: model.isShowingMosaicResult,
                                             alignmentStars: showAlignmentStars ? alignmentStars : [],
                                             magnification: $magnification, fitToWindow: $fitToWindow)
                            .padding(16)
                    } else {
                        WorkspaceDisplayImage(url: url, preview: model.photoPreview, curves: model.interactiveCurve,
                                              edits: model.photoDraft, input: model.currentInputURL,
                                              allowsDraft: !showArtifactMarkedPreview && !isComparing,
                                              alignmentStars: showAlignmentStars && !isComparing ? alignmentStars : [],
                                              magnification: $magnification, fitToWindow: $fitToWindow)
                            .padding(16)
                    }
                } else {
                    ContentUnavailableView(model.localized(.noImage), systemImage: "photo")
                        .environment(\.colorScheme, .dark)
                }
                if let failure = interaction.loadFailure {
                    ContentUnavailableView {
                        Label(chinese ? "无法读取图像" : "Unable to load image", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button(chinese ? "重试" : "Retry") {
                            if let url = displayedURL, isScientific(url) {
                                scientificPreviews.invalidate(url.path, model: model)
                            }
                            interaction.loadFailure = nil
                            reload += 1
                        }
                        .accessibilityIdentifier("workspace.image.retry")
                    }
                    .environment(\.colorScheme, .dark)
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
            ResultComparisonView(currentURL: currentURL, referenceURL: previousResult,
                                 chinese: chinese, historySources: comparisonHistorySources)
        }
        .task(id: comparisonLookupKey) {
            let key = comparisonLookupKey
            // The history lookup validates source files. Run it only when the
            // editing context changes, not for every pointer/pixel update.
            let reference = ResultComparisonHistory.finishingInput(current: key.currentURL, operations: key.operations)
            guard !Task.isCancelled else { return }
            comparisonLookup = ComparisonLookup(key: key, url: reference)
        }
        .onChange(of: comparisonURL != nil, initial: true) { _, available in
            onComparisonAvailabilityChanged(available)
        }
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
        .onChange(of: currentURL) { _, _ in
            comparing = false
            interaction.pixel = nil
        }
        .onChange(of: model.artifactMarkedPreviewURL) { _, url in showArtifactMarkedPreview = url != nil }
        .onDisappear {
            interaction.releaseTemporaryActions()
            onComparisonAvailabilityChanged(false)
        }
        .accessibilityIdentifier("workspace.canvas")
    }

    private var alignmentStars: [CGPoint] { model.visibleMosaicReport?.placements.flatMap(\.alignmentStars) ?? [] }
    private var contentIdentity: String { model.project.id.uuidString + ":" + (model.selectedAssetID?.uuidString ?? "none") }
    private var currentURL: URL? {
        if showArtifactMarkedPreview, let marked = model.artifactMarkedPreviewURL { return marked }
        return model.previewURL ?? model.selectedAsset?.originalURL
    }
    private var comparisonURL: URL? {
        if !showArtifactMarkedPreview, validDraft || validCurve { return model.currentInputURL }
        // Reject the old result immediately, including the render before the
        // task for a new selection/input/history has had a chance to run.
        guard comparisonLookup?.key == comparisonLookupKey else { return nil }
        return comparisonLookup?.url
    }
    private var comparisonLookupKey: ComparisonLookupKey {
        ComparisonLookupKey(projectID: model.project.id, selectedAssetID: model.selectedAssetID,
                            currentURL: currentURL, inputURL: model.currentInputURL,
                            operations: model.project.editGraph.operations)
    }
    private var isComparing: Bool {
        // AppKit defers publishing the footer release during sheet attachment.
        // Exclude a transient hold in the very update that presents the sheet.
        let temporary = !showResultComparison && (heldComparison || externallyComparing)
        return (comparing || temporary) && comparisonURL != nil
    }
    private var displayedURL: URL? { isComparing ? comparisonURL : currentURL }
    private func isScientific(_ url: URL?) -> Bool { ["fit", "fits", "fts"].contains(url?.pathExtension.lowercased() ?? "") }

    private var validDraft: Bool { hasDraft && model.photoPreview.frame?.input == model.currentInputURL }
    private var validCurve: Bool { hasCurve && model.interactiveCurve.frame?.input == model.currentInputURL }

    private var info: CanvasHUDInfo {
        var result = interaction.displayedInfo ?? requestedInfo
        let dimensions = interaction.imageSize
        result.dimensions = dimensions.width > 0 && dimensions.height > 0 ? "\(Int(dimensions.width)) × \(Int(dimensions.height))" : ""
        return result
    }

    private var requestedInfo: CanvasHUDInfo {
        let source: String
        if isComparing { source = chinese ? "调整前" : "Before" }
        else if showArtifactMarkedPreview { source = model.localized(.markedPreview) }
        else if validDraft || validCurve { source = chinese ? "调整预览" : "Adjustment preview" }
        else if model.isShowingMosaicResult { source = chinese ? "拼接成片" : "Mosaic result" }
        else if model.isShowingMosaicPreview { source = chinese ? "拼接预览" : "Mosaic preview" }
        else if model.isShowingCurrentResult { source = chinese ? "当前成片" : "Current result" }
        else if model.isShowingLatestDeepSkyResult { source = chinese ? "堆栈成片" : "Stack result" }
        else if model.isShowingSelectedOriginal || currentURL == model.selectedAsset?.originalURL { source = chinese ? "单张原片" : "Single frame" }
        else { source = chinese ? "预览" : "Preview" }
        // Native/FITS canvases render display pixels. No linear sample claim is
        // made from an extension or a display TIFF's bit depth.
        return CanvasHUDInfo(fileName: displayedURL?.lastPathComponent ?? model.localized(.noImage),
                             dimensions: "", source: source, domain: chinese ? "显示域" : "Display")
    }

    private var loadingLabel: String? {
        if model.isProcessing { return model.progressMessage ?? (chinese ? "处理中…" : "Processing…") }
        if model.isRawPreviewUpdating || interaction.loading { return chinese ? "更新预览…" : "Updating preview…" }
        return nil
    }

    @ViewBuilder private var sourceMenu: some View {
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
            Button(chinese ? "单张原片" : "Single frame") { model.showSelectedOriginal() }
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

    @ViewBuilder private var overlayMenu: some View {
        if model.isShowingMosaicPreview || model.isShowingMosaicResult {
            Toggle(chinese ? "配准星点（\(alignmentStars.count)）" : "Alignment stars (\(alignmentStars.count))", isOn: $showAlignmentStars)
                .disabled(alignmentStars.isEmpty)
                .help(alignmentStars.isEmpty ? (chinese ? "当前结果没有配准星点" : "This result contains no alignment stars") : (chinese ? "显示配准星点位置" : "Show alignment star positions"))
                .accessibilityIdentifier("mosaic.overlay")
        }
        if model.artifactMarkedPreviewURL != nil {
            Toggle(model.localized(.markedPreview), isOn: $showArtifactMarkedPreview)
        }
        if alignmentStars.isEmpty && model.artifactMarkedPreviewURL == nil {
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
    private var commands: CanvasCommandActions {
        CanvasCommandActions(canPerform: { interaction.acceptsCommands },
                             fit: { if interaction.acceptsCommands { fit() } },
                             actualSize: { if interaction.acceptsCommands { actualSize() } },
                             zoomIn: { if interaction.acceptsCommands { zoomIn() } },
                             zoomOut: { if interaction.acceptsCommands { zoomOut() } },
                             toggleZoom: { if interaction.acceptsCommands { toggleZoom() } },
                             toggleComparison: { if interaction.acceptsCommands, comparisonURL != nil { comparing.toggle() } })
    }

    private var previousResult: URL? {
        if let input = ResultComparisonHistory.finishingInput(current: currentURL, operations: model.project.editGraph.operations) { return input }
        guard currentURL == model.latestDeepSkyResultURL else { return nil }
        return model.project.editGraph.operations.reversed().compactMap { operation -> URL? in
            guard operation.isEnabled, operation.parameters["mode"] == "deepSkyRecipe",
                  let path = operation.parameters["output"], !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            return url != currentURL && FileManager.default.fileExists(atPath: path) ? url : nil
        }.first
    }
    private var comparisonHistorySources: ResultComparisonSources? {
        guard let current = currentURL, let reference = previousResult else { return nil }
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
private struct WorkspaceDisplayImage: View {
    let url: URL
    @ObservedObject var preview: PhotoAdjustmentPreview
    @ObservedObject var curves: InteractiveCurvePreview
    @ObservedObject var edits: PhotoAdjustmentDraft
    let input: URL?
    let allowsDraft: Bool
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
                           decodedImage: curve?.image ?? (curve == nil ? draft?.image : nil),
                           decodedSize: curve == nil ? draft?.sourceSize : nil,
                           samplePoint: samplePoint, alignmentStars: alignmentStars)
    }
}
