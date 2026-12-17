import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    // Use the same transfer as reopening the FITS. Keep the full-size
    // display copy at 16 bits for non-scientific exports.
    private func scientificMosaicPreview(input: URL, output: URL) async throws -> ProcessingCommandResult {
        try await makeDeepSkyReviewPreview(input: input, output: output, mode: fitsMode, fullPrecision: true)
    }

    private func renderMosaicPreview(input: URL, output: URL, width: Int) async throws -> ProcessingCommandResult {
        var displayInput = input
        let isLinear = ["fit", "fits", "fts"].contains(input.pathExtension.lowercased())
        if isLinear {
            displayInput = output.deletingLastPathComponent()
                .appendingPathComponent("mosaic-display-\(UUID().uuidString).tiff")
        }
        defer { if isLinear { try? FileManager.default.removeItem(at: displayInput) } }
        if isLinear {
            _ = try await scientificMosaicPreview(input: input, output: displayInput)
            try Task.checkCancellation()
        }
        return try await processingService.makePreview(input: displayInput, output: output, width: width,
                                                      rawOptions: parameters.rawProcessingOptions)
    }

    private func mosaicInputSignature(_ panels: [PhotonStackAsset]) -> String {
        panels.map { panel in
            MosaicPanelProcessor.sourceKey(panel.mosaicFolder?.frames ?? [panel.originalURL])
        }.joined(separator: ",")
    }

    private func mosaicGraph(signature: String) -> MosaicGraph {
        MosaicGraph(panels: signature.components(separatedBy: ","), engine: cacheBuildIdentity,
                    backend: computeBackend, stitch: mosaicStitchParameters, previewWidth: parameters.mosaicPreviewWidth)
    }

    private func preparedMosaicInputs(_ panels: [PhotonStackAsset], progressEnd: Double = 0) async throws -> [URL] {
        var inputs: [URL] = []
        for (index, panel) in panels.enumerated() {
            try Task.checkCancellation()
            guard let group = panel.mosaicFolder, group.frames.count > 1 else {
                inputs.append(panel.mosaicFolder?.frames.first ?? panel.originalURL)
                continue
            }
            do {
                let span = progressEnd / Double(panels.count)
                let parent = ProcessingProgressContext.progressScope
                let lower = Double(index) * span
                let upper = Double(index + 1) * span
                let scope = ProcessingProgressScope(lowerBound: parent?.map(lower) ?? lower, upperBound: parent?.map(upper) ?? upper)
                let master = try await ProcessingProgressContext.$progressScope.withValue(scope) {
                    try await preparedPanelMaster(group, panel: panel, index: index, count: panels.count)
                }
                inputs.append(master)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw PhotonStackAppCore.WorkflowError("\(panel.displayName) · \(processingErrorMessage(error))")
            }
        }
        return inputs
    }

    private func preparedPanelMaster(_ group: MosaicPanelFolder, panel: PhotonStackAsset, index: Int, count: Int) async throws -> URL {
        let fingerprint = mosaicInputSignature([panel])
        guard let key = mosaicGraph(signature: fingerprint).panelKey(0) else { throw DeepSkyRecipeError.invalidReport }
        let root = deepSkyWorkingDirectory.appendingPathComponent("mosaic-panels", isDirectory: true)
        let plan = MosaicPanelProcessor(frames: group.frames, root: root, key: key, fingerprint: fingerprint)
        if let hit = try await plan.cachedMaster() { return hit }
        try Task.checkCancellation()
        let status = language == .simplifiedChinese ? "正在堆栈天区" : "Stacking panel"
        stackingMosaicPanel = "\(status) \(index + 1)/\(count) · \(panel.displayName) (\(group.frames.count))"
        defer { stackingMosaicPanel = nil }
        if plan.requiresRecipe && deepSkySchema == nil { deepSkySchema = try await processingService.deepSkySchema() }
        return try await plan.render(using: processingService, schema: deepSkySchema, backend: computeBackend,
                                     analysisWorkers: analysisWorkerCount, stackWorkers: stackWorkerCount)
    }

    public func runMosaic() async {
        if let hint = missingMosaicPanelHint { errorMessage = hint; return }
        guard rejectMissingAsset(in: mosaicAssets) == false else {
            return
        }
        await runJob(title: "Mosaic", kind: .mosaic) {
            let panels = self.mosaicAssets
            guard panels.isEmpty == false else {
                throw PhotonStackAppCore.WorkflowError(self.localized(.mosaicNoPanels))
            }

            var operationParameters = self.mosaicStitchParameters
            operationParameters["panels"] = String(panels.count)
            operationParameters["panelIDs"] = panels.map(\.id.uuidString).joined(separator: ",")
            operationParameters["panelSignature"] = self.mosaicInputSignature(panels)
            operationParameters["panelSources"] = try MosaicPanelFolder.encodeSelection(panels)

            let root = self.currentProjectDirectory?.appendingPathComponent("processing", isDirectory: true) ?? self.previewDirectory
            let runDirectory = root.appendingPathComponent("mosaic-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
            let panelProgress = panels.contains { ($0.mosaicFolder?.frames.count ?? 0) > 1 } ? 0.2 : 0
            let inputs = try await self.preparedMosaicInputs(panels, progressEnd: panelProgress)
            let mosaicOutput = runDirectory.appendingPathComponent(inputs.allSatisfy { AssetKind.detect(from: $0) == .fits } ? "mosaic.fits" : "mosaic.tiff")
            let scientific = mosaicOutput.pathExtension == "fits"
            let previewOutput = runDirectory.appendingPathComponent(scientific ? "mosaic-developed.tiff" : "mosaic-preview.png")
            let progressScope = ProcessingProgressContext.progressScope
            progressScope?.update(lowerBound: panelProgress, upperBound: 1.0 / 3.0)
            defer {
                progressScope?.update(lowerBound: 0, upperBound: 1)
            }

            let mosaicResult = try await self.processingService.mosaic(
                inputs: inputs,
                output: mosaicOutput,
                overlapPixels: self.parameters.mosaicOverlapPixels,
                projection: self.parameters.mosaicProjection,
                layout: self.parameters.mosaicLayout,
                alignment: self.parameters.mosaicAlignment,
                blendMode: self.parameters.mosaicBlendMode,
                exposureMatching: self.parameters.mosaicExposureMatching,
                adaptiveBackground: self.parameters.mosaicAdaptiveBackground,
                columns: self.parameters.mosaicColumns,
                previewWidth: nil
            )
            try Task.checkCancellation()
            let qualityReport = try WorkspaceReportDecoder.parseMosaicQualityReport(
                mosaicResult,
                expectedPanelCount: panels.count
            )
            operationParameters["alignmentReport"] = String(decoding: try JSONEncoder().encode(qualityReport), as: UTF8.self)
            self.updateProgress(1.0 / 3.0, message: self.language == .simplifiedChinese ? "拼接完成" : "Mosaic assembled")
            progressScope?.update(lowerBound: 1.0 / 3.0, upperBound: 2.0 / 3.0)
            let previewResult: ProcessingCommandResult
            if scientific {
                previewResult = try await self.scientificMosaicPreview(input: mosaicOutput, output: previewOutput)
            } else {
                previewResult = try await self.renderMosaicPreview(input: mosaicOutput, output: previewOutput,
                                                                   width: self.parameters.previewWidth)
            }
            try Task.checkCancellation()
            self.updateProgress(2.0 / 3.0, message: self.language == .simplifiedChinese ? "拼接预览已生成" : "Mosaic preview")

            progressScope?.update(lowerBound: 2.0 / 3.0, upperBound: 1)
            try await self.commitPreviewAfterHistogramRefresh(previewOutput)
            self.mosaicQualityReport = qualityReport
            self.mosaicQualityReportSourceURL = previewOutput.standardizedFileURL
            self.updateProgress(1.0, message: self.language == .simplifiedChinese ? "已更新拼接直方图" : "Mosaic histogram")
            var artifactMetrics = ["panels": String(panels.count)]
            artifactMetrics["matches"] = String(qualityReport.matches)
            artifactMetrics["fallbackPanels"] = String(qualityReport.fallbackPanels)
            artifactMetrics["autoAligned"] = String(qualityReport.autoAligned)
            artifactMetrics["exposureMatched"] = String(qualityReport.exposureMatched)
            artifactMetrics["blend"] = qualityReport.blend
            self.appendDerivedArtifactAndLayer(
                kind: .editedImage,
                name: "Mosaic",
                operationKind: .mosaic,
                sourceArtifactIDs: self.sourceArtifactIDs(for: panels),
                outputDirectory: runDirectory,
                outputURLs: scientific ? [mosaicOutput, previewOutput] : [mosaicOutput],
                parameters: operationParameters,
                metrics: artifactMetrics,
                layerKind: .baseImage,
                makeActive: !self.usesMosaicWorkflow
            )
            if self.usesMosaicWorkflow { self.activeLayerID = nil }
            self.recordOperation(
                .mosaic,
                parameters: operationParameters,
                outputURL: mosaicOutput,
                previewProxyURL: previewOutput
            )

            return [self.message(for: mosaicResult), self.message(for: previewResult)].joined(separator: "\n\n")
        }
    }

    public func runMosaicPreview() async {
        if let hint = missingMosaicPanelHint { errorMessage = hint; return }
        guard rejectMissingAsset(in: mosaicAssets) == false else {
            return
        }
        let plannedOutput = makeCachedMosaicPreviewOutput(for: mosaicAssets)
        await runJob(title: "Mosaic Preview", kind: .mosaic, outputURL: plannedOutput) {
            let panels = self.mosaicAssets
            guard panels.isEmpty == false else {
                throw PhotonStackAppCore.WorkflowError(self.localized(.mosaicNoPanels))
            }
            let progressScope = ProcessingProgressContext.progressScope
            defer {
                progressScope?.update(lowerBound: 0, upperBound: 1)
            }

            let previewOutput = plannedOutput
            try FileManager.default.createDirectory(at: previewOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
            if self.mosaicQualityReport != nil,
               self.mosaicQualityReportSourceURL == previewOutput.standardizedFileURL,
               let cached = self.cachedResultIfAvailable(output: previewOutput, command: "mosaic preview") {
                progressScope?.update(lowerBound: 0, upperBound: 1)
                try await self.commitPreviewAfterHistogramRefresh(previewOutput)
                return self.message(for: cached)
            }

            let panelProgress = panels.contains { ($0.mosaicFolder?.frames.count ?? 0) > 1 } ? 0.55 : 0
            let inputs = try await self.preparedMosaicInputs(panels, progressEnd: panelProgress)
            progressScope?.update(lowerBound: panelProgress, upperBound: 0.85)
            // Keep scientific samples linear until the display proxy is rendered.
            let scientificPreview = inputs.allSatisfy { AssetKind.detect(from: $0) == .fits }
                ? self.previewDirectory.appendingPathComponent("mosaic-proxy-\(UUID().uuidString).fits") : nil
            defer { if let scientificPreview { try? FileManager.default.removeItem(at: scientificPreview) } }
            let mosaicResult = try await self.processingService.mosaic(
                inputs: inputs,
                output: scientificPreview ?? previewOutput,
                overlapPixels: self.parameters.mosaicOverlapPixels,
                projection: self.parameters.mosaicProjection,
                layout: self.parameters.mosaicLayout,
                alignment: self.parameters.mosaicAlignment,
                blendMode: self.parameters.mosaicBlendMode,
                exposureMatching: self.parameters.mosaicExposureMatching,
                adaptiveBackground: self.parameters.mosaicAdaptiveBackground,
                columns: self.parameters.mosaicColumns,
                previewWidth: self.parameters.mosaicPreviewWidth
            )
            try Task.checkCancellation()
            if let scientificPreview {
                _ = try await self.renderMosaicPreview(input: scientificPreview, output: previewOutput,
                    width: self.parameters.mosaicPreviewWidth)
            }
            let qualityReport = try WorkspaceReportDecoder.parseMosaicQualityReport(
                mosaicResult,
                expectedPanelCount: panels.count
            )
            self.updateProgress(0.85, message: self.language == .simplifiedChinese ? "预览拼接完成" : "Mosaic preview assembled")
            progressScope?.update(lowerBound: 0.85, upperBound: 1)
            try await self.commitPreviewAfterHistogramRefresh(previewOutput)
            self.mosaicQualityReport = qualityReport
            self.mosaicQualityReportSourceURL = previewOutput.standardizedFileURL
            self.updateProgress(1.0, message: self.language == .simplifiedChinese ? "已更新预览直方图" : "Mosaic preview histogram")

            return self.message(for: mosaicResult)
        }
    }

    func replayMosaicMacro(
        _ operation: EditOperation,
        mode: EditGraphReplayMode
    ) async throws -> URL {
        var panels = try replayAssetsParameter("panelIDs", in: operation, fallback: mosaicAssets)
        if let value = operation.parameters["panelSources"] {
            let folders = try MosaicPanelFolder.decodeSelection(value)
            for index in panels.indices { panels[index].mosaicFolder = folders[panels[index].id.uuidString] }
        }
        guard panels.isEmpty == false else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }

        let overlapPixels = intParameter("overlapPixels", in: operation, defaultValue: parameters.mosaicOverlapPixels)
        let projection = mosaicProjectionParameter("projection", in: operation, defaultValue: parameters.mosaicProjection)
        let layout = mosaicLayoutParameter("layout", in: operation, defaultValue: parameters.mosaicLayout)
        let alignment = mosaicAlignmentParameter("alignment", in: operation, defaultValue: parameters.mosaicAlignment)
        let blendMode = mosaicBlendModeParameter("blend", in: operation, defaultValue: parameters.mosaicBlendMode)
        let exposureMatching = boolParameter(
            "exposureMatching",
            in: operation,
            defaultValue: parameters.mosaicExposureMatching
        )
        // Older histories predate the additive field. A change to the live
        // toggle must never alter their replay or share a different cache key.
        let adaptive = boolParameter("adaptiveBackground", in: operation, defaultValue: false)
        let columns = intParameter("columns", in: operation, defaultValue: parameters.mosaicColumns)
        let cacheURL = panels[0].originalURL
        let output = makeCachedPreviewOutput(
            prefix: "replay-mosaic",
            input: cacheURL,
            parameters: [
                "overlapPixels": String(overlapPixels),
                "projection": projection.rawValue,
                "layout": layout.rawValue,
                "alignment": alignment.rawValue,
                "blend": blendMode.rawValue,
                "exposureMatching": String(exposureMatching),
                "adaptiveBackground": String(adaptive),
                "columns": String(columns),
                "panels": mosaicInputSignature(panels),
                "width": mode == .preview ? String(parameters.previewWidth) : "full",
                "replayMode": mode.cacheKey,
                "display": mode == .preview ? fitsMode.displayCacheKey : "linear",
            ],
            extension: mode.scientificOutputExtension
        )
        _ = try await runValidatedCachedStep(output: output, command: "mosaic") {
            let inputs = try await preparedMosaicInputs(panels)
            let mosaicOutput: URL
            if mode == .fullResolutionExport {
                mosaicOutput = output
            } else {
                let runDirectory = trackReplayTemporaryDirectory(
                    previewDirectory.appendingPathComponent("replay-mosaic-\(UUID().uuidString)", isDirectory: true)
                )
                try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
                mosaicOutput = runDirectory.appendingPathComponent(inputs.allSatisfy { AssetKind.detect(from: $0) == .fits } ? "mosaic.fits" : "mosaic.tiff")
            }
            let result = try await processingService.mosaic(
                inputs: inputs,
                output: mosaicOutput,
                overlapPixels: overlapPixels,
                projection: projection,
                layout: layout,
                alignment: alignment,
                blendMode: blendMode,
                exposureMatching: exposureMatching,
                adaptiveBackground: adaptive,
                columns: columns,
                previewWidth: mode == .preview ? parameters.previewWidth : nil
            )
            try Task.checkCancellation()
            if mode != .fullResolutionExport {
                _ = try await renderMosaicPreview(input: mosaicOutput, output: output, width: parameters.previewWidth)
            }
            return result
        }
        return output
    }

    private func mosaicProjectionParameter(
        _ name: String,
        in operation: EditOperation,
        defaultValue: MosaicProjection
    ) -> MosaicProjection {
        guard let value = operation.parameters[name],
              let projection = MosaicProjection(rawValue: value)
        else {
            return defaultValue
        }
        return projection
    }

    private func mosaicLayoutParameter(
        _ name: String,
        in operation: EditOperation,
        defaultValue: MosaicLayoutMode
    ) -> MosaicLayoutMode {
        guard let value = operation.parameters[name],
              let layout = MosaicLayoutMode(rawValue: value)
        else {
            return defaultValue
        }
        return layout
    }

    private func mosaicAlignmentParameter(
        _ name: String,
        in operation: EditOperation,
        defaultValue: MosaicAlignmentMode
    ) -> MosaicAlignmentMode {
        guard let value = operation.parameters[name],
              let alignment = MosaicAlignmentMode(rawValue: value)
        else {
            return defaultValue
        }
        return alignment
    }

    private func mosaicBlendModeParameter(
        _ name: String,
        in operation: EditOperation,
        defaultValue: MosaicBlendMode
    ) -> MosaicBlendMode {
        guard let value = operation.parameters[name],
              let blendMode = MosaicBlendMode(rawValue: value)
        else {
            return defaultValue
        }
        return blendMode
    }

    func inputSignature(_ urls: [URL]) -> String {
        urls.map { url in
            let modifiedAt = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0
            return "\(url.path)@\(modifiedAt)"
        }
        .joined(separator: ",")
    }

    var mosaicStitchParameters: [String: String] {
        [
            "overlapPixels": String(parameters.mosaicOverlapPixels),
            "projection": parameters.mosaicProjection.rawValue,
            "layout": parameters.mosaicLayout.rawValue,
            "alignment": parameters.mosaicAlignment.rawValue,
            "blend": parameters.mosaicBlendMode.rawValue,
            "exposureMatching": String(parameters.mosaicExposureMatching),
            "adaptiveBackground": String(parameters.mosaicAdaptiveBackground),
            "columns": String(parameters.mosaicColumns)
        ]
    }

    /// Use the same settings and original-frame fingerprint as the actual stitch.
    func mosaicJourneyProducts(for panels: [PhotonStackAsset]) -> (preview: Bool, result: Bool) {
        let operation = latestMosaicOperation
        guard !panels.isEmpty, mosaicQualityReportSourceURL != nil || operation != nil else { return (false, false) }
        let signature = mosaicInputSignature(panels)
        let preview = mosaicQualityReportSourceURL == makeCachedMosaicPreviewOutput(for: panels, signature: signature).standardizedFileURL
        guard let recorded = operation?.parameters else { return (preview, false) }
        guard recorded["panelIDs"] == panels.map(\.id.uuidString).joined(separator: ","),
              mosaicStitchParameters.allSatisfy({
                  let prior = recorded[$0.key] ?? ($0.key == "adaptiveBackground" ? "false" : nil)
                  return prior == $0.value
              }) else { return (preview, false) }
        if recorded["panelSignature"] == signature { return (preview, true) }
        // Legacy UI state can recognize its old generation key. New render
        // requests always use the current graph and verify the panel receipt.
        if let prior = recorded["panelSignature"], prior.split(separator: ",").first?.count ?? 0 <= 16 {
            let legacy = panels.map { panel in
                let frames = panel.mosaicFolder?.frames ?? [panel.originalURL]
                return stableDigest(frames.map { "\($0.path)|\(fileSignature($0))" }.joined(separator: "\n"))
            }.joined(separator: ",")
            if prior == legacy { return (preview, true) }
        }
        // Projects saved before folder stacking recorded the master paths and modification times.
        let legacy = recorded["panelSignature"]?.hasPrefix("/") == true && panels.allSatisfy { $0.mosaicFolder == nil }
        return (preview, legacy && recorded["panelSignature"] == inputSignature(panels.map(\.originalURL)))
    }

    private func makeCachedMosaicPreviewOutput(for panels: [PhotonStackAsset], signature: String? = nil) -> URL {
        let graph = mosaicGraph(signature: signature ?? mosaicInputSignature(panels))
        return makeCachedPreviewOutput(prefix: "mosaic-preview", input: panels.first?.originalURL ?? previewDirectory,
                                       parameters: ["node": graph.previewKey, "display": fitsMode.displayCacheKey])
    }
}
