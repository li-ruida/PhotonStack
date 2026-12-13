import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    public func makePreviewCacheCleanupPlan() -> PreviewCacheCleanupPlan? {
        guard isProcessing == false,
              isBatchRunning == false,
              isRawPreviewUpdating == false,
              activeTask == nil,
              foregroundTaskRequested == false
        else {
            return nil
        }

        do {
            errorMessage = nil
            return try buildPreviewCacheCleanupPlan()
        } catch {
            errorMessage = processingErrorMessage(error)
            return nil
        }
    }

    public func requestPreviewCacheCleanup() {
        guard let plan = makePreviewCacheCleanupPlan() else {
            return
        }
        guard plan.fileCount > 0 else {
            clearPreviewCache(plan)
            return
        }
        pendingPreviewCacheCleanupPlan = plan
    }

    public func cancelPreviewCacheCleanup() {
        pendingPreviewCacheCleanupPlan = nil
    }

    public func confirmPreviewCacheCleanup(_ plan: PreviewCacheCleanupPlan) {
        pendingPreviewCacheCleanupPlan = nil
        clearPreviewCache(plan)
    }

    public func clearPreviewCache(_ requestedPlan: PreviewCacheCleanupPlan) {
        guard isProcessing == false,
              isBatchRunning == false,
              isRawPreviewUpdating == false,
              activeTask == nil,
              foregroundTaskRequested == false
        else {
            return
        }

        do {
            let currentPlan = try buildPreviewCacheCleanupPlan()
            let requestedPaths = Set(requestedPlan.fileURLs.map { $0.standardizedFileURL.path })
            for url in currentPlan.fileURLs
            where requestedPaths.contains(url.standardizedFileURL.path) {
                try FileManager.default.removeItem(at: url)
            }
            try pruneEmptyManagedPreviewDirectories()
            errorMessage = nil
            commandOutput = localized(.previewCacheCleared)
        } catch {
            errorMessage = processingErrorMessage(error)
        }
    }

    public func clearPreviewCache() {
        guard let plan = makePreviewCacheCleanupPlan() else {
            return
        }
        clearPreviewCache(plan)
    }

    public func storageSnapshot() async throws -> WorkspaceStorageSnapshot {
        let root = previewDirectory
        let protectedPaths = previewCacheProtectedPaths()
        let scan = Task.detached(priority: .utility) {
            try WorkspaceStorageScanner.scan(root: root, protectedPaths: protectedPaths).snapshot
        }
        return try await withTaskCancellationHandler {
            try await scan.value
        } onCancel: {
            scan.cancel()
        }
    }

    private func buildPreviewCacheCleanupPlan() throws -> PreviewCacheCleanupPlan {
        let scan = try WorkspaceStorageScanner.scan(root: previewDirectory, protectedPaths: previewCacheProtectedPaths(), includeUnknownFiles: false)
        return PreviewCacheCleanupPlan(fileURLs: scan.reclaimableURLs, totalBytes: scan.snapshot.reclaimableBytes)
    }

    private func pruneEmptyManagedPreviewDirectories() throws {
        guard FileManager.default.fileExists(atPath: previewDirectory.path) else {
            return
        }
        let contents = try FileManager.default.contentsOfDirectory(
            at: previewDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        for directory in contents where Self.isManagedPreviewDirectoryName(directory.lastPathComponent) {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                continue
            }
            try pruneManagedPreviewDirectoryIfEmpty(directory)
        }
    }

    private func pruneManagedPreviewDirectoryIfEmpty(_ directory: URL) throws {
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        for child in contents {
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isDirectory == true, values.isSymbolicLink != true {
                try pruneManagedPreviewDirectoryIfEmpty(child)
            }
        }
        if try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private static func isManagedPreviewFileName(_ name: String) -> Bool {
        WorkspaceStorageScanner.isManagedFileName(name)
    }

    private static func isManagedPreviewDirectoryName(_ name: String) -> Bool {
        WorkspaceStorageScanner.isManagedDirectoryName(name)
    }

    func previewCacheProtectedPaths(resolvingAliases: Bool = true) -> Set<String> {
        var paths: Set<String> = []
        var visited: Set<String> = []

        func add(_ url: URL?) {
            if let url {
                let standardizedURL = url.standardizedFileURL
                guard visited.insert(standardizedURL.path).inserted else { return }
                var candidates = [standardizedURL]
                if resolvingAliases {
                    candidates.append(URL(fileURLWithPath: PhotonStackProject.assetIdentityPath(for: standardizedURL)))
                }
                for candidate in candidates {
                    paths.insert(candidate.path)
                    if isManagedPreviewCacheOutput(candidate) {
                        paths.insert(previewCacheReceiptURL(for: candidate).standardizedFileURL.path)
                    }
                }
            }
        }

        func add(_ graph: EditGraph) {
            for operation in graph.operations {
                // Includes report/sourceMaster/inputPath provenance, not just the
                // displayed output. History retains these references as well.
                for path in operation.parameters.values where path.hasPrefix("/") && !path.contains("\n") {
                    add(URL(fileURLWithPath: path))
                }
                if let selection = operation.parameters["panelSources"], let folders = try? MosaicPanelFolder.decodeSelection(selection) {
                    for folder in folders.values { folder.frames.forEach { add($0) } }
                }
                if let report = operation.parameters["report"] {
                    add(URL(fileURLWithPath: report).deletingLastPathComponent().appendingPathComponent(DeepSkyResultReuse.receiptFileName))
                }
            }
        }

        func add(_ layers: [ProcessingLayer]) {
            for layer in layers {
                add(layer.inputURL)
            }
        }

        add(previewURL)
        add(artifactMarkedPreviewURL)
        add(registrationReport?.outputURL)
        add(project.workspaceState?.previewURL)
        add(currentResultBookmark?.previewURL)
        add(project.workspaceState?.lastResult?.previewURL)
        add(project.editGraph)
        add(project.layers)
        // Imported products can live inside an app-managed cache directory.
        // Once imported, their source bytes are originals regardless of name.
        for asset in project.assets {
            add(asset.originalURL)
            asset.mosaicFolder?.frames.forEach { add($0) }
        }
        if let report = project.deepSkySettings?.lastReport {
            for path in [report.master, report.backgroundMaster, report.developed,
                         report.rejectionLow, report.rejectionHigh, report.sensorPatternReport ?? ""]
                + report.noiseReferencePaths + report.drizzlePaths + report.analysisCachePaths where !path.isEmpty {
                add(URL(fileURLWithPath: path))
            }
            report.frames.forEach { add(URL(fileURLWithPath: $0.input)) }
        }
        for artifact in project.artifacts {
            artifact.outputURLs.forEach { add($0) }
            artifact.frames.forEach { add($0.sourceURL); add($0.outputURL) }
            for path in artifact.parameters.values where path.hasPrefix("/") && !path.contains("\n") {
                add(URL(fileURLWithPath: path))
            }
        }
        for item in batchQueue {
            add(item.inputURL)
            add(item.outputURL)
        }
        for state in history.previews {
            add(state.previewURL)
            add(state.editGraph)
            add(state.layers)
        }
        for state in history.undoStack + history.redoStack {
            add(state.editGraph)
            add(state.layers)
        }
        return paths
    }

    func makePreviewOutput(prefix: String, extension pathExtension: String) -> URL {
        previewDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
            .appendingPathExtension(pathExtension)
    }

    static func managedPreviewDirectory(for projectID: PhotonStackProject.ID) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotonStackPreviews", isDirectory: true)
            .appendingPathComponent(projectID.uuidString, isDirectory: true)
    }

    func makeCachedPreviewOutput(
        prefix: String,
        input: URL,
        parameters: [String: String],
        extension pathExtension: String = "png",
        includeEditGraph: Bool = true,
        replayFingerprint: String? = nil
    ) -> URL {
        let parameterText = parameters
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: "|")
        var keyParts = [
            "schema=\(previewCacheSchemaVersion)",
            "build=\(cacheBuildIdentity)",
            "project=\(project.id.uuidString)",
            "prefix=\(prefix)",
            "input=\(input.path)",
            "source=\(fileSignature(input))",
            "parameters=\(parameterText)",
        ]
        if let replayFingerprint {
            keyParts.append("lineage=\(replayFingerprint)")
            keyParts.append("generation=\(cacheOutputSignature(input))")
            keyParts.append("backend=\(computeBackend.rawValue)")
        } else if includeEditGraph {
            keyParts.append("editGraph=\(editGraphCacheSignature(project.editGraph))")
        }
        let key = keyParts.joined(separator: "|")
        let digest = stableDigest(key)
        return previewDirectory
            .appendingPathComponent("cache-\(prefix)-\(digest)")
            .appendingPathExtension(pathExtension)
    }

    private func editGraphCacheSignature(_ editGraph: EditGraph) -> String {
        let text = editGraph.operations.map { operation in
            let parameters = operation.parameters
                .filter { $0.key != "output" }
                .map { "\($0.key)=\($0.value)" }
                .sorted()
                .joined(separator: ",")
            return "\(operation.id.uuidString):\(operation.kind.rawValue):\(operation.isEnabled):\(parameters)"
        }
        .joined(separator: ";")
        return stableDigest(text)
    }

    func fileSignature(_ url: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return "missing"
        }

        let modifiedAt = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return "\(modifiedAt):\(size)"
    }

    func sanitizedFilename(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = value.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let sanitized = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return sanitized.isEmpty ? "photonstack" : sanitized
    }

    func cachedResultIfAvailable(output: URL, command: String) -> ProcessingCommandResult? {
        guard CachedImage.isUsable(output), hasValidatedCacheReceipt(for: output) else {
            invalidateCacheReceipt(for: output)
            return nil
        }
        return ProcessingCommandResult(
            command: ["cache", command, output.path],
            exitCode: 0,
            standardOutput: "Using cached preview: \(output.path)",
            standardError: ""
        )
    }

    private func isManagedPreviewCacheOutput(_ output: URL) -> Bool {
        let standardizedOutput = output.standardizedFileURL
        let standardizedDirectory = previewDirectory.standardizedFileURL
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "hif"]
        return standardizedOutput.deletingLastPathComponent() == standardizedDirectory &&
            standardizedOutput.lastPathComponent.hasPrefix("cache-") &&
            imageExtensions.contains(standardizedOutput.pathExtension.lowercased())
    }

    private func previewCacheReceiptURL(for output: URL) -> URL {
        output.appendingPathExtension("photonstack-cache-receipt")
    }

    private func cacheOutputSignature(_ output: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: output.path) else {
            return "missing"
        }
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(fileSignature(output)):\(fileNumber)"
    }

    private func validatedCacheReceipt(for output: URL) -> PreviewCacheReceipt? {
        guard isManagedPreviewCacheOutput(output),
              let data = try? Data(contentsOf: previewCacheReceiptURL(for: output)),
              let receipt = try? JSONDecoder().decode(PreviewCacheReceipt.self, from: data)
        else {
            return nil
        }
        guard receipt.schema == previewCacheReceiptSchemaVersion,
              receipt.buildIdentity == cacheBuildIdentity,
              receipt.outputPath == output.standardizedFileURL.path,
              receipt.outputSignature == cacheOutputSignature(output)
        else {
            return nil
        }
        return receipt
    }

    private func hasValidatedCacheReceipt(for output: URL) -> Bool {
        validatedCacheReceipt(for: output) != nil
    }

    func cachedRawDecodeStatus(for output: URL) -> RawDecodeStatus? {
        validatedCacheReceipt(for: output)?.rawDecodeStatus
    }

    func recordValidatedCacheOutput(_ output: URL, rawDecodeStatus: RawDecodeStatus? = nil) {
        guard isManagedPreviewCacheOutput(output), CachedImage.isUsable(output) else {
            invalidateCacheReceipt(for: output)
            return
        }
        let receipt = PreviewCacheReceipt(
            schema: previewCacheReceiptSchemaVersion,
            buildIdentity: cacheBuildIdentity,
            outputPath: output.standardizedFileURL.path,
            outputSignature: cacheOutputSignature(output),
            rawDecodeStatus: rawDecodeStatus
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(receipt)
            try data.write(to: previewCacheReceiptURL(for: output), options: .atomic)
        } catch {
            invalidateCacheReceipt(for: output)
        }
    }

    func invalidateCacheReceipt(for output: URL?) {
        guard let output, isManagedPreviewCacheOutput(output) else {
            return
        }
        try? FileManager.default.removeItem(at: previewCacheReceiptURL(for: output))
    }

    func runValidatedCachedStep(
        output: URL,
        command: String,
        operation: () async throws -> ProcessingCommandResult
    ) async throws -> ProcessingCommandResult {
        if let cached = cachedResultIfAvailable(output: output, command: command) {
            return cached
        }
        let result = try await operation()
        try Task.checkCancellation()
        recordValidatedCacheOutput(output)
        return result
    }

    func stableDigest(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
