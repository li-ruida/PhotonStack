import Foundation
import CryptoKit
import PhotonStackAppCore

/// Panel preparation runs outside the scene actor. Only complete masters with a
/// matching receipt may satisfy a panel node in another preview or full stitch.
package struct MosaicPanelProcessor: Sendable {
    private let frames: [URL]
    private let root, output: URL
    private let fingerprint: String
    package let requiresRecipe: Bool
    private var receipt: URL { output.appendingPathExtension("sha256") }

    package init(frames: [URL], root: URL, key: String, fingerprint: String) {
        self.frames = frames
        self.root = root
        self.fingerprint = fingerprint
        let scientific = frames.allSatisfy { [.fits, .raw].contains(AssetKind.detect(from: $0)) }
        requiresRecipe = scientific && frames.count >= 3
        output = root.appendingPathComponent(key).appendingPathExtension(scientific ? "fits" : "tiff")
    }

    package static func sourceKey(_ frames: [URL]) -> String {
        var hash = SHA256()
        for frame in frames {
            let attributes = try? FileManager.default.attributesOfItem(atPath: frame.resolvingSymlinksInPath().path)
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let bytes = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            hash.update(data: Data("\(frame.path.utf8.count):\(frame.path):\(modified):\(bytes):\(inode)\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    package func cachedMaster() async throws -> URL? {
        try Task.checkCancellation()
        if let missing = frames.first(where: { !FileManager.default.isReadableFile(atPath: $0.path) }) {
            throw PhotonStackAppCore.WorkflowError("找不到原片 / Missing frame\n\(missing.path)")
        }
        guard CachedImage.isUsable(output),
              let info = try? receipt.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == 64,
              let expected = try? String(contentsOf: receipt, encoding: .utf8),
              try CachedImage.digest(output) == expected else { return nil }
        guard fingerprint == Self.sourceKey(frames) else { throw DeepSkyRecipeError.inputsChanged }
        return output
    }

    package func render(using service: any ProcessingService, schema: DeepSkySchema?, backend: DeepSkyComputeBackend,
                        analysisWorkers: Int, stackWorkers: Int) async throws -> URL {
        let staging = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let master: URL
        let digest: String
        if requiresRecipe {
            guard let schema else { throw DeepSkyRecipeError.unsupportedVersion }
            // Panel staging only consumes the master. Keep pixel rejection
            // enabled, but avoid writing two full-size diagnostic maps.
            var settings = DeepSkySettings()
            settings.values["stack.rejection-maps"] = "off"
            let recipe = try settings.recipe(schema: schema, inputs: frames)
            let file = staging.appendingPathComponent("recipe.txt")
            try recipe.write(to: file, atomically: true, encoding: .utf8)
            let report = try await service.deepSky(recipe: file, outputDirectory: staging.appendingPathComponent("run"),
                analyzeOnly: false, analysisWorkers: analysisWorkers, stackWorkers: stackWorkers, computeBackend: backend)
            master = URL(fileURLWithPath: report.master)
            // deepSky already hashed this validated file inside our private staging directory.
            guard let verified = report.masterSHA256 else { throw DeepSkyRecipeError.invalidReport }
            digest = verified
        } else {
            master = staging.appendingPathComponent(output.lastPathComponent)
            _ = try await service.stack(inputs: frames, output: master, method: .average, alignment: .similarity)
            digest = try CachedImage.digest(master)
        }
        try Task.checkCancellation()
        guard CachedImage.isUsable(master) else { throw DeepSkyRecipeError.invalidReport }
        guard fingerprint == Self.sourceKey(frames) else { throw DeepSkyRecipeError.inputsChanged }
        try Task.checkCancellation()
        guard rename(master.path, output.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try digest.write(to: receipt, atomically: true, encoding: .utf8)
        return output
    }
}
