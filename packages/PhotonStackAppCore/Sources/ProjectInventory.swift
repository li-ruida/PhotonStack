import Foundation
import PhotonStorage

/// Logical bytes of distinct package paths. APFS may share their physical blocks.
/// Unreferenced items are informational and never deleted in place.
public struct ProjectInventory: Sendable {
    public let revisionCount: Int
    public let liveCount: Int
    public let liveBytes: Int64
    public let historicalBytes: Int64
    public let missing: [URL]
    public let unreferenced: [URL]
    public let unreferencedBytes: Int64
}

extension ProjectRepository {
    private struct Catalog {
        var count = 0
        var current: Set<URL> = []
        var digest: [URL: String] = [:]
    }

    private func catalog(in root: URL, projectID: UUID, journal: ProjectJournal) throws -> Catalog {
        let decoder = JSONDecoder()
        let revisions = try journal.history()
        guard !revisions.isEmpty else { throw JournalError.revisionMissing }
        var result = Catalog()
        for revision in revisions {
            try Task.checkCancellation()
            let data = try journal.read(revision: revision.id)
            let index = try decoder.decode(ProjectPackage.Index.self, from: data)
            guard index.project.id == projectID else { throw JournalError.wrongProject }
            for (path, product) in index.products {
                let file = try ProjectPackage.productURL(path, folder: product.folder, in: root)
                if let previous = result.digest[file], previous != product.digest { throw JournalError.damagedRevision }
                result.digest[file] = product.digest
                if result.count == 0 { result.current.insert(file) }
            }
            result.count += 1
        }
        guard try journal.history() == revisions else { throw CocoaError(.fileReadUnknown) }
        return result
    }

    public func inventory(in directory: URL, projectID: UUID) throws -> ProjectInventory {
        let base = directory.resolvingSymlinksInPath().standardizedFileURL
        let database = base.appendingPathComponent(Self.databaseName)
        let journal = try ProjectJournal(at: database, create: false, limit: maximumDocumentBytes)
        let index = try catalog(in: base, projectID: projectID, journal: journal)
        var live: Int64 = 0, history: Int64 = 0, other: Int64 = 0
        var missing = Set(index.digest.keys), extra: [URL] = []
        let productRoot = base.appendingPathComponent("Products", isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: productRoot.path) {
            guard productRoot.resolvingSymlinksInPath().path == productRoot.path else { throw JournalError.damagedRevision }
            for folder in try fm.contentsOfDirectory(at: productRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                try Task.checkCancellation()
                guard UUID(uuidString: folder.lastPathComponent) != nil else { continue }
                let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink == false else { continue }
                for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    let file = file.standardizedFileURL
                    guard let info = FileVersionStamp(file.path, followSymlinks: false) else { continue }
                    if missing.remove(file) != nil {
                        live += info.size
                        if !index.current.contains(file) { history += info.size }
                    } else {
                        other += info.size
                        extra.append(file)
                    }
                }
            }
        }
        return ProjectInventory(revisionCount: index.count, liveCount: index.digest.count - missing.count,
                                liveBytes: live, historicalBytes: history, missing: missing.sorted { $0.path < $1.path },
                                unreferenced: extra.sorted { $0.path < $1.path }, unreferencedBytes: other)
    }

    /// Keep every saved manual and automatic revision. Unpublished files, including
    /// those of an overlapping writer, stay in the source package undisturbed.
    public func copySavedRevisions(from directory: URL, projectID: UUID, to target: URL) throws {
        let fm = FileManager.default
        let base = directory.resolvingSymlinksInPath().standardizedFileURL
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard target.isFileURL, !fm.fileExists(atPath: target.path), base.path != parent.path,
              !parent.path.hasPrefix(base.path + "/") else { throw CocoaError(.fileWriteFileExists) }
        let stage = parent.appendingPathComponent(".photonstack-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let source = try ProjectJournal(at: base.appendingPathComponent(Self.databaseName),
                                        create: false, limit: maximumDocumentBytes)
        let snapshot = stage.appendingPathComponent(Self.databaseName)
        try source.snapshot(to: snapshot)
        let copy = try ProjectJournal(at: snapshot, create: false, limit: maximumDocumentBytes)
        let index = try catalog(in: base, projectID: projectID, journal: copy)
        for (file, expected) in index.digest {
            try Task.checkCancellation()
            let folder = file.deletingLastPathComponent().lastPathComponent
            let path = stage.appendingPathComponent("Products", isDirectory: true).appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            let dest = path.appendingPathComponent(file.lastPathComponent)
            guard let stamp = FileVersionStamp(file.path, followSymlinks: false) else { throw JournalError.damagedRevision }
            try fm.copyItem(at: file, to: dest)
            guard FileVersionStamp(file.path, followSymlinks: false) == stamp,
                  FileVersionStamp(dest.path, followSymlinks: false) != nil,
                  try ProjectPackage.digest(dest) == expected else { throw JournalError.damagedRevision }
        }
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: target)
    }
}
