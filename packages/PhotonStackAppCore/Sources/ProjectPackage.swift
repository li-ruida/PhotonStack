import Foundation
import PhotonStorage

/// The original asset URLs stay external. Only rendered products and the
/// auxiliary files needed to interpret a scientific master are archived.
struct ProjectPackage: Codable {
    /// Incremental writes only need product generations and the owning ID.
    /// Read and checksum the whole revision, but skip decoding its edit history.
    struct Index: Decodable {
        struct Owner: Decodable { let id: UUID }
        let project: Owner
        let products: [String: Product]
    }

    struct Product: Codable {
        let folder: UUID
        let digest: String
        let generation: String
        // The archived copy has its own identity. Older packages are verified
        // once on the next save, then unchanged masters need only a stat.
        let archiveGeneration: String?
    }
    let project: PhotonStackProject
    let products: [String: Product]

    private static func archiveGeneration(_ file: URL) throws -> String {
        guard let version = FileVersionStamp(file.path, followSymlinks: false) else {
            throw JournalError.damagedRevision
        }
        return version.archiveSignature
    }

    private static func generation(_ file: URL) throws -> String {
        guard let version = FileVersionStamp(file.path, followSymlinks: false) else {
            throw JournalError.damagedRevision
        }
        return "v2:" + version.reviewSignature
    }

    static func digest(_ file: URL) throws -> String {
        try StorageDigest.fileHex(file)
    }

    static func productURL(_ source: String, folder: UUID, in root: URL) throws -> URL {
        guard let sourcePath = ProjectResourcePath(source) else { throw JournalError.damagedRevision }
        let name = sourcePath.name
        #if os(Windows)
        guard !name.contains("\\"), !name.contains(":") else { throw JournalError.damagedRevision }
        #endif
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let url = base.appendingPathComponent("Products", isDirectory: true)
            .appendingPathComponent(folder.uuidString, isDirectory: true).appendingPathComponent(name)
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.path else {
            throw JournalError.damagedRevision
        }
        return url
    }

    static func archive(_ project: PhotonStackProject, in root: URL, previous: Index?) throws -> Self {
        let fm = FileManager.default
        let originals = Set(project.assets.map { $0.originalURL.standardizedFileURL.path })
        var files = Set<URL>()
        // Preserve the relative layout of compound scientific results and
        // their receipts. Unrelated edits often share one scratch directory.
        // A new sibling there must not duplicate every previous revision.
        var bundles = Set<String>()
        var manifests = Set<URL>()
        func parentPath(_ file: URL) -> String { file.deletingLastPathComponent().standardizedFileURL.path }
        for artifact in project.artifacts where [.stackMaster, .editedImage, .mask, .meteorLayer, .starLayer].contains(artifact.kind) {
            files.formUnion(artifact.outputURLs)
            // Keep explicitly listed worker manifests next to their scientific
            // products. Never discover auxiliary files by walking a directory.
            let companions: Set<String>
            switch artifact.parameters["productBundle"] {
            case "star-layers": companions = ["layers.txt", "provenance.txt"]
            case "star-render": companions = ["recipe.json"]
            case "channel-compose": companions = ["recipe.txt"]
            default: companions = []
            }
            if !companions.isEmpty {
                let folders = Set(artifact.outputURLs.filter { AssetKind.detect(from: $0) == .fits }.map(parentPath))
                manifests.formUnion(artifact.outputURLs.filter {
                    companions.contains($0.lastPathComponent) && folders.contains(parentPath($0))
                })
            }
            if artifact.outputURLs.count > 1 || artifact.kind == .stackMaster {
                bundles.formUnion(artifact.outputURLs.map(parentPath))
            }
        }
        if let preview = project.workspaceState?.previewURL { files.insert(preview) }
        if let result = project.workspaceState?.lastResult { files.insert(result.previewURL) }
        files.formUnion(project.layers.compactMap(\.inputURL))
        var auxiliary = Set<String>()
        if let report = project.deepSkySettings?.lastReport {
            let paths = [report.master, report.backgroundMaster, report.developed, report.rejectionHigh, report.rejectionLow]
            auxiliary = Set(report.noiseReferencePaths + report.drizzlePaths + report.monoPaths + [report.sensorPatternReport ?? ""])
            for path in paths + auxiliary where path.hasPrefix("/") {
                guard let file = ProjectResourcePath.localInput(path) else { continue }
                files.insert(file)
                bundles.insert(parentPath(file))
            }
        }

        // Keep original reports and reuse evidence byte-for-byte. Rewriting
        // them after a package move would invalidate their recorded hashes.
        var evidence = Set<URL>()
        func retainEvidence(for output: URL) {
            let parent = output.deletingLastPathComponent()
            let appReport = parent.appendingPathComponent("app-report.json")
            let receipt = parent.appendingPathComponent("app-result-reuse.json")
            if fm.fileExists(atPath: receipt.path) || previous?.products[receipt.path] != nil {
                bundles.insert(parentPath(output))
                evidence.insert(receipt)
                evidence.insert(appReport)
            }
        }
        if let developed = project.deepSkySettings?.lastReport?.developed, developed.hasPrefix("/"),
           let local = ProjectResourcePath.localInput(developed) {
            retainEvidence(for: local)
        }
        for op in project.editGraph.operations where op.kind == .stack && op.parameters["mode"] == "deepSkyRecipe" {
            if let path = op.parameters["output"], path.hasPrefix("/") {
                guard let output = ProjectResourcePath.localInput(path) else { continue }
                files.insert(output)
                retainEvidence(for: output)
            }
        }
        files.formUnion(evidence)
        let groups = Dictionary(grouping: files.filter { url in
            guard url.isFileURL, !ProjectResourcePath.isForeign(url), !originals.contains(url.standardizedFileURL.path) else { return false }
            return manifests.contains(url) || evidence.contains(url) || [.fits, .tiff, .png, .jpeg, .heif].contains(AssetKind.detect(from: url)) ||
                (auxiliary.contains(url.path) && ["txt","json","csv"].contains(url.pathExtension.lowercased()))
        }, by: { url in
            let parent = parentPath(url)
            return bundles.contains(parent) ? parent : url.standardizedFileURL.path
        })

        var prior: [String: (Product, URL)] = [:]
        for (path, product) in previous?.products ?? [:] {
            let archived = try productURL(path, folder: product.folder, in: root)
            prior[path] = (product, archived)
            prior[archived.path] = (product, archived)
        }
        var products: [String: Product] = [:]
        for group in groups.values {
            try Task.checkCancellation()
            var retained: [String: Product] = [:]
            var expectedDigests: [String: String] = [:]
            var inputs: [String: URL] = [:]
            for file in group {
                let path = file.path
                if let (old, archived) = prior[path],
                   archived.path == path || !fm.fileExists(atPath: path) || (try? generation(file)) == old.generation {
                    expectedDigests[path] = old.digest
                    // If the archive vanished, a surviving external source
                    // can rebuild it only when the copied bytes still match.
                    if archived.path != path, !fm.fileExists(atPath: archived.path), fm.fileExists(atPath: path) {
                        inputs[path] = file
                        continue
                    }
                    let stamp = try archiveGeneration(archived)
                    if stamp != old.archiveGeneration {
                        guard try digest(archived) == old.digest,
                              try archiveGeneration(archived) == stamp else { throw JournalError.damagedRevision }
                    }
                    retained[path] = Product(folder: old.folder, digest: old.digest,
                                             generation: old.generation, archiveGeneration: stamp)
                    inputs[path] = archived
                    continue
                }
                if fm.fileExists(atPath: path) { inputs[path] = file }
                else if evidence.contains(file) { throw JournalError.damagedRevision }
            }
            if retained.count == inputs.count && Set(retained.values.map(\.folder)).count <= 1 {
                products.merge(retained) { old, _ in old }
                continue
            }

            // Publish immutable siblings together. An interrupted save can only
            // leave an unreferenced folder, never mutate a committed revision.
            let folder = UUID()
            for (path, file) in inputs {
                try Task.checkCancellation()
                let original = try generation(file)
                let target = try productURL(path, folder: folder, in: root)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: file, to: target)
                let stamp = try archiveGeneration(target)
                let hash = try digest(target)
                guard try generation(file) == original, try archiveGeneration(target) == stamp else {
                    throw JournalError.damagedRevision
                }
                if let expected = expectedDigests[path], hash != expected { throw JournalError.damagedRevision }
                products[path] = Product(folder: folder, digest: hash,
                                         generation: retained[path]?.generation ?? original, archiveGeneration: stamp)
            }
        }
        return Self(project: project, products: products)
    }

    func restore(in root: URL) throws -> PhotonStackProject {
        var resolved: [String: URL] = [:]
        for (path, product) in products {
            let file = try Self.productURL(path, folder: product.folder, in: root)
            _ = try Self.generation(file)
            guard try Self.digest(file) == product.digest else { throw JournalError.damagedRevision }
            guard let key = ProjectResourcePath(path)?.key,
                  resolved.updateValue(file, forKey: key) == nil else { throw JournalError.damagedRevision }
        }
        func relocate(_ url: URL) -> URL {
            guard let key = ProjectResourcePath(url)?.key else { return url }
            return resolved[key] ?? url
        }
        func path(_ value: String) -> String {
            if let file = resolved[value] { return file.path }
            guard let reference = ProjectResourcePath(value), reference.isWindows else { return value }
            return resolved[reference.key]?.path ?? value
        }
        func parameters(_ values: [String: String]) -> [String: String] {
            values.mapValues(path)
        }
        var copy = project
        for i in copy.layers.indices {
            copy.layers[i].inputURL = copy.layers[i].inputURL.map(relocate)
            copy.layers[i].parameters = parameters(copy.layers[i].parameters)
        }
        for i in copy.artifacts.indices {
            var artifact = copy.artifacts[i]
            artifact.outputURLs = artifact.outputURLs.map(relocate)
            artifact.parameters = parameters(artifact.parameters)
            for j in artifact.frames.indices {
                artifact.frames[j].outputURL = artifact.frames[j].outputURL.map(relocate)
                artifact.frames[j].sourceURL = artifact.frames[j].sourceURL.map(relocate)
            }
            copy.artifacts[i] = artifact
        }
        for i in copy.editGraph.operations.indices {
            copy.editGraph.operations[i].parameters = parameters(copy.editGraph.operations[i].parameters)
        }
        if var state = copy.workspaceState {
            state.previewURL = state.previewURL.map(relocate)
            if var last = state.lastResult {
                last.previewURL = relocate(last.previewURL)
                if last.graphFingerprint == project.resultGraphFingerprint() {
                    last.graphFingerprint = copy.resultGraphFingerprint()
                }
                state.lastResult = last
            }
            copy.workspaceState = state
        }
        if var report = copy.deepSkySettings?.lastReport {
            report.master = path(report.master)
            report.backgroundMaster = path(report.backgroundMaster)
            report.developed = path(report.developed)
            report.rejectionHigh = path(report.rejectionHigh)
            report.rejectionLow = path(report.rejectionLow)
            report.noiseReference = report.noiseReference.map(path)
            report.noiseReferenceManifest = report.noiseReferenceManifest.map(path)
            report.noiseReferenceInputs = report.noiseReferenceInputs.map(path)
            report.monoMaster = report.monoMaster.map(path)
            report.monoCoverage = report.monoCoverage.map(path)
            report.drizzleWeights = report.drizzleWeights.map(path)
            report.drizzleProvenance = report.drizzleProvenance.map(path)
            report.sensorPatternReport = report.sensorPatternReport.map(path)
            copy.deepSkySettings?.lastReport = report
        }
        return copy
    }
}

extension PhotonStackProject {
    public func resultGraphFingerprint() -> String {
        struct State: Encodable { let graph: EditGraph; let layers: [ProcessingLayer]; let masks: [ProcessingArtifact] }
        let ids = Set(layers.compactMap(\.maskArtifactID))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(State(graph: editGraph, layers: layers,
            masks: artifacts.filter { ids.contains($0.id) })) else { return "" }
        return StorageDigest.hex(data)
    }
}
