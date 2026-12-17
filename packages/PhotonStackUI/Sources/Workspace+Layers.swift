import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import CoreImage

extension PhotonStackWorkspaceModel {
    public func previewLayerStack() async {
        guard canPreviewVisibleLayerStack else {
            errorMessage = localized(.missingWorkspaceSourceError)
            return
        }
        await runLocalJob(title: "Preview Layer Stack", kind: .preview) {
            let visibleLayers = self.visiblePreviewLayers
            guard visibleLayers.isEmpty == false else {
                throw LayerStackPreviewError.noVisibleLayers
            }

            let output = self.makePreviewOutput(prefix: "layer-stack", extension: "png")
            let masks = self.previewMasks(visibleLayers)
            try await Task.detached(priority: .userInitiated) {
                try LayerRenderer.renderLayerStack(layers: visibleLayers, output: output, format: .RGBA8, maskInputURLs: masks)
            }.value
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output, canvasMode: .layerComposite)
            return "Layer stack preview: \(output.path)"
        }
    }

    func waitForLayerStackPreview() async { await layerPreviewTask?.value }

    @discardableResult
    func refreshVisibleLayerStackPreview(
        trackHistory: Bool = false,
        allowWhileProcessing: Bool = false,
        onFailure: (() -> Void)? = nil
    ) -> Bool {
        guard allowWhileProcessing || isProcessing == false else {
            return false
        }
        let visibleLayers = visiblePreviewLayers
        if let unavailableLayer = visibleLayers.first(where: {
            isLayerInputAvailable($0) == false || isLayerMaskInputAvailable($0) == false
        }) {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(unavailableLayer.name)"
            return false
        }
        guard let firstURL = visibleLayers.first?.inputURL
            ?? emptyLayerStackSourceLayer?.inputURL
        else {
            previewURL = nil
            previewOperationID = nil
            editGraphNeedsReplay = false
            canvasMode = .sourcePreview
            histogram = nil
            curveReferenceHistogram = nil
            artifactTrailReport = nil
            cloudRegionReport = nil
            detectedStarCount = nil
            replaceMarkedPreview(nil)
            commandOutput = "\(localized(.previewLayerStack)): 0"
            errorMessage = nil
            return true
        }

        let output = makeCachedPreviewOutput(
            prefix: visibleLayers.isEmpty ? "layer-stack-empty" : "layer-stack-live",
            input: firstURL,
            parameters: [
                "layers": visibleLayers.isEmpty ? "empty" : layerStackSignature(visibleLayers),
            ]
        )

        layerPreviewGeneration += 1
        let revision = layerPreviewGeneration
        layerPreviewTask?.cancel()
        let projectID = project.id
        let selection = selectedAssetID
        let layers = project.layers
        let masks = previewMasks(visibleLayers)
        layerPreviewTask = Task {
            defer { if revision == layerPreviewGeneration { layerPreviewTask = nil } }
            do {
                try await Task.sleep(for: .milliseconds(32))
                try await layerPreviewWorker.render {
                    if visibleLayers.isEmpty {
                        try LayerRenderer.renderEmptyLayerStack(sourceURL: firstURL, output: output, format: .RGBA8)
                    } else {
                        try LayerRenderer.renderLayerStack(layers: visibleLayers, output: output, format: .RGBA8, maskInputURLs: masks)
                    }
                }
                try Task.checkCancellation()
                guard revision == layerPreviewGeneration, project.id == projectID,
                      selectedAssetID == selection, project.layers == layers,
                      previewMasks(visibleLayers) == masks else { return }
                setPreview(output, trackHistory: trackHistory, canvasMode: .layerComposite)
                commandOutput = "\(localized(.previewLayerStack)): \(visibleLayers.count)"
                errorMessage = nil
                triggerAutosave()
            } catch {
                guard !Task.isCancelled, revision == layerPreviewGeneration,
                      project.id == projectID, project.layers == layers else { return }
                if onFailure != nil || processingService.requiresExistingInputFiles {
                    if let onFailure {
                        onFailure()
                    } else {
                        // A destructive source/artifact change cannot be rolled
                        // back here; never leave its obsolete composite visible.
                        previewURL = nil
                        previewOperationID = nil
                        editGraphNeedsReplay = false
                        artifactTrailReport = nil
                        cloudRegionReport = nil
                        detectedStarCount = nil
                        replaceMarkedPreview(nil)
                        histogram = nil
                        curveReferenceHistogram = nil
                    }
                    errorMessage = processingErrorMessage(error)
                    triggerAutosave()
                } else {
                    canvasMode = .layerComposite
                }
            }
        }
        return true
    }

    @discardableResult
    private func performLayerCompositeMutation(_ mutation: () -> Void) -> Bool {
        let projectSnapshot = project
        let activeLayerSnapshot = activeLayerID
        let previewHistorySnapshot = history.previews
        let redoSnapshot = history.forward
        let errorMessageSnapshot = errorMessage

        mutation()
        let expectedGeneration = projectChangeGeneration + 1
        let rollback = {
            guard self.projectChangeGeneration == expectedGeneration else { return }
            self.project = projectSnapshot
            self.activeLayerID = activeLayerSnapshot
            self.history.previews = previewHistorySnapshot
            self.history.forward = redoSnapshot
        }
        guard refreshVisibleLayerStackPreview(onFailure: processingService.requiresExistingInputFiles ? rollback : nil) else {
            if processingService.requiresExistingInputFiles == false {
                canvasMode = .layerComposite
                errorMessage = errorMessageSnapshot
                triggerAutosave()
                return true
            }
            project = projectSnapshot
            activeLayerID = activeLayerSnapshot
            history.previews = previewHistorySnapshot
            history.forward = redoSnapshot
            return false
        }
        triggerAutosave()
        return true
    }

    func reconcileLayerCompositeAfterProjectMutation(layerStackChanged: Bool) {
        guard layerStackChanged, canvasMode == .layerComposite else {
            errorMessage = nil
            return
        }

        errorMessage = nil
        guard refreshVisibleLayerStackPreview() == false else {
            return
        }

        previewURL = nil
        previewOperationID = nil
        editGraphNeedsReplay = false
        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
    }

    public func previewArtifact(_ artifact: ProcessingArtifact) {
        guard canModifyWorkspaceProducts,
              project.artifacts.contains(where: { $0.id == artifact.id })
        else {
            return
        }
        guard let url = artifact.previewURL else {
            return
        }
        guard rejectUnavailableWorkspaceURL(url, name: artifact.name) == false else {
            return
        }
        history.beginBrowsing(from: currentPreviewHistoryState())
        activeLayerID = nil
        setPreview(url, trackHistory: false, canvasMode: .sourcePreview)
        synchronizeAdjustmentTarget()
        triggerAutosave()
    }

    public func previewLayer(_ layer: ProcessingLayer) {
        selectLayer(layer)
    }

    public func selectLayer(_ layer: ProcessingLayer) {
        guard canModifyWorkspaceProducts,
              project.layers.contains(where: { $0.id == layer.id })
        else {
            return
        }
        guard let url = layer.inputURL else {
            return
        }
        guard rejectUnavailableWorkspaceURL(url, name: layer.name) == false else {
            return
        }
        history.beginBrowsing(from: currentPreviewHistoryState())
        if layer.kind == .mask {
            activeLayerID = layer.id
            setPreview(url, trackHistory: false, canvasMode: .sourcePreview)
            synchronizeAdjustmentTarget()
            commandOutput = "\(localized(.activeLayerLabel)): \(layer.name)"
            triggerAutosave()
        } else {
            activeLayerID = layer.id
            canvasMode = .layerComposite
            _ = refreshVisibleLayerStackPreview()
            commandOutput = "\(localized(.activeLayerLabel)): \(layer.name)"
            triggerAutosave()
        }
    }

    public func createLayer(from asset: PhotonStackAsset) {
        guard canModifyWorkspaceProducts,
              project.assets.contains(where: { $0.id == asset.id }),
              rejectMissingAsset(in: [asset]) == false
        else {
            return
        }
        let layer = ProcessingLayer(
            name: asset.displayName,
            kind: .baseImage,
            inputURL: asset.originalURL,
            parameters: [
                "source": "asset",
                "assetID": asset.id.uuidString,
            ]
        )
        _ = performLayerCompositeMutation {
            appendPreviewHistoryState()
            project.appendLayer(layer)
            activeLayerID = layer.id
        }
    }

    public func createLayer(from artifact: ProcessingArtifact) {
        guard canModifyWorkspaceProducts,
              project.artifacts.contains(where: { $0.id == artifact.id }),
              let previewURL = artifact.previewURL
        else {
            return
        }
        guard rejectUnavailableWorkspaceURL(previewURL, name: artifact.name) == false else {
            return
        }
        guard canCreateLayer(from: artifact) else {
            return
        }
        let layer = ProcessingLayer(
            name: artifact.name,
            kind: layerKind(for: artifact.kind),
            sourceArtifactID: artifact.id,
            inputURL: previewURL,
            parameters: [
                "source": "artifact",
                "artifactKind": artifact.kind.rawValue,
            ]
        )
        if layer.kind == .mask {
            appendPreviewHistoryState()
            project.appendLayer(layer)
            activeLayerID = layer.id
            setPreview(previewURL, trackHistory: false, canvasMode: .sourcePreview)
            triggerAutosave()
        } else {
            _ = performLayerCompositeMutation {
                appendPreviewHistoryState()
                project.appendLayer(layer)
                activeLayerID = layer.id
            }
        }
    }

    public func deleteProcessingLayer(_ layerID: ProcessingLayer.ID) {
        guard canModifyWorkspaceProducts,
              let index = project.layers.firstIndex(where: { $0.id == layerID })
        else {
            return
        }

        _ = performLayerCompositeMutation {
            appendPreviewHistoryState()
            let removedLayer = project.layers[index]
            let survivingParentID = removedLayer.parameters["sourceLayerID"]
                .flatMap(UUID.init(uuidString:))
                .flatMap { parentID in
                    project.layers.contains(where: { $0.id == parentID && $0.id != layerID }) ? parentID : nil
                }
            project.layers.remove(at: index)

            for childIndex in project.layers.indices
            where project.layers[childIndex].parameters["sourceLayerID"] == layerID.uuidString {
                if let survivingParentID, survivingParentID != project.layers[childIndex].id {
                    project.layers[childIndex].parameters["sourceLayerID"] = survivingParentID.uuidString
                } else {
                    project.layers[childIndex].parameters.removeValue(forKey: "sourceLayerID")
                }
            }

            if activeLayerID == layerID {
                activeLayerID = preferredActiveLayerID(near: index)
            }
            project.updatedAt = Date()
        }
    }

    func preferredActiveLayerID(near removedIndex: Int) -> ProcessingLayer.ID? {
        func nearestID(in candidates: [(offset: Int, element: ProcessingLayer)]) -> ProcessingLayer.ID? {
            candidates.min { lhs, rhs in
                let lhsDistance = abs(lhs.offset - removedIndex)
                let rhsDistance = abs(rhs.offset - removedIndex)
                if lhsDistance == rhsDistance {
                    return lhs.offset > rhs.offset
                }
                return lhsDistance < rhsDistance
            }?.element.id
        }

        let indexedLayers = Array(project.layers.enumerated())
        return nearestID(in: indexedLayers.filter {
            $0.element.kind != .mask && isLayerInputAvailable($0.element)
        }) ?? nearestID(in: indexedLayers.filter { isLayerInputAvailable($0.element) })
    }

    public func layerIsVisible(_ layerID: ProcessingLayer.ID) -> Bool {
        project.layers.first { $0.id == layerID }?.isVisible ?? false
    }

    public func canShowLayer(_ layerID: ProcessingLayer.ID) -> Bool {
        guard let layer = project.layers.first(where: { $0.id == layerID }),
              layer.kind != .mask,
              isLayerInputAvailable(layer),
              isLayerMaskInputAvailable(layer)
        else {
            return false
        }
        return editOperation(for: layer)?.isEnabled != false
    }

    public func layerOpacity(_ layerID: ProcessingLayer.ID) -> Double {
        project.layers.first { $0.id == layerID }?.opacity ?? 1.0
    }

    enum LayerSliderValue {
        case opacity(Double), maskDensity(Double), maskFeather(Double)
    }

    func commitLayerSlider(_ value: LayerSliderValue, to id: ProcessingLayer.ID) {
        guard canModifyWorkspaceProducts, let index = project.layers.firstIndex(where: { $0.id == id }) else { return }
        let previous = project.layers
        var adjusted = previous[index]
        guard adjusted.kind != .mask, isLayerInputAvailable(adjusted), isLayerMaskInputAvailable(adjusted) else { return }
        switch value {
        case let .opacity(value):
            guard value.isFinite else { return }
            adjusted.opacity = min(max(0, value), 1)
        case let .maskDensity(value):
            guard value.isFinite, adjusted.maskArtifactID != nil else { return }
            let density = min(max(0, value), 1)
            guard density != layerMaskDensity(id) else { return }
            adjusted.parameters["maskDensity"] = String(density)
        case let .maskFeather(value):
            guard value.isFinite, let size = layerMaskPixelSize(id) else { return }
            let dimension = max(1, min(size.width, size.height))
            let fraction = min(max(0, value / dimension), 0.1)
            guard fraction != (adjusted.parameters["maskFeatherFraction"].flatMap(Double.init) ?? 0) else { return }
            adjusted.parameters["maskFeatherFraction"] = String(fraction)
        }
        guard adjusted != previous[index] else { return }
        let visible = visiblePreviewLayers.map { $0.id == id ? adjusted : $0 }
        guard let source = visible.first?.inputURL ?? emptyLayerStackSourceLayer?.inputURL else { return }
        if let missing = visible.first(where: { !isLayerInputAvailable($0) || !isLayerMaskInputAvailable($0) }) {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(missing.name)"
            return
        }
        let projectID = project.id
        let masks = previewMasks(visible)
        let history = currentPreviewHistoryState()
        let output = makePreviewOutput(prefix: "layer-stack-live", extension: "png")
        launch {
            await self.runLocalJob(title: "Preview Layer Stack", kind: .preview) {
                var committed = false
                defer { if !committed { try? FileManager.default.removeItem(at: output) } }
                try await Task.detached(priority: .userInitiated) {
                    if visible.isEmpty {
                        try LayerRenderer.renderEmptyLayerStack(sourceURL: source, output: output, format: .RGBA8)
                    } else {
                        try LayerRenderer.renderLayerStack(layers: visible, output: output, format: .RGBA8, maskInputURLs: masks)
                    }
                }.value
                try Task.checkCancellation()
                guard self.project.id == projectID, self.project.layers == previous, self.previewMasks(visible) == masks
                else { throw CancellationError() }
                self.appendPreviewHistoryState(history)
                self.project.layers[index] = adjusted
                self.project.updatedAt = Date()
                self.setPreview(output, trackHistory: false, canvasMode: .layerComposite)
                self.triggerAutosave()
                committed = true
                return "\(self.localized(.previewLayerStack)): \(visible.count)"
            }
        }
    }

    public func layerBlendMode(_ layerID: ProcessingLayer.ID) -> ProcessingLayerBlendMode {
        project.layers.first { $0.id == layerID }?.blendMode ?? .normal
    }

    public func layerMaskArtifact(_ layerID: ProcessingLayer.ID) -> ProcessingArtifact? {
        guard let artifactID = project.layers.first(where: { $0.id == layerID })?.maskArtifactID else {
            return nil
        }
        return project.artifacts.first { $0.id == artifactID && $0.kind == .mask }
    }

    public func layerMaskIsInverted(_ layerID: ProcessingLayer.ID) -> Bool {
        project.layers.first(where: { $0.id == layerID })?.parameters["maskInverted"] == "true"
    }

    public func layerMaskDensity(_ layerID: ProcessingLayer.ID) -> Double {
        let value = project.layers.first(where: { $0.id == layerID })?.parameters["maskDensity"]
            .flatMap(Double.init) ?? 1
        return ProcessingLimits.normalizedFinite(value, in: 0...1, fallback: 1)
    }

    public func layerMaskPixelSize(_ layerID: ProcessingLayer.ID) -> CGSize? {
        guard let url = layerMaskArtifact(layerID)?.previewURL,
              let size = imagePixelSize(at: url)
        else {
            return nil
        }
        return CGSize(width: size.width, height: size.height)
    }

    public func layerMaskFeatherRadius(_ layerID: ProcessingLayer.ID) -> Double {
        guard let layer = project.layers.first(where: { $0.id == layerID }),
              let size = layerMaskPixelSize(layerID)
        else {
            return 0
        }
        let fraction = ProcessingLimits.normalizedFinite(
            layer.parameters["maskFeatherFraction"].flatMap(Double.init) ?? 0,
            in: 0...0.1,
            fallback: 0
        )
        return fraction * min(size.width, size.height)
    }

    public func setLayerMaskInverted(_ layerID: ProcessingLayer.ID, inverted: Bool) {
        guard canModifyWorkspaceProducts,
              let layer = project.layers.first(where: { $0.id == layerID }),
              isLayerMaskInputAvailable(layer),
              layerMaskIsInverted(layerID) != inverted
        else {
            return
        }
        setLayerMaskParameter(
            layerID,
            key: "maskInverted",
            value: String(inverted),
            trackHistory: true
        )
    }

    public func beginLayerMaskAdjustment(_ layerID: ProcessingLayer.ID) {
        guard canModifyWorkspaceProducts,
              project.layers.contains(where: {
            $0.id == layerID && $0.kind != .mask && $0.maskArtifactID != nil && isLayerMaskInputAvailable($0)
        }) else {
            return
        }
        guard pendingLayerMaskAdjustment?.layerID != layerID else {
            return
        }
        pendingLayerOpacityAdjustment = nil
        pendingLayerMaskAdjustment = LayerAdjustmentSession(
            layerID: layerID,
            historyState: currentPreviewHistoryState()
        )
    }

    public func endLayerMaskAdjustment(_ layerID: ProcessingLayer.ID) {
        guard pendingLayerMaskAdjustment?.layerID == layerID else {
            return
        }
        pendingLayerMaskAdjustment = nil
    }

    public func setLayerMaskDensity(_ layerID: ProcessingLayer.ID, density: Double) {
        guard canModifyWorkspaceProducts else {
            return
        }
        let adjustment = pendingLayerMaskAdjustment.flatMap { $0.layerID == layerID ? $0 : nil }
        if setLayerMaskParameter(
            layerID,
            key: "maskDensity",
            value: String(ProcessingLimits.normalizedFinite(
                density,
                in: 0...1,
                fallback: layerMaskDensity(layerID)
            )),
            historyState: adjustment?.historyState
        ), adjustment != nil {
            pendingLayerMaskAdjustment = nil
        }
    }

    public func setLayerMaskFeatherRadius(_ layerID: ProcessingLayer.ID, radius: Double) {
        guard canModifyWorkspaceProducts,
              radius.isFinite,
              let size = layerMaskPixelSize(layerID)
        else {
            return
        }
        let minimumDimension = max(1, min(size.width, size.height))
        let fraction = min(max(radius / minimumDimension, 0), 0.1)
        let adjustment = pendingLayerMaskAdjustment.flatMap { $0.layerID == layerID ? $0 : nil }
        if setLayerMaskParameter(
            layerID,
            key: "maskFeatherFraction",
            value: String(fraction),
            historyState: adjustment?.historyState
        ), adjustment != nil {
            pendingLayerMaskAdjustment = nil
        }
    }

    /// Interactive edits render both products before publishing either. The
    /// layer, mask and undo history change together in a single main-actor turn.
    func saveMaskBrushEdits(_ strokes: [MaskBrushStroke], session: MaskBrushSession) async -> Bool {
        let zh = language == .simplifiedChinese
        let changed = zh ? "图层或蒙版已更改。请重新打开画笔，核对来源后再编辑。"
            : "The layer or mask changed. Reopen the brush and check the source before editing."
        let edits = strokes.filter { !$0.points.isEmpty && $0.opacity > 0 }
        guard !Task.isCancelled, !edits.isEmpty, canModifyWorkspaceProducts, layerPreviewTask == nil,
              session.matches(self), let index = project.layers.firstIndex(where: { $0.id == session.layer.id }),
              let original = layerMaskArtifact(session.layer.id) else {
            errorMessage = changed
            return false
        }
        guard pendingTool == nil else { errorMessage = pendingAdjustmentMessage; return false }
        let layers = project.layers
        let visible = visiblePreviewLayers
        let masks = previewMasks(visible)
        let output = makePreviewOutput(prefix: "mask-brush", extension: "png")
        let composite = makePreviewOutput(prefix: "layer-stack-live", extension: "png")
        let generation = projectChangeGeneration
        var saved = false
        launch {
            await self.runLocalJob(title: "Preview Layer Stack", kind: .preview) {
                defer {
                    if !saved {
                        try? FileManager.default.removeItem(at: output)
                        try? FileManager.default.removeItem(at: composite)
                    }
                }
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    guard session.filesMatch else { throw MaskBrushSourceChanged(message: changed) }
                    let artifact = try MaskBrushSession.render(edits, from: original, input: session.maskURL, output: output)
                    try Task.checkCancellation()
                    if visible.isEmpty {
                        try LayerRenderer.renderEmptyLayerStack(sourceURL: session.referenceURL, output: composite, format: .RGBA8)
                    } else {
                        var updated = masks
                        updated[session.layer.id] = output
                        try LayerRenderer.renderLayerStack(layers: visible, output: composite, format: .RGBA8, maskInputURLs: updated)
                    }
                    return artifact
                }
                let artifact = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard self.projectChangeGeneration == generation, session.matches(self),
                      self.project.layers == layers, self.previewMasks(visible) == masks else {
                    throw MaskBrushSourceChanged(message: changed)
                }
                self.appendPreviewHistoryState()
                self.project.appendArtifact(artifact)
                self.project.layers[index].maskArtifactID = artifact.id
                self.project.updatedAt = Date()
                self.setPreview(composite, trackHistory: false, canvasMode: .layerComposite)
                saved = true
                self.triggerAutosave()
                return zh ? "已保存 \(edits.count) 段蒙版笔迹" : "Saved \(edits.count) mask stroke segments"
            }
        }
        guard let task = activeTask else { return false }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return saved
    }

    /// Synchronous compatibility API for existing callers. The editor uses
    /// saveMaskBrushEdits(_:session:) to render off the UI actor.
    @discardableResult
    public func applyMaskBrushEdits(_ strokes: [MaskBrushStroke], to layerID: ProcessingLayer.ID) -> Bool {
        let visibleStrokes = strokes.filter { $0.points.isEmpty == false && $0.opacity > 0 }
        guard canModifyWorkspaceProducts,
              visibleStrokes.isEmpty == false,
              let layerIndex = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[layerIndex].kind != .mask,
              let sourceArtifact = layerMaskArtifact(layerID),
              isArtifactPreviewAvailable(sourceArtifact),
              let sourceURL = sourceArtifact.previewURL
        else {
            return false
        }

        if let missing = visiblePreviewLayers.first(where: { layer in
            guard let input = layer.inputURL else { return true }
            return !FileManager.default.fileExists(atPath: input.path)
        }) {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(missing.name)"
            return false
        }
        do {
            let output = makePreviewOutput(prefix: "mask-brush", extension: "png")
            let artifact = try MaskBrushSession.render(visibleStrokes, from: sourceArtifact, input: sourceURL, output: output)

            let projectSnapshot = project
            let activeLayerSnapshot = activeLayerID
            let previewHistorySnapshot = history.previews
            let redoSnapshot = history.forward
            appendPreviewHistoryState()
            project.appendArtifact(artifact)
            project.layers[layerIndex].maskArtifactID = artifact.id
            project.updatedAt = Date()
            let expectedGeneration = projectChangeGeneration + 1
            let rollback = {
                guard self.projectChangeGeneration == expectedGeneration else { return }
                self.project = projectSnapshot
                self.activeLayerID = activeLayerSnapshot
                self.history.previews = previewHistorySnapshot
                self.history.forward = redoSnapshot
                try? FileManager.default.removeItem(at: output)
            }
            guard refreshVisibleLayerStackPreview(onFailure: rollback) else {
                project = projectSnapshot
                activeLayerID = activeLayerSnapshot
                history.previews = previewHistorySnapshot
                history.forward = redoSnapshot
                try? FileManager.default.removeItem(at: output)
                return false
            }
            commandOutput = "Mask brush: \(visibleStrokes.count) stroke(s)"
            errorMessage = nil
            triggerAutosave()
            return true
        } catch {
            errorMessage = processingErrorMessage(error)
            return false
        }
    }

    public func setLayerMask(_ layerID: ProcessingLayer.ID, artifactID: ProcessingArtifact.ID?) {
        guard canModifyWorkspaceProducts else {
            return
        }
        applyLayerMask(layerID, artifactID: artifactID)
    }

    func applyLayerMask(_ layerID: ProcessingLayer.ID, artifactID: ProcessingArtifact.ID?) {
        guard let index = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[index].kind != .mask
        else {
            return
        }
        if let artifactID {
            guard let artifact = project.artifacts.first(where: {
                $0.id == artifactID && $0.kind == .mask
            }), isArtifactPreviewAvailable(artifact) else {
                return
            }
        }
        guard project.layers[index].maskArtifactID != artifactID else {
            return
        }

        _ = performLayerCompositeMutation {
            appendPreviewHistoryState()
            project.layers[index].maskArtifactID = artifactID
            project.layers[index].parameters.removeValue(forKey: "maskInverted")
            project.layers[index].parameters.removeValue(forKey: "maskDensity")
            project.layers[index].parameters.removeValue(forKey: "maskFeatherFraction")
            project.updatedAt = Date()
        }
    }

    @discardableResult
    private func setLayerMaskParameter(
        _ layerID: ProcessingLayer.ID,
        key: String,
        value: String,
        trackHistory: Bool = false,
        historyState: PreviewHistoryState? = nil
    ) -> Bool {
        guard let index = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[index].kind != .mask,
              project.layers[index].maskArtifactID != nil,
              isLayerMaskInputAvailable(project.layers[index]),
              project.layers[index].parameters[key] != value
        else {
            return false
        }

        return performLayerCompositeMutation {
            if let historyState {
                appendPreviewHistoryState(historyState)
            } else if trackHistory {
                appendPreviewHistoryState()
            }
            project.layers[index].parameters[key] = value
            project.updatedAt = Date()
        }
    }

    func ensureImageLayer(for input: URL) -> ProcessingLayer.ID {
        let inputIdentity = Self.workspaceFileIdentityPath(for: input)
        let matchingLayers = project.layers.filter {
            $0.kind != .mask && $0.inputURL.map {
                Self.workspaceFileIdentityPath(for: $0) == inputIdentity
            } == true
        }
        if matchingLayers.count == 1, let existingLayer = matchingLayers.first {
            activeLayerID = existingLayer.id
            return existingLayer.id
        }

        let sourceAsset = project.assets.first {
            Self.workspaceFileIdentityPath(for: $0.originalURL) == inputIdentity
        }
        let layer = ProcessingLayer(
            name: sourceAsset?.displayName ?? input.lastPathComponent,
            kind: .baseImage,
            inputURL: input,
            parameters: [
                "source": "automatic",
                "assetID": sourceAsset?.id.uuidString ?? "",
            ]
        )
        project.appendLayer(layer)
        activeLayerID = layer.id
        return layer.id
    }

    public func setLayerVisibility(_ layerID: ProcessingLayer.ID, isVisible: Bool) {
        guard canModifyWorkspaceProducts,
              let index = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[index].kind != .mask
        else {
            return
        }

        if isVisible,
           let operation = editOperation(for: project.layers[index]),
           operation.isEnabled == false {
            errorMessage = localized(.disabledOperationLayer)
            return
        }

        if isVisible,
           (isLayerInputAvailable(project.layers[index]) == false ||
               isLayerMaskInputAvailable(project.layers[index]) == false) {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(project.layers[index].name)"
            return
        }

        guard project.layers[index].isVisible != isVisible else {
            return
        }

        _ = performLayerCompositeMutation {
            appendPreviewHistoryState()
            project.layers[index].isVisible = isVisible
            project.updatedAt = Date()
        }
    }

    public func beginLayerOpacityAdjustment(_ layerID: ProcessingLayer.ID) {
        guard canModifyWorkspaceProducts,
              project.layers.contains(where: {
            $0.id == layerID &&
                $0.kind != .mask &&
                isLayerInputAvailable($0) &&
                isLayerMaskInputAvailable($0)
        }) else {
            return
        }
        guard pendingLayerOpacityAdjustment?.layerID != layerID else {
            return
        }
        pendingLayerMaskAdjustment = nil
        pendingLayerOpacityAdjustment = LayerAdjustmentSession(
            layerID: layerID,
            historyState: currentPreviewHistoryState()
        )
    }

    public func endLayerOpacityAdjustment(_ layerID: ProcessingLayer.ID) {
        guard pendingLayerOpacityAdjustment?.layerID == layerID else {
            return
        }
        pendingLayerOpacityAdjustment = nil
    }

    public func setLayerOpacity(_ layerID: ProcessingLayer.ID, opacity: Double) {
        guard canModifyWorkspaceProducts,
              let index = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[index].kind != .mask,
              isLayerInputAvailable(project.layers[index]),
              isLayerMaskInputAvailable(project.layers[index])
        else {
            return
        }

        let clampedOpacity = ProcessingLimits.normalizedFinite(
            opacity,
            in: 0...1,
            fallback: project.layers[index].opacity
        )
        guard project.layers[index].opacity != clampedOpacity else {
            return
        }

        let adjustment = pendingLayerOpacityAdjustment.flatMap { $0.layerID == layerID ? $0 : nil }
        let succeeded = performLayerCompositeMutation {
            if let adjustment {
                appendPreviewHistoryState(adjustment.historyState)
            }
            project.layers[index].opacity = clampedOpacity
            project.updatedAt = Date()
        }
        if succeeded, adjustment != nil {
            pendingLayerOpacityAdjustment = nil
        }
    }

    public func setLayerBlendMode(_ layerID: ProcessingLayer.ID, blendMode: ProcessingLayerBlendMode) {
        guard canModifyWorkspaceProducts,
              let index = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[index].kind != .mask,
              isLayerInputAvailable(project.layers[index]),
              isLayerMaskInputAvailable(project.layers[index])
        else {
            return
        }

        guard project.layers[index].blendMode != blendMode else {
            return
        }

        _ = performLayerCompositeMutation {
            appendPreviewHistoryState()
            project.layers[index].blendMode = blendMode
            project.updatedAt = Date()
        }
    }

    public func canMoveProcessingLayer(_ layerID: ProcessingLayer.ID, direction: EditOperationMoveDirection) -> Bool {
        canModifyWorkspaceProducts && processingLayerMoveTargetIndex(layerID, direction: direction) != nil
    }

    public func moveProcessingLayer(_ layerID: ProcessingLayer.ID, direction: EditOperationMoveDirection) {
        guard canModifyWorkspaceProducts,
              let index = project.layers.firstIndex(where: { $0.id == layerID }),
              let targetIndex = processingLayerMoveTargetIndex(layerID, direction: direction)
        else {
            return
        }

        _ = performLayerCompositeMutation {
            appendPreviewHistoryState()
            project.layers.swapAt(index, targetIndex)
            project.updatedAt = Date()
        }
    }

    private func processingLayerMoveTargetIndex(
        _ layerID: ProcessingLayer.ID,
        direction: EditOperationMoveDirection
    ) -> Int? {
        guard let index = project.layers.firstIndex(where: { $0.id == layerID }),
              project.layers[index].kind != .mask
        else {
            return nil
        }

        switch direction {
        case .up:
            return project.layers.indices.dropFirst(index + 1).first(where: {
                project.layers[$0].kind != .mask
            })
        case .down:
            return project.layers.indices.prefix(index).reversed().first(where: {
                project.layers[$0].kind != .mask
            })
        }
    }

    func layerKind(for artifactKind: ProcessingArtifactKind) -> ProcessingLayerKind {
        switch artifactKind {
        case .mask:
            return .mask
        case .meteorLayer:
            return .meteors
        case .starLayer:
            return .stars
        case .editedImage:
            return .adjustment
        case .rawSequence, .decodedSequence, .calibratedSequence, .registeredSequence, .cleanedTimelapseSequence, .stackMaster:
            return .baseImage
        }
    }

    private func previewMasks(_ layers: [ProcessingLayer]) -> [UUID: URL] {
        var masks: [UUID: URL] = [:]
        for layer in layers {
            if let id = layer.maskArtifactID { masks[layer.id] = project.artifacts.first { $0.id == id }?.previewURL }
        }
        return masks
    }
    private func renderLayerStackPreview(layers: [ProcessingLayer], output: URL) throws {
        try LayerRenderer.renderLayerStack(layers: layers, output: output, format: .RGBA8, maskInputURLs: previewMasks(layers))
    }
}
