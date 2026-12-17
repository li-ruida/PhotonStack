import Foundation
import Darwin
import PhotonStackAppCore

/// Inventory of the current preview directory. Unknown files are retained, never
/// treated as reclaimable just because they share a directory with app outputs.
public struct WorkspaceStorageSnapshot: Sendable {
    public let rootURL: URL
    public let managedFileCount: Int
    public let managedBytes: Int64
    public let protectedFileCount: Int
    public let protectedBytes: Int64
    public let reclaimableFileCount: Int
    public let reclaimableBytes: Int64
    public let availableCapacityBytes: Int64?
}

struct WorkspaceStorageScan: Sendable {
    let snapshot: WorkspaceStorageSnapshot
    let plan: PreviewCacheCleanupPlan
}

enum WorkspaceStorageScanner {
    static func isManagedFileName(_ name: String) -> Bool {
        ["cache-", "artifact-marked-", "cloud-marked-", "export-layer-stack-",
         "layer-stack-", "mask-brush-", "meteor-layer-", "replay-", "restore-meteors-"]
            .contains { name.hasPrefix($0) }
    }

    static func isManagedDirectoryName(_ name: String) -> Bool {
        ["clean-sequence-", "mosaic-", "registered-batch-", "replay-", "workflow-"]
            .contains { name.hasPrefix($0) }
    }

    static func scan(root: URL, protectedPaths: Set<String>, includeUnknownFiles: Bool = true) throws -> WorkspaceStorageScan {
        try Task.checkCancellation()
        var protectedPaths = protectedPaths
        // A calibrated input depends on adjacent signed evidence and its
        // original or portable solved master. Retain surviving sidecars even
        // if the recipe is temporarily unreadable or incomplete.
        var bundles = Set<URL>()
        for path in Array(protectedPaths) {
            try Task.checkCancellation()
            let alias = PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: path))
            protectedPaths.insert(alias)
            if alias != path { protectedPaths.insert(alias + ".photonstack-cache-receipt") }
            if alias.hasSuffix("/calibrated.fits") || path.hasSuffix("/calibrated.fits") {
                bundles.insert(URL(fileURLWithPath: alias).deletingLastPathComponent())
            }
        }
        for directory in bundles {
            try Task.checkCancellation()
            let recipe = directory.appendingPathComponent("recipe.txt")
            let dependencies = SpectralCalibrationDisplayPreview.dependencies(for: recipe)
            for item in dependencies + [directory.appendingPathComponent("source-master.fits")] {
                protectedPaths.insert(item.path)
                protectedPaths.insert(PhotonStackProject.assetIdentityPath(for: item))
            }
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var allCount = 0, retainedCount = 0
        var allBytes: Int64 = 0, retainedBytes: Int64 = 0, reclaimableBytes: Int64 = 0
        var reclaimable: [URL: FileVersionStamp] = [:]
        func collect(_ directory: URL, owned: Bool, topLevel: Bool = false) throws {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                try Task.checkCancellation()
                let url = url.standardizedFileURL
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    let childOwned = owned || (topLevel && isManagedDirectoryName(url.lastPathComponent))
                    // Cleanup confirmation only needs owned candidates; do not
                    // synchronously walk potentially large unrelated folders.
                    if childOwned || includeUnknownFiles { try collect(url, owned: childOwned) }
                } else if values.isRegularFile == true {
                    let bytes = Int64(max(0, values.fileSize ?? 0))
                    allCount += 1; allBytes += bytes
                    let eligible = owned || (topLevel && isManagedFileName(url.lastPathComponent))
                    if eligible, !protectedPaths.contains(url.path), !protectedPaths.contains(url.resolvingSymlinksInPath().path),
                       let version = FileVersionStamp(url.path, followSymlinks: false) {
                        reclaimable[url] = version
                        reclaimableBytes += bytes
                    } else {
                        retainedCount += 1; retainedBytes += bytes
                    }
                }
            }
        }
        if FileManager.default.fileExists(atPath: root.path) { try collect(root, owned: false, topLevel: true) }
        var volume = root
        while !FileManager.default.fileExists(atPath: volume.path), volume.path != "/" { volume.deleteLastPathComponent() }
        // Match the engine's currently available filesystem capacity. The
        // important-usage estimate includes reclaimable OS storage and can be
        // materially larger than the space available to a stack right now.
        let available = (try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        return WorkspaceStorageScan(snapshot: WorkspaceStorageSnapshot(
            rootURL: root, managedFileCount: allCount, managedBytes: allBytes,
            protectedFileCount: retainedCount, protectedBytes: retainedBytes,
            reclaimableFileCount: reclaimable.count, reclaimableBytes: reclaimableBytes,
            availableCapacityBytes: available
        ), plan: PreviewCacheCleanupPlan(totalBytes: reclaimableBytes, versions: reclaimable))
    }

    // Only unlink individual files reviewed by the user that are still orphans
    // and still the same generation. rmdir cannot recursively remove new files.
    static func clear(_ requested: PreviewCacheCleanupPlan, matching current: PreviewCacheCleanupPlan, root: URL) throws {
        let directory = root.standardizedFileURL
        let resolved = directory.resolvingSymlinksInPath().path + "/"
        var parents = Set<URL>()
        for (url, version) in current.versions {
            try Task.checkCancellation()
            guard requested.versions[url] == version, url.resolvingSymlinksInPath().path.hasPrefix(resolved),
                  FileVersionStamp(url.path, followSymlinks: false) == version else { continue }
            guard unlink(url.path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var parent = url.deletingLastPathComponent()
            while parent.path != directory.path && parent.path.hasPrefix(directory.path + "/") {
                parents.insert(parent)
                parent.deleteLastPathComponent()
            }
        }
        for url in parents.sorted(by: { $0.path.count > $1.path.count })
        where url.resolvingSymlinksInPath().path.hasPrefix(resolved) {
            try Task.checkCancellation()
            _ = rmdir(url.path)
        }
    }
}
