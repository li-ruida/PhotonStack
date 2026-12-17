import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    public func astroDevelopPreview(settings: AstroDevelopSettings) async {
        guard let current = validatedCurrentInputURL() else { return }
        liveTone.cancel(self)
        let input = visibleScientificMaster ?? current
        let operationParameters = settings.operationParameters
        let output = makeCachedPreviewOutput(prefix: "astro-develop-v1", input: input, parameters: operationParameters, extension: "tiff")
        await runProcessingJob(title: "Deep Sky Development", kind: .stretch, outputURL: output) {
            let result: ProcessingCommandResult
            if let cached = self.cachedResultIfAvailable(output: output, command: "develop") {
                result = cached
            } else {
                result = try await self.processingService.develop(input: input, output: output, settings: settings)
            }
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.stretch, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func autoStretchPreview() async {
        guard let current = validatedCurrentInputURL() else { return }
        liveTone.cancel(self)
        let input = visibleScientificMaster ?? current
        let target = parameters.stretchTargetBackground
        let operationParameters = ["targetBackground": String(target)]
        let output = makeCachedPreviewOutput(prefix: "stretch", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Auto Stretch", kind: .stretch, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "stretch") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.stretch, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.autoStretch(
                input: input,
                output: output,
                targetBackground: target
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.stretch, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func localContrastPreview() async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let operationParameters = ["amount": String(parameters.localContrastAmount), "radius": String(parameters.localContrastRadius)]
        let output = makeCachedPreviewOutput(prefix: "contrast", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Local Contrast", kind: .localContrast, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "local-contrast") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.localContrast, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.localContrast(
                input: input,
                output: output,
                amount: self.parameters.localContrastAmount,
                radius: self.parameters.localContrastRadius
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.localContrast, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func denoisePreview() async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let operationParameters = [
            "amount": String(parameters.denoiseAmount),
            "chromaAmount": String(parameters.denoiseChromaAmount),
            "radius": String(parameters.denoiseRadius),
        ]
        let output = makeCachedPreviewOutput(prefix: "denoise", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Denoise", kind: .denoise, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "denoise") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.denoise, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.denoise(
                input: input,
                output: output,
                amount: self.parameters.denoiseAmount,
                chromaAmount: self.parameters.denoiseChromaAmount,
                radius: self.parameters.denoiseRadius
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.denoise, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func sharpenPreview() async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let operationParameters = ["amount": String(parameters.sharpenAmount), "radius": String(parameters.sharpenRadius)]
        let output = makeCachedPreviewOutput(prefix: "sharpen", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Sharpen", kind: .sharpen, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "sharpen") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.sharpen, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.sharpen(
                input: input,
                output: output,
                amount: self.parameters.sharpenAmount,
                radius: self.parameters.sharpenRadius
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.sharpen, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func reduceStarsPreview() async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let operationParameters = [
            "amount": String(parameters.starReductionAmount),
            "profileAware": String(parameters.profileAwareStarReduction),
            "edgeAware": String(parameters.edgeAwareStarReduction),
        ]
        let output = makeCachedPreviewOutput(prefix: "stars", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Reduce Stars", kind: .starReduce, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "stars reduce") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.starReduce, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.reduceStars(
                input: input,
                output: output,
                amount: self.parameters.starReductionAmount,
                profileAware: self.parameters.profileAwareStarReduction,
                edgeAware: self.parameters.edgeAwareStarReduction
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.starReduce, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func reduceComaPreview() async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let operationParameters = [
            "amount": String(parameters.comaReductionAmount),
            "radius": String(parameters.comaReductionRadius),
            "eccentricity": String(parameters.comaReductionEccentricity),
            "edgeAware": String(parameters.edgeAwareComaReduction),
        ]
        let output = makeCachedPreviewOutput(prefix: "coma", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Reduce Coma", kind: .comaReduce, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "stars coma") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.comaReduce, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.reduceComa(
                input: input,
                output: output,
                amount: self.parameters.comaReductionAmount,
                radius: self.parameters.comaReductionRadius,
                eccentricity: self.parameters.comaReductionEccentricity,
                edgeAware: self.parameters.edgeAwareComaReduction
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.comaReduce, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func detectStars(sigmaThreshold: Double, minPeak: Double, maxStars: Int = 50_000) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let threshold = ProcessingLimits.normalizedFinite(sigmaThreshold, in: 0.1...20, fallback: 3)
        let peak = ProcessingLimits.normalizedFinite(minPeak, in: 0...1, fallback: 0.05)
        let limit = min(max(maxStars, 1), 100_000)
        let operationParameters = [
            "sigmaThreshold": String(threshold),
            "minPeak": String(peak),
            "maxStars": String(limit),
        ]
        await runProcessingJob(title: "Detect Stars", kind: .starDetect, outputURL: nil) {
            let result = try await self.processingService.detectStars(
                input: input,
                sigmaThreshold: threshold,
                minPeak: peak,
                maxStars: limit
            )
            try Task.checkCancellation()
            self.detectedStarCount = try WorkspaceReportDecoder.parseStarCount(result, expectedCommand: "stars detect")
            self.recordOperation(.starDetect, parameters: operationParameters, outputURL: nil)
            return result
        }
    }

    public func createStarMask(
        radius: Int,
        largeRadius: Int,
        layered: Bool,
        sigmaThreshold: Double,
        minPeak: Double
    ) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }
        let targetLayerID = activeLayer.flatMap { $0.kind == .mask ? nil : $0.id }

        let maskRadius = min(max(radius, 1), 32)
        let largeStarRadius = min(max(largeRadius, maskRadius), 64)
        let threshold = ProcessingLimits.normalizedFinite(sigmaThreshold, in: 0.1...20, fallback: 3)
        let peak = ProcessingLimits.normalizedFinite(minPeak, in: 0...1, fallback: 0.05)
        let operationParameters = [
            "radius": String(maskRadius),
            "largeRadius": String(largeStarRadius),
            "layered": String(layered),
            "sigmaThreshold": String(threshold),
            "minPeak": String(peak),
            "maxStars": "50000",
            "input": input.path,
        ]
        let output = makeCachedPreviewOutput(prefix: "star-mask", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Create Star Mask", kind: .starMask, outputURL: output) {
            let result: ProcessingCommandResult
            var metrics: [String: String] = [:]
            let cachedArtifacts = self.project.artifacts.filter {
                $0.kind == .mask && $0.previewURL.map {
                    Self.urlsReferenceSameFile($0, output)
                } == true
            }
            if cachedArtifacts.count == 1,
               let artifact = cachedArtifacts.first,
               let storedMetrics = WorkspaceReportDecoder.validatedStoredStarMaskMetrics(artifact.metrics),
               let cached = self.cachedResultIfAvailable(output: output, command: "stars mask") {
                result = cached
                metrics = storedMetrics
            } else {
                result = try await self.processingService.createStarMask(
                    input: input,
                    output: output,
                    radius: maskRadius,
                    largeRadius: largeStarRadius,
                    layered: layered,
                    sigmaThreshold: threshold,
                    minPeak: peak,
                    maxStars: 50_000
                )
                try Task.checkCancellation()
                metrics = try WorkspaceReportDecoder.parseStarMaskMetrics(result)
            }

            try Task.checkCancellation()
            self.setPreview(output)
            self.detectedStarCount = metrics["stars"].flatMap(Int.init)
            let artifact: ProcessingArtifact
            let matchingArtifacts = self.project.artifacts.filter {
                $0.kind == .mask && $0.previewURL.map {
                    Self.urlsReferenceSameFile($0, output)
                } == true
            }
            if matchingArtifacts.count == 1, let existingArtifact = matchingArtifacts.first {
                artifact = existingArtifact
            } else {
                artifact = self.appendDerivedArtifactAndLayer(
                    kind: .mask,
                    name: "Star Mask",
                    operationKind: .starMask,
                    outputURLs: [output],
                    parameters: operationParameters,
                    metrics: metrics,
                    layerKind: .mask,
                    isVisible: false,
                    makeActive: false
                )
            }
            let resolvedTargetLayerID = targetLayerID ?? self.ensureImageLayer(for: input)
            self.applyLayerMask(resolvedTargetLayerID, artifactID: artifact.id)
            self.recordOperation(
                .starMask,
                parameters: operationParameters,
                outputURL: output,
                sourceURL: input
            )
            return result
        }
    }

    public func detectArtifactTrails() async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        await runProcessingJob(title: "Detect Trails", kind: .artifactDetect, outputURL: nil) {
            let result = try await self.processingService.detectArtifacts(input: input)
            try Task.checkCancellation()
            var report = try WorkspaceReportDecoder.parseArtifactTrailReport(result)
            report.sourceURL = input.standardizedFileURL
            if report.imageWidth == nil || report.imageHeight == nil,
               let size = self.imagePixelSize(at: input) {
                report.imageWidth = Int(size.width)
                report.imageHeight = Int(size.height)
            }
            self.artifactTrailReport = report
            let selected = Set(report.topItems.filter { $0.kind != "meteor" }.prefix(8).map(\.index))
            self.updateArtifactMarkedPreview(
                input: input,
                report: report,
                selectedIndices: selected
            )
            await self.markedPreviewTask?.value
            return result
        }
    }

    public func refreshArtifactMarkedPreview(selectedIndices: Set<Int>) {
        guard canModifyWorkspaceProducts,
              let report = artifactTrailReport,
              let input = validatedDisplayInputURL(allowStandaloneFITS: true),
              report.sourceURL.map({ Self.urlsReferenceSameFile($0, input) }) == true
        else {
            return
        }
        updateArtifactMarkedPreview(
            input: input,
            report: report,
            selectedIndices: selectedIndices
        )
    }

    public func removeArtifactTrails(selectedIndices: [Int]? = nil, removeMeteors: Bool = false) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let selected = selectedIndices?.sorted()
        var operationParameters = [
            "algorithmRevision": artifactRemovalCacheRevision,
            "selectedIndices": selected?.map(String.init).joined(separator: ",") ?? "",
            "removeAirplanes": "true",
            "removeDrones": "true",
            "removeSatellites": "true",
            "removeMeteors": String(removeMeteors),
        ]
        let encodedSelection: String? = if let selected,
                                           selected.isEmpty == false,
                                           let report = artifactTrailReport,
                                           report.sourceURL.map({ Self.urlsReferenceSameFile($0, input) }) == true {
            WorkspaceReportDecoder.encodedArtifactTrailSelection(selected, report: report)
        } else {
            nil
        }
        if let encodedSelection {
            operationParameters["selectedTrailsV1"] = encodedSelection
        }
        let detectedTrailsV1: String? = if let report = artifactTrailReport,
                                           report.sourceURL.map({ Self.urlsReferenceSameFile($0, input) }) == true {
            WorkspaceReportDecoder.encodedArtifactTrailRemovalHints(report)
        } else {
            nil
        }
        let output = makeCachedPreviewOutput(prefix: "artifacts", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Remove Trails", kind: .artifactRemove, outputURL: output) {
            if selected != nil, encodedSelection == nil {
                throw ProcessingServiceError.invalidSelection(command: "artifacts remove")
            }
            if let cached = self.cachedResultIfAvailable(output: output, command: "artifacts remove") {
                try Task.checkCancellation()
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.artifactRemove, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result: ProcessingCommandResult
            if let service = self.processingService as? CLIProcessingService,
               let detectedTrailsV1 {
                result = try await service.removeArtifacts(
                    input: input,
                    output: output,
                    selectedIndices: selected,
                    removeAirplanes: true,
                    removeDrones: true,
                    removeSatellites: true,
                    removeMeteors: removeMeteors,
                    detectedTrailsV1: detectedTrailsV1
                )
            } else {
                result = try await self.processingService.removeArtifacts(
                    input: input,
                    output: output,
                    selectedIndices: selected,
                    removeAirplanes: true,
                    removeDrones: true,
                    removeSatellites: true,
                    removeMeteors: removeMeteors
                )
            }
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.artifactRemove, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func cleanTimelapseArtifactSequence() async {
        let frames = timelapseArtifactSequenceFrames
        guard frames.isEmpty == false else {
            errorMessage = localized(.workflowNoLights)
            return
        }
        guard rejectMissingAsset(in: frames) == false else {
            return
        }

        let baseOutputDirectory = project.batchOutputDirectory ?? previewDirectory
        let outputDirectory = baseOutputDirectory.appendingPathComponent("clean-sequence-\(UUID().uuidString)", isDirectory: true)
        let outputFormat = project.batchOutputFormat == .tiff ? "tiff" : "png"
        let sourceArtifactIDs = sourceArtifactIDs(for: frames)
        var operationParameters = [
            "mode": "cleanSequence",
            "frames": String(frames.count),
            "source": lightAssets.isEmpty ? "allAssets" : "lights",
            "sourceFrameIDs": frames.map(\.id.uuidString).joined(separator: ","),
            "outputFormat": outputFormat,
            "removeAirplanes": "true",
            "removeDrones": "true",
            "removeSatellites": "true",
            "preserveMeteors": "true",
            "minWeight": "0.3",
            "sequenceMinLength": "36",
            "sequenceMinBrightness": "0.02",
            "recurrenceThreshold": "2",
        ]
        for (index, frame) in frames.enumerated() {
            operationParameters["inputPath.\(index)"] = frame.originalURL.path
        }

        await runProcessingJob(title: localized(.cleanTimelapseTrails), kind: .artifactRemove, outputURL: outputDirectory) {
            let result = try await self.processingService.cleanArtifactSequence(
                inputs: frames.map(\.originalURL),
                outputDirectory: outputDirectory,
                outputFormat: outputFormat,
                minWeight: 0.30,
                recurrenceThreshold: 2
            )
            try Task.checkCancellation()
            let report = try self.validatedBatchReport(
                result,
                expectedCommand: "artifacts clean-sequence",
                expectedInputs: frames.map(\.originalURL),
                outputDirectory: outputDirectory,
                expectedOutputFormat: outputFormat
            )
            let artifact = WorkspaceReportDecoder.cleanedTimelapseSequenceArtifact(
                name: self.localized(.cleanTimelapseTrails),
                from: report.object,
                items: report.items,
                sourceFrames: frames,
                outputDirectory: outputDirectory,
                sourceArtifactIDs: sourceArtifactIDs
            )
            let previewURL = artifact.previewURL
            let previewHistogram: HistogramSnapshot?
            if let previewURL {
                previewHistogram = try await self.bestEffortHistogram(for: previewURL)
            } else {
                previewHistogram = nil
            }
            try Task.checkCancellation()
            self.project.appendArtifact(artifact)
            if let previewURL {
                self.setPreview(previewURL)
                self.histogram = previewHistogram
                self.project.appendLayer(
                    ProcessingLayer(
                        name: artifact.name,
                        kind: .baseImage,
                        sourceArtifactID: artifact.id,
                        inputURL: previewURL,
                        parameters: ["source": "cleanedTimelapseSequence"]
                    )
                )
                self.recordOperation(.artifactRemove, parameters: operationParameters, outputURL: previewURL)
            } else {
                self.recordOperation(.artifactRemove, parameters: operationParameters, outputURL: outputDirectory)
            }
            return result
        }
    }

    public func extractMeteorLayer() async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let output = makePreviewOutput(prefix: "meteor-layer", extension: "png")
        await runProcessingJob(title: "Extract Meteor Layer", kind: .meteorRestore, outputURL: output) {
            let result = try await self.processingService.extractMeteors(input: input, output: output)
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.appendDerivedArtifactAndLayer(
                kind: .meteorLayer,
                name: "Meteor Layer",
                operationKind: .meteorRestore,
                sourceArtifactIDs: self.activeLayer?.sourceArtifactID.map { [$0] } ?? [],
                outputURLs: [output],
                parameters: ["mode": "extract"],
                layerKind: .meteors,
                blendMode: .screen
            )
            self.recordOperation(.meteorRestore, parameters: ["mode": "extract"], outputURL: output)
            return result
        }
    }

    public func restoreMeteorsFromSelectedAsset() async {
        guard let base = validatedDisplayInputURL(allowStandaloneFITS: true), let sourceAsset = selectedAsset else {
            return
        }
        guard rejectMissingAsset(in: [sourceAsset]) == false else {
            return
        }
        let source = sourceAsset.originalURL

        let output = makePreviewOutput(prefix: "restore-meteors", extension: "tiff")
        await runProcessingJob(title: "Restore Meteors", kind: .meteorRestore, outputURL: output) {
            let result = try await self.processingService.restoreMeteors(base: base, source: source, output: output)
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(
                .meteorRestore,
                parameters: [
                    "mode": "restore",
                    "source": source.lastPathComponent,
                    "sourceAssetID": sourceAsset.id.uuidString,
                    "sourcePath": source.path,
                ],
                outputURL: output,
                promoteToLayer: true,
                sourceURL: base
            )
            return result
        }
    }

    public func backgroundPreview(
        model: String,
        mode: String,
        strength: Double,
        preserveBrightness: Bool = true,
        protectBrightTargets: Bool = true
    ) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let normalizedModel = ["global", "grid"].contains(model) ? model : "grid"
        let normalizedMode = ["subtract", "divide"].contains(mode) ? mode : "subtract"
        let clampedStrength = ProcessingLimits.normalizedFinite(strength, in: 0...1, fallback: 0.35)
        let operationParameters = [
            "model": normalizedModel,
            "mode": normalizedMode,
            "strength": String(clampedStrength),
            "preserveBrightness": String(preserveBrightness),
            "protectBrightTargets": String(protectBrightTargets),
        ]
        let output = makeCachedPreviewOutput(prefix: "background", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Background", kind: .background, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "background") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.background, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.background(
                input: input,
                output: output,
                model: normalizedModel,
                mode: normalizedMode,
                strength: clampedStrength,
                preserveBrightness: preserveBrightness,
                protectBrightTargets: protectBrightTargets
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.background, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func detectClouds() async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        await runProcessingJob(title: "Detect Clouds", kind: .cloudDetect, outputURL: nil) {
            let result = try await self.processingService.detectClouds(input: input)
            try Task.checkCancellation()
            var report = try WorkspaceReportDecoder.parseCloudRegionReport(result)
            report.sourceURL = input.standardizedFileURL
            if report.imageWidth == nil || report.imageHeight == nil,
               let size = self.imagePixelSize(at: input) {
                report.imageWidth = Int(size.width)
                report.imageHeight = Int(size.height)
            }
            self.cloudRegionReport = report
            self.updateCloudMarkedPreview(
                input: input,
                report: report,
                selectedIndices: []
            )
            await self.markedPreviewTask?.value
            return result
        }
    }

    public func detectCloudsTemporally() async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }
        let references = temporalCloudReferenceURLs(for: input)
        guard references.count >= 2 else {
            errorMessage = "Temporal cloud detection needs at least two other loaded frames."
            return
        }
        await runProcessingJob(title: "Detect Clouds Across Frames", kind: .cloudDetect, outputURL: nil) {
            var arguments = ["clouds", "temporal-detect", "--input", input.path]
            for reference in references {
                arguments.append(contentsOf: ["--reference", reference.path])
            }
            let result = try await self.processingService.runCLI(arguments: arguments)
            try Task.checkCancellation()
            var report = try WorkspaceReportDecoder.parseCloudRegionReport(result)
            report.sourceURL = input.standardizedFileURL
            if report.imageWidth == nil || report.imageHeight == nil,
               let size = self.imagePixelSize(at: input) {
                report.imageWidth = Int(size.width)
                report.imageHeight = Int(size.height)
            }
            self.cloudRegionReport = report
            self.updateCloudMarkedPreview(input: input, report: report, selectedIndices: [])
            await self.markedPreviewTask?.value
            return result
        }
    }

    public func refreshCloudMarkedPreview(selectedIndices: Set<Int>) {
        guard canModifyWorkspaceProducts,
              let report = cloudRegionReport,
              let input = validatedDisplayInputURL(allowStandaloneFITS: true),
              report.sourceURL.map({ Self.urlsReferenceSameFile($0, input) }) == true
        else {
            return
        }
        updateCloudMarkedPreview(
            input: input,
            report: report,
            selectedIndices: selectedIndices
        )
    }

    public func removeClouds(selectedIndices: [Int]? = nil, strength: Double) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let clampedStrength = ProcessingLimits.normalizedFinite(
            strength,
            in: 0...1,
            fallback: parameters.cloudRemovalStrength
        )
        let selected = selectedIndices?.sorted()
        let usesTemporalDetection: Bool
        let temporalReferences: [URL]
        if let report = cloudRegionReport,
           report.temporalFramesUsed > 0,
           report.sourceURL.map({ Self.urlsReferenceSameFile($0, input) }) == true {
            usesTemporalDetection = true
            temporalReferences = temporalCloudReferenceURLs(for: input)
        } else {
            usesTemporalDetection = false
            temporalReferences = []
        }
        let command = usesTemporalDetection ? "clouds temporal-remove" : "clouds remove"
        var operationParameters = [
            "selectedIndices": selected?.map(String.init).joined(separator: ",") ?? "",
            "strength": String(clampedStrength),
            "temporalReferences": temporalReferences.map(\.path).joined(separator: "|"),
        ]
        let encodedSelection: String? = if let selected,
                                           selected.isEmpty == false,
                                           let report = cloudRegionReport,
                                           report.sourceURL.map({ Self.urlsReferenceSameFile($0, input) }) == true {
            WorkspaceReportDecoder.encodedCloudRegionSelection(selected, report: report)
        } else {
            nil
        }
        if let encodedSelection {
            operationParameters["selectedCloudRegionsV1"] = encodedSelection
        }
        let output = makeCachedPreviewOutput(prefix: "clouds", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Remove Clouds", kind: .cloudRemove, outputURL: output) {
            if selected != nil, encodedSelection == nil {
                throw ProcessingServiceError.invalidSelection(command: command)
            }
            if usesTemporalDetection, temporalReferences.count < 2 {
                throw ProcessingServiceError.invalidSelection(command: command)
            }
            if let cached = self.cachedResultIfAvailable(output: output, command: command) {
                try Task.checkCancellation()
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.parameters.cloudRemovalStrength = clampedStrength
                self.recordOperation(.cloudRemove, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result: ProcessingCommandResult
            if usesTemporalDetection {
                var arguments = ["clouds", "temporal-remove", "--input", input.path, "--output", output.path, "--strength", String(clampedStrength)]
                if let selected, selected.isEmpty == false {
                    arguments.append(contentsOf: ["--selected-indices", selected.map(String.init).joined(separator: ",")])
                }
                for reference in temporalReferences {
                    arguments.append(contentsOf: ["--reference", reference.path])
                }
                result = try await self.processingService.runCLI(arguments: arguments)
            } else {
                result = try await self.processingService.removeClouds(
                    input: input,
                    output: output,
                    selectedIndices: selected,
                    strength: clampedStrength
                )
            }
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.parameters.cloudRemovalStrength = clampedStrength
            self.recordOperation(.cloudRemove, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func normalizePreview(targetBackground: Double, targetScale: Double) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let normalizedBackground = ProcessingLimits.normalizedFinite(targetBackground, in: 0.02...0.6, fallback: 0.25)
        let normalizedScale = ProcessingLimits.normalizedFinite(targetScale, in: 0.5...2, fallback: 1)
        let operationParameters = [
            "targetBackground": String(normalizedBackground),
            "targetScale": String(normalizedScale),
        ]
        let output = makeCachedPreviewOutput(prefix: "normalize", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Normalize", kind: .normalize, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "normalize") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.normalize, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.normalize(
                input: input,
                output: output,
                targetBackground: normalizedBackground,
                targetScale: normalizedScale
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.normalize, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    func startPhotoAdjustment(_ adjustments: PhotoAdjustments, input: URL) {
        guard canProcessCurrentInput, !editGraphNeedsReplay, input == currentInputURL,
              PhotoAdjustments.supports(input), !adjustments.isNeutral else { return }
        if pendingTool == .photo {
            markPhotoDraft(for: input)
            applyPendingAdjustment()
            return
        }
        launch { await self.applyPhotoAdjustment(adjustments, input: input) }
    }

    func applyPhotoAdjustment(_ adjustments: PhotoAdjustments, input: URL) async {
        guard input == validatedDisplayInputURL(), PhotoAdjustments.supports(input),
              !editGraphNeedsReplay, !adjustments.isNeutral else { return }
        let values = adjustments.operationParameters.merging(rawDecodeParameters()) { value, _ in value }
        let output = photoAdjustmentOutput(input: input, settings: adjustments, rawOptions: parameters.rawProcessingOptions)
        await runProcessingJob(title: language.processingOperationName(.photoAdjust), kind: .photoAdjust, outputURL: output) {
            let result = try await self.runValidatedCachedStep(output: output, command: "photo-adjust") {
                try await PhotoAdjustmentRenderer().writeTIFF(input: input, output: output, adjustments: adjustments)
                return ProcessingCommandResult(command: ["photo-adjust"], exitCode: 0, standardOutput: "", standardError: "")
            }
            try Task.checkCancellation()
            self.commitPreviewWithDeferredHistogramRefresh(output)
            self.recordOperation(.photoAdjust, parameters: values, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    func photoAdjustmentOutput(input: URL, settings: PhotoAdjustments, rawOptions: RawProcessingOptions) -> URL {
        var cacheValues = settings.operationParameters
        if !PhotoAdjustments.supports(input) {
            cacheValues.merge(rawDecodeParameters(from: rawOptions)) { value, _ in value }
        }
        return makeCachedPreviewOutput(prefix: "photo-adjust-v1", input: input, parameters: cacheValues,
                                       extension: "tiff", includeEditGraph: false)
    }

    public func startContinuumTonePreview(settings: ContinuumToneSettings) {
        launch { await self.continuumTonePreview(settings: settings) }
    }

    public func continuumTonePreview(settings: ContinuumToneSettings) async {
        guard let input = validatedDisplayInputURL() else { return }
        guard settings.isValid else { errorMessage = processingErrorMessage(ContinuumToneError.invalidSettings); return }
        guard AssetKind.detect(from: input) != .fits else {
            errorMessage = processingErrorMessage(ContinuumToneError.displayImageRequired); return
        }
        let operationParameters = settings.operationParameters
        let output = makeCachedPreviewOutput(prefix: "continuum-tone-v1", input: input,
            parameters: operationParameters, extension: "tiff")
        await runProcessingJob(title: "Diffuse Tone", kind: .localContrast, outputURL: output) {
            let result: ProcessingCommandResult
            if let cached = self.cachedResultIfAvailable(output: output, command: "local-contrast") {
                result = cached
            } else {
                result = try await self.processingService.continuumTone(input: input, output: output, settings: settings)
            }
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.localContrast, parameters: operationParameters, outputURL: output,
                promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func startDisplayGridPreview(settings: DisplayGridSettings) {
        launch { await self.displayGridPreview(settings: settings) }
    }

    public func displayGridPreview(settings: DisplayGridSettings) async {
        guard let input = validatedDisplayInputURL() else { return }
        guard settings.isValid else { errorMessage = processingErrorMessage(DisplayGridError.invalidSettings); return }
        guard DisplayGridSettings.supports(input) else {
            errorMessage = processingErrorMessage(DisplayGridError.displayImageRequired); return
        }
        let operationParameters = settings.operationParameters
        let output = makeCachedPreviewOutput(prefix: "display-grid-v1", input: input,
            parameters: operationParameters, extension: "tiff")
        await runProcessingJob(title: "Display Grid Reduction", kind: .denoise, outputURL: output) {
            let result: ProcessingCommandResult
            if let cached = self.cachedResultIfAvailable(output: output, command: "suppress-grid") {
                result = cached
            } else {
                result = try await self.processingService.suppressDisplayGrid(input: input, output: output, settings: settings)
            }
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.denoise, parameters: operationParameters, outputURL: output,
                promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func startGreenCastPreview(settings: GreenCastSettings) {
        launch { await self.greenCastPreview(settings: settings) }
    }

    public func greenCastPreview(settings: GreenCastSettings) async {
        guard let input = validatedDisplayInputURL() else { return }
        var normalized = settings
        normalized.amount = ProcessingLimits.normalizedFinite(settings.amount, in: 0...1, fallback: 0.65)
        normalized.backgroundLimit = ProcessingLimits.normalizedFinite(settings.backgroundLimit, in: 0...1, fallback: 0.32)
        normalized.greenThreshold = ProcessingLimits.normalizedFinite(settings.greenThreshold, in: 0...1, fallback: 0)
        let appliedSettings = normalized
        let operationParameters = appliedSettings.operationParameters
        let output = makeCachedPreviewOutput(prefix: "green-cast-v1", input: input,
            parameters: operationParameters, extension: "tiff")
        await runProcessingJob(title: "Green Cast Adjustment", kind: .colorNeutralize, outputURL: output) {
            let result: ProcessingCommandResult
            if let cached = self.cachedResultIfAvailable(output: output, command: "color remove-green") {
                result = cached
            } else {
                result = try await self.processingService.removeGreenCast(input: input, output: output, settings: appliedSettings)
            }
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.colorNeutralize, parameters: operationParameters, outputURL: output,
                promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func colorNeutralizePreview(strength: Double) async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let normalizedStrength = ProcessingLimits.normalizedFinite(strength, in: 0...1, fallback: 1)
        let operationParameters = ["strength": String(normalizedStrength)]
        let output = makeCachedPreviewOutput(prefix: "neutralize", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Color Neutralize", kind: .colorNeutralize, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "color neutralize") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.colorNeutralize, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.colorNeutralize(
                input: input,
                output: output,
                strength: normalizedStrength
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.colorNeutralize, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func colorSaturatePreview(amount: Double) async {
        guard let input = validatedDisplayInputURL() else {
            return
        }

        let normalizedAmount = ProcessingLimits.normalizedFinite(amount, in: -0.5...1.5, fallback: 0.2)
        let operationParameters = ["amount": String(normalizedAmount)]
        let output = makeCachedPreviewOutput(prefix: "saturate", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Color Saturate", kind: .colorSaturate, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "color saturate") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.colorSaturate, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.colorSaturate(
                input: input,
                output: output,
                amount: normalizedAmount
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.colorSaturate, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func deconvolvePreview(iterations: Int, radius: Int, sigma: Double) async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        let normalizedIterations = min(max(iterations, 1), 32)
        let normalizedRadius = min(max(radius, 1), 8)
        let normalizedSigma = ProcessingLimits.normalizedFinite(sigma, in: 0.5...3.5, fallback: 1.2)
        let operationParameters = [
            "iterations": String(normalizedIterations),
            "radius": String(normalizedRadius),
            "sigma": String(normalizedSigma),
        ]
        let output = makeCachedPreviewOutput(prefix: "deconvolve", input: input, parameters: operationParameters)
        await runProcessingJob(title: "Deconvolve", kind: .deconvolve, outputURL: output) {
            if let cached = self.cachedResultIfAvailable(output: output, command: "deconvolve") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.recordOperation(.deconvolve, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return cached
            }
            let result = try await self.processingService.deconvolve(
                input: input,
                output: output,
                iterations: normalizedIterations,
                radius: normalizedRadius,
                sigma: normalizedSigma
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.recordOperation(.deconvolve, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return result
        }
    }

    public func refreshHistogram() async {
        guard let input = validatedDisplayInputURL(allowStandaloneFITS: true) else {
            return
        }

        await runJob(title: "Histogram", kind: .histogram) {
            let result = try await self.processingService.histogram(input: input, bins: 64)
            try Task.checkCancellation()
            let snapshot = try WorkspaceReportDecoder.parseHistogram(result, expectedBins: 64)
            self.histogram = snapshot
            self.curveReferenceHistogram = snapshot
            return self.message(for: result)
        }
    }

    public func applyCurvePreview(
        inputOverride: URL? = nil,
        referenceHistogramOverride: HistogramSnapshot? = nil
    ) async {
        guard let input = validatedDisplayInputURL(), inputOverride == nil || inputOverride == input else {
            return
        }

        let rawOptions = parameters.rawProcessingOptions
        let operationParameters = curveOperationParameters(
            points: parameters.curveEditorPoints,
            channel: parameters.curveChannel
        ).merging(rawDecodeParameters(from: rawOptions), uniquingKeysWith: { _, new in new })
        let curvePoints = parameters.curveEditorPoints
        let curvePointPairs = parameters.curvePointPairs
        let curveChannel = parameters.curveChannel
        let inputWidth = resolvedPixelWidthForCurveProcessing(at: input)
        let previewWidth = interactiveCurvePreviewWidth(for: parameters.previewWidth)
        let commitsProxy = processingService is CLIProcessingService &&
            inputWidth.map { $0 > previewWidth } == true
        var cacheParameters = operationParameters
        if commitsProxy {
            cacheParameters["previewWidth"] = String(previewWidth)
            cacheParameters["previewOnly"] = "true"
        }
        let output = makeCachedPreviewOutput(prefix: "curves", input: input, parameters: cacheParameters)

        await runProcessingJob(title: "Apply Curve", kind: .curves, outputURL: output) {
            let startedAt = Date()
            var executionPath = "processing-service"
            let referenceHistogram: HistogramSnapshot?
            if let referenceHistogramOverride {
                referenceHistogram = referenceHistogramOverride
            } else if let existingHistogram = self.curveReferenceHistogram {
                referenceHistogram = existingHistogram
            } else {
                referenceHistogram = try await self.bestEffortHistogram(for: input)
            }
            if let cached = self.cachedResultIfAvailable(output: output, command: "curves") {
                let annotated = self.annotatedCurveApplyResult(cached, executionSource: "cache")
                self.logCurveTelemetry(
                    event: "apply-curve-complete",
                    startedAt: startedAt,
                    source: "cache",
                    width: self.imagePixelWidth(at: input),
                    points: curvePoints.count
                )
                self.commitPreviewWithDeferredHistogramRefresh(
                    output,
                    resetCurveReferenceHistogram: false
                )
                self.curveReferenceHistogram = referenceHistogram
                self.recordOperation(.curves, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
                return annotated
            }
            let result: ProcessingCommandResult
            if let bridged = try await self.runEngineCurveApplyIfAvailable(
                input: input,
                output: output,
                points: curvePointPairs,
                channel: curveChannel,
                rawOptions: rawOptions,
                widthOverride: commitsProxy ? previewWidth : nil,
                retainDecodedSource: commitsProxy
            ) {
                executionPath = commitsProxy ? "engine-bridge-proxy" : "engine-bridge"
                result = bridged
            } else if commitsProxy {
                executionPath = "processing-service-proxy"
                result = try await self.processingService.makeCurvePreview(
                    input: input,
                    output: output,
                    width: previewWidth,
                    rawOptions: rawOptions,
                    points: curvePointPairs,
                    channel: curveChannel
                )
            } else {
                executionPath = "processing-service"
                result = try await self.processingService.curves(
                    input: input,
                    output: output,
                    points: curvePointPairs,
                    channel: curveChannel, rawOptions: rawOptions
                )
            }
            try Task.checkCancellation()
            self.logCurveTelemetry(
                event: "apply-curve-complete",
                startedAt: startedAt,
                source: executionPath,
                width: self.imagePixelWidth(at: input),
                points: curvePoints.count
            )
            self.commitPreviewWithDeferredHistogramRefresh(
                output,
                resetCurveReferenceHistogram: false
            )
            self.curveReferenceHistogram = referenceHistogram
            self.recordOperation(.curves, parameters: operationParameters, outputURL: output, promoteToLayer: true, sourceURL: input)
            return self.annotatedCurveApplyResult(result, executionSource: executionPath)
        }
    }
}
