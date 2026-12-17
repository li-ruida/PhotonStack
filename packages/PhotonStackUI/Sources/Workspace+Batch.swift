import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    public func enqueueCurrent(_ kind: ProcessingOperationKind) {
        guard isBatchRunning == false,
              batchTask == nil,
              let input = validatedDisplayInputURL(allowStandaloneFITS: true)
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
        var previousVersion: FileVersionStamp? = nil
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

        // Refill one slot per completion. A slow exposure no longer stalls
        // unrelated queued work. Generation checks still retire obsolete queues.
        let service = processingService, previewDirectory = previewDirectory
        let settings = parameters
        let pending = batchQueue.indices.filter { batchQueue[$0].status == .queued }
        var cursor = 0, running = 0
        var reserved = Set<String>()
        await withTaskGroup(of: BatchItemOutcome.self) { group in
            while batchGeneration == generation {
                let limit = max(1, min(project.batchMaxConcurrentTasks, 4))
                while !Task.isCancelled && !isBatchPaused && running < limit && cursor < pending.count {
                    let index = pending[cursor]
                    cursor += 1
                    batchQueue[index].status = .running
                    batchQueue[index].recordAttempt()
                    let item = batchQueue[index]
                    let parameters = batchParameters(for: item.kind)
                    let output: URL
                    do {
                        var candidate = try makeBatchOutputURL(for: item, parameters: parameters)
                        if reserved.contains(candidate.path) {
                            let ext = candidate.pathExtension
                            candidate = candidate.deletingLastPathComponent()
                                .appendingPathComponent("batch-" + UUID().uuidString).appendingPathExtension(ext)
                        }
                        reserved.insert(candidate.path)
                        output = candidate
                    } catch {
                        batchQueue[index].status = .failed
                        batchQueue[index].message = error.localizedDescription
                        batchItemProgress[item.id] = 1
                        persistBatchQueue()
                        errorMessage = error.localizedDescription
                        updateBatchAggregateProgress(message: item.title)
                        continue
                    }
                    let jobID = UUID()
                    batchProgressJobItems[jobID] = item.id
                    running += 1
                    persistBatchQueue()
                    group.addTask {
                        let previousVersion = FileVersionStamp(output.path, followSymlinks: false)
                        do {
                            let result = try await ProcessingProgressContext.$jobID.withValue(jobID) {
                                try await Self.runQueuedItem(item, output: output, parameters: settings,
                                                              previewDirectory: previewDirectory, processingService: service)
                            }
                            return BatchItemOutcome(index: index, output: output, parameters: parameters, result: result,
                                                    errorMessage: nil, wasCancelled: false, progressJobID: jobID,
                                                    previousVersion: previousVersion)
                        } catch {
                            return BatchItemOutcome(index: index, output: output, parameters: parameters, result: nil,
                                                    errorMessage: error.localizedDescription,
                                                    wasCancelled: error is CancellationError || Task.isCancelled, progressJobID: jobID)
                        }
                    }
                }
                if running == 0 {
                    if Task.isCancelled || cursor == pending.count { break }
                    // Paused, and no child left that could wake group.next().
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                guard let outcome = await group.next() else { break }
                running -= 1
                guard batchGeneration == generation, batchQueue.indices.contains(outcome.index) else { break }
                finishBatchItem(outcome)
            }
            if batchGeneration != generation { group.cancelAll() }
        }
    }

    static func verifiedBatchPublication(at url: URL, replacing previous: FileVersionStamp?) -> Bool {
        guard let current = FileVersionStamp(url.path, followSymlinks: false), current != previous else { return false }
        return CachedImage.isUsable(url)
    }

    private func finishBatchItem(_ outcome: BatchItemOutcome) {
        let index = outcome.index
        batchProgressJobItems.removeValue(forKey: outcome.progressJobID)
        batchItemProgress[batchQueue[index].id] = 1
        // A cancelled service can report success without publishing. Only a
        // changed, readable product may survive a late cancellation. An old
        // preview at this deterministic path is not evidence of this attempt.
        let latePublication = Task.isCancelled && outcome.result != nil
        let published = !latePublication || outcome.output.map {
            Self.verifiedBatchPublication(at: $0, replacing: outcome.previousVersion)
        } == true
        if let result = outcome.result, let output = outcome.output, published {
            batchQueue[index].status = .succeeded
            batchQueue[index].outputURL = output
            batchQueue[index].message = message(for: result)
            setPreview(output)
            recordOperation(batchQueue[index].kind, parameters: outcome.parameters, outputURL: output,
                            sourceURL: batchQueue[index].inputURL)
            commandOutput = batchQueue[index].message
        } else if outcome.wasCancelled || Task.isCancelled {
            batchQueue[index].status = .cancelled
            batchQueue[index].message = localized(.cancellingTask)
        } else {
            batchQueue[index].status = .failed
            batchQueue[index].message = outcome.errorMessage ?? "Batch item failed"
            errorMessage = batchQueue[index].message
        }
        persistBatchQueue()
        updateBatchAggregateProgress(message: batchQueue[index].title)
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
