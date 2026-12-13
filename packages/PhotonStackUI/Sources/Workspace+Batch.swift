import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    public func enqueueCurrent(_ kind: ProcessingOperationKind) {
        guard isBatchRunning == false,
              batchTask == nil,
              let input = validatedCurrentInputURL()
        else {
            return
        }
        guard Self.supportedBatchOperationKinds.contains(kind) else {
            errorMessage = processingErrorMessage(BatchQueueError.unsupportedOperation)
            return
        }

        let item = BatchQueueItem(title: kind.rawValue, kind: kind, inputURL: input)
        batchQueue.append(item)
        persistBatchQueue()
    }

    public func enqueueAllAssets(_ kind: ProcessingOperationKind) {
        guard isBatchRunning == false,
              batchTask == nil,
              project.assets.isEmpty == false,
              rejectMissingAsset(in: project.assets) == false
        else {
            return
        }
        guard Self.supportedBatchOperationKinds.contains(kind) else {
            errorMessage = processingErrorMessage(BatchQueueError.unsupportedOperation)
            return
        }
        let items = project.assets.map { asset in
            BatchQueueItem(title: "\(kind.rawValue) \(asset.displayName)", kind: kind, inputURL: asset.originalURL)
        }
        batchQueue.append(contentsOf: items)
        persistBatchQueue()
    }

    public func startBatchQueue() {
        guard isBatchRunning == false, isProcessing == false, activeTask == nil else {
            return
        }
        let queuedItems = batchQueue.filter { $0.status == .queued }
        guard queuedItems.isEmpty == false else {
            return
        }
        guard let missingInput = queuedItems.first(where: { inputFileExists($0.inputURL) == false }) else {
            startAvailableBatchQueue()
            return
        }
        errorMessage = "\(localized(.missingAssetProcessingError)): \(missingInput.inputURL.lastPathComponent)"
    }

    private func startAvailableBatchQueue() {

        rawPreviewGeneration += 1
        rawPreviewTask?.cancel()
        rawPreviewTask = nil
        isRawPreviewUpdating = false
        scene.startBatch { generation in
            await self.runBatchQueue(generation: generation)
        }
        activeBatchItemIDs = Set(batchQueue.lazy.filter { $0.status == .queued }.map(\.id))
        batchProgressJobItems.removeAll()
        batchItemProgress = Dictionary(uniqueKeysWithValues: activeBatchItemIDs.map { ($0, 0) })
        updateBatchAggregateProgress()
    }

    public func pauseBatchQueue() {
        guard isBatchRunning else {
            return
        }
        isBatchPaused = true
    }

    public func resumeBatchQueue() {
        guard isBatchRunning else {
            return
        }
        isBatchPaused = false
    }

    public func retryFailedBatchItems() {
        guard isBatchRunning == false, batchTask == nil else {
            return
        }
        for index in batchQueue.indices where batchQueue[index].status == .failed || batchQueue[index].status == .cancelled {
            batchQueue[index].status = .queued
            batchQueue[index].message = ""
        }
        persistBatchQueue()
    }

    public func clearBatchQueue() {
        guard isBatchRunning == false, batchTask == nil else {
            return
        }
        batchQueue.removeAll()
        persistBatchQueue()
    }

    public func setBatchOutputDirectory(_ directory: URL) {
        guard isBatchRunning == false, batchTask == nil else {
            return
        }
        _ = directory.startAccessingSecurityScopedResource()
        project.setBatchOutputDirectory(directory)
        triggerAutosave()
    }

    public func clearBatchOutputDirectory() {
        guard isBatchRunning == false, batchTask == nil else {
            return
        }
        project.setBatchOutputDirectory(nil)
        triggerAutosave()
    }

    public func setBatchOutputFormat(_ format: BatchOutputFormat) {
        guard isBatchRunning == false, batchTask == nil else {
            return
        }
        project.setBatchOutputFormat(format)
        triggerAutosave()
    }

    public func setBatchMaxConcurrentTasks(_ count: Int) {
        guard isBatchRunning == false, batchTask == nil else {
            return
        }
        project.setBatchMaxConcurrentTasks(count)
        triggerAutosave()
    }

    private func makeBatchOutputURL(for item: BatchQueueItem, parameters: [String: String]) throws -> URL {
        guard let outputDirectory = project.batchOutputDirectory else {
            return makeCachedPreviewOutput(
                prefix: "batch-\(item.kind.rawValue)",
                input: item.inputURL,
                parameters: parameters,
                extension: project.batchOutputFormat.fileExtension
            )
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let parameterText = parameters
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: "|")
        let cacheKey = [
            "schema=\(previewCacheSchemaVersion)",
            "build=\(cacheBuildIdentity)",
            "input=\(item.inputURL.path)",
            "source=\(fileSignature(item.inputURL))",
            "operation=\(item.kind.rawValue)",
            "parameters=\(parameterText)",
        ].joined(separator: "|")
        let digest = String(stableDigest(cacheKey).prefix(8))
        let baseName = sanitizedFilename(item.inputURL.deletingPathExtension().lastPathComponent)
        let filename = "\(baseName)-\(item.kind.rawValue)-\(digest).\(project.batchOutputFormat.fileExtension)"
        return outputDirectory.appendingPathComponent(filename)
    }

    private struct BatchItemOutcome: Sendable {
        var index: Int
        var output: URL?
        var parameters: [String: String]
        var result: ProcessingCommandResult?
        var errorMessage: String?
        var wasCancelled: Bool
        var progressJobID: UUID
    }

    private static let supportedBatchOperationKinds: [ProcessingOperationKind] = [
        .stretch,
        .denoise,
        .sharpen,
        .starReduce,
        .comaReduce,
    ]

    private func runBatchQueue(generation: Int) async {
        defer {
            if batchGeneration == generation {
                persistBatchQueue()
                scene.finishBatch(generation: generation)
                activeBatchItemIDs.removeAll()
                batchProgressJobItems.removeAll()
                batchItemProgress.removeAll()
                importPendingAssetsIfPossible()
            }
        }

        while true {
            guard batchGeneration == generation else {
                return
            }
            guard batchQueue.contains(where: { $0.status == .queued }) else {
                return
            }
            while isBatchPaused {
                if batchGeneration != generation {
                    return
                }
                if Task.isCancelled {
                    markRunningBatchItemsCancelled()
                    return
                }
                try? await Task.sleep(for: .milliseconds(150))
            }

            guard batchGeneration == generation else {
                return
            }
            if Task.isCancelled {
                markRunningBatchItemsCancelled()
                return
            }

            let indices = nextQueuedBatchIndices(limit: project.batchMaxConcurrentTasks)
            guard indices.isEmpty == false else {
                return
            }

            for index in indices {
                batchQueue[index].status = .running
                batchQueue[index].recordAttempt()
            }
            persistBatchQueue()

            let workItems = indices.map { index -> (index: Int, item: BatchQueueItem, output: URL?, parameters: [String: String], setupError: String?) in
                let item = batchQueue[index]
                let operationParameters = batchParameters(for: item.kind)
                do {
                    return (index, item, try makeBatchOutputURL(for: item, parameters: operationParameters), operationParameters, nil)
                } catch {
                    return (index, item, nil, operationParameters, error.localizedDescription)
                }
            }

            for workItem in workItems where workItem.setupError != nil {
                guard batchGeneration == generation else {
                    return
                }
                batchQueue[workItem.index].status = .failed
                batchQueue[workItem.index].message = workItem.setupError ?? ""
                batchItemProgress[workItem.item.id] = 1
                persistBatchQueue()
                errorMessage = workItem.setupError
                updateBatchAggregateProgress(message: workItem.item.title)
            }

            let runnableItems = workItems.compactMap { workItem -> (index: Int, item: BatchQueueItem, output: URL, parameters: [String: String], progressJobID: UUID)? in
                guard let output = workItem.output, workItem.setupError == nil else {
                    return nil
                }
                return (workItem.index, workItem.item, output, workItem.parameters, UUID())
            }
            for workItem in runnableItems {
                batchProgressJobItems[workItem.progressJobID] = workItem.item.id
            }

            await withTaskGroup(of: BatchItemOutcome.self) { group in
                let service = processingService
                let previewDirectory = previewDirectory
                let parameters = parameters
                for workItem in runnableItems {
                    group.addTask {
                        do {
                            let result = try await ProcessingProgressContext.$jobID.withValue(workItem.progressJobID) {
                                try await Self.runQueuedItem(
                                    workItem.item,
                                    output: workItem.output,
                                    parameters: parameters,
                                    previewDirectory: previewDirectory,
                                    processingService: service
                                )
                            }
                            return BatchItemOutcome(
                                index: workItem.index,
                                output: workItem.output,
                                parameters: workItem.parameters,
                                result: result,
                                errorMessage: nil,
                                wasCancelled: false,
                                progressJobID: workItem.progressJobID
                            )
                        } catch is CancellationError {
                            return BatchItemOutcome(
                                index: workItem.index,
                                output: workItem.output,
                                parameters: workItem.parameters,
                                result: nil,
                                errorMessage: nil,
                                wasCancelled: true,
                                progressJobID: workItem.progressJobID
                            )
                        } catch {
                            return BatchItemOutcome(
                                index: workItem.index,
                                output: workItem.output,
                                parameters: workItem.parameters,
                                result: nil,
                                errorMessage: error.localizedDescription,
                                wasCancelled: false,
                                progressJobID: workItem.progressJobID
                            )
                        }
                    }
                }

                for await outcome in group {
                    guard batchGeneration == generation else {
                        continue
                    }
                    guard batchQueue.indices.contains(outcome.index) else {
                        continue
                    }
                    batchProgressJobItems.removeValue(forKey: outcome.progressJobID)
                    batchItemProgress[batchQueue[outcome.index].id] = 1

                    if outcome.wasCancelled || Task.isCancelled {
                        batchQueue[outcome.index].status = .cancelled
                        batchQueue[outcome.index].message = localized(.cancellingTask)
                        persistBatchQueue()
                        updateBatchAggregateProgress(message: batchQueue[outcome.index].title)
                        continue
                    }

                    if let result = outcome.result, let output = outcome.output {
                        batchQueue[outcome.index].status = .succeeded
                        batchQueue[outcome.index].outputURL = output
                        batchQueue[outcome.index].message = message(for: result)
                        persistBatchQueue()
                        setPreview(output)
                        recordOperation(
                            batchQueue[outcome.index].kind,
                            parameters: outcome.parameters,
                            outputURL: output,
                            sourceURL: batchQueue[outcome.index].inputURL
                        )
                        commandOutput = batchQueue[outcome.index].message
                        updateBatchAggregateProgress(message: batchQueue[outcome.index].title)
                    } else {
                        batchQueue[outcome.index].status = .failed
                        batchQueue[outcome.index].message = outcome.errorMessage ?? "Batch item failed"
                        persistBatchQueue()
                        errorMessage = batchQueue[outcome.index].message
                        updateBatchAggregateProgress(message: batchQueue[outcome.index].title)
                    }
                }
            }

            guard batchGeneration == generation else {
                return
            }
            if Task.isCancelled {
                markRunningBatchItemsCancelled()
                return
            }
        }
    }

    private func nextQueuedBatchIndices(limit: Int) -> [Int] {
        let clampedLimit = max(1, min(limit, 4))
        return Array(batchQueue.indices.filter { batchQueue[$0].status == .queued }.prefix(clampedLimit))
    }

    func markRunningBatchItemsCancelled() {
        for index in batchQueue.indices where batchQueue[index].status == .running {
            batchQueue[index].status = .cancelled
            batchQueue[index].message = localized(.cancellingTask)
        }
        persistBatchQueue()
    }

    private static func runQueuedItem(
        _ item: BatchQueueItem,
        output: URL,
        parameters: ProcessingParameters,
        previewDirectory: URL,
        processingService: any ProcessingService
    ) async throws -> ProcessingCommandResult {
        try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        try Task.checkCancellation()
        let result: ProcessingCommandResult
        switch item.kind {
        case .stretch:
            result = try await processingService.autoStretch(
                input: item.inputURL,
                output: output,
                targetBackground: parameters.stretchTargetBackground
            )
        case .denoise:
            result = try await processingService.denoise(
                input: item.inputURL,
                output: output,
                amount: parameters.denoiseAmount,
                chromaAmount: parameters.denoiseChromaAmount,
                radius: parameters.denoiseRadius
            )
        case .sharpen:
            result = try await processingService.sharpen(
                input: item.inputURL,
                output: output,
                amount: parameters.sharpenAmount,
                radius: parameters.sharpenRadius
            )
        case .starReduce:
            result = try await processingService.reduceStars(
                input: item.inputURL,
                output: output,
                amount: parameters.starReductionAmount,
                profileAware: parameters.profileAwareStarReduction,
                edgeAware: parameters.edgeAwareStarReduction
            )
        case .comaReduce:
            result = try await processingService.reduceComa(
                input: item.inputURL,
                output: output,
                amount: parameters.comaReductionAmount,
                radius: parameters.comaReductionRadius,
                eccentricity: parameters.comaReductionEccentricity,
                edgeAware: parameters.edgeAwareComaReduction
            )
        default:
            throw BatchQueueError.unsupportedOperation
        }
        try Task.checkCancellation()
        return result
    }

    private func batchParameters(for kind: ProcessingOperationKind) -> [String: String] {
        switch kind {
        case .stretch:
            return ["targetBackground": String(parameters.stretchTargetBackground)]
        case .denoise:
            return [
                "amount": String(parameters.denoiseAmount),
                "chromaAmount": String(parameters.denoiseChromaAmount),
                "radius": String(parameters.denoiseRadius),
            ]
        case .sharpen:
            return ["amount": String(parameters.sharpenAmount), "radius": String(parameters.sharpenRadius)]
        case .starReduce:
            return [
                "amount": String(parameters.starReductionAmount),
                "profileAware": String(parameters.profileAwareStarReduction),
                "edgeAware": String(parameters.edgeAwareStarReduction),
            ]
        case .comaReduce:
            return [
                "amount": String(parameters.comaReductionAmount),
                "radius": String(parameters.comaReductionRadius),
                "eccentricity": String(parameters.comaReductionEccentricity),
                "edgeAware": String(parameters.edgeAwareComaReduction),
            ]
        default:
            return [:]
        }
    }
}
