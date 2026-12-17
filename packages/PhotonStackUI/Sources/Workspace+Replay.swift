import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

extension PhotonStackWorkspaceModel {
    func replayEditGraph() async {
        await runJob(title: "Replay Edit Graph", kind: .preview) {
            guard self.hasAmbiguousEditGraphProvenance == false else {
                throw EditGraphReplayError(message: self.localized(.editGraphAmbiguousProvenance))
            }
            try FileManager.default.createDirectory(at: self.previewDirectory, withIntermediateDirectories: true)

            guard let replayPlan = self.previewEditGraphReplayPlan()
                ?? self.fallbackPreviewEditGraphReplayPlan()
            else {
                if self.project.editGraph.operations.contains(where: \.isEnabled) == false {
                    return self.localized(.noEditOperations)
                }
                throw EditGraphReplayError(message: self.localized(.editGraphAmbiguousProvenance))
            }
            let enabledOperations = replayPlan.operations
            var input = replayPlan.input

            var log: [String] = []
            var appliedCount = 0
            var replayedOperationOutputs: [EditOperation.ID: URL] = [:]
            var retainedReplayOutputs: Set<URL> = []
            self.detectedStarCount = nil
            self.clearReplayTemporaryDirectories()
            self.replayStackSourceInputs = nil
            self.replayRegisteredSequence = nil
            self.replayNeedsMeteorSequenceSources = enabledOperations.contains(where: self.isMeteorSequenceRestore)
            let total = max(enabledOperations.count + 1, 1)
            let progressScope = ProcessingProgressContext.progressScope
            defer {
                progressScope?.update(lowerBound: 0, upperBound: 1)
                self.replayStackSourceInputs = nil
                self.replayRegisteredSequence = nil
                self.replayNeedsMeteorSequenceSources = false
                self.clearReplayTemporaryDirectories(retaining: retainedReplayOutputs)
            }

            for (index, operation) in enabledOperations.enumerated() {
                try Task.checkCancellation()
                let lowerBound = Double(index) / Double(total)
                let upperBound = Double(index + 1) / Double(total)
                progressScope?.update(lowerBound: lowerBound, upperBound: upperBound)
                self.updateProgress(lowerBound, message: self.language.processingOperationName(operation.kind))
                let output = try await self.applyReplayOperation(
                    operation, input: input, mode: .preview, fingerprint: replayPlan.fingerprints[operation.id]
                )
                try Task.checkCancellation()
                input = output
                replayedOperationOutputs[operation.id] = output
                appliedCount += 1
                log.append("Applied \(operation.kind.rawValue): \(output.lastPathComponent)")
            }

            let histogramLowerBound = Double(enabledOperations.count) / Double(total)
            progressScope?.update(lowerBound: histogramLowerBound, upperBound: 1)
            self.updateProgress(histogramLowerBound, message: self.language == .simplifiedChinese ? "更新直方图" : "Replay histogram")
            if appliedCount > 0 || replayPlan.anchorOperationID != nil {
                // Copy creation and redo already save the original bookmark
                // with its graph. Restoring the pixels adds no further edit.
                let restoringCopy = enabledOperations.last?.isFITSReviewCopy == true &&
                    self.previewOperationID == replayPlan.anchorOperationID
                try await self.commitPreviewAfterHistogramRefresh(
                    input, trackHistory: !restoringCopy && !self.editGraphNeedsReplay,
                    resetDetectedStarCount: false,
                    operationID: replayPlan.anchorOperationID ?? enabledOperations.last?.id
                )
                retainedReplayOutputs = self.updateReplayedOperationLayerOutputs(replayedOperationOutputs)
                retainedReplayOutputs.insert(input.standardizedFileURL)
                self.editGraphNeedsReplay = false
                self.triggerAutosave()
            }
            self.updateProgress(1, message: self.language == .simplifiedChinese ? "重新处理完成" : "Replay complete")

            return log.isEmpty ? self.localized(.noEditOperations) : log.joined(separator: "\n")
        }
    }

    func previewEditGraphReplayPlan() -> EditGraphReplayPlan? {
        if let previewOperationID,
           let plan = editGraphReplayPlan(
               finalOperationID: previewOperationID,
               finalOperationIsEligible: { _ in true }
           ) {
            return plan
        }

        var targets: [URL] = []
        if let previewURL {
            targets.append(previewURL)
        }
        if let savedPreview = project.workspaceState?.previewURL,
           targets.contains(where: { Self.urlsReferenceSameFile($0, savedPreview) }) == false {
            targets.append(savedPreview)
        }

        for target in targets {
            if let plan = editGraphReplayPlan(
                targetURL: target,
                finalOperationIsEligible: { _ in true }
            ) {
                return plan
            }
        }
        return nil
    }

    private func fallbackPreviewEditGraphReplayPlan() -> EditGraphReplayPlan? {
        guard let selectedAsset else {
            return nil
        }
        let enabledOperations = project.editGraph.operations.filter(\.isEnabled)
        guard enabledOperations.isEmpty == false else {
            return nil
        }

        func identityPath(_ path: String) -> String {
            Self.workspaceFileIdentityPath(for: URL(fileURLWithPath: path))
        }

        var expectedInputPath: String? = Self.workspaceFileIdentityPath(for: selectedAsset.originalURL)
        for operation in enabledOperations {
            if operation.kind == .rawDecode,
               let rawAssetID = operation.parameters["assetID"].flatMap(UUID.init(uuidString:)),
               let recordedAsset = project.assets.first(where: { $0.id == rawAssetID }),
               recordedAsset.id != selectedAsset.id {
                    return nil
            }
            if let recordedInput = operation.parameters["input"],
               let expectedInputPath,
               identityPath(recordedInput) != expectedInputPath {
                return nil
            }
            if replayOperationAdvancesMainImage(operation) {
                expectedInputPath = operation.parameters["output"].map(identityPath)
            }
        }

        return EditGraphReplayPlan(
            input: selectedAsset.originalURL,
            operations: enabledOperations,
            anchorOperationID: enabledOperations.last?.id
        )
    }

    private func replayOperationAdvancesMainImage(_ operation: EditOperation) -> Bool {
        switch operation.kind {
        case .calibrate, .starDetect, .starMask, .inspect, .histogram,
             .artifactDetect, .cloudDetect, .export:
            return false
        case .artifactRemove:
            return operation.parameters["mode"] != "cleanSequence"
        case .meteorRestore:
            return operation.parameters["mode"] != "extract"
        default:
            return true
        }
    }

    func applyReplayOperation(
        _ operation: EditOperation,
        input: URL,
        mode: EditGraphReplayMode,
        fingerprint: String? = nil,
        returnScientificMaster: Bool = false
    ) async throws -> URL {
        if let invalidParameter = Self.invalidEditOperationParameterKey(in: operation) {
            throw EditGraphReplayError(
                message: "\(localized(.invalidEditOperationParameter)): \(operation.kind.rawValue).\(invalidParameter)"
            )
        }

        // Only pure image transforms use this path. Sequence operations have
        // extra inputs, receipts and side effects owned by their executors.
        func transform(_ prefix: String, _ effective: [String: String],
                       run: (URL) async throws -> ProcessingCommandResult) async throws -> URL {
            guard let fingerprint, mode == .preview else {
                let output = makeReplayOutput(prefix: prefix, mode: mode)
                _ = try await run(output)
                return output
            }
            let output = makeCachedPreviewOutput(prefix: prefix, input: input, parameters: effective,
                                                 replayFingerprint: fingerprint)
            _ = try await runValidatedCachedStep(output: output, command: prefix) { try await run(output) }
            return output
        }

        switch operation.kind {
        case .rawDecode:
            let recordedAsset = try replayRawAsset(for: operation)
            guard Self.urlsReferenceSameFile(input, recordedAsset.originalURL) else {
                throw EditGraphReplayError(
                    message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                )
            }
            if mode == .fullResolutionExport {
                let operationParameters = operation.parameters.merging(
                    ["mode": "fullResolutionExport"],
                    uniquingKeysWith: { _, new in new }
                )
                let output = makeCachedPreviewOutput(
                    prefix: "export-replay-raw",
                    input: input,
                    parameters: operationParameters,
                    extension: rawOptionsParameter(in: operation).linearOutput ? "fits" : "tiff",
                    replayFingerprint: fingerprint
                )
                _ = try await runValidatedCachedStep(output: output, command: "raw full-resolution") {
                    let rawOptions = rawOptionsParameter(in: operation)
                    return try await processingService.convert(
                        input: input,
                        output: output,
                        options: ExportOptions(
                            bitDepth: .sixteen,
                            colorSpace: rawOptions.linearOutput ? .linearSRGB : .srgb,
                            fitsValueMode: .scientific,
                            jpegQuality: 1.0
                        ),
                        rawOptions: rawOptions
                    )
                }
                return output
            }
            let output = makeCachedPreviewOutput(
                prefix: "replay-raw",
                input: input,
                parameters: operation.parameters,
                replayFingerprint: fingerprint
            )
            _ = try await runValidatedCachedStep(output: output, command: "raw preview") {
                try await processingService.makePreview(
                    input: input,
                    output: output,
                    width: intParameter("width", in: operation, defaultValue: min(max(parameters.previewWidth, 320), 1200)),
                    rawOptions: rawOptionsParameter(in: operation)
                )
            }
            return output
        case .background:
            let model = operation.parameters["model"] ?? "grid"
            let backgroundMode = operation.parameters["mode"] ?? "subtract"
            let preserveBrightness = boolParameter(
                "preserveBrightness",
                in: operation,
                defaultValue: false
            )
            let protectBrightTargets = boolParameter(
                "protectBrightTargets",
                in: operation,
                defaultValue: false
            )
            let operationParameters = [
                "model": model,
                "mode": backgroundMode,
                "strength": operation.parameters["strength"] ?? "0.35",
                "preserveBrightness": String(preserveBrightness),
                "protectBrightTargets": String(protectBrightTargets),
                "replayMode": mode.cacheKey,
            ]
            let strength = doubleParameter("strength", in: operation, defaultValue: 0.35)
            let output = makeCachedPreviewOutput(
                prefix: "replay-background",
                input: input,
                parameters: operationParameters,
                extension: mode.outputExtension(preservingScientificValuesFrom: input),
                replayFingerprint: fingerprint
            )
            _ = try await runValidatedCachedStep(output: output, command: "background") {
                try await processingService.background(
                    input: input,
                    output: output,
                    model: model,
                    mode: backgroundMode,
                    strength: strength,
                    preserveBrightness: preserveBrightness,
                    protectBrightTargets: protectBrightTargets
                )
            }
            return output
        case .normalize:
            let targetBackground = doubleParameter("targetBackground", in: operation, defaultValue: 0.25)
            let targetScale = doubleParameter("targetScale", in: operation, defaultValue: 1.0)
            let operationParameters = [
                "targetBackground": String(targetBackground),
                "targetScale": String(targetScale),
                "replayMode": mode.cacheKey,
            ]
            let output = makeCachedPreviewOutput(
                prefix: "replay-normalize",
                input: input,
                parameters: operationParameters,
                extension: mode.outputExtension(preservingScientificValuesFrom: input),
                replayFingerprint: fingerprint
            )
            _ = try await runValidatedCachedStep(output: output, command: "normalize") {
                try await processingService.normalize(
                    input: input,
                    output: output,
                    targetBackground: targetBackground,
                    targetScale: targetScale
                )
            }
            return output
        case .stack:
            if operation.parameters["mode"] == "deepSkyRecipe", let recipe = operation.parameters["recipe"] {
                if !returnScientificMaster, let reportPath = operation.parameters["report"], let outputPath = operation.parameters["output"],
                   let verified = try await processingService.reusableDeepSkyResult(
                    reportURL: URL(fileURLWithPath: reportPath), recipe: recipe,
                    output: URL(fileURLWithPath: outputPath), buildIdentity: cacheBuildIdentity, computeBackend: computeBackend,
                    validationMode: mode == .fullResolutionExport ? .recordedExport : .currentEngine) {
                    return verified
                }
                let directory = trackReplayTemporaryDirectory(previewDirectory.appendingPathComponent("replay-deep-sky-\(UUID().uuidString)"))
                let recipeURL = previewDirectory.appendingPathComponent("recipe-\(UUID().uuidString).txt")
                try recipe.write(to: recipeURL, atomically: true, encoding: .utf8)
                defer { try? FileManager.default.removeItem(at: recipeURL) }
                let report = try await processingService.deepSky(
                    recipe: recipeURL,
                    outputDirectory: directory,
                    analyzeOnly: false,
                    analysisWorkers: analysisWorkerCount,
                    stackWorkers: stackWorkerCount,
                    computeBackend: computeBackend
                )
                // A portable display step consumes the new target's cropped
                // FITS, exactly as visibleScientificMaster does on the canvas.
                return URL(fileURLWithPath: returnScientificMaster ? report.backgroundMaster : report.developed)
            }
            return try await replayStackMacro(operation, mode: mode)
        case .drizzle:
            return try await replayDrizzleMacro(operation, mode: mode)
        case .mosaic:
            return try await replayMosaicMacro(operation, mode: mode)
        case .preview:
            if mode == .fullResolutionExport || operation.parameters["source"] == "layerStack" {
                return input
            }
            let output = makePreviewOutput(prefix: "replay-preview", extension: "png")
            let width = intParameter("width", in: operation, defaultValue: parameters.previewWidth)
            _ = try await processingService.makePreview(
                input: input,
                output: output,
                width: width,
                rawOptions: rawOptionsParameter(in: operation)
            )
            return output
        case .crop:
            guard let aspect = operation.parameters["aspect"] else {
                throw EditGraphReplayError(
                    message: "\(localized(.invalidEditOperationParameter)): \(operation.kind.rawValue).aspect"
                )
            }
            let output = makeReplayOutput(
                prefix: "replay-crop",
                mode: mode,
                preservingScientificValuesFrom: input
            )
            var arguments = [
                "crop",
                "--input", input.path,
                "--output", output.path,
                "--aspect", aspect,
            ]
            if let margin = operation.parameters["margin"] {
                arguments.append(contentsOf: ["--margin", margin])
            }
            _ = try await processingService.runCLI(arguments: arguments)
            try Task.checkCancellation()
            return output
        case .calibrate:
            // Calibration is a sequence operation. The following stack node
            // rebuilds its calibrated inputs when recorded cache files are gone.
            return input
        case .register:
            if boolParameter("batch", in: operation, defaultValue: false) {
                let reference = try replayAssetParameter(
                    "referenceID",
                    legacyNameParameter: "reference",
                    in: operation
                )
                let movingFrames = try replayAssetsParameter(
                    "selectedMovingFrameIDs",
                    in: operation,
                    fallback: project.assets.filter { $0.id != reference.id }
                )
                guard movingFrames.isEmpty == false else {
                    throw EditGraphReplayError(
                        message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                    )
                }
                guard movingFrames.contains(where: { $0.id == reference.id }) == false else {
                    throw EditGraphReplayError(
                        message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                    )
                }
                let outputDirectory = trackReplayTemporaryDirectory(previewDirectory.appendingPathComponent(
                    "replay-registered-batch-\(UUID().uuidString)",
                    isDirectory: true
                ))
                let alignment = alignmentMethodParameter("alignment", in: operation, defaultValue: .distortion)
                let outputFormat = mode == .fullResolutionExport ? "fits" : "tiff"
                let result = try await processingService.registerBatch(
                    reference: reference.originalURL,
                    inputs: movingFrames.map(\.originalURL),
                    outputDirectory: outputDirectory,
                    alignment: alignment == .none ? .distortion : alignment,
                    outputFormat: outputFormat
                )
                try Task.checkCancellation()
                let outputs = try registeredSequenceOutputs(
                    from: result,
                    expectedInputs: [reference.originalURL] + movingFrames.map(\.originalURL),
                    outputDirectory: outputDirectory,
                    mode: alignment == .none ? .distortion : alignment,
                    outputFormat: outputFormat
                )
                replayRegisteredSequence = ReplayRegisteredSequence(
                    artifactID: operation.parameters["artifactID"].flatMap(UUID.init(uuidString:)),
                    outputs: outputs
                )
                return outputs.dropFirst().first ?? outputs[0]
            }
            let reference = try replayAssetParameter(
                "referenceID",
                legacyNameParameter: "reference",
                in: operation
            )
            let moving = try replayAssetParameter(
                "movingID",
                legacyNameParameter: "moving",
                in: operation
            )
            guard reference.id != moving.id else {
                throw EditGraphReplayError(
                    message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                )
            }
            let output = makePreviewOutput(
                prefix: "replay-register",
                extension: mode == .fullResolutionExport ? "fits" : "tiff"
            )
            let alignment = alignmentMethodParameter("alignment", in: operation, defaultValue: .translation)
            _ = try await processingService.register(
                reference: reference.originalURL,
                moving: moving.originalURL,
                output: output,
                alignment: alignment == .none ? .translation : alignment
            )
            return output
        case .stretch:
            if operation.isFITSReviewCopy {
                return try await replayFITSReviewCopy(operation, input: input)
            }
            if operation.parameters["mode"] == "astro-v1" {
                let output = makePreviewOutput(prefix: "replay-develop", extension: "tiff")
                _ = try await processingService.develop(input: input, output: output,
                    settings: AstroDevelopSettings(operationParameters: operation.parameters))
                return output
            }
            let targetBackground = doubleParameter("targetBackground", in: operation, defaultValue: parameters.stretchTargetBackground)
            return try await transform("replay-stretch", ["targetBackground": String(targetBackground)]) { output in
                try await processingService.autoStretch(input: input, output: output, targetBackground: targetBackground)
            }
        case .curves:
            let output = makeReplayOutput(prefix: "replay-curves", mode: mode)
            var curveParameters = parameters
            curveParameters.curveBlackPoint = doubleParameter("black", in: operation, defaultValue: parameters.curveBlackPoint)
            curveParameters.curveMidInput = doubleParameter("midInput", in: operation, defaultValue: parameters.curveMidInput)
            curveParameters.curveMidOutput = doubleParameter("midOutput", in: operation, defaultValue: parameters.curveMidOutput)
            curveParameters.curveWhitePoint = doubleParameter("white", in: operation, defaultValue: parameters.curveWhitePoint)
            curveParameters.curveChannel = CurveChannel(rawValue: operation.parameters["channel"] ?? "") ?? .rgb
            if let points = curvePointsParameter(in: operation) {
                curveParameters.curvePoints = points
            }
            // Historical curves without stored decode controls used the CLI's display RAW domain.
            let rawOptions = operation.parameters["rawLinear"] == nil
                ? RawProcessingOptions(linearOutput: false) : rawOptionsParameter(in: operation)
            if let bridged = try await runEngineCurveApplyIfAvailable(
                input: input,
                output: output,
                points: curveParameters.curvePointPairs,
                channel: curveParameters.curveChannel, rawOptions: rawOptions
            ) {
                _ = bridged
            } else {
                _ = try await processingService.curves(
                    input: input,
                    output: output,
                    points: curveParameters.curvePointPairs,
                    channel: curveParameters.curveChannel, rawOptions: rawOptions
                )
            }
            return output
        case .localContrast:
            if operation.parameters["mode"] == "continuum-v1" {
                guard let settings = ContinuumToneSettings(operationParameters: operation.parameters) else {
                    throw ContinuumToneError.invalidSettings
                }
                let output = makePreviewOutput(prefix: "replay-continuum-tone", extension: "tiff")
                _ = try await processingService.continuumTone(input: input, output: output, settings: settings)
                return output
            }
            let amount = doubleParameter("amount", in: operation, defaultValue: parameters.localContrastAmount)
            let radius = intParameter("radius", in: operation, defaultValue: parameters.localContrastRadius)
            return try await transform("replay-contrast", ["amount": String(amount), "radius": String(radius)]) { output in
                try await processingService.localContrast(input: input, output: output, amount: amount, radius: radius)
            }
        case .denoise:
            if operation.parameters["mode"] != nil {
                guard let settings = DisplayGridSettings(operationParameters: operation.parameters) else {
                    throw DisplayGridError.invalidSettings
                }
                let output = makePreviewOutput(prefix: "replay-display-grid", extension: "tiff")
                _ = try await processingService.suppressDisplayGrid(input: input, output: output, settings: settings)
                return output
            }
            let amount = doubleParameter("amount", in: operation, defaultValue: parameters.denoiseAmount)
            let chromaAmount = doubleParameter("chromaAmount", in: operation, defaultValue: parameters.denoiseChromaAmount)
            let radius = intParameter("radius", in: operation, defaultValue: parameters.denoiseRadius)
            return try await transform("replay-denoise", ["amount": String(amount), "chromaAmount": String(chromaAmount), "radius": String(radius)]) { output in
                try await processingService.denoise(input: input, output: output, amount: amount, chromaAmount: chromaAmount, radius: radius)
            }
        case .sharpen:
            let amount = doubleParameter("amount", in: operation, defaultValue: parameters.sharpenAmount)
            let radius = intParameter("radius", in: operation, defaultValue: parameters.sharpenRadius)
            return try await transform("replay-sharpen", ["amount": String(amount), "radius": String(radius)]) { output in
                try await processingService.sharpen(input: input, output: output, amount: amount, radius: radius)
            }
        case .deconvolve:
            let output = makeReplayOutput(prefix: "replay-deconvolve", mode: mode)
            let iterations = intParameter("iterations", in: operation, defaultValue: 8)
            let radius = intParameter("radius", in: operation, defaultValue: 2)
            let sigma = doubleParameter("sigma", in: operation, defaultValue: 1.2)
            _ = try await processingService.deconvolve(
                input: input,
                output: output,
                iterations: iterations,
                radius: radius,
                sigma: sigma
            )
            return output
        case .colorNeutralize:
            if operation.parameters["mode"] == "removeGreen" {
                if operation.parameters["greenMethod"] != nil {
                    // Display styling stays TIFF during full-resolution export replay too.
                    let output = makePreviewOutput(prefix: "replay-green-cast", extension: "tiff")
                    _ = try await processingService.removeGreenCast(input: input, output: output,
                        settings: GreenCastSettings(operationParameters: operation.parameters))
                    return output
                }
                let output = makeReplayOutput(prefix: "replay-remove-green", mode: mode)
                _ = try await processingService.removeGreenCast(
                    input: input,
                    output: output,
                    amount: doubleParameter("amount", in: operation, defaultValue: 0.65),
                    backgroundLimit: doubleParameter("backgroundLimit", in: operation, defaultValue: 0.32)
                )
                return output
            }
            let output = makeReplayOutput(prefix: "replay-neutralize", mode: mode)
            let strength = doubleParameter("strength", in: operation, defaultValue: 1.0)
            _ = try await processingService.colorNeutralize(input: input, output: output, strength: strength)
            return output
        case .photoAdjust:
            guard let settings = PhotoAdjustments(operationParameters: operation.parameters) else {
                throw EditGraphReplayError(message: localized(.invalidEditOperationParameter))
            }
            let rawOptions = rawOptionsParameter(in: operation)
            let output = photoAdjustmentOutput(input: input, settings: settings, rawOptions: rawOptions)
            _ = try await runValidatedCachedStep(output: output, command: "photo-adjust") {
                // A full-resolution replay can reach a scientific source where
                // the editor was showing an already decoded display proxy.
                let displayInput = PhotoAdjustments.supports(input) ? input :
                    makePreviewOutput(prefix: "replay-photo-source", extension: "tiff")
                defer { if displayInput != input { try? FileManager.default.removeItem(at: displayInput) } }
                if displayInput != input {
                    _ = try await processingService.convert(input: input, output: displayInput,
                        options: ExportOptions(bitDepth: .sixteen), rawOptions: rawOptions)
                }
                try await PhotoAdjustmentRenderer().writeTIFF(input: displayInput, output: output, adjustments: settings)
                return ProcessingCommandResult(command: ["photo-adjust"], exitCode: 0, standardOutput: "", standardError: "")
            }
            return output
        case .colorSaturate:
            let output = makeReplayOutput(prefix: "replay-saturate", mode: mode)
            let amount = doubleParameter("amount", in: operation, defaultValue: 0.2)
            _ = try await processingService.colorSaturate(input: input, output: output, amount: amount)
            return output
        case .starDetect:
            if mode == .fullResolutionExport {
                return input
            }
            let result = try await processingService.detectStars(
                input: input,
                sigmaThreshold: doubleParameter("sigmaThreshold", in: operation, defaultValue: 3.0),
                minPeak: doubleParameter("minPeak", in: operation, defaultValue: 0.05),
                maxStars: intParameter("maxStars", in: operation, defaultValue: 50_000)
            )
            try Task.checkCancellation()
            detectedStarCount = try WorkspaceReportDecoder.parseStarCount(result, expectedCommand: "stars detect")
            return input
        case .starMask:
            if mode == .fullResolutionExport {
                return input
            }
            let output = makePreviewOutput(prefix: "replay-star-mask", extension: "png")
            let result = try await processingService.createStarMask(
                input: input,
                output: output,
                radius: intParameter("radius", in: operation, defaultValue: 2),
                largeRadius: intParameter("largeRadius", in: operation, defaultValue: 6),
                layered: boolParameter("layered", in: operation, defaultValue: true),
                sigmaThreshold: doubleParameter("sigmaThreshold", in: operation, defaultValue: 3.0),
                minPeak: doubleParameter("minPeak", in: operation, defaultValue: 0.05),
                maxStars: intParameter("maxStars", in: operation, defaultValue: 50_000)
            )
            try Task.checkCancellation()
            detectedStarCount = try WorkspaceReportDecoder.parseStarCount(result, expectedCommand: "stars mask")
            return input
        case .starReduce:
            let output = makeReplayOutput(prefix: "replay-stars", mode: mode)
            let amount = doubleParameter("amount", in: operation, defaultValue: parameters.starReductionAmount)
            let profileAware = boolParameter("profileAware", in: operation, defaultValue: parameters.profileAwareStarReduction)
            let edgeAware = boolParameter("edgeAware", in: operation, defaultValue: parameters.edgeAwareStarReduction)
            _ = try await processingService.reduceStars(
                input: input,
                output: output,
                amount: amount,
                profileAware: profileAware,
                edgeAware: edgeAware
            )
            return output
        case .comaReduce:
            let output = makeReplayOutput(prefix: "replay-coma", mode: mode)
            let amount = doubleParameter("amount", in: operation, defaultValue: parameters.comaReductionAmount)
            let radius = intParameter("radius", in: operation, defaultValue: parameters.comaReductionRadius)
            let eccentricity = doubleParameter("eccentricity", in: operation, defaultValue: parameters.comaReductionEccentricity)
            let edgeAware = boolParameter("edgeAware", in: operation, defaultValue: parameters.edgeAwareComaReduction)
            _ = try await processingService.reduceComa(
                input: input,
                output: output,
                amount: amount,
                radius: radius,
                eccentricity: eccentricity,
                edgeAware: edgeAware
            )
            return output
        case .artifactRemove:
            if operation.parameters["mode"] == "cleanSequence" {
                if mode == .fullResolutionExport {
                    return input
                }
                let sequenceInputs: [URL]
                if operation.parameters["sourceFrameIDs"] != nil {
                    sequenceInputs = try replayAssetsParameter(
                        "sourceFrameIDs",
                        in: operation,
                        fallback: []
                    ).map(\.originalURL)
                } else if let rawFrameCount = operation.parameters["frames"] {
                    guard let recordedFrameCount = Int(rawFrameCount), recordedFrameCount > 0 else {
                        throw EditGraphReplayError(
                            message: "\(localized(.invalidEditOperationParameter)): \(operation.kind.rawValue).frames"
                        )
                    }
                    let recordedInputs = (0..<recordedFrameCount).compactMap { index -> URL? in
                        guard let path = operation.parameters["inputPath.\(index)"]?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                              path.isEmpty == false
                        else {
                            return nil
                        }
                        return URL(fileURLWithPath: path)
                    }
                    guard recordedInputs.count == recordedFrameCount else {
                        throw EditGraphReplayError(
                            message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                        )
                    }
                    sequenceInputs = recordedInputs
                } else {
                    sequenceInputs = (lightAssets.isEmpty ? project.assets : lightAssets).map(\.originalURL)
                }
                guard sequenceInputs.isEmpty == false else {
                    throw EditGraphReplayError(
                        message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                    )
                }
                let outputDirectory = trackReplayTemporaryDirectory(previewDirectory.appendingPathComponent(
                    "replay-clean-sequence-\(UUID().uuidString)",
                    isDirectory: true
                ))
                let result = try await processingService.cleanArtifactSequence(
                    inputs: sequenceInputs,
                    outputDirectory: outputDirectory,
                    outputFormat: operation.parameters["outputFormat"] ?? "png",
                    minWeight: doubleParameter("minWeight", in: operation, defaultValue: 0.30),
                    recurrenceThreshold: intParameter("recurrenceThreshold", in: operation, defaultValue: 2)
                )
                try Task.checkCancellation()
                _ = try validatedBatchReport(
                    result,
                    expectedCommand: "artifacts clean-sequence",
                    expectedInputs: sequenceInputs,
                    outputDirectory: outputDirectory,
                    expectedOutputFormat: operation.parameters["outputFormat"] ?? "png"
                )
                return input
            }
            let output = makeReplayOutput(
                prefix: "replay-artifacts",
                mode: mode,
                preservingScientificValuesFrom: input
            )
            let removeMeteors = boolParameter("removeMeteors", in: operation, defaultValue: false)
            let selectedIndices: [Int]
            if let encodedSelection = operation.parameters["selectedTrailsV1"] {
                let detection = try await processingService.detectArtifacts(input: input)
                try Task.checkCancellation()
                var report = try WorkspaceReportDecoder.parseArtifactTrailReport(detection)
                report.sourceURL = input.standardizedFileURL
                if report.imageWidth == nil || report.imageHeight == nil,
                   let size = imagePixelSize(at: input) {
                    report.imageWidth = Int(size.width)
                    report.imageHeight = Int(size.height)
                }
                selectedIndices = try WorkspaceReportDecoder.matchedArtifactTrailIndices(
                    encodedSelection,
                    in: report,
                    operationKind: operation.kind
                )
            } else {
                selectedIndices = try intListParameter("selectedIndices", in: operation)
            }
            _ = try await processingService.removeArtifacts(
                input: input,
                output: output,
                selectedIndices: selectedIndices.isEmpty ? nil : selectedIndices,
                removeAirplanes: boolParameter("removeAirplanes", in: operation, defaultValue: true),
                removeDrones: boolParameter("removeDrones", in: operation, defaultValue: true),
                removeSatellites: boolParameter("removeSatellites", in: operation, defaultValue: true),
                removeMeteors: removeMeteors
            )
            return output
        case .cloudRemove:
            let output = makeReplayOutput(prefix: "replay-clouds", mode: mode)
            let selectedIndices: [Int]
            if let encodedSelection = operation.parameters["selectedCloudRegionsV1"] {
                let detection = try await processingService.detectClouds(input: input)
                try Task.checkCancellation()
                var report = try WorkspaceReportDecoder.parseCloudRegionReport(detection)
                report.sourceURL = input.standardizedFileURL
                if report.imageWidth == nil || report.imageHeight == nil,
                   let size = imagePixelSize(at: input) {
                    report.imageWidth = Int(size.width)
                    report.imageHeight = Int(size.height)
                }
                selectedIndices = try WorkspaceReportDecoder.matchedCloudRegionIndices(
                    encodedSelection,
                    in: report,
                    operationKind: operation.kind
                )
            } else {
                selectedIndices = try intListParameter("selectedIndices", in: operation)
            }
            _ = try await processingService.removeClouds(
                input: input,
                output: output,
                selectedIndices: selectedIndices.isEmpty ? nil : selectedIndices,
                strength: doubleParameter("strength", in: operation, defaultValue: parameters.cloudRemovalStrength)
            )
            return output
        case .meteorRestore:
            let meteorMode = operation.parameters["mode"] ?? "restore"
            if meteorMode == "extract" {
                if mode == .fullResolutionExport {
                    return input
                }
                let output = makePreviewOutput(prefix: "replay-meteor-layer", extension: "png")
                _ = try await processingService.extractMeteors(input: input, output: output)
                return input
            }
            if meteorMode == "restoreSequence" {
                let sourceCount = intParameter("sources", in: operation, defaultValue: 0)
                guard sourceCount > 0 else {
                    throw EditGraphReplayError(
                        message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                    )
                }
                if operation.parameters["sourceLightIDs"] != nil {
                    let recordedLights = try replayAssetsParameter(
                        "sourceLightIDs",
                        in: operation,
                        fallback: []
                    )
                    guard recordedLights.count == sourceCount else {
                        throw EditGraphReplayError(
                            message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                        )
                    }
                }
                let recordedSources = (0..<sourceCount).compactMap { index -> URL? in
                    guard let path = operation.parameters["sourcePath.\(index)"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                          path.isEmpty == false
                    else {
                        return nil
                    }
                    return URL(fileURLWithPath: path)
                }
                let meteorSources: [URL]
                if let replayStackSourceInputs, replayStackSourceInputs.count == sourceCount {
                    meteorSources = replayStackSourceInputs
                } else {
                    guard recordedSources.count == sourceCount else {
                        throw EditGraphReplayError(
                            message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                        )
                    }
                    meteorSources = recordedSources
                }
                replayStackSourceInputs = nil
                var restoredOutput = input
                for (index, source) in meteorSources.enumerated() {
                    let output = makePreviewOutput(
                        prefix: "replay-restore-meteors-\(index + 1)",
                        extension: mode == .fullResolutionExport && AssetKind.detect(from: restoredOutput) == .fits
                            ? "fits"
                            : "tiff"
                    )
                    _ = try await processingService.restoreMeteors(
                        base: restoredOutput,
                        source: source,
                        output: output
                    )
                    try Task.checkCancellation()
                    restoredOutput = output
                }
                return restoredOutput
            }
            let source: URL
            if operation.parameters["sourceAssetID"] != nil {
                let sourceAssets = try replayAssetsParameter(
                    "sourceAssetID",
                    in: operation,
                    fallback: []
                )
                guard sourceAssets.count == 1 else {
                    throw EditGraphReplayError(
                        message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                    )
                }
                source = sourceAssets[0].originalURL
            } else if let sourceName = operation.parameters["source"],
                      project.assets.filter({ $0.displayName == sourceName }).count == 1,
                      let legacyAsset = project.assets.first(where: { $0.displayName == sourceName }) {
                source = legacyAsset.originalURL
            } else if let sourcePath = operation.parameters["sourcePath"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      sourcePath.isEmpty == false {
                source = URL(fileURLWithPath: sourcePath)
            } else {
                throw EditGraphReplayError(
                    message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
                )
            }
            let output = makePreviewOutput(
                prefix: "replay-restore-meteors",
                extension: mode == .fullResolutionExport && AssetKind.detect(from: input) == .fits
                    ? "fits"
                    : "tiff"
            )
            _ = try await processingService.restoreMeteors(
                base: input,
                source: source,
                output: output
            )
            return output
        case .inspect, .histogram, .artifactDetect, .cloudDetect, .export:
            throw EditGraphReplayError(
                message: "\(localized(.editGraphUnsupportedOperation)): \(operation.kind.rawValue)"
            )
        }
    }

    func isMeteorSequenceRestore(_ operation: EditOperation) -> Bool {
        operation.kind == .meteorRestore && operation.parameters["mode"] == "restoreSequence"
    }

    private func replayStackMacro(
        _ operation: EditOperation,
        mode: EditGraphReplayMode
    ) async throws -> URL {
        let artifactOutput = operation.parameters["artifactID"]
            .flatMap(UUID.init(uuidString:))
            .flatMap { artifactID in
                project.artifacts.first(where: {
                    $0.id == artifactID && $0.kind == .stackMaster
                })?.previewURL
            }
            .flatMap { CachedImage.isUsable($0) ? $0 : nil }
        let reusableArtifactOutput = artifactOutput.flatMap { output -> URL? in
            switch mode {
            case .preview:
                return AssetKind.detect(from: output) == .fits ? nil : output
            case .fullResolutionExport:
                return AssetKind.detect(from: output) == .fits ? output : nil
            }
        }
        if let reusableArtifactOutput, replayNeedsMeteorSequenceSources == false {
            return reusableArtifactOutput
        }
        if let artifactOutput,
           mode == .preview,
           AssetKind.detect(from: artifactOutput) == .fits,
           replayNeedsMeteorSequenceSources == false {
            let output = makeCachedPreviewOutput(
                prefix: "replay-stack-display",
                input: artifactOutput,
                parameters: ["replayMode": mode.cacheKey]
            )
            _ = try await runValidatedCachedStep(output: output, command: "stack preview") {
                try await processingService.makePreview(
                    input: artifactOutput,
                    output: output,
                    width: parameters.previewWidth,
                    rawOptions: parameters.rawProcessingOptions
                )
            }
            return output
        }

        let method = stackMethodParameter("stackMethod", in: operation, defaultValue: stackMethodParameter("method", in: operation, defaultValue: parameters.workflowStackMethod))
        let alignment = alignmentMethodParameter("alignment", in: operation, defaultValue: parameters.workflowAlignment)
        let recordedInputCount = intParameter("inputs", in: operation, defaultValue: 0)
        let recordedInputs = (0..<recordedInputCount).compactMap { index -> URL? in
            guard let path = operation.parameters["inputPath.\(index)"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  path.isEmpty == false
            else {
                return nil
            }
            return URL(fileURLWithPath: path)
        }
        let recordedArtifactName = operation.parameters["sourceArtifact"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAuthoritativeRecordedSources = operation.parameters["sourceArtifactID"] != nil ||
            (recordedArtifactName?.isEmpty == false && recordedArtifactName != "lights") ||
            operation.parameters["calibrationLightIDs"] != nil
        if operation.parameters["inputs"] != nil,
           recordedInputs.count != recordedInputCount,
           hasAuthoritativeRecordedSources == false {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }
        let registeredArtifact = try registeredSourceArtifact(
            for: operation,
            recordedInputs: recordedInputs
        )
        if let registeredArtifact,
           operation.parameters["calibrationLightIDs"] != nil {
            let recordedLights = try replayAssetsParameter(
                "calibrationLightIDs",
                in: operation,
                fallback: []
            )
            guard registeredArtifactMatches(registeredArtifact, lights: recordedLights) else {
                throw missingRecordedArtifactError(operation.kind)
            }
        }
        let sourceInputs: [URL]
        if let registeredArtifact {
            let expectedCount = recordedInputCount > 0
                ? recordedInputCount
                : max(registeredArtifact.frameCount, registeredArtifact.outputURLs.count)
            guard expectedCount > 0 else {
                throw missingRecordedArtifactError(operation.kind)
            }
            let recordedArtifactID = operation.parameters["sourceArtifactID"].flatMap(UUID.init(uuidString:))
            let contextMatches = replayRegisteredSequence.map { sequence in
                recordedArtifactID == nil || sequence.artifactID == nil || sequence.artifactID == recordedArtifactID
            } ?? false
            if let replayRegisteredSequence,
               contextMatches,
               replayRegisteredSequence.outputs.count >= expectedCount {
                sourceInputs = Array(replayRegisteredSequence.outputs.prefix(expectedCount))
                self.replayRegisteredSequence = nil
            } else if recordedInputs.count == expectedCount,
                      recordedInputs.allSatisfy(CachedImage.isUsable) {
                sourceInputs = recordedInputs
            } else {
                let artifactOutputs = Array(registeredArtifact.outputURLs.prefix(expectedCount))
                if artifactOutputs.count == expectedCount,
                   artifactOutputs.allSatisfy(CachedImage.isUsable) {
                    sourceInputs = artifactOutputs
                } else {
                    let rebuiltOutputs = try await rebuildRegisteredSequenceInputs(
                        artifact: registeredArtifact
                    )
                    guard rebuiltOutputs.count >= expectedCount else {
                        throw missingRecordedArtifactError(operation.kind)
                    }
                    sourceInputs = Array(rebuiltOutputs.prefix(expectedCount))
                }
            }
        } else if operation.parameters["calibrationLightIDs"] == nil,
                  recordedInputCount > 0,
                  recordedInputs.count == recordedInputCount,
                  recordedInputs.allSatisfy(CachedImage.isUsable) {
            sourceInputs = recordedInputs
        } else {
            let calibrationOperation = calibrationOperation(before: operation)
            var calibrationParameters = operation.parameters
            if let calibrationOperation {
                calibrationParameters.merge(calibrationOperation.parameters) { _, recorded in recorded }
            }
            let replayLights = try replayAssetsParameter(
                "calibrationLightIDs",
                in: calibrationParameters,
                operationKind: operation.kind,
                fallback: lightAssets
            )
            let shouldCalibrate = calibrationOperation?.isEnabled
                ?? boolParameter("calibrationApplied", in: operation, defaultValue: false)
            if shouldCalibrate {
                sourceInputs = try await rebuildCalibratedStackInputs(
                    lights: replayLights,
                    stackOperation: operation,
                    calibrationParameters: calibrationParameters
                )
            } else {
                sourceInputs = try await rebuildDecodedStackInputs(
                    lights: replayLights,
                    stackOperation: operation
                )
            }
        }
        guard sourceInputs.isEmpty == false else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }
        replayStackSourceInputs = sourceInputs
        if let reusableArtifactOutput {
            return reusableArtifactOutput
        }

        let cacheInput = sourceInputs.map(\.path).joined(separator: "|")
        let cacheURL = URL(fileURLWithPath: cacheInput)
        let output = makeCachedPreviewOutput(
            prefix: "replay-stack",
            input: cacheURL,
            parameters: [
                "alignment": alignment.rawValue,
                "lights": inputSignature(sourceInputs),
                "method": method.rawValue,
            ],
            extension: mode == .fullResolutionExport ? "fits" : "tiff"
        )
        _ = try await runValidatedCachedStep(output: output, command: "stack") {
            try await processingService.stack(
                inputs: sourceInputs,
                output: output,
                method: method,
                alignment: alignment
            )
        }
        return output
    }

    private func makeReplayOutput(
        prefix: String,
        mode: EditGraphReplayMode,
        preservingScientificValuesFrom input: URL? = nil
    ) -> URL {
        let outputExtension = input.map(mode.outputExtension(preservingScientificValuesFrom:))
            ?? mode.outputExtension
        return makePreviewOutput(prefix: prefix, extension: outputExtension)
    }

    func doubleParameter(_ name: String, in operation: EditOperation, defaultValue: Double) -> Double {
        let text = operation.parameters[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let value = Double(text), value.isFinite else {
            return defaultValue
        }
        return value
    }

    func doubleParameter(
        _ name: String,
        parameters: [String: String],
        defaultValue: Double
    ) -> Double {
        let text = parameters[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let value = Double(text), value.isFinite else {
            return defaultValue
        }
        return value
    }

    func intParameter(_ name: String, in operation: EditOperation, defaultValue: Int) -> Int {
        let text = operation.parameters[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Int(text) ?? defaultValue
    }

    func intParameter(
        _ name: String,
        parameters: [String: String],
        defaultValue: Int
    ) -> Int {
        let text = parameters[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Int(text) ?? defaultValue
    }

    private func intListParameter(_ name: String, in operation: EditOperation) throws -> [Int] {
        guard let value = operation.parameters[name] else {
            return []
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return []
        }
        let tokens = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let values = tokens.compactMap(Int.init)
        guard values.count == tokens.count,
              values.allSatisfy({ $0 >= 0 }),
              Set(values).count == values.count
        else {
            throw EditGraphReplayError(
                message: "\(localized(.invalidEditOperationParameter)): \(operation.kind.rawValue).\(name)"
            )
        }
        return values
    }

    func curvePointsParameter(in operation: EditOperation) -> [CurveEditorPoint]? {
        guard let encoded = operation.parameters["points"], encoded.isEmpty == false else {
            return nil
        }
        let tokens = encoded.split(separator: ",", omittingEmptySubsequences: false)
        let points = tokens.compactMap { token -> CurveEditorPoint? in
            let parts = token.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  let input = Double(parts[0]),
                  input.isFinite,
                  let output = Double(parts[1]),
                  output.isFinite else {
                return nil
            }
            return CurveEditorPoint(input: input, output: output)
        }
        return points.count == tokens.count && points.count >= 2 ? points : nil
    }

    func encodedCurvePoints(_ points: [CurveEditorPoint]) -> String {
        points
            .map { "\($0.input):\($0.output)" }
            .joined(separator: ",")
    }

    func boolParameter(_ name: String, in operation: EditOperation, defaultValue: Bool) -> Bool {
        guard let value = operation.parameters[name]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return defaultValue
        }
        switch value {
        case "true", "1", "yes", "on":
            return true
        case "false", "0", "no", "off":
            return false
        default:
            return defaultValue
        }
    }

    func boolParameter(
        _ name: String,
        parameters: [String: String],
        defaultValue: Bool
    ) -> Bool {
        guard let value = parameters[name]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return defaultValue
        }
        switch value {
        case "true", "1", "yes", "on":
            return true
        case "false", "0", "no", "off":
            return false
        default:
            return defaultValue
        }
    }

    func rawOptionsParameter(in operation: EditOperation) -> RawProcessingOptions {
        rawOptionsParameter(in: operation.parameters)
    }

    func rawOptionsParameter(in values: [String: String]) -> RawProcessingOptions {
        var options = RawProcessingOptions(
            whiteBalanceMode: RawWhiteBalanceMode(rawValue: values["rawWhiteBalance"] ?? "") ?? parameters.rawProcessingOptions.whiteBalanceMode,
            manualWhiteBalanceTemperature: doubleParameter(
                "rawTemperature",
                parameters: values,
                defaultValue: parameters.rawProcessingOptions.manualWhiteBalanceTemperature
            ),
            manualWhiteBalanceTint: doubleParameter(
                "rawTint",
                parameters: values,
                defaultValue: parameters.rawProcessingOptions.manualWhiteBalanceTint
            ),
            exposureBias: doubleParameter("rawExposureBias", parameters: values, defaultValue: parameters.rawProcessingOptions.exposureBias),
            blackLevelMode: RawBlackLevelMode(rawValue: values["rawBlackLevel"] ?? "") ?? parameters.rawProcessingOptions.blackLevelMode,
            manualBlackLevel: doubleParameter(
                "rawBlackValue",
                parameters: values,
                defaultValue: parameters.rawProcessingOptions.manualBlackLevel
            ),
            demosaicQuality: RawDemosaicQuality(rawValue: values["rawDemosaic"] ?? "") ?? parameters.rawProcessingOptions.demosaicQuality,
            linearOutput: boolParameter("rawLinear", parameters: values, defaultValue: parameters.rawProcessingOptions.linearOutput)
        )
        options.manualWhiteBalanceTemperature = ProcessingLimits.normalizedFinite(
            options.manualWhiteBalanceTemperature,
            in: 2000...50000,
            fallback: parameters.rawProcessingOptions.manualWhiteBalanceTemperature
        )
        options.manualWhiteBalanceTint = ProcessingLimits.normalizedFinite(
            options.manualWhiteBalanceTint,
            in: -150...150,
            fallback: parameters.rawProcessingOptions.manualWhiteBalanceTint
        )
        options.exposureBias = ProcessingLimits.normalizedFinite(
            options.exposureBias,
            in: -2...2,
            fallback: parameters.rawProcessingOptions.exposureBias
        )
        options.manualBlackLevel = ProcessingLimits.normalizedFinite(
            options.manualBlackLevel,
            in: 0...1,
            fallback: parameters.rawProcessingOptions.manualBlackLevel
        )
        return options
    }

    func stackMethodParameter(_ name: String, in operation: EditOperation, defaultValue: StackMethod) -> StackMethod {
        guard let value = operation.parameters[name],
              let method = StackMethod(rawValue: value)
        else {
            return defaultValue
        }
        return method
    }

    private func alignmentMethodParameter(_ name: String, in operation: EditOperation, defaultValue: AlignmentMethod) -> AlignmentMethod {
        guard let value = operation.parameters[name],
              let method = AlignmentMethod(rawValue: value)
        else {
            return defaultValue
        }
        return method
    }

    func trackReplayTemporaryDirectory(_ directory: URL) -> URL {
        replayTemporaryDirectories.insert(directory.standardizedFileURL)
        return directory
    }

    func clearReplayTemporaryDirectories(retaining outputs: Set<URL> = []) {
        let retainedOutputs = Set(outputs.map(\.standardizedFileURL))
        for directory in replayTemporaryDirectories {
            let directoryPrefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
            if retainedOutputs.contains(where: { $0.path.hasPrefix(directoryPrefix) }) {
                continue
            }
            try? FileManager.default.removeItem(at: directory)
        }
        replayTemporaryDirectories.removeAll()
    }

    private func updateReplayedOperationLayerOutputs(
        _ outputs: [EditOperation.ID: URL]
    ) -> Set<URL> {
        var retainedOutputs: Set<URL> = []
        var changed = false
        for index in project.layers.indices {
            guard let operationID = project.layers[index].parameters["operationID"]
                .flatMap(UUID.init(uuidString:)),
                let output = outputs[operationID]
            else {
                continue
            }
            let standardizedOutput = output.standardizedFileURL
            retainedOutputs.insert(standardizedOutput)
            if project.layers[index].inputURL?.standardizedFileURL != standardizedOutput {
                project.layers[index].inputURL = standardizedOutput
                changed = true
            }
        }
        if changed {
            project.updatedAt = Date()
        }
        return retainedOutputs
    }

    func editGraphReplayPlan(
        targetURL: URL? = nil,
        finalOperationID: EditOperation.ID? = nil,
        finalOperationIsEligible: (EditOperation) -> Bool
    ) -> EditGraphReplayPlan? {
        guard targetURL != nil || finalOperationID != nil else {
            return nil
        }
        let operations = project.editGraph.operations
        let matchingIndices = operations.indices.filter { index in
            let operation = operations[index]
            let matchesTarget: Bool
            if let finalOperationID {
                matchesTarget = operation.id == finalOperationID
            } else if let targetURL {
                matchesTarget = Self.storedPath(
                    operation.parameters["output"],
                    references: targetURL
                ) || Self.storedPath(
                    operation.parameters["previewOutput"],
                    references: targetURL
                )
            } else {
                matchesTarget = false
            }
            return matchesTarget &&
                finalOperationIsEligible(operation) &&
                (operation.isEnabled || finalOperationID != nil)
        }
        guard matchingIndices.count == 1, let finalIndex = matchingIndices.first else {
            return nil
        }

        let dependencies = try? EditDependencyGraph(project.editGraph, assets: project.assets,
                                                    fallback: selectedAsset?.originalURL)
        return dependencies?.replay(through: finalIndex)
    }
}
