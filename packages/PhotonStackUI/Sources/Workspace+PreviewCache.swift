import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    private func storageScan(includingUnknown: Bool) async throws -> WorkspaceStorageScan {
        let root = previewDirectory
        let references = PreviewCacheReferences(self)
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let paths = references.protectedPaths(resolvingAliases: false)
            try Task.checkCancellation()
            return try WorkspaceStorageScanner.scan(root: root, protectedPaths: paths, includeUnknownFiles: includingUnknown)
        }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard root == previewDirectory, references == PreviewCacheReferences(self)
        else { throw CancellationError() }
        return result
    }

    public func storageSnapshot() async throws -> WorkspaceStorageSnapshot {
        try await storageScan(includingUnknown: true).snapshot
    }

    public func makePreviewCacheCleanupPlan() async -> PreviewCacheCleanupPlan? {
        guard !hasActiveProcessing, layerPreviewTask == nil else { return nil }
        do {
            errorMessage = nil
            let scan = try await storageScan(includingUnknown: false)
            return hasActiveProcessing || layerPreviewTask != nil ? nil : scan.plan
        } catch is CancellationError { return nil }
        catch {
            errorMessage = processingErrorMessage(error)
            return nil
        }
    }

    public func requestPreviewCacheCleanup() async {
        guard let plan = await makePreviewCacheCleanupPlan() else { return }
        if plan.fileCount > 0 { pendingPreviewCacheCleanupPlan = plan }
        else { commandOutput = localized(.previewCacheCleared) }
    }

    public func cancelPreviewCacheCleanup() {
        pendingPreviewCacheCleanupPlan = nil
    }

    public func confirmPreviewCacheCleanup(_ plan: PreviewCacheCleanupPlan) async {
        pendingPreviewCacheCleanupPlan = nil
        await clearPreviewCache(plan)
    }

    public func clearPreviewCache(_ requested: PreviewCacheCleanupPlan) async {
        guard !hasActiveProcessing, layerPreviewTask == nil else { return }
        guard requested.fileCount > 0 else {
            commandOutput = localized(.previewCacheCleared)
            return
        }
        await runLocalJob(title: language == .simplifiedChinese ? "清理预览缓存" : "Clear preview cache", kind: .inspect) {
            let current = try await self.storageScan(includingUnknown: false)
            guard self.layerPreviewTask == nil else { throw CancellationError() }
            let root = self.previewDirectory
            let task = Task.detached(priority: .utility) {
                try WorkspaceStorageScanner.clear(requested, matching: current.plan, root: root)
            }
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            return self.localized(.previewCacheCleared)
        }
    }

    public func clearPreviewCache() async {
        guard let plan = await makePreviewCacheCleanupPlan() else { return }
        await clearPreviewCache(plan)
    }

    func previewCacheProtectedPaths(resolvingAliases: Bool = true) -> Set<String> {
        PreviewCacheReferences(self).protectedPaths(resolvingAliases: resolvingAliases)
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
        // An unavailable file must not collide with a previous successful load.
        FileVersionStamp(url.path)?.reviewSignature ?? "unavailable-\(UUID().uuidString)"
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
        fileSignature(output)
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
