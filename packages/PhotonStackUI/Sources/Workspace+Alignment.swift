import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    public func runDrizzle(scale: Int, pixfrac: Double = 1.0, alignment: AlignmentMethod) async {
        guard rejectMissingAsset(in: lightAssets) == false else {
            return
        }
        let normalizedScale = min(max(scale, 1), 4)
        let normalizedPixfrac = ProcessingLimits.normalizedFinite(pixfrac, in: 0.1...1, fallback: 1)
        let plannedLights = lightAssets
        let plannedCacheInput = URL(fileURLWithPath: plannedLights.map(\.originalURL.path).joined(separator: "|"))
        let plannedOutput = makeCachedPreviewOutput(
            prefix: "drizzle",
            input: plannedCacheInput,
            parameters: [
                "scale": String(normalizedScale),
                "pixfrac": String(normalizedPixfrac),
                "alignment": alignment.rawValue,
                "frames": String(plannedLights.count),
                "lightIDs": plannedLights.map(\.id.uuidString).joined(separator: ","),
                "lights": inputSignature(plannedLights.map(\.originalURL)),
            ],
            extension: "tiff"
        )
        await runJob(title: "Drizzle", kind: .drizzle, outputURL: plannedOutput) {
            let lights = self.lightAssets
            guard lights.isEmpty == false else {
                throw PhotonStackAppCore.WorkflowError(self.localized(.workflowNoLights))
            }

            let operationParameters = [
                "scale": String(normalizedScale),
                "pixfrac": String(normalizedPixfrac),
                "alignment": alignment.rawValue,
                "frames": String(lights.count),
                "lightIDs": lights.map(\.id.uuidString).joined(separator: ","),
                "lights": self.inputSignature(lights.map(\.originalURL)),
            ]
            let cacheInput = URL(fileURLWithPath: lights.map(\.originalURL.path).joined(separator: "|"))
            let output = self.makeCachedPreviewOutput(
                prefix: "drizzle",
                input: cacheInput,
                parameters: operationParameters,
                extension: "tiff"
            )
            if let cached = self.cachedResultIfAvailable(output: output, command: "drizzle") {
                try await self.commitPreviewAfterHistogramRefresh(output)
                self.appendDerivedArtifactAndLayer(
                    kind: .editedImage,
                    name: "Drizzle \(normalizedScale)x",
                    operationKind: .drizzle,
                    sourceArtifactIDs: self.sourceArtifactIDs(for: lights),
                    outputURLs: [output],
                    parameters: operationParameters,
                    metrics: [
                        "frames": String(lights.count),
                        "scale": String(normalizedScale),
                        "pixfrac": String(normalizedPixfrac),
                        "alignment": alignment.rawValue,
                    ],
                    layerKind: .baseImage
                )
                self.recordOperation(.drizzle, parameters: operationParameters, outputURL: output)
                return self.message(for: cached)
            }

            let result = try await self.processingService.drizzle(
                inputs: lights.map(\.originalURL),
                output: output,
                scale: normalizedScale,
                pixfrac: normalizedPixfrac,
                alignment: alignment
            )
            try Task.checkCancellation()
            try await self.commitPreviewAfterHistogramRefresh(output)
            self.appendDerivedArtifactAndLayer(
                kind: .editedImage,
                name: "Drizzle \(normalizedScale)x",
                operationKind: .drizzle,
                sourceArtifactIDs: self.sourceArtifactIDs(for: lights),
                outputURLs: [output],
                parameters: operationParameters,
                metrics: [
                    "frames": String(lights.count),
                    "scale": String(normalizedScale),
                    "pixfrac": String(normalizedPixfrac),
                    "alignment": alignment.rawValue,
                ],
                layerKind: .baseImage
            )
            self.recordOperation(.drizzle, parameters: operationParameters, outputURL: output)
            return self.message(for: result)
        }
    }

    public func register(reference: PhotonStackAsset, moving: PhotonStackAsset, alignment: AlignmentMethod) async {
        guard reference.id != moving.id,
              project.assets.contains(where: { $0.id == reference.id }),
              project.assets.contains(where: { $0.id == moving.id })
        else {
            return
        }
        guard rejectMissingAsset(in: [reference, moving]) == false else {
            return
        }
        let mode = alignment == .none ? AlignmentMethod.translation : alignment
        let operationParameters = [
            "reference": reference.id.uuidString,
            "moving": moving.id.uuidString,
            "alignment": mode.rawValue,
        ]
        let scientificOutput = makeCachedPreviewOutput(
            prefix: "registered",
            input: moving.originalURL,
            parameters: operationParameters,
            extension: "fits"
        )
        let previewOutput = makeCachedPreviewOutput(
            prefix: "registered-preview",
            input: scientificOutput,
            parameters: operationParameters,
            extension: "png"
        )

        await runProcessingJob(title: "Register Frames", kind: .register, outputURL: previewOutput) {
            let result = try await self.processingService.register(
                reference: reference.originalURL,
                moving: moving.originalURL,
                output: scientificOutput,
                alignment: mode
            )
            try Task.checkCancellation()
            let report = try WorkspaceReportDecoder.parseRegistrationReport(
                result,
                reference: reference,
                moving: moving,
                mode: mode,
                output: scientificOutput
            )
            let previewResult = try await self.processingService.makePreview(
                input: scientificOutput,
                output: previewOutput,
                width: self.parameters.previewWidth,
                rawOptions: self.parameters.rawProcessingOptions
            )
            try Task.checkCancellation()
            self.registrationReport = report
            try await self.commitPreviewAfterHistogramRefresh(previewOutput)
            let recordedParameters = [
                "reference": reference.displayName,
                "referenceID": reference.id.uuidString,
                "moving": moving.displayName,
                "movingID": moving.id.uuidString,
                "alignment": mode.rawValue,
                "matches": String(report.matches),
                "previewPath": previewOutput.path,
            ]
            self.appendDerivedArtifactAndLayer(
                kind: .registeredSequence,
                name: "Registered \(moving.displayName)",
                operationKind: .register,
                sourceArtifactIDs: self.sourceArtifactIDs(for: [reference, moving]),
                outputDirectory: scientificOutput.deletingLastPathComponent(),
                outputURLs: [scientificOutput],
                parameters: recordedParameters,
                metrics: [
                    "matches": String(report.matches),
                    "dx": String(report.dx),
                    "dy": String(report.dy),
                    "scale": String(report.scale),
                    "rotationDegrees": String(report.rotationDegrees),
                ],
                layerKind: .baseImage
            )
            self.recordOperation(.register, parameters: recordedParameters, outputURL: previewOutput)
            return ProcessingCommandResult(
                command: result.command,
                exitCode: result.exitCode,
                standardOutput: [result.standardOutput, previewResult.standardOutput]
                    .filter { $0.isEmpty == false }
                    .joined(separator: "\n"),
                standardError: [result.standardError, previewResult.standardError]
                    .filter { $0.isEmpty == false }
                    .joined(separator: "\n"),
                durationMilliseconds: result.durationMilliseconds
            )
        }
    }

    public func registerBatch(reference: PhotonStackAsset, alignment: AlignmentMethod) async {
        let mode = alignment == .none ? AlignmentMethod.distortion : alignment
        syncBatchRegistrationSelection(selectNewCandidates: false)
        let movingFrames = selectedBatchRegistrationMovingFrames(reference: reference)
        guard movingFrames.isEmpty == false else {
            errorMessage = localized(.registrationNoFramesSelected)
            return
        }
        guard rejectMissingAsset(in: [reference] + movingFrames) == false else {
            return
        }

        let outputDirectory = previewDirectory.appendingPathComponent("registered-batch-\(UUID().uuidString)", isDirectory: true)
        let sourceArtifactIDs = sourceArtifactIDs(for: [reference] + movingFrames)
        let operationParameters = [
            "reference": reference.displayName,
            "referenceID": reference.id.uuidString,
            "alignment": mode.rawValue,
            "frames": String(movingFrames.count + 1),
            "movingFrames": String(movingFrames.count),
            "selectedMovingFrameIDs": movingFrames.map(\.id.uuidString).joined(separator: ","),
            "batch": "true",
        ]

        await runProcessingJob(title: localized(.registerBatchFrames), kind: .register, outputURL: outputDirectory) {
            let result = try await self.processingService.registerBatch(
                reference: reference.originalURL,
                inputs: movingFrames.map(\.originalURL),
                outputDirectory: outputDirectory,
                alignment: mode,
                outputFormat: "fits"
            )
            try Task.checkCancellation()
            let report = try self.validatedBatchReport(
                result,
                expectedCommand: "register-batch",
                expectedInputs: [reference.originalURL] + movingFrames.map(\.originalURL),
                outputDirectory: outputDirectory,
                expectedMode: mode,
                expectedOutputFormat: "fits"
            )
            var artifact = WorkspaceReportDecoder.registeredSequenceArtifact(
                from: report.object,
                items: report.items,
                reference: reference,
                movingFrames: movingFrames,
                outputDirectory: outputDirectory,
                mode: mode,
                sourceArtifactIDs: sourceArtifactIDs
            )
            let outputItems = report.items.compactMap { item -> (path: String, isReference: Bool)? in
                guard let path = item["output"] as? String else {
                    return nil
                }
                return (path, item["reference"] as? Bool ?? false)
            }
            if let previewOutput = outputItems.first(where: { $0.isReference == false }) ?? outputItems.first {
                let firstOutput = previewOutput.path
                let scientificOutput = URL(fileURLWithPath: firstOutput)
                let displayPreview = self.makeCachedPreviewOutput(
                    prefix: "registered-batch-preview",
                    input: scientificOutput,
                    parameters: operationParameters,
                    extension: "png"
                )
                _ = try await self.processingService.makePreview(
                    input: scientificOutput,
                    output: displayPreview,
                    width: self.parameters.previewWidth,
                    rawOptions: self.parameters.rawProcessingOptions
                )
                let histogram = try await self.bestEffortHistogram(for: displayPreview)
                try Task.checkCancellation()
                artifact.parameters["previewPath"] = displayPreview.path
                artifact.parameters["outputFormat"] = "fits"
                self.project.appendArtifact(artifact)
                self.project.appendLayer(
                    ProcessingLayer(
                        name: artifact.name,
                        kind: .baseImage,
                        sourceArtifactID: artifact.id,
                        inputURL: displayPreview,
                        parameters: ["source": "registeredSequence"]
                    )
                )
                self.setPreview(displayPreview)
                self.histogram = histogram
                var recordedParameters = operationParameters
                recordedParameters["artifactID"] = artifact.id.uuidString
                recordedParameters["outputFormat"] = "fits"
                recordedParameters["previewPath"] = displayPreview.path
                self.recordOperation(.register, parameters: recordedParameters, outputURL: displayPreview)
            } else {
                throw ProcessingServiceError.invalidReport(command: "register-batch")
            }
            return result
        }
    }

    public func runStackWorkflow() async {
        guard rejectMissingAsset(in: lightAssets + darkAssets + biasAssets + flatAssets) == false else {
            return
        }
        if let warning = calibrationConfigurationWarning {
            errorMessage = warning
            return
        }
        await runJob(title: "Calibrate and Stack", kind: .stack, outputURL: nil) {
            let lights = self.lightAssets
            guard lights.isEmpty == false else {
                throw PhotonStackAppCore.WorkflowError(self.localized(.workflowNoLights))
            }
            let registeredSequence = self.latestArtifact(kind: .registeredSequence, minimumFrameCount: lights.count)
                .flatMap { artifact -> ProcessingArtifact? in
                    let outputs = Array(artifact.outputURLs.prefix(lights.count))
                    guard outputs.count == lights.count,
                          outputs.allSatisfy(CachedImage.isUsable),
                          self.registeredArtifactMatches(artifact, lights: lights)
                    else {
                        return nil
                    }
                    return artifact
                }

            var log: [String] = []
            let runDirectory = self.previewDirectory.appendingPathComponent("workflow-\(UUID().uuidString)", isDirectory: true)
            let mastersDirectory = runDirectory.appendingPathComponent("masters", isDirectory: true)
            try FileManager.default.createDirectory(at: mastersDirectory, withIntermediateDirectories: true)
            log.append("Workflow directory: \(runDirectory.path)")
            log.append("Lights: \(lights.count), darks: \(self.darkAssets.count), bias: \(self.biasAssets.count), flats: \(self.flatAssets.count)")

            let masterSteps = [self.darkAssets, self.biasAssets, self.flatAssets].filter { $0.isEmpty == false }.count
            let restoreMeteorSteps = self.parameters.workflowRestoreMeteors ? lights.count : 0
            let alignmentPasses = 1
            let prealignmentSteps = self.parameters.workflowAlignment == .none ? 0 : max(lights.count - 1, 0) * alignmentPasses
            let totalSteps = max(
                masterSteps + lights.count + prealignmentSteps + restoreMeteorSteps + 17,
                1
            )
            var completedSteps = 0
            let progressScope = ProcessingProgressContext.progressScope
            let stepSpan = 1.0 / Double(totalSteps)
            progressScope?.update(lowerBound: 0, upperBound: stepSpan)
            defer {
                progressScope?.update(lowerBound: 0, upperBound: 1)
            }
            @MainActor func advanceProgress(_ message: String) {
                completedSteps += 1
                let fraction = min(Double(completedSteps) / Double(totalSteps), 1)
                let nextStep = min(Double(completedSteps + 1) / Double(totalSteps), 1)
                progressScope?.update(lowerBound: fraction, upperBound: nextStep)
                self.updateProgress(fraction, message: message)
            }

            let masterMethod = self.parameters.workflowMasterMethod == .average ? StackMethod.average : StackMethod.median
            var calibrationRawOptions = self.parameters.rawProcessingOptions
            calibrationRawOptions.linearOutput = true
            let masterDark = try await self.createMasterIfNeeded(
                title: "master dark",
                assets: self.darkAssets,
                output: mastersDirectory.appendingPathComponent("master-dark.fits"),
                method: masterMethod,
                rawOptions: calibrationRawOptions,
                log: &log
            )
            if masterDark != nil {
                advanceProgress(self.language == .simplifiedChinese ? "已生成主暗场" : "Master dark")
            }
            let masterBias = try await self.createMasterIfNeeded(
                title: "master bias",
                assets: self.biasAssets,
                output: mastersDirectory.appendingPathComponent("master-bias.fits"),
                method: masterMethod,
                rawOptions: calibrationRawOptions,
                log: &log
            )
            if masterBias != nil {
                advanceProgress(self.language == .simplifiedChinese ? "已生成主偏置帧" : "Master bias")
            }
            let masterFlat = try await self.createMasterIfNeeded(
                title: "master flat",
                assets: self.flatAssets,
                output: mastersDirectory.appendingPathComponent("master-flat.fits"),
                method: masterMethod,
                rawOptions: calibrationRawOptions,
                log: &log
            )
            if masterFlat != nil {
                advanceProgress(self.language == .simplifiedChinese ? "已生成主平场" : "Master flat")
            }

            let hasCalibrationFrames = masterDark != nil || masterBias != nil || masterFlat != nil
            var stackInputs: [URL] = []
            var usedRegisteredSequence: ProcessingArtifact?
            if let registeredSequence,
               hasCalibrationFrames == false,
               registeredSequence.outputURLs.count >= lights.count {
                usedRegisteredSequence = registeredSequence
                stackInputs = Array(registeredSequence.outputURLs.prefix(lights.count))
                log.append("Using registered sequence artifact:")
                log.append("  \(registeredSequence.name)")
                log.append("  frames: \(stackInputs.count)")
                log.append("  output: \(registeredSequence.outputDirectory?.path ?? registeredSequence.previewURL?.deletingLastPathComponent().path ?? "")")
                advanceProgress(self.language == .simplifiedChinese ? "已读取配准序列" : "Loaded registered sequence")
            } else if hasCalibrationFrames {
                let calibratedDirectory = runDirectory.appendingPathComponent("calibrated", isDirectory: true)
                try FileManager.default.createDirectory(at: calibratedDirectory, withIntermediateDirectories: true)

                for light in lights {
                    try Task.checkCancellation()
                    let output = calibratedDirectory
                        .appendingPathComponent(light.id.uuidString + "-" + light.originalURL.deletingPathExtension().lastPathComponent)
                        .appendingPathExtension("calibrated.fits")
                    let calibrated = try await self.processingService.calibrate(
                        light: light.originalURL,
                        output: output,
                        dark: masterDark,
                        bias: masterBias,
                        flat: masterFlat,
                        darkBiasState: self.parameters.workflowDarkBiasState,
                        flatBiasState: self.parameters.workflowFlatBiasState,
                        rawOptions: calibrationRawOptions
                    )
                    try Task.checkCancellation()
                    log.append("Calibrated \(light.displayName):")
                    log.append(self.message(for: calibrated))
                    stackInputs.append(output)
                    advanceProgress(self.language == .simplifiedChinese ? "已校准 \(light.displayName)" : "Calibrated \(light.displayName)")
                }
            } else {
                log.append("No calibration frames assigned; decoding RAW lights with current RAW settings before stacking.")
                let rawDecodeDirectory = runDirectory.appendingPathComponent("decoded-raw", isDirectory: true)
                var createdRawDecodeDirectory = false
                let rawDecodeExportOptions = ExportOptions(
                    bitDepth: .sixteen,
                    colorSpace: self.parameters.rawProcessingOptions.linearOutput ? .linearSRGB : .srgb,
                    fitsValueMode: .scientific
                )
                for light in lights {
                    try Task.checkCancellation()
                    if light.kind == .raw {
                        if createdRawDecodeDirectory == false {
                            try FileManager.default.createDirectory(at: rawDecodeDirectory, withIntermediateDirectories: true)
                            createdRawDecodeDirectory = true
                        }
                        let decodedOutput = rawDecodeDirectory
                            .appendingPathComponent(light.id.uuidString + "-" + light.originalURL.deletingPathExtension().lastPathComponent)
                            .appendingPathExtension("decoded.fits")
                        let decoded = try await self.processingService.convert(
                            input: light.originalURL,
                            output: decodedOutput,
                            options: rawDecodeExportOptions,
                            rawOptions: self.parameters.rawProcessingOptions
                        )
                        try Task.checkCancellation()
                        log.append("Decoded RAW \(light.displayName):")
                        log.append(self.message(for: decoded))
                        stackInputs.append(decodedOutput)
                        advanceProgress(self.language == .simplifiedChinese ? "已解码 \(light.displayName)" : "Decoded \(light.displayName)")
                    } else {
                        stackInputs.append(light.originalURL)
                        advanceProgress(self.language == .simplifiedChinese ? "已加入队列：\(light.displayName)" : "Queued \(light.displayName)")
                    }
                }
            }

            let requestedAlignment = usedRegisteredSequence == nil ? self.parameters.workflowAlignment : .none
            if requestedAlignment != .none && stackInputs.count > 1 {
                let alignedDirectory = runDirectory.appendingPathComponent("aligned", isDirectory: true)
                try FileManager.default.createDirectory(at: alignedDirectory, withIntermediateDirectories: true)

                let referenceIndex = stackInputs.count / 2
                let referenceURL = stackInputs[referenceIndex]
                var alignedInputs = stackInputs
                log.append("Pre-aligning lights before stacking:")
                log.append("Reference frame: \(referenceURL.lastPathComponent), alignment: \(requestedAlignment.rawValue)")
                if requestedAlignment == .distortion {
                    log.append("Distortion alignment uses projective baseline matching followed by residual refinement passes.")
                }

                for index in stackInputs.indices {
                    try Task.checkCancellation()
                    let input = stackInputs[index]
                    let baseName = input.deletingPathExtension().lastPathComponent
                    if index == referenceIndex {
                        log.append("Kept reference aligned frame \(input.lastPathComponent):")
                        log.append("  output: \(input.path)")
                        continue
                    }

                    let output = alignedDirectory
                        .appendingPathComponent("\(String(format: "%02d", index + 1))-\(baseName)")
                        .appendingPathExtension("aligned.fits")

                    var passInput = input
                    for pass in 1...alignmentPasses {
                        try Task.checkCancellation()
                        let passOutput: URL
                        if pass == alignmentPasses {
                            passOutput = output
                        } else {
                            passOutput = alignedDirectory
                                .appendingPathComponent("\(String(format: "%02d", index + 1))-\(baseName).pass\(pass)")
                                .appendingPathExtension("aligned.fits")
                        }

                        let registerResult = try await self.processingService.register(
                            reference: referenceURL,
                            moving: passInput,
                            output: passOutput,
                            alignment: requestedAlignment
                        )
                        try Task.checkCancellation()
                        log.append("Aligned \(input.lastPathComponent):")
                        log.append(self.message(for: registerResult))
                        let metrics = try WorkspaceReportDecoder.parseRegistrationMetrics(
                            registerResult,
                            mode: requestedAlignment,
                            output: passOutput
                        )
                        log.append(
                            "Alignment check: pass=\(pass), matches=\(metrics.matches), fallback=\(metrics.usedFallback)"
                        )
                        passInput = passOutput
                        advanceProgress(self.language == .simplifiedChinese ? "已对齐 \(input.lastPathComponent)（第 \(pass) 遍）" : "Aligned \(input.lastPathComponent) pass \(pass)")
                    }
                    alignedInputs[index] = output
                }

                stackInputs = alignedInputs
            }

            let stackOutput = runDirectory.appendingPathComponent("stack.fits")
            let stackResult = try await self.processingService.stack(
                inputs: stackInputs,
                output: stackOutput,
                method: self.parameters.workflowStackMethod,
                alignment: .none
            )
            try Task.checkCancellation()
            log.append("Stacked calibrated lights:")
            log.append(self.message(for: stackResult))
            advanceProgress(self.language == .simplifiedChinese ? "已合成校准后的亮场" : "Stacked calibrated lights")

            var finalStackOutput = stackOutput
            if self.parameters.workflowRestoreMeteors {
                for (index, source) in stackInputs.enumerated() {
                    try Task.checkCancellation()
                    let output = runDirectory.appendingPathComponent("stack-meteors-\(index + 1).fits")
                    let restoreResult = try await self.processingService.restoreMeteors(
                        base: finalStackOutput,
                        source: source,
                        output: output
                    )
                    try Task.checkCancellation()
                    log.append("Restored meteors from \(lights[index].displayName):")
                    log.append(self.message(for: restoreResult))
                    finalStackOutput = output
                    advanceProgress(self.language == .simplifiedChinese ? "已恢复流星 \(index + 1)/\(stackInputs.count)" : "Restored meteors \(index + 1)/\(stackInputs.count)")
                }
            }

            let backgroundCorrectedStack = runDirectory.appendingPathComponent("stack-background.fits")
            let backgroundResult = try await self.processingService.background(
                input: finalStackOutput,
                output: backgroundCorrectedStack,
                model: "grid",
                mode: "subtract",
                strength: 0.55,
                preserveBrightness: true,
                protectBrightTargets: true
            )
            try Task.checkCancellation()
            log.append("Removed stacked-frame background gradient:")
            log.append(self.message(for: backgroundResult))
            finalStackOutput = backgroundCorrectedStack
            advanceProgress(self.language == .simplifiedChinese ? "已校正背景渐变" : "Removed background gradient")

            let stretchedPreview = runDirectory.appendingPathComponent("stack-stretched.png")
            let stretchResult = try await self.processingService.autoStretch(
                input: finalStackOutput,
                output: stretchedPreview,
                targetBackground: self.parameters.stretchTargetBackground
            )
            try Task.checkCancellation()
            log.append("Auto-stretched stack preview:")
            log.append(self.message(for: stretchResult))
            advanceProgress(self.language == .simplifiedChinese ? "已拉伸堆栈预览" : "Auto-stretched stack preview")

            let neutralizedPreview = runDirectory.appendingPathComponent("stack-neutralized.png")
            let neutralizeResult = try await self.processingService.colorNeutralize(
                input: stretchedPreview,
                output: neutralizedPreview,
                strength: 0.35
            )
            try Task.checkCancellation()
            log.append("Neutralized background color:")
            log.append(self.message(for: neutralizeResult))
            advanceProgress(self.language == .simplifiedChinese ? "已中和色偏" : "Neutralized color")

            let saturatedPreview = runDirectory.appendingPathComponent("stack-saturated.png")
            let saturateResult = try await self.processingService.colorSaturate(
                input: neutralizedPreview,
                output: saturatedPreview,
                amount: 0.18
            )
            try Task.checkCancellation()
            log.append("Balanced saturation:")
            log.append(self.message(for: saturateResult))
            advanceProgress(self.language == .simplifiedChinese ? "已调整饱和度" : "Balanced saturation")

            let denoisedPreview = runDirectory.appendingPathComponent("stack-denoised.png")
            let denoiseResult = try await self.processingService.denoise(
                input: saturatedPreview,
                output: denoisedPreview,
                amount: self.parameters.denoiseAmount,
                chromaAmount: self.parameters.denoiseChromaAmount,
                radius: self.parameters.denoiseRadius
            )
            try Task.checkCancellation()
            log.append("Reduced luminance/chroma noise:")
            log.append(self.message(for: denoiseResult))
            advanceProgress(self.language == .simplifiedChinese ? "预览降噪完成" : "Denoised preview")

            let contrastPreview = runDirectory.appendingPathComponent("stack-local-contrast.png")
            let contrastResult = try await self.processingService.localContrast(
                input: denoisedPreview,
                output: contrastPreview,
                amount: self.parameters.localContrastAmount,
                radius: self.parameters.localContrastRadius
            )
            try Task.checkCancellation()
            log.append("Enhanced local Milky Way contrast:")
            log.append(self.message(for: contrastResult))
            advanceProgress(self.language == .simplifiedChinese ? "已增强局部对比度" : "Enhanced local contrast")

            let redBalancedPreview = runDirectory.appendingPathComponent("stack-red-balanced.png")
            let redCurveResult = try await self.processingService.curves(
                input: contrastPreview,
                output: redBalancedPreview,
                points: [(0.0, 0.0), (0.45, 0.47), (1.0, 1.0)],
                channel: .red
            )
            try Task.checkCancellation()
            log.append("Applied red channel color balance:")
            log.append(self.message(for: redCurveResult))
            advanceProgress(self.language == .simplifiedChinese ? "已调整红通道" : "Balanced red channel")

            let greenBalancedPreview = runDirectory.appendingPathComponent("stack-green-balanced.png")
            let greenCurveResult = try await self.processingService.curves(
                input: redBalancedPreview,
                output: greenBalancedPreview,
                points: [(0.0, 0.0), (0.42, 0.37), (0.70, 0.66), (1.0, 1.0)],
                channel: .green
            )
            try Task.checkCancellation()
            log.append("Applied green channel color balance:")
            log.append(self.message(for: greenCurveResult))
            advanceProgress(self.language == .simplifiedChinese ? "已调整绿通道" : "Balanced green channel")

            let blueBalancedPreview = runDirectory.appendingPathComponent("stack-blue-balanced.png")
            let blueCurveResult = try await self.processingService.curves(
                input: greenBalancedPreview,
                output: blueBalancedPreview,
                points: [(0.0, 0.0), (0.45, 0.455), (1.0, 1.0)],
                channel: .blue
            )
            try Task.checkCancellation()
            log.append("Applied blue channel color balance:")
            log.append(self.message(for: blueCurveResult))
            advanceProgress(self.language == .simplifiedChinese ? "已调整蓝通道" : "Balanced blue channel")

            let luminanceBalancedPreview = runDirectory.appendingPathComponent("stack-luminance-balanced.png")
            let luminanceCurveResult = try await self.processingService.curves(
                input: blueBalancedPreview,
                output: luminanceBalancedPreview,
                points: [(0.0, 0.0), (0.25, 0.18), (0.55, 0.55), (1.0, 1.0)],
                channel: .luminance
            )
            try Task.checkCancellation()
            log.append("Applied luminance contrast balance:")
            log.append(self.message(for: luminanceCurveResult))
            advanceProgress(self.language == .simplifiedChinese ? "已调整亮度" : "Balanced luminance")

            let greenSuppressedPreview = runDirectory.appendingPathComponent("stack-green-suppressed.png")
            let greenSuppressResult = try await self.processingService.removeGreenCast(
                input: luminanceBalancedPreview,
                output: greenSuppressedPreview,
                amount: 0.70,
                backgroundLimit: 0.34
            )
            try Task.checkCancellation()
            log.append("Suppressed low-background green cast:")
            log.append(self.message(for: greenSuppressResult))
            advanceProgress(self.language == .simplifiedChinese ? "已校正绿色偏色" : "Suppressed green cast")

            let starReducedPreview = runDirectory.appendingPathComponent("stack-star-reduced.png")
            let starReductionResult = try await self.processingService.reduceStars(
                input: greenSuppressedPreview,
                output: starReducedPreview,
                amount: self.parameters.starReductionAmount,
                profileAware: self.parameters.profileAwareStarReduction,
                edgeAware: self.parameters.edgeAwareStarReduction
            )
            try Task.checkCancellation()
            log.append("Reduced star dominance:")
            log.append(self.message(for: starReductionResult))
            advanceProgress(self.language == .simplifiedChinese ? "已缩星" : "Reduced star dominance")

            let comaReducedPreview = runDirectory.appendingPathComponent("stack-coma-rounded.png")
            let comaReductionResult = try await self.processingService.reduceComa(
                input: starReducedPreview,
                output: comaReducedPreview,
                amount: self.parameters.comaReductionAmount,
                radius: self.parameters.comaReductionRadius,
                eccentricity: self.parameters.comaReductionEccentricity,
                edgeAware: self.parameters.edgeAwareComaReduction
            )
            try Task.checkCancellation()
            log.append("Rounded short star trails:")
            log.append(self.message(for: comaReductionResult))
            advanceProgress(self.language == .simplifiedChinese ? "已修正星点拖尾" : "Rounded star trails")

            let finalPreview = runDirectory.appendingPathComponent("stack-final.png")
            let polishStarReductionAmount = min(0.55, self.parameters.starReductionAmount + 0.15)
            let polishStarReductionResult = try await self.processingService.reduceStars(
                input: comaReducedPreview,
                output: finalPreview,
                amount: polishStarReductionAmount,
                profileAware: self.parameters.profileAwareStarReduction,
                edgeAware: self.parameters.edgeAwareStarReduction
            )
            try Task.checkCancellation()
            log.append("Polished shortened star profiles:")
            log.append(self.message(for: polishStarReductionResult))
            advanceProgress(self.language == .simplifiedChinese ? "已修正星点轮廓" : "Polished star profiles")

            let framedPreview = runDirectory.appendingPathComponent("stack-final-framed.png")
            let cropResult = try await self.processingService.runCLI(arguments: [
                "crop",
                "--input", finalPreview.path,
                "--output", framedPreview.path,
                "--aspect", "16:9",
                "--margin", "0.20",
            ])
            try Task.checkCancellation()
            log.append("Applied composition crop:")
            log.append(self.message(for: cropResult))
            advanceProgress(self.language == .simplifiedChinese ? "已裁切" : "Applied composition crop")

            try await self.commitPreviewAfterHistogramRefresh(framedPreview)
            advanceProgress(self.language == .simplifiedChinese ? "已更新直方图" : "Updated histogram")
            var sourceArtifactIDs = usedRegisteredSequence.map { [$0.id] } ?? []
            let sourceAssets = lights + self.darkAssets + self.biasAssets + self.flatAssets
            for sourceID in self.sourceArtifactIDs(for: sourceAssets)
                where sourceArtifactIDs.contains(sourceID) == false {
                sourceArtifactIDs.append(sourceID)
            }
            let stackArtifact = ProcessingArtifact(
                kind: .stackMaster,
                name: "Stack Master",
                operationKind: .stack,
                sourceArtifactIDs: sourceArtifactIDs,
                outputDirectory: runDirectory,
                outputURLs: [stackOutput],
                parameters: [
                    "stackMethod": self.parameters.workflowStackMethod.rawValue,
                    "alignment": requestedAlignment.rawValue,
                    "inputs": String(stackInputs.count),
                    "calibrationLightIDs": lights.map(\.id.uuidString).joined(separator: ","),
                    "calibrationDarkIDs": self.darkAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationBiasIDs": self.biasAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationFlatIDs": self.flatAssets.map(\.id.uuidString).joined(separator: ","),
                    "darkBiasState": self.parameters.workflowDarkBiasState.rawValue,
                    "flatBiasState": self.parameters.workflowFlatBiasState.rawValue,
                ],
                metrics: ["frames": String(stackInputs.count)]
            )
            self.project.appendArtifact(stackArtifact)
            let finalArtifact = ProcessingArtifact(
                kind: .editedImage,
                name: "Edited Stack Result",
                operationKind: .stack,
                sourceArtifactIDs: [stackArtifact.id],
                outputDirectory: runDirectory,
                outputURLs: [framedPreview],
                parameters: [
                    "background": "grid subtract 0.55",
                    "stretch": String(self.parameters.stretchTargetBackground),
                    "starReduction": String(self.parameters.starReductionAmount),
                    "comaReduction": String(self.parameters.comaReductionAmount),
                ],
                metrics: ["preview": framedPreview.lastPathComponent]
            )
            self.project.appendArtifact(finalArtifact)
            self.project.appendLayer(
                ProcessingLayer(
                    name: "Edited Stack",
                    kind: .baseImage,
                    sourceArtifactID: finalArtifact.id,
                    inputURL: framedPreview,
                    parameters: ["source": "stackWorkflow"]
                )
            )
            var stackOperationParameters = [
                "masterMethod": masterMethod.rawValue,
                "stackMethod": self.parameters.workflowStackMethod.rawValue,
                "alignment": requestedAlignment.rawValue,
                "lights": String(lights.count),
                "inputs": String(stackInputs.count),
                "artifactID": stackArtifact.id.uuidString,
                "sourceArtifact": usedRegisteredSequence?.name ?? "lights",
                "calibrationApplied": String(hasCalibrationFrames),
                "calibrationLightIDs": lights.map(\.id.uuidString).joined(separator: ","),
                "calibrationDarkIDs": self.darkAssets.map(\.id.uuidString).joined(separator: ","),
                "calibrationBiasIDs": self.biasAssets.map(\.id.uuidString).joined(separator: ","),
                "calibrationFlatIDs": self.flatAssets.map(\.id.uuidString).joined(separator: ","),
                "darkBiasState": self.parameters.workflowDarkBiasState.rawValue,
                "flatBiasState": self.parameters.workflowFlatBiasState.rawValue,
            ]
            stackOperationParameters.merge(self.rawDecodeParameters()) { _, recorded in recorded }
            if let usedRegisteredSequence {
                stackOperationParameters["sourceArtifactID"] = usedRegisteredSequence.id.uuidString
            }
            for (index, input) in stackInputs.enumerated() {
                stackOperationParameters["inputPath.\(index)"] = input.path
            }
            if hasCalibrationFrames {
                var calibrationParameters = [
                    "masterMethod": masterMethod.rawValue,
                    "calibrationLightIDs": lights.map(\.id.uuidString).joined(separator: ","),
                    "calibrationDarkIDs": self.darkAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationBiasIDs": self.biasAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationFlatIDs": self.flatAssets.map(\.id.uuidString).joined(separator: ","),
                    "darkBiasState": self.parameters.workflowDarkBiasState.rawValue,
                    "flatBiasState": self.parameters.workflowFlatBiasState.rawValue,
                ]
                calibrationParameters.merge(self.rawDecodeParameters(from: calibrationRawOptions)) { _, recorded in recorded }
                self.recordOperation(
                    .calibrate,
                    parameters: calibrationParameters,
                    outputURL: nil
                )
            }
            self.recordOperation(.stack, parameters: stackOperationParameters, outputURL: stackOutput)
            if self.parameters.workflowRestoreMeteors {
                var meteorParameters = [
                    "mode": "restoreSequence",
                    "sources": String(stackInputs.count),
                    "sourceLightIDs": lights.map(\.id.uuidString).joined(separator: ","),
                ]
                for (index, source) in stackInputs.enumerated() {
                    meteorParameters["sourcePath.\(index)"] = source.path
                }
                self.recordOperation(.meteorRestore, parameters: meteorParameters, outputURL: finalStackOutput)
            }
            self.recordOperation(.background, parameters: ["model": "grid", "mode": "subtract", "strength": "0.55"], outputURL: backgroundCorrectedStack)
            self.recordOperation(.stretch, parameters: ["targetBackground": String(self.parameters.stretchTargetBackground)], outputURL: stretchedPreview)
            self.recordOperation(.colorNeutralize, parameters: ["strength": "0.35"], outputURL: neutralizedPreview)
            self.recordOperation(.colorSaturate, parameters: ["amount": "0.18"], outputURL: saturatedPreview)
            self.recordOperation(
                .denoise,
                parameters: [
                    "amount": String(self.parameters.denoiseAmount),
                    "chromaAmount": String(self.parameters.denoiseChromaAmount),
                    "radius": String(self.parameters.denoiseRadius),
                ],
                outputURL: denoisedPreview
            )
            self.recordOperation(
                .localContrast,
                parameters: [
                    "amount": String(self.parameters.localContrastAmount),
                    "radius": String(self.parameters.localContrastRadius),
                ],
                outputURL: contrastPreview
            )
            self.recordOperation(.curves, parameters: ["channel": "red", "points": "0:0,0.45:0.47,1:1"], outputURL: redBalancedPreview)
            self.recordOperation(.curves, parameters: ["channel": "green", "points": "0:0,0.42:0.37,0.70:0.66,1:1"], outputURL: greenBalancedPreview)
            self.recordOperation(.curves, parameters: ["channel": "blue", "points": "0:0,0.45:0.455,1:1"], outputURL: blueBalancedPreview)
            self.recordOperation(.curves, parameters: ["channel": "luminance", "points": "0:0,0.25:0.18,0.55:0.55,1:1"], outputURL: luminanceBalancedPreview)
            self.recordOperation(.colorNeutralize, parameters: ["mode": "removeGreen", "amount": "0.70", "backgroundLimit": "0.34"], outputURL: greenSuppressedPreview)
            self.recordOperation(
                .starReduce,
                parameters: [
                    "amount": String(self.parameters.starReductionAmount),
                    "profileAware": String(self.parameters.profileAwareStarReduction),
                    "edgeAware": String(self.parameters.edgeAwareStarReduction),
                ],
                outputURL: starReducedPreview
            )
            self.recordOperation(
                .comaReduce,
                parameters: [
                    "amount": String(self.parameters.comaReductionAmount),
                    "radius": String(self.parameters.comaReductionRadius),
                    "eccentricity": String(self.parameters.comaReductionEccentricity),
                    "edgeAware": String(self.parameters.edgeAwareComaReduction),
                ],
                outputURL: comaReducedPreview
            )
            self.recordOperation(
                .starReduce,
                parameters: [
                    "amount": String(min(0.55, self.parameters.starReductionAmount + 0.15)),
                    "profileAware": String(self.parameters.profileAwareStarReduction),
                    "edgeAware": String(self.parameters.edgeAwareStarReduction),
                    "mode": "postComaPolish",
                ],
                outputURL: finalPreview
            )
            self.recordOperation(
                .crop,
                parameters: ["aspect": "16:9", "margin": "0.20"],
                outputURL: framedPreview
            )

            return log.joined(separator: "\n\n")
        }
    }

    func createMasterIfNeeded(
        title: String,
        assets: [PhotonStackAsset],
        output: URL,
        method: StackMethod,
        rawOptions: RawProcessingOptions,
        log: inout [String]
    ) async throws -> URL? {
        guard assets.isEmpty == false else {
            return nil
        }
        try Task.checkCancellation()
        let result = try await processingService.createMaster(
            output: output,
            method: method,
            inputs: assets.map(\.originalURL),
            rawOptions: rawOptions
        )
        log.append("Created \(title):")
        log.append(message(for: result))
        return output
    }
}
