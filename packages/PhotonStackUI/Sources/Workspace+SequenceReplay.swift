import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    func registeredSourceArtifact(
        for operation: EditOperation,
        recordedInputs: [URL]
    ) throws -> ProcessingArtifact? {
        if let rawArtifactID = operation.parameters["sourceArtifactID"] {
            guard let artifactID = UUID(uuidString: rawArtifactID),
                  let artifact = project.artifacts.first(where: {
                      $0.id == artifactID && $0.kind == .registeredSequence
                  })
            else {
                throw missingRecordedArtifactError(operation.kind)
            }
            return artifact
        }
        guard let artifactName = operation.parameters["sourceArtifact"],
              artifactName != "lights"
        else {
            return nil
        }
        let candidates = project.artifacts.filter {
            $0.kind == .registeredSequence && $0.name == artifactName
        }
        if recordedInputs.isEmpty == false {
            let exactMatches = candidates.filter { artifact in
                let candidateOutputs = Array(artifact.outputURLs.prefix(recordedInputs.count))
                return candidateOutputs.count == recordedInputs.count &&
                    zip(candidateOutputs, recordedInputs).allSatisfy { pair in
                        Self.urlsReferenceSameFile(pair.0, pair.1)
                    }
            }
            if exactMatches.count == 1 {
                return exactMatches[0]
            }
        }
        guard candidates.count == 1 else {
            throw missingRecordedArtifactError(operation.kind)
        }
        return candidates[0]
    }

    func registeredArtifactMatches(
        _ artifact: ProcessingArtifact,
        lights: [PhotonStackAsset]
    ) -> Bool {
        let lightIDs = Set(lights.map(\.id))
        if let rawSourceIDs = artifact.parameters["sourceFrameIDs"] {
            let tokens = rawSourceIDs.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let sourceIDs = tokens.compactMap(UUID.init(uuidString:))
            return sourceIDs.count == lights.count &&
                sourceIDs.count == tokens.count &&
                Set(sourceIDs) == lightIDs
        }
        let sourceURLs = artifact.frames.compactMap(\.sourceURL).map {
            Self.workspaceFileIdentityPath(for: $0)
        }
        return sourceURLs.count == lights.count &&
            Set(sourceURLs) == Set(lights.map {
                Self.workspaceFileIdentityPath(for: $0.originalURL)
            })
    }

    func rebuildRegisteredSequenceInputs(
        artifact: ProcessingArtifact
    ) async throws -> [URL] {
        let sourceAssets: [PhotonStackAsset]
        if artifact.parameters["sourceFrameIDs"] != nil {
            sourceAssets = try replayAssetsParameter(
                "sourceFrameIDs",
                in: artifact.parameters,
                operationKind: .register,
                fallback: []
            )
        } else {
            sourceAssets = try legacyRegisteredSequenceAssets(artifact)
        }
        guard sourceAssets.count >= 2 else {
            throw missingRecordedArtifactError(.register)
        }
        let referenceID = artifact.parameters["referenceID"].flatMap(UUID.init(uuidString:))
        let referenceIndex = referenceID.flatMap { id in sourceAssets.firstIndex(where: { $0.id == id }) }
            ?? artifact.frames.firstIndex(where: \.isReference)
            ?? 0
        guard sourceAssets.indices.contains(referenceIndex) else {
            throw missingRecordedArtifactError(.register)
        }
        let reference = sourceAssets[referenceIndex]
        let movingFrames = sourceAssets.enumerated().compactMap { index, asset in
            index == referenceIndex ? nil : asset
        }
        guard movingFrames.isEmpty == false else {
            throw missingRecordedArtifactError(.register)
        }

        let outputDirectory = trackReplayTemporaryDirectory(previewDirectory.appendingPathComponent(
            "replay-registered-artifact-\(artifact.id.uuidString)-\(UUID().uuidString)",
            isDirectory: true
        ))
        let alignment = artifact.parameters["alignment"]
            .flatMap(AlignmentMethod.init(rawValue:))
            ?? .distortion
        let result = try await processingService.registerBatch(
            reference: reference.originalURL,
            inputs: movingFrames.map(\.originalURL),
            outputDirectory: outputDirectory,
            alignment: alignment == .none ? .distortion : alignment,
            outputFormat: "fits"
        )
        try Task.checkCancellation()
        return try registeredSequenceOutputs(
            from: result,
            expectedInputs: [reference.originalURL] + movingFrames.map(\.originalURL),
            outputDirectory: outputDirectory,
            mode: alignment == .none ? .distortion : alignment,
            outputFormat: "fits"
        )
    }

    private func legacyRegisteredSequenceAssets(
        _ artifact: ProcessingArtifact
    ) throws -> [PhotonStackAsset] {
        guard artifact.frames.isEmpty == false else {
            throw missingRecordedArtifactError(.register)
        }
        var assets: [PhotonStackAsset] = []
        assets.reserveCapacity(artifact.frames.count)
        for frame in artifact.frames {
            guard let sourceURL = frame.sourceURL else {
                throw missingRecordedArtifactError(.register)
            }
            let matches = project.assets.filter {
                Self.urlsReferenceSameFile($0.originalURL, sourceURL)
            }
            guard matches.count == 1 else {
                throw missingRecordedArtifactError(.register)
            }
            assets.append(matches[0])
        }
        return assets
    }

    func registeredSequenceOutputs(
        from result: ProcessingCommandResult,
        expectedInputs: [URL],
        outputDirectory: URL,
        mode: AlignmentMethod,
        outputFormat: String
    ) throws -> [URL] {
        guard expectedInputs.isEmpty == false else {
            throw ProcessingServiceError.outputMissing(path: outputDirectory.path)
        }
        let report = try validatedBatchReport(
            result,
            expectedCommand: "register-batch",
            expectedInputs: expectedInputs,
            outputDirectory: outputDirectory,
            expectedMode: mode,
            expectedOutputFormat: outputFormat
        )
        let outputs = report.items.compactMap { item -> URL? in
            (item["output"] as? String).map(URL.init(fileURLWithPath:))
        }
        guard outputs.count == expectedInputs.count else {
            throw ProcessingServiceError.outputMissing(path: outputDirectory.path)
        }
        return outputs
    }

    func validatedBatchReport(
        _ result: ProcessingCommandResult,
        expectedCommand: String,
        expectedInputs: [URL],
        outputDirectory: URL,
        expectedMode: AlignmentMethod? = nil,
        expectedOutputFormat: String? = nil
    ) throws -> (object: [String: Any], items: [[String: Any]]) {
        do {
            let expectedItemCount = expectedInputs.count
            guard expectedItemCount > 0,
                  let object = try WorkspaceReportDecoder.parseJSONObject(from: result.standardOutput),
                  object["type"] as? String == "complete",
                  object["command"] as? String == expectedCommand,
                  WorkspaceReportDecoder.jsonInteger(object["frames"]) == expectedItemCount,
                  WorkspaceReportDecoder.jsonInteger(object["failedFrames"]) == 0,
                  let reportedOutputDirectory = object["outputDirectory"] as? String,
                  reportedOutputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  URL(fileURLWithPath: reportedOutputDirectory).standardizedFileURL == outputDirectory.standardizedFileURL,
                  let items = object["items"] as? [[String: Any]],
                  items.count == expectedItemCount,
                  items.enumerated().allSatisfy({ index, item in
                      guard WorkspaceReportDecoder.jsonBoolean(item["ok"]) == true,
                            let input = item["input"] as? String,
                            input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                            URL(fileURLWithPath: input).standardizedFileURL == expectedInputs[index].standardizedFileURL,
                            let output = item["output"] as? String,
                            output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                            Self.batchOutputIsUsable(
                                URL(fileURLWithPath: output),
                                inside: outputDirectory
                            )
                      else {
                          return false
                      }
                      return true
                  })
            else {
                throw ProcessingServiceError.invalidReport(command: expectedCommand)
            }
            let outputURLs = items.compactMap { item in
                (item["output"] as? String).map { URL(fileURLWithPath: $0).standardizedFileURL }
            }
            guard Set(outputURLs.map(\.path)).count == expectedItemCount else {
                throw ProcessingServiceError.invalidReport(command: expectedCommand)
            }
            if let expectedMode {
                guard object["mode"] as? String == expectedMode.rawValue,
                      WorkspaceReportDecoder.jsonInteger(object["alignedFrames"]) == expectedItemCount,
                      items.enumerated().allSatisfy({ index, item in
                          WorkspaceReportDecoder.jsonBoolean(item["reference"]) == (index == 0)
                      })
                else {
                    throw ProcessingServiceError.invalidReport(command: expectedCommand)
                }
            }
            if let expectedOutputFormat {
                guard object["outputFormat"] as? String == expectedOutputFormat,
                      outputURLs.allSatisfy({ outputURL in
                          Self.outputExtension(
                              outputURL.pathExtension,
                              matchesFormat: expectedOutputFormat
                          )
                      })
                else {
                    throw ProcessingServiceError.invalidReport(command: expectedCommand)
                }
                if expectedCommand == "artifacts clean-sequence",
                   WorkspaceReportDecoder.jsonInteger(object["cleanedFrames"]) != expectedItemCount {
                    throw ProcessingServiceError.invalidReport(command: expectedCommand)
                }
            }
            return (object, items)
        } catch let error as ProcessingServiceError {
            throw error
        } catch {
            throw ProcessingServiceError.invalidReport(command: expectedCommand)
        }
    }

    private static func batchOutputIsUsable(_ output: URL, inside outputDirectory: URL) -> Bool {
        let resolvedDirectory = outputDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedOutput = output.standardizedFileURL.resolvingSymlinksInPath()
        let directoryPrefix = resolvedDirectory.path.hasSuffix("/")
            ? resolvedDirectory.path
            : resolvedDirectory.path + "/"
        guard resolvedOutput.path.hasPrefix(directoryPrefix) else {
            return false
        }
        return CachedImage.isUsable(resolvedOutput)
    }

    static func outputExtension(_ pathExtension: String, matchesFormat format: String) -> Bool {
        let normalizedExtension = pathExtension.lowercased()
        switch format.lowercased() {
        case "png":
            return normalizedExtension == "png"
        case "tif", "tiff":
            return normalizedExtension == "tif" || normalizedExtension == "tiff"
        case "fit", "fits", "fts":
            return normalizedExtension == "fit" || normalizedExtension == "fits" || normalizedExtension == "fts"
        default:
            return false
        }
    }

    func missingRecordedArtifactError(
        _ operationKind: ProcessingOperationKind
    ) -> EditGraphReplayError {
        EditGraphReplayError(
            message: "\(localized(.editGraphMissingRecordedArtifact)): \(operationKind.rawValue)"
        )
    }

    func rebuildDecodedStackInputs(
        lights: [PhotonStackAsset],
        stackOperation: EditOperation
    ) async throws -> [URL] {
        let rawOptions = rawOptionsParameter(in: stackOperation)
        let decodeExportOptions = ExportOptions(
            bitDepth: .sixteen,
            colorSpace: rawOptions.linearOutput ? .linearSRGB : .srgb,
            fitsValueMode: .scientific,
            jpegQuality: 1.0
        )
        var inputs: [URL] = []
        inputs.reserveCapacity(lights.count)
        for light in lights {
            try Task.checkCancellation()
            guard light.kind == .raw else {
                inputs.append(light.originalURL)
                continue
            }
            var decodeParameters = rawDecodeParameters(from: rawOptions)
            decodeParameters["assetID"] = light.id.uuidString
            decodeParameters["replayMode"] = "stackInput"
            let output = makeCachedPreviewOutput(
                prefix: "replay-stack-raw",
                input: light.originalURL,
                parameters: decodeParameters,
                extension: "fits"
            )
            _ = try await runValidatedCachedStep(output: output, command: "stack raw decode") {
                try await processingService.convert(
                    input: light.originalURL,
                    output: output,
                    options: decodeExportOptions,
                    rawOptions: rawOptions
                )
            }
            inputs.append(output)
        }
        return inputs
    }

    func calibrationOperation(before stackOperation: EditOperation) -> EditOperation? {
        guard let stackIndex = project.editGraph.operations.firstIndex(where: { $0.id == stackOperation.id }) else {
            return nil
        }
        return project.editGraph.operations[..<stackIndex]
            .reversed()
            .first { $0.kind == .calibrate }
    }

    func replayAssetsParameter(
        _ name: String,
        in operation: EditOperation,
        fallback: [PhotonStackAsset]
    ) throws -> [PhotonStackAsset] {
        try replayAssetsParameter(
            name,
            in: operation.parameters,
            operationKind: operation.kind,
            fallback: fallback
        )
    }

    func replayRawAsset(for operation: EditOperation) throws -> PhotonStackAsset {
        if let rawAssetID = operation.parameters["assetID"] {
            guard let assetID = UUID(uuidString: rawAssetID),
                  let asset = project.assets.first(where: { $0.id == assetID && $0.kind == .raw })
            else {
                throw EditGraphReplayError(
                    message: "\(localized(.editGraphMissingRecordedAssets)): \(operation.kind.rawValue)"
                )
            }
            return asset
        }

        let rawAssets = project.assets.filter { $0.kind == .raw }
        guard rawAssets.count == 1 else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }
        return rawAssets[0]
    }

    func replayAssetParameter(
        _ name: String,
        legacyNameParameter: String,
        in operation: EditOperation
    ) throws -> PhotonStackAsset {
        let legacyName = operation.parameters[legacyNameParameter]
        let legacyMatches = legacyName.map { name in
            project.assets.filter { $0.displayName == name }
        } ?? []
        let resolved = try replayAssetsParameter(
            name,
            in: operation,
            fallback: legacyMatches.count == 1 ? legacyMatches : []
        )
        guard resolved.count == 1 else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }
        return resolved[0]
    }

    func replayAssetsParameter(
        _ name: String,
        in parameters: [String: String],
        operationKind: ProcessingOperationKind,
        fallback: [PhotonStackAsset],
        allowsEmpty: Bool = false
    ) throws -> [PhotonStackAsset] {
        guard let value = parameters[name] else {
            return fallback
        }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedValue.isEmpty, allowsEmpty {
            return []
        }
        let tokens = trimmedValue.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let ids = tokens.compactMap(UUID.init(uuidString:))
        guard ids.isEmpty == false,
              ids.count == tokens.count,
              tokens.allSatisfy({ $0.isEmpty == false })
        else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operationKind.rawValue)"
            )
        }
        var assetsByID: [PhotonStackAsset.ID: PhotonStackAsset] = [:]
        for asset in project.assets {
            guard assetsByID[asset.id] == nil else {
                throw EditGraphReplayError(
                    message: "\(localized(.editGraphInvalidRecordedAssets)): \(operationKind.rawValue)"
                )
            }
            assetsByID[asset.id] = asset
        }
        let resolved = ids.compactMap { assetsByID[$0] }
        guard resolved.count == ids.count else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphMissingRecordedAssets)): \(operationKind.rawValue)"
            )
        }
        return resolved
    }

    func rebuildCalibratedStackInputs(
        lights: [PhotonStackAsset],
        stackOperation: EditOperation,
        calibrationParameters: [String: String]
    ) async throws -> [URL] {
        let darks = try replayAssetsParameter(
            "calibrationDarkIDs",
            in: calibrationParameters,
            operationKind: stackOperation.kind,
            fallback: darkAssets,
            allowsEmpty: true
        )
        let biases = try replayAssetsParameter(
            "calibrationBiasIDs",
            in: calibrationParameters,
            operationKind: stackOperation.kind,
            fallback: biasAssets,
            allowsEmpty: true
        )
        let flats = try replayAssetsParameter(
            "calibrationFlatIDs",
            in: calibrationParameters,
            operationKind: stackOperation.kind,
            fallback: flatAssets,
            allowsEmpty: true
        )
        guard darks.isEmpty == false || biases.isEmpty == false || flats.isEmpty == false else {
            return lights.map(\.originalURL)
        }

        let masterMethod = calibrationParameters["masterMethod"]
            .flatMap(StackMethod.init(rawValue:))
            ?? stackMethodParameter("masterMethod", in: stackOperation, defaultValue: .median)
        let darkBiasState = calibrationParameters["darkBiasState"]
            .flatMap(CalibrationBiasState.init(rawValue:))
            ?? .included
        let flatBiasState = calibrationParameters["flatBiasState"]
            .flatMap(CalibrationBiasState.init(rawValue:))
            ?? .included
        var calibrationRawOptions = rawOptionsParameter(in: stackOperation)
        if calibrationParameters["rawWhiteBalance"] != nil {
            calibrationRawOptions = rawOptionsParameter(in: calibrationParameters)
        }
        calibrationRawOptions.linearOutput = true
        let outputDirectory = trackReplayTemporaryDirectory(previewDirectory.appendingPathComponent(
            "replay-calibration-\(stackOperation.id.uuidString)",
            isDirectory: true
        ))
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var log: [String] = []
        let masterDark = try await createMasterIfNeeded(
            title: "master dark",
            assets: darks,
            output: outputDirectory.appendingPathComponent("master-dark.fits"),
            method: masterMethod,
            rawOptions: calibrationRawOptions,
            log: &log
        )
        let masterBias = try await createMasterIfNeeded(
            title: "master bias",
            assets: biases,
            output: outputDirectory.appendingPathComponent("master-bias.fits"),
            method: masterMethod,
            rawOptions: calibrationRawOptions,
            log: &log
        )
        let masterFlat = try await createMasterIfNeeded(
            title: "master flat",
            assets: flats,
            output: outputDirectory.appendingPathComponent("master-flat.fits"),
            method: masterMethod,
            rawOptions: calibrationRawOptions,
            log: &log
        )

        var calibratedInputs: [URL] = []
        calibratedInputs.reserveCapacity(lights.count)
        for (index, light) in lights.enumerated() {
            try Task.checkCancellation()
            let baseName = light.originalURL.deletingPathExtension().lastPathComponent
            let output = outputDirectory.appendingPathComponent(
                "\(index + 1)-\(baseName).calibrated.fits"
            )
            _ = try await processingService.calibrate(
                light: light.originalURL,
                output: output,
                dark: masterDark,
                bias: masterBias,
                flat: masterFlat,
                darkBiasState: darkBiasState,
                flatBiasState: flatBiasState,
                rawOptions: calibrationRawOptions
            )
            calibratedInputs.append(output)
        }
        return calibratedInputs
    }

    func replayDrizzleMacro(
        _ operation: EditOperation,
        mode: EditGraphReplayMode
    ) async throws -> URL {
        let lights = try replayAssetsParameter("lightIDs", in: operation, fallback: lightAssets)
        guard lights.isEmpty == false else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }

        let scale = intParameter("scale", in: operation, defaultValue: 2)
        let pixfrac = doubleParameter("pixfrac", in: operation, defaultValue: 1.0)
        let alignment: AlignmentMethod
        if let rawAlignment = operation.parameters["alignment"],
           let storedAlignment = AlignmentMethod(rawValue: rawAlignment) {
            alignment = storedAlignment
        } else {
            alignment = boolParameter("alignTranslation", in: operation, defaultValue: true) ? .translation : .none
        }
        let cacheInput = lights.map(\.originalURL.path).joined(separator: "|")
        let cacheURL = URL(fileURLWithPath: cacheInput)
        let output = makeCachedPreviewOutput(
            prefix: "replay-drizzle",
            input: cacheURL,
            parameters: [
                "scale": String(scale),
                "pixfrac": String(pixfrac),
                "alignment": alignment.rawValue,
                "lights": inputSignature(lights.map(\.originalURL)),
                "replayMode": mode.cacheKey,
            ],
            extension: mode.scientificOutputExtension
        )
        _ = try await runValidatedCachedStep(output: output, command: "drizzle") {
            try await processingService.drizzle(
                inputs: lights.map(\.originalURL),
                output: output,
                scale: scale,
                pixfrac: pixfrac,
                alignment: alignment
            )
        }
        return output
    }
}
