import Foundation
import PhotonStackAppCore

/// A run always owns a fresh directory. Only an engine-validated analysis
/// checkpoint may cross the boundary between an interrupted run and its retry.
public struct DeepSkyRunDirectory: Sendable {
    public let output: URL
    public let candidate: URL?

    public static func prepare(in root: URL, recipe: String, backend: DeepSkyComputeBackend,
                               previous: String?, forceFresh: Bool = false) async throws -> Self {
        try Task.checkCancellation()
        let graph = DeepSkyGraph(recipe: recipe, policy: .receipt)
        let prefix = "deep-sky-v1-" + backend.rawValue + "-" + graph.fingerprint(.registration) + "-"
        let output = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        if forceFresh { return Self(output: output, candidate: nil) }
        var newest: (file: URL, date: Date)?
        // The name is a lookup hint only. Avoid parsing arbitrary manifests or
        // following a link out of the project's processing directory.
        let runs = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles])) ?? []
        for run in runs where run.lastPathComponent.hasPrefix(prefix) {
            try Task.checkCancellation()
            guard UUID(uuidString: String(run.lastPathComponent.dropFirst(prefix.count))) != nil,
                  let folder = try? run.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  folder.isDirectory == true, folder.isSymbolicLink != true else { continue }
            let file = run.appendingPathComponent("analysis-cache.bin")
            guard let date = modificationDate(file) else { continue }
            if date > (newest?.date ?? .distantPast) { newest = (file, date) }
        }
        if let previous, !previous.isEmpty {
            let url = URL(fileURLWithPath: previous)
            // Preserve the recorded spelling on ties (including /var vs /private/var).
            if let date = modificationDate(url), date >= (newest?.date ?? .distantPast) {
                newest = (url, date)
            }
        }
        return Self(output: output, candidate: newest?.file)
    }

    private static func modificationDate(_ file: URL) -> Date? {
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                                             .contentModificationDateKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size >= 80, size <= 768 << 20,
              let digest = try? file.appendingPathExtension("sha256")
                .resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              digest.isRegularFile == true, digest.isSymbolicLink != true, digest.fileSize == 65 else { return nil }
        return info.contentModificationDate
    }
}
