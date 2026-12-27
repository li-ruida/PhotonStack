import Foundation
import PhotonStackAppCore

/// Inventory of the current workspace. Only an explicit backup reads image
/// content. File existence alone never authorizes a relink or scientific reuse.
struct ProjectRecovery: Sendable {
    enum Purpose: Int, CaseIterable, Sendable { case display, edit, rebuild }

    struct File: Sendable {
        let url: URL
        let purpose: Purpose
        let size: Int64?
    }

    let files: [File]
    let calibrated: [UUID: [URL]]

    /// Folder imports make one representative asset. A saved stitch can
    /// reference a different snapshot of that same folder. Neither set may
    /// be rediscovered from the contents of the directory at backup time.
    private static func panelFrames(_ project: PhotonStackProject) throws -> [URL] {
        var frames = Set<URL>()
        for asset in project.assets {
            guard let folder = asset.mosaicFolder else { continue }
            frames.insert(asset.originalURL)
            frames.formUnion(folder.frames)
        }
        for operation in project.editGraph.operations where operation.kind == .mosaic {
            try Task.checkCancellation()
            guard let snapshot = operation.parameters["panelSources"] else { continue }
            for folder in try MosaicPanelFolder.decodeSelection(snapshot).values {
                frames.formUnion(folder.frames)
            }
        }
        return Set(frames.map(\.standardizedFileURL)).sorted { $0.path < $1.path }
    }

    init(_ project: PhotonStackProject, preview: URL?) throws {
        var items = [String: File]()
        var bundles = [UUID: [URL]]()
        func add(_ url: URL?, _ purpose: Purpose) {
            guard let url, url.isFileURL else { return }
            let foreign = ProjectResourcePath.isForeign(url)
            let path = foreign ? url : url.standardizedFileURL
            let key = ProjectResourcePath.storedPath(path)
            if let prior = items[key], prior.purpose.rawValue <= purpose.rawValue { return }
            items[key] = File(url: path, purpose: purpose, size: foreign ? nil : FileVersionStamp(path.path)?.size)
        }
        add(preview ?? project.workspaceState?.previewURL, .display)
        add(project.workspaceState?.lastResult?.previewURL, .display)
        for layer in project.layers { add(layer.inputURL, .edit) }
        for item in project.artifacts where [.editedImage, .stackMaster, .mask, .starLayer, .meteorLayer].contains(item.kind) {
            for url in item.outputURLs { add(url, .edit) }
        }
        if let settings = project.deepSkySettings {
            for key in ["calibration.darks", "calibration.flats", "calibration.biases"] {
                for path in DeepSkySettings.calibrationPaths(settings.values[key] ?? "") ?? [] {
                    add(ProjectResourcePath.referenceURL(path), .rebuild)
                }
            }
            if let report = settings.lastReport {
                for path in [report.master, report.backgroundMaster, report.developed] + report.monoPaths
                    where path.hasPrefix("/") { add(ProjectResourcePath.referenceURL(path), .edit) }
                for frame in report.frames { add(ProjectResourcePath.referenceURL(frame.input), .rebuild) }
            }
        }
        for frame in try Self.panelFrames(project) { add(frame, .rebuild) }
        for asset in project.assets {
            try Task.checkCancellation()
            let url = asset.originalURL
            add(url, .rebuild)
            guard !ProjectResourcePath.isForeign(url), url.lastPathComponent == "calibrated.fits" else { continue }
            add(url, .edit)
            guard let recipe = SpectralCalibrationDisplayPreview.recipe(for: url) else {
                add(url.deletingLastPathComponent().appendingPathComponent("recipe.txt"), .edit)
                continue
            }
            let dependencies = SpectralCalibrationDisplayPreview.dependencies(for: recipe)
            for file in dependencies { add(file, .edit) }
            bundles[asset.id] = [url] + dependencies
        }
        calibrated = bundles
        files = items.values.sorted { $0.url.path < $1.url.path }
    }

    struct Manifest: Codable {
        let project: UUID
        let digests: [UUID: String]
        let spectral: [UUID: [String: String]]?
        // Stable source path -> copy folder. A frame also imported as an
        // individual asset reuses that asset's folder and digest.
        let panelFiles: [String: UUID]?
    }

    // This creates a separate, relocatable backup with source hashes. The
    // project, scientific report, signed recipe and original assets stay intact.
    func backup(_ project: PhotonStackProject, to directory: URL, includeOriginals: Bool) throws -> URL {
        let fm = FileManager.default
        let stage = directory.appendingPathComponent(".photonstack-\(UUID())", isDirectory: true)
        let target = directory.appendingPathComponent("Sources-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        var hashes = [UUID: String]()
        var bundles = [UUID: [String: String]]()
        let expected = project.recoverySourceDigests
        var sources = project.assets.map { (id: $0.id, url: $0.originalURL) }
        var panels = [String: UUID]()
        if includeOriginals {
            var ids = [String: UUID]()
            for source in sources { ids[source.url.standardizedFileURL.path] = source.id }
            for frame in try Self.panelFrames(project) {
                guard frame.isFileURL else { throw CocoaError(.fileReadCorruptFile) }
                if let id = ids[frame.path] {
                    panels[frame.path] = id
                } else {
                    let id = UUID()
                    panels[frame.path] = id
                    sources.append((id, frame))
                }
            }
        }
        for source in sources {
            try Task.checkCancellation()
            let science = calibrated[source.id]
            guard includeOriginals || science != nil else { continue }
            if source.url.lastPathComponent == "calibrated.fits" && science == nil {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: source.url.path])
            }
            let destination = stage.appendingPathComponent(source.id.uuidString, isDirectory: true)
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            let parts = science ?? [source.url]
            var expectedByName = [String: String]()
            if let science {
                let recipe = science[1]
                guard let length = FileVersionStamp(recipe.path)?.size, length < 2 * 1024 * 1024 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let lines = try String(contentsOf: recipe, encoding: .utf8).split(separator: "\n")
                guard lines.count >= 2, let sha = lines[1].split(separator: " ").last, sha.count == 64 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                expectedByName["source-master.fits"] = String(sha)
                for line in lines.dropFirst(2) {
                    let fields = line.split(separator: " ")
                    if fields.count == 3 && ["product", "dependency"].contains(fields[0]) {
                        expectedByName[String(fields[1])] = String(fields[2])
                    }
                }
                guard expectedByName["calibrated.fits"] != nil else { throw CocoaError(.fileReadCorruptFile) }
            }
            for (index, file) in parts.enumerated() {
                let name = science != nil && index == parts.count - 1 ? "source-master.fits" : file.lastPathComponent
                let output = destination.appendingPathComponent(name)
                guard !ProjectResourcePath.isForeign(file), let stamp = FileVersionStamp(file.path, followSymlinks: false) else {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: file.path])
                }
                let hash = try CalibrationLibrary.fileDigest(file)
                if let required = expectedByName.removeValue(forKey: name) ?? expected[file.path], required != hash {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file.path])
                }
                try fm.copyItem(at: file, to: output)
                guard FileVersionStamp(file.path, followSymlinks: false) == stamp,
                      FileVersionStamp(output.path, followSymlinks: false) != nil,
                      try CalibrationLibrary.fileDigest(output) == hash else { throw CocoaError(.fileReadCorruptFile) }
                if index == 0 { hashes[source.id] = hash }
                if science != nil { bundles[source.id, default: [:]][name] = hash }
            }
            guard expectedByName.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        }
        guard !hashes.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
        let manifest = Manifest(project: project.id, digests: hashes, spectral: bundles, panelFiles: panels)
        let data = try JSONEncoder().encode(manifest)
        guard data.count < 32 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        try data.write(to: stage.appendingPathComponent("sources.json"))
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: target)
        return target
    }

    struct Proposal: Sendable {
        let updated: PhotonStackProject
        let changes: [URL: URL]
        let versions: [URL: FileVersionStamp]
        let missing: Int
    }

    static func propose(_ project: PhotonStackProject, folder: URL) throws -> Proposal {
        let directory = folder.resolvingSymlinksInPath().standardizedFileURL
        let manifest = directory.appendingPathComponent("sources.json")
        var archived = [UUID: String]()
        var bundles = [UUID: [String: String]]()
        var panels = [String: UUID]()
        var changes = [URL: URL](), versions = [URL: FileVersionStamp]()
        if let version = FileVersionStamp(manifest.path, followSymlinks: false), version.size < 32 * 1024 * 1024 {
            let record = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest))
            guard record.project == project.id, FileVersionStamp(manifest.path, followSymlinks: false) == version
            else { throw CocoaError(.fileReadCorruptFile) }
            archived = record.digests
            bundles = record.spectral ?? [:]
            panels = record.panelFiles ?? [:]
            versions[manifest] = version
        }
        let hashes = project.recoverySourceDigests
        var updated = project, missing = 0
        let frames = try panelFrames(project)
        let framePaths = Set(frames.map(\.path))
        let assetPaths = Set(project.assets.map { $0.originalURL.standardizedFileURL.path })
        var sources = project.assets.map { (id: $0.id, url: $0.originalURL) }
        let folders = Set(panels.values)
        func panelID(_ source: URL) -> UUID? {
            if let id = panels[source.standardizedFileURL.path] { return id }
            // A previous recovery replaced the original with a copy. Its
            // parent UUID survives subsequent moves of the entire backup.
            guard let id = UUID(uuidString: source.deletingLastPathComponent().lastPathComponent),
                  folders.contains(id) else { return nil }
            return id
        }
        for frame in frames where !assetPaths.contains(frame.path) {
            guard let id = panelID(frame) else {
                if FileVersionStamp(frame.path) == nil { missing += 1 }
                continue
            }
            sources.append((id, frame))
        }
        var seen = Set<FileVersionStamp>()
        let offline = try sources.filter { source in
            try Task.checkCancellation()
            guard !ProjectResourcePath.isForeign(source.url), let stamp = FileVersionStamp(source.url.path) else { return true }
            seen.insert(stamp)
            return false
        }
        // A manifest owns its UUID layout, including panel and SPCC dependencies.
        // For loose originals retain the existing flat-folder fallback.
        let mapping = versions[manifest] == nil
            ? AssetRootMapping(originals: offline.map(\.url), destination: directory) : nil
        for source in offline {
            try Task.checkCancellation()
            let old = source.url
            guard ProjectResourcePath.isForeign(old) || FileVersionStamp(old.path) == nil else { continue }
            missing += 1
            guard let expected = hashes[ProjectResourcePath.storedPath(old)] ?? archived[source.id] else { continue }
            if framePaths.contains(old.standardizedFileURL.path) {
                guard panelID(old) == source.id, archived[source.id] == expected else { continue }
            }
            let candidates: [URL]
            if let mapping {
                candidates = mapping.candidates(for: old)
            } else {
                let parent = archived[source.id] == nil ? directory : directory.appendingPathComponent(source.id.uuidString)
                guard let name = ProjectResourcePath(old)?.name else { continue }
                candidates = [parent.appendingPathComponent(name).standardizedFileURL]
            }
            var match: (URL, FileVersionStamp)?
            for file in candidates {
                guard file.resolvingSymlinksInPath().path == file.path,
                      let version = FileVersionStamp(file.path, followSymlinks: false),
                      !seen.contains(version), try CalibrationLibrary.fileDigest(file) == expected,
                      FileVersionStamp(file.path, followSymlinks: false) == version else { continue }
                match = (file, version)
                break
            }
            guard let (file, version) = match else { continue }
            if old.lastPathComponent == "calibrated.fits" || bundles[source.id] != nil {
                guard let bundle = bundles[source.id], bundle[file.lastPathComponent] == expected,
                      let recipe = SpectralCalibrationDisplayPreview.recipe(for: file) else { continue }
                let evidence = SpectralCalibrationDisplayPreview.dependencies(for: recipe)
                let required = Set(evidence.map(\.lastPathComponent) + [file.lastPathComponent])
                guard required == Set(bundle.keys), required.contains("source-master.fits") else { continue }
                var checked = [URL: FileVersionStamp]()
                for part in evidence {
                    guard part.deletingLastPathComponent().standardizedFileURL.path == file.deletingLastPathComponent().path,
                          let stamp = FileVersionStamp(part.path, followSymlinks: false),
                          try CalibrationLibrary.fileDigest(part) == bundle[part.lastPathComponent],
                          FileVersionStamp(part.path) == stamp else { break }
                    checked[part] = stamp
                }
                guard checked.count == evidence.count else { continue }
                versions.merge(checked) { _, new in new }
            }
            changes[old] = file
            versions[file] = version
            seen.insert(version)
        }
        // Never publish a partial mosaic. Even surviving online frames
        // must still match the same signed snapshot as the missing ones.
        if changes.keys.contains(where: { framePaths.contains($0.standardizedFileURL.path) }) {
            var complete = true
            for old in frames where changes[old] == nil {
                try Task.checkCancellation()
                guard !ProjectResourcePath.isForeign(old), let id = panelID(old), let hash = archived[id],
                      let version = FileVersionStamp(old.path, followSymlinks: false),
                      try CalibrationLibrary.fileDigest(old) == hash,
                      FileVersionStamp(old.path, followSymlinks: false) == version else {
                    complete = false
                    break
                }
                versions[old] = version
            }
            if !complete {
                changes = changes.filter { !framePaths.contains($0.key.standardizedFileURL.path) }
            }
        }
        for asset in project.assets {
            guard let file = changes[asset.originalURL] else { continue }
            guard updated.relinkAsset(asset.id, to: file) else { throw CocoaError(.fileReadCorruptFile) }
        }
        if !frames.isEmpty, !changes.isEmpty { try updated.relinkMosaicFrames(changes) }
        return Proposal(updated: updated, changes: changes, versions: versions, missing: missing)
    }
}
