import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

/// Drafts are lightweight parameters, scoped to a project and a particular
/// input node. The display proxy is never a candidate for full-size export.
struct AdjustmentTarget: Hashable {
    let project: UUID
    let asset: UUID?
    let layer: UUID?
    let operation: UUID?
    let input: URL
}

enum AdjustmentTool: Equatable {
    case photo, curve, stretch, develop, background, normalize

    func name(chinese: Bool) -> String {
        switch self {
        case .photo: chinese ? "基础调整" : "basic edits"
        case .curve: chinese ? "曲线" : "curve"
        case .stretch: chinese ? "拉伸" : "stretch"
        case .develop: chinese ? "深空显影" : "development"
        case .background: chinese ? "背景校正" : "background correction"
        case .normalize: chinese ? "信号归一化" : "normalization"
        }
    }
}

enum AdjustmentValues: Equatable {
    case photo(PhotoAdjustments)
    case curve([CurveEditorPoint], CurveChannel)
    case tone(TonePreviewSettings)

    var tool: AdjustmentTool {
        switch self {
        case .photo: .photo
        case .curve: .curve
        case .tone(.stretch): .stretch
        case .tone(.develop): .develop
        case .tone(.background): .background
        case .tone(.normalize): .normalize
        }
    }
}

struct PendingAdjustment: Equatable {
    let target: AdjustmentTarget
    let source: URL
    let version: PreviewFileVersion?
    let canvasVersion: PreviewFileVersion?
    var values: AdjustmentValues
}

@MainActor
final class AdjustmentWorkspace {
    // No bitmap, engine session or file handle is retained when browsing.
    var parked: [AdjustmentTarget: PendingAdjustment] = [:]
    var current: PendingAdjustment?
    var applying = false
}

extension PhotonStackWorkspaceModel {
    var adjustmentTarget: AdjustmentTarget? {
        guard let input = currentInputURL else { return nil }
        // Selecting another frame changes where “Show original” leads. It
        // does not change the owner of a stack, mosaic or specific layer.
        let layer = canvasMode == .layerComposite ? activeLayer : nil
        let owner: UUID?
        if let layer {
            owner = layer.parameters["assetID"].flatMap(UUID.init(uuidString:))
        } else if let id = previewOperationID,
                  let op = project.editGraph.operations.last(where: { $0.id == id }),
                  op.kind == .stack || op.kind == .mosaic {
            owner = nil
        } else {
            owner = selectedAssetID
        }
        return AdjustmentTarget(project: project.id, asset: owner, layer: layer?.id,
                                operation: previewOperationID, input: input)
    }

    var hasWorkspaceDrafts: Bool { pendingTool != nil || !adjustments.parked.isEmpty }

    var exportSourceTitle: String {
        guard committedExportChoice != nil else { return sourceDescription }
        return sourceDescription + (language == .simplifiedChinese ? " · 不含试调" : " · Unapplied edits excluded")
    }

    // A standalone master may already be stacked or calibrated. The selected
    // source only represents one exposure in the context of a sequence.
    private var isStandaloneImage: Bool {
        guard project.assets.count == 1, let asset = project.assets.first,
              asset.kind == .fits || asset.kind == .tiff,
              !usesMosaicWorkflow, asset.role != .mosaic, asset.mosaicFolder == nil,
              (project.deepSkySettings?.lastReport?.inputCount ?? 0) <= 1 else { return false }
        return !project.artifacts.contains { $0.kind == .rawSequence && $0.frames.count > 1 }
            && !project.editGraph.operations.contains {
                ($0.kind == .stack || $0.kind == .mosaic) && $0.parameters["output"] != nil
            }
    }

    var selectedSourceTitle: String {
        let zh = language == .simplifiedChinese
        return isStandaloneImage ? (zh ? "当前图像" : "Current image") : (zh ? "单张原片" : "Single frame")
    }

    private var sourceDescription: String {
        let zh = language == .simplifiedChinese
        if canvasMode == .layerComposite { return zh ? "图层合成" : "Layer composite" }
        if isShowingMosaicResult { return zh ? "拼接成片" : "Mosaic result" }
        if isShowingMosaicPreview { return zh ? "拼接预览" : "Mosaic preview" }
        if isShowingLatestDeepSkyResult { return zh ? "堆栈成片" : "Stack result" }
        if isShowingSelectedOriginal { return selectedSourceTitle }
        if previewOperationID != nil || isShowingCurrentResult { return zh ? "已应用的后期版本" : "Applied edits" }
        return zh ? "当前图像" : "Current image"
    }

    var exportActionTitle: String {
        let zh = language == .simplifiedChinese
        if pendingTool != nil { return zh ? "选择导出版本…" : "Choose version…" }
        if isShowingSelectedOriginal {
            if isStandaloneImage { return zh ? "导出当前图像…" : "Export current image…" }
            return zh ? "导出单张原片…" : "Export single frame…"
        }
        if isShowingMosaicPreview { return zh ? "导出拼接预览…" : "Export mosaic preview…" }
        return zh ? "导出成片…" : "Export image…"
    }

    var adjustmentChangedMessage: String {
        language == .simplifiedChinese
            ? "来源文件已更改，原调整没有套用。请检查新图像后重新调整。"
            : "The source changed. The earlier edits were not applied. Inspect the new image before editing."
    }

    var pendingAdjustmentMessage: String {
        let zh = language == .simplifiedChinese
        let tool = pendingTool?.name(chinese: zh) ?? (zh ? "调整" : "edits")
        return zh ? "「\(tool)」尚未应用。请先应用或取消预览。"
            : "Pending \(tool). Apply or cancel the preview first."
    }

    /// Only publish on tool transitions. A slider drag can update these
    /// values many times per second without invalidating the whole workspace.
    @discardableResult
    func stageAdjustment(_ values: AdjustmentValues, source: URL) -> Bool {
        guard let target = adjustmentTarget else { return false }
        if var current = adjustments.current {
            guard current.target == target, current.source == source else { return false }
            if current.values.tool == .photo && values.tool != .photo {
                errorMessage = pendingAdjustmentMessage
                return false
            }
            guard sourceIsCurrent(current) else {
                invalidateChangedAdjustment()
                return false
            }
            current.values = values
            adjustments.current = current
        } else {
            let version = PreviewFileVersion(source.path)
            adjustments.current = .init(target: target, source: source, version: version,
                canvasVersion: source == target.input ? version : PreviewFileVersion(target.input.path), values: values)
        }
        if pendingTool != values.tool { pendingTool = values.tool }
        return true
    }

    private func sourceIsCurrent(_ draft: PendingAdjustment) -> Bool {
        guard draft.target == adjustmentTarget else { return false }
        if case let .tone(settings) = draft.values,
           settings.source(input: draft.target.input, master: visibleScientificMaster) != draft.source { return false }
        let version = PreviewFileVersion(draft.source.path)
        if draft.source != draft.target.input && PreviewFileVersion(draft.target.input.path) != draft.canvasVersion { return false }
        return draft.version == version && (version != nil || !processingService.requiresExistingInputFiles)
    }

    @discardableResult
    func validatePendingAdjustment() -> Bool {
        guard let draft = adjustments.current else { return pendingTool == nil }
        guard sourceIsCurrent(draft) else {
            invalidateChangedAdjustment()
            return false
        }
        return true
    }

    private func invalidateChangedAdjustment() {
        discardPendingAdjustment()
        errorMessage = adjustmentChangedMessage
    }

    func clearPendingValues(for tool: AdjustmentTool? = nil) {
        guard tool == nil || pendingTool == tool else { return }
        adjustments.current = nil
        if pendingTool != nil { pendingTool = nil }
        endExportChoice()
    }

    func discardPendingAdjustment() {
        let curve = pendingTool == .curve
        clearPendingValues()
        resetPhotoDraft()
        cancelCurvePreview()
        if curve { parameters.resetCurve() }
    }

    func parkAdjustment() {
        guard let draft = adjustments.current else { return }
        if !adjustments.applying { adjustments.parked[draft.target] = draft }
        discardPendingAdjustment()
    }

    /// Removed or manually relinked inputs cannot regain a previous draft.
    /// Retain drafts for every independent source still in the project.
    func retireDrafts(assets: Set<UUID>, layers: Set<UUID> = [], operations: Set<UUID> = []) {
        func isRetired(_ target: AdjustmentTarget) -> Bool {
            target.asset.map(assets.contains) == true || target.layer.map(layers.contains) == true ||
                target.operation.map(operations.contains) == true
        }
        if let draft = adjustments.current, isRetired(draft.target) { discardPendingAdjustment() }
        adjustments.parked = adjustments.parked.filter { !isRetired($0.key) }
    }

    /// Selection actions call this synchronously. The root also observes node
    /// changes for layer selection and programmatic navigation.
    func synchronizeAdjustmentTarget() {
        let target = adjustmentTarget
        if let current = adjustments.current {
            guard current.target != target else { return }
            parkAdjustment()
        }
        guard !hasActiveProcessing, let target, let saved = adjustments.parked.removeValue(forKey: target) else { return }
        restoreAdjustment(saved)
    }

    private func restoreAdjustment(_ draft: PendingAdjustment) {
        guard sourceIsCurrent(draft) else {
            errorMessage = adjustmentChangedMessage
            return
        }
        switch draft.values {
        case .photo(let edits):
            photoDraft.settings = edits
            markPhotoDraft(for: draft.target.input)
            photoPreview.schedule(input: draft.target.input, settings: edits)
        case let .curve(points, channel):
            parameters.curveChannel = channel
            parameters.replaceCurvePoints(points)
            scheduleCurvePreview(points: points)
        case .tone(let settings):
            if case .stretch(let target) = settings { parameters.stretchTargetBackground = target }
            liveTone.request(settings, model: self)
        }
    }

    var canApplyPendingAdjustment: Bool {
        guard canModifyWorkspaceProducts, canProcessCurrentInput, !editGraphNeedsReplay,
              let draft = adjustments.current, draft.target == adjustmentTarget else { return false }
        if case let .photo(settings) = draft.values { return !settings.isNeutral && PhotoAdjustments.supports(draft.target.input) }
        return true
    }

    /// Use exactly the settings associated with the last request, including
    /// when the matching preview frame has not arrived yet.
    func applyPendingAdjustment(then completion: (@MainActor () -> Void)? = nil) {
        guard canApplyPendingAdjustment, validatePendingAdjustment(), let draft = adjustments.current else { return }
        let priorJob = latestJob?.id
        let priorOperation = previewOperationID
        let priorSelection = selectedAssetID
        adjustments.applying = true
        clearPendingValues()
        if draft.values.tool == .photo { resetPhotoDraft() }
        launch {
            defer { self.adjustments.applying = false }
            guard self.sourceIsCurrent(draft) else { self.errorMessage = self.adjustmentChangedMessage; return }
            switch draft.values {
            case .photo(let edits):
                await self.applyPhotoAdjustment(edits, input: draft.target.input)
            case let .curve(points, channel):
                self.parameters.curveChannel = channel
                self.parameters.replaceCurvePoints(points)
                await self.applyCurvePreview(inputOverride: draft.target.input)
            case .tone(.stretch(let target)):
                self.parameters.stretchTargetBackground = target
                await self.autoStretchPreview()
            case .tone(.develop(let settings)):
                await self.astroDevelopPreview(settings: settings)
            case let .tone(.background(grid, divide, strength, preserve, protect)):
                await self.backgroundPreview(model: grid ? "grid" : "global", mode: divide ? "divide" : "subtract",
                                             strength: strength, preserveBrightness: preserve, protectBrightTargets: protect)
            case let .tone(.normalize(target, scale)):
                await self.normalizePreview(targetBackground: target, targetScale: scale)
            }
        }
        guard let task = activeTask else { adjustments.applying = false; restoreAdjustment(draft); return }
        Task { @MainActor [weak self] in
            await task.value
            guard let self, self.project.id == draft.target.project else { return }
            if self.latestJob?.id != priorJob, self.latestJob?.status == .succeeded,
               let applied = self.previewOperationID, applied != priorOperation,
               self.project.editGraph.operations.last?.id == applied,
               self.selectedAssetID == priorSelection, !self.hasActiveProcessing {
                completion?()
            } else if self.adjustmentTarget == draft.target, self.pendingTool == nil {
                if self.hasActiveProcessing { self.adjustments.parked[draft.target] = draft }
                else { self.restoreAdjustment(draft) }
            }
        }
    }

    /// Consent is scoped to one save panel, one source version and one exact
    /// draft. A cancelled sheet or changed draft cannot authorize a later save.
    @discardableResult
    func chooseCommittedExport() -> Bool {
        guard canRequestImageExport, validatePendingAdjustment(), let current = adjustments.current else { return false }
        committedExportChoice = current
        return true
    }

    func endExportChoice() {
        if committedExportChoice != nil { committedExportChoice = nil }
    }

    @discardableResult
    func validateExportVersion() -> Bool {
        if let choice = committedExportChoice {
            guard choice == adjustments.current, sourceIsCurrent(choice) else {
                errorMessage = adjustmentChangedMessage
                return false
            }
        } else if pendingTool != nil || hasPendingPhotoEdit || liveTone.active || interactiveCurve.frame != nil {
            errorMessage = pendingAdjustmentMessage
            return false
        }
        return true
    }
}

extension PhotonStackWorkspaceModel {
    var unsavedDraftWarning: String {
        guard hasWorkspaceDrafts else { return "" }
        return language == .simplifiedChinese
            ? "\n\n未应用的调整只在当前工作区保留。保存项目只会保存已应用的步骤。取消可返回继续调整。"
            : "\n\nUnapplied edits stay in this workspace only. Saving the project keeps applied steps. Cancel to resume editing."
    }
}

struct AdjustmentExportDecision: ViewModifier {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var presented: Bool
    let showSettings: @MainActor () -> Void

    @State private var action: Selection?
    private enum Selection { case apply, committed }

    func body(content: Content) -> some View {
        content.sheet(isPresented: $presented, onDismiss: completeChoice) {
            let zh = model.language == .simplifiedChinese
            let name = model.pendingTool?.name(chinese: zh) ?? (zh ? "调整" : "edits")
            VStack(alignment: .leading, spacing: 16) {
                Text(zh ? "导出哪个版本？" : "Which version should be exported?")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.exportSourceTitle).font(.headline)
                    if let source = model.adjustments.current?.source {
                        Text(source.lastPathComponent)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .help(source.path)
                    }
                }
                Divider()
                option(title: zh ? "应用并导出…" : "Apply and export…",
                       note: zh ? "先将「\(name)」写入编辑历史，再按最新调整导出。"
                           : "Add the pending \(name) to history and export the updated image.",
                       identifier: "export.apply-draft", selection: .apply)
                    .disabled(!model.canApplyPendingAdjustment)
                option(title: zh ? "导出已应用版本…" : "Export last applied version…",
                       note: zh ? "保留本次试调。导出的图像不含「\(name)」的试调效果。"
                           : "Keep your draft available. The export excludes the pending \(name).",
                       identifier: "export.committed", selection: .committed)
                HStack {
                    Spacer()
                    Button(zh ? "返回调整" : "Return to edits") { presented = false }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("export.return")
                }
            }
            .padding(22).frame(width: 472, alignment: .leading)
        }
    }

    private func option(title: String, note: String, identifier: String, selection: Selection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(title) {
                action = selection
                presented = false
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier(identifier)
            .accessibilityHint(note)
            Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // Open the format sheet only after the version sheet releases its window.
    private func completeChoice() {
        let choice = action
        action = nil
        switch choice {
        case .apply: model.applyPendingAdjustment(then: showSettings)
        case .committed:
            if model.chooseCommittedExport() { showSettings() }
        case nil: model.endExportChoice()
        }
    }
}
