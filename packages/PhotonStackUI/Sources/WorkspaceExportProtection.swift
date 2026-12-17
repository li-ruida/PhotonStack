import Foundation

enum WorkspaceExportProtection {
    enum Failure: LocalizedError {
        case protectedSource(String)
        var errorDescription: String? {
            switch self {
            case let .protectedSource(path):
                "不能覆盖项目原片或处理所需文件，请另选导出位置。 / Choose another export location to preserve the project source or processing input.\n\(path)"
            }
        }
    }

    static func validateInBackground(_ destination: URL, sources: [URL], managedPreviewDirectory: URL? = nil) async throws {
        let validation = Task.detached(priority: .userInitiated) {
            try validate(destination, sources: sources, managedPreviewDirectory: managedPreviewDirectory)
        }
        try await withTaskCancellationHandler {
            try await validation.value
            try Task.checkCancellation()
        } onCancel: { validation.cancel() }
    }

    static func validate(_ destination: URL, sources: [URL], managedPreviewDirectory: URL? = nil) throws {
        try Task.checkCancellation()
        let target = destination.standardizedFileURL
        let resolvedTarget = target.resolvingSymlinksInPath()
        let targetIdentity = fileIdentity(resolvedTarget)
        let previewDirectory = managedPreviewDirectory?.standardizedFileURL
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "hif"]
        var pending = sources
        var visited: Set<String> = []
        while let source = pending.popLast() {
            try Task.checkCancellation()
            let logical = source.standardizedFileURL
            guard visited.insert(logical.path).inserted else { continue }
            let resolved = logical.resolvingSymlinksInPath()
            if resolved.lastPathComponent == "calibrated.fits",
               let recipe = SpectralCalibrationDisplayPreview.recipe(for: resolved) {
                pending += SpectralCalibrationDisplayPreview.dependencies(for: recipe)
            }
            if resolvedTarget.path == resolved.path || target.path == logical.path ||
                (targetIdentity != nil && targetIdentity == fileIdentity(resolved)) {
                throw Failure.protectedSource(source.path)
            }
            // Match cache protection even when a source alias outside the
            // preview directory points to an app-managed image inside it.
            for candidate in [logical, resolved] where
                candidate.deletingLastPathComponent() == previewDirectory &&
                candidate.lastPathComponent.hasPrefix("cache-") &&
                imageExtensions.contains(candidate.pathExtension.lowercased()) {
                pending.append(candidate.appendingPathExtension("photonstack-cache-receipt"))
            }
        }
    }

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private static func fileIdentity(_ url: URL) -> FileIdentity? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return FileIdentity(device: device.uint64Value, inode: inode.uint64Value)
    }
}
