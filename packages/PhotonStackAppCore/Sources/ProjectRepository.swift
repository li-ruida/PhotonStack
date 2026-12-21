import PhotonStorage
import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum ProjectRepositoryError: LocalizedError, Equatable {
    case duplicateIdentifier(collection: String)

    public var errorDescription: String? {
        switch self {
        case let .duplicateIdentifier(collection):
            return "Project contains duplicate identifiers in \(collection)"
        }
    }
}

public actor ProjectRepository {
    public static let projectFileName = "project.json"
    public static let databaseName = ProjectJournal.filename
    public static let packageExtension = "photonstack"
    public typealias Revision = SavedRevision
    public static let maximumDocumentBytes: UInt64 = 256 * 1_024 * 1_024

    private let encoder: JSONEncoder
    private let packageEncoder: JSONEncoder
    private let compactEncoder: JSONEncoder
    private let decoder: JSONDecoder
    private let fileManager: FileManager
    let maximumDocumentBytes: UInt64

    #if canImport(Darwin)
    private struct AssetIdentity {
        let parent: String
        let inode: ino_t
        let device: dev_t
        let changed: timespec
        let path: String
    }
    private var lastAssets: [String: AssetIdentity] = [:]

    private func autosaveIdentities(_ assets: [PhotonStackAsset]) -> [String] {
        var parents: [String: String] = [:], next: [String: AssetIdentity] = [:]
        let paths = assets.map { asset -> String in
            let url = asset.originalURL.standardizedFileURL
            let path = url.path
            var st = stat()
            // Resolve aliases and missing leaves every time. A symlink further
            // down a link chain may change without changing the first link.
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                return PhotonStackProject.assetIdentityPath(for: url)
            }
            let directory = url.deletingLastPathComponent()
            let parent = parents[directory.path] ?? PhotonStackProject.assetIdentityPath(for: directory)
            parents[directory.path] = parent
            if let entry = lastAssets[path], entry.parent == parent, entry.inode == st.st_ino, entry.device == st.st_dev,
               entry.changed.tv_sec == st.st_ctimespec.tv_sec, entry.changed.tv_nsec == st.st_ctimespec.tv_nsec {
                next[path] = entry
                return entry.path
            }
            let canonical = PhotonStackProject.assetIdentityPath(for: url)
            next[path] = AssetIdentity(parent: parent, inode: st.st_ino, device: st.st_dev, changed: st.st_ctimespec, path: canonical)
            return canonical
        }
        lastAssets = next
        return paths
    }
    #endif

    public init(
        fileManager: FileManager = .default,
        maximumDocumentBytes: UInt64 = ProjectRepository.maximumDocumentBytes
    ) {
        self.fileManager = fileManager
        self.maximumDocumentBytes = maximumDocumentBytes
        self.encoder = JSONEncoder()
        self.packageEncoder = JSONEncoder()
        self.compactEncoder = JSONEncoder()
        self.decoder = JSONDecoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        compactEncoder.dateEncodingStrategy = .iso8601
        packageEncoder.outputFormatting = [.sortedKeys]
        packageEncoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    public func save(_ project: PhotonStackProject, to directory: URL) throws {
        try write(project, to: directory, using: encoder)
    }

    public func autosave(_ project: PhotonStackProject, to directory: URL) throws {
        #if canImport(Darwin)
        try write(project, to: directory, using: compactEncoder, paths: autosaveIdentities(project.assets))
        #else
        try write(project, to: directory, using: compactEncoder)
        #endif
    }

    private func write(_ project: PhotonStackProject, to directory: URL, using encoder: JSONEncoder, paths: [String]? = nil) throws {
        try Self.validateIdentityUniqueness(in: project, paths: paths)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = directory.appendingPathComponent(Self.projectFileName)
        let database = directory.appendingPathComponent(Self.databaseName)
        let existing = fileManager.fileExists(atPath: database.path)
        if existing || (directory.pathExtension.lowercased() == Self.packageExtension &&
                        !fileManager.fileExists(atPath: legacy.path)) {
            let journal = try ProjectJournal(at: database, create: true, limit: maximumDocumentBytes)
            let previous: ProjectPackage.Index?
            if existing, try journal.hasRevisions() {
                previous = try decoder.decode(ProjectPackage.Index.self, from: journal.read())
                guard previous?.project.id == project.id else { throw JournalError.wrongProject }
            } else {
                previous = nil
            }
            let snapshot = try ProjectPackage.archive(project, in: directory, previous: previous)
            let data = try packageEncoder.encode(snapshot)
            try BoundedDocumentIO.requireFits(data, maximumBytes: maximumDocumentBytes)
            var records = project.assets.map { ProjectRecord("asset", $0.id, $0.originalURL.path) }
            records += project.editGraph.operations.map { ProjectRecord("edit", $0.id, $0.kind.rawValue) }
            records += project.artifacts.map { ProjectRecord("artifact", $0.id, $0.kind.rawValue) }
            records += project.layers.map { ProjectRecord("layer", $0.id, $0.name) }
            try Task.checkCancellation()
            try journal.save(project: project.id, document: data, records: records, automatic: encoder === compactEncoder)
            return
        }
        let data = try encoder.encode(project)
        try BoundedDocumentIO.requireFits(data, maximumBytes: maximumDocumentBytes)
        try data.write(to: legacy, options: .atomic)
    }

    #if os(macOS)
    /// Only a native package owns its directory. Legacy folders can contain
    /// arbitrary user files, including the original exposures.
    public func moveProjectToTrash(at directory: URL, expectedID: UUID?, protecting assets: [PhotonStackAsset]) throws {
        let root = directory.standardizedFileURL
        guard root.isFileURL, root.path != "/",
              try fileManager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw CocoaError(.fileReadInvalidFileName) }

        let package = root.pathExtension.lowercased() == Self.packageExtension
        let database = root.appendingPathComponent(Self.databaseName)
        let manifest = package ? database : root.appendingPathComponent(Self.projectFileName)
        guard (package || !fileManager.fileExists(atPath: database.path)),
              try fileManager.attributesOfItem(atPath: manifest.path)[.type] as? FileAttributeType == .typeRegular
        else { throw CocoaError(.fileReadCorruptFile) }

        let stored: PhotonStackProject
        if package {
            // Inspect the saved identity without restoring or hashing the products.
            let data = try ProjectJournal(at: database, create: false, limit: maximumDocumentBytes).read()
            stored = try decoder.decode(ProjectPackage.self, from: data).project
        } else {
            stored = try load(from: root)
        }
        guard expectedID == nil || stored.id == expectedID else { throw JournalError.wrongProject }
        let target = package ? root : manifest
        let targetPath = target.resolvingSymlinksInPath().path
        for asset in stored.assets + assets {
            for url in [asset.originalURL] + (asset.mosaicFolder?.frames ?? []) {
                try Task.checkCancellation()
                let path = url.resolvingSymlinksInPath().standardizedFileURL.path
                if path == targetPath || (package && path.hasPrefix(targetPath + "/")) {
                    throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey:
                        "项目中包含原片，无法移到废纸篓。 / The project contains original images and cannot be moved to Trash."])
                }
            }
        }
        try Task.checkCancellation()
        try fileManager.trashItem(at: target, resultingItemURL: nil)
    }
    #endif

    public func history(in directory: URL) throws -> [Revision] {
        let url = directory.appendingPathComponent(Self.databaseName)
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        return try ProjectJournal(at: url, create: false, limit: maximumDocumentBytes).history()
    }

    public func load(from directory: URL, revision: Int64? = nil) throws -> PhotonStackProject {
        let url = directory.appendingPathComponent(Self.databaseName)
        if fileManager.fileExists(atPath: url.path) {
            let journal = try ProjectJournal(at: url, create: false, limit: maximumDocumentBytes)
            let snapshot = try decoder.decode(ProjectPackage.self, from: journal.read(revision: revision))
            try Self.validateIdentityUniqueness(in: snapshot.project)
            return try snapshot.restore(in: directory)
        }
        guard revision == nil else { throw JournalError.revisionMissing }
        let data = try BoundedDocumentIO.read(
            from: directory.appendingPathComponent(Self.projectFileName),
            maximumBytes: maximumDocumentBytes,
            fileManager: fileManager
        )
        let project = try decoder.decode(PhotonStackProject.self, from: data)
        try Self.validateIdentityUniqueness(in: project)
        return project
    }

    private static func validateIdentityUniqueness(in project: PhotonStackProject, paths: [String]? = nil) throws {
        try requireUnique(project.assets.map(\.id), collection: "assets")
        try requireUnique(
            paths ?? project.assets.map { PhotonStackProject.assetIdentityPath(for: $0.originalURL) },
            collection: "asset locations"
        )
        try requireUnique(project.editGraph.operations.map(\.id), collection: "edit operations")
        try requireUnique(project.artifacts.map(\.id), collection: "artifacts")
        try requireUnique(project.layers.map(\.id), collection: "layers")
        try requireUnique(project.batchQueue.map(\.id), collection: "batch queue items")
        for artifact in project.artifacts {
            try requireUnique(
                artifact.frames.map(\.id),
                collection: "frames of artifact \(artifact.name)"
            )
        }
    }

    private static func requireUnique<ID: Hashable>(
        _ identifiers: [ID],
        collection: String
    ) throws {
        guard Set(identifiers).count == identifiers.count else {
            throw ProjectRepositoryError.duplicateIdentifier(collection: collection)
        }
    }
}
