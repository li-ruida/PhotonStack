import AppKit
import PhotonStackProcessing

/// Verify Gaia's original query and spectra once per selection. Every fit
/// still checks the source and the exact catalog bytes consumed by the CLI.
private struct VerifiedGaiaCatalog: Sendable {
    let querySHA, sourceSHA, catalogSHA: String

    static func failure(_ reason: String) -> ProcessingServiceError {
        .invalidArguments("Gaia snapshot verification failed. Choose the data for this master or fetch a new catalog. " + reason)
    }

    static func verify(directory: URL, source: URL, previous: Self?, service: any ProcessingService) async throws -> Self {
        let query = directory.appendingPathComponent("query.json")
        func digest() throws -> String { gaiaSHA(try GaiaResponseCache.read(query, limit: 512 * 1024)) }
        do {
            let sha = try digest()
            if let previous {
                guard sha == previous.querySHA else { throw GaiaDataError.invalid("Gaia query changed") }
                return previous
            }
            let field = try await GaiaSpectralField.read(source, service: service)
            let result = try await GaiaSpectralDownload(service: service).reopen(directory, source: source, field: field)
            guard try digest() == sha else { throw GaiaDataError.invalid("Gaia query changed during verification") }
            return Self(querySHA: sha, sourceSHA: field.sha, catalogSHA: result.manifest.catalogSHA)
        } catch is CancellationError { throw CancellationError() }
        catch { throw failure(error.localizedDescription) }
    }
}

@MainActor final class SpectralCalibrationSession: ObservableObject {
    @Published var settings = SpectralCalibrationSettings()
    @Published private(set) var source: URL {
        didSet {
            sourceRevision &+= 1
            sourceIsSPCCProduct = SpectralCalibrationDisplayPreview.recipe(for: source) != nil
        }
    }
    private(set) var sourceRevision: UInt = 0
    private(set) var sourceIsSPCCProduct = false
    @Published private(set) var profile: URL?
    @Published private(set) var profileName: String?
    @Published private(set) var catalog: URL?
    @Published private(set) var report: SpectralCalibrationReport?
    @Published private(set) var output: URL?
    @Published private(set) var beforeImage: NSImage?
    @Published private(set) var afterImage: NSImage?
    @Published private(set) var busy = false
    @Published var error: String?
    private var acceptedProfile: URL?, acceptedCatalog: URL?
    private var gaiaDirectory: URL?
    private var verifiedGaia: VerifiedGaiaCatalog?
    private let service: any ProcessingService
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStack-SPCC-\(UUID())")
    private var task: Task<Void, Never>?
    var canReview: Bool { !sourceIsSPCCProduct && settings.isValid && profile != nil && catalog != nil }
    var canExclude: Bool { report != nil && catalog == acceptedCatalog }
    var isCurrent: Bool { report != nil && settings == report?.options && profile == acceptedProfile && catalog == acceptedCatalog }
    init(source: URL, service: any ProcessingService = CLIProcessingService.makeDefault()) {
        self.source = source.resolvingSymlinksInPath(); self.service = service
        sourceIsSPCCProduct = SpectralCalibrationDisplayPreview.recipe(for: source) != nil
    }
    func chooseSource(_ url: URL) {
        guard !busy else { return }
        // An explicit re-selection can be a replacement at the same path.
        // The device response is reusable, the field and star IDs are not.
        source = url.resolvingSymlinksInPath(); report = nil; output = nil; beforeImage = nil; afterImage = nil
        acceptedProfile = nil; acceptedCatalog = nil
        catalog = nil; gaiaDirectory = nil; verifiedGaia = nil
        settings.excluded = []; error = nil
    }
    func chooseProfile(_ url: URL, name: String? = nil) {
        guard !busy else { return }
        profile = url.resolvingSymlinksInPath(); profileName = name; acceptedProfile = nil; error = nil
    }
    func chooseCatalog(_ url: URL, fromGaia: Bool = false) {
        guard !busy else { return }
        let resolved = url.resolvingSymlinksInPath()
        // A local selection of Gaia's catalog.txt must pass the same checks
        // as the download sheet, even when reached via a symbolic link.
        let snapshot = [url, resolved].first { file in
            file.lastPathComponent.lowercased() == "catalog.txt" &&
                FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("query.json").path)
        }
        gaiaDirectory = (snapshot ?? (fromGaia ? url : nil))?.deletingLastPathComponent().resolvingSymlinksInPath()
        verifiedGaia = nil
        catalog = resolved; acceptedCatalog = nil; settings.excluded = []; error = nil
    }
    func exclude(_ id: String, _ excluded: Bool) {
        guard !busy, canExclude, report?.stars.contains(where: { $0.id == id }) == true else { return }
        var ids = Set(settings.excluded); if excluded { ids.insert(id) } else { ids.remove(id) }; settings.excluded = ids.sorted()
    }
    func begin() {
        guard !busy, task == nil else { return }
        busy = true
        task = Task {
            defer { task = nil; busy = false }
            do { try await performReview(); error = nil }
            catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
    func cancel() { task?.cancel() }
    func close() {
        let pending = task; pending?.cancel(); let folder = root
        Task { await pending?.value; try? FileManager.default.removeItem(at: folder) }
    }
    private func decode(_ text: String, directory: URL) async throws -> SpectralCalibrationReport {
        struct Response: Decodable { var type, command, directory: String; var report: SpectralCalibrationReport }
        let r = try await Task.detached(priority: .userInitiated) {
            let value = try JSONDecoder().decode(Response.self, from: Data(text.utf8))
            guard value.type == "complete", value.command == "spcc", value.report.isValid,
                  URL(fileURLWithPath: value.directory).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path else {
                throw ProcessingServiceError.invalidReport(command: "spcc")
            }
            return value.report
        }.value
        try Task.checkCancellation(); return r
    }
    private func images(_ folder: URL, report: SpectralCalibrationReport) throws -> (NSImage, NSImage?) {
        guard let before = NSImage(contentsOf: folder.appendingPathComponent("before.tiff")) else { throw ProcessingServiceError.invalidReport(command: "spcc-preview") }
        let after = report.fit.valid ? NSImage(contentsOf: folder.appendingPathComponent("after.tiff")) : nil
        guard !report.fit.valid || after != nil else { throw ProcessingServiceError.invalidReport(command: "spcc-preview") }
        return (before, after)
    }
    func review() async throws {
        guard !busy else { throw ProcessingServiceError.invalidArguments("Spectral calibration is busy.") }
        busy = true; defer { busy = false }
        try await performReview()
    }
    private func performReview() async throws {
        try Task.checkCancellation()
        // A damaged SPCC result may fail to reopen. It must never become a
        // fresh linear input merely because verification of its recipe failed.
        if sourceIsSPCCProduct || SpectralCalibrationDisplayPreview.recipe(for: source) != nil {
            sourceIsSPCCProduct = true
            throw ProcessingServiceError.invalidArguments("Open the SPCC result folder or select the original linear master before calibration.")
        }
        guard canReview, let profile, let catalog else { throw ProcessingServiceError.invalidArguments("Choose a response profile and catalog, and check the aperture settings.") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.appendingPathComponent(UUID().uuidString), requested = settings
        var args = ["spcc", "--input", source.path, "--profile", profile.path, "--catalog", catalog.path, "--output-dir", folder.path]+requested.arguments
        do {
            if let gaiaDirectory {
                verifiedGaia = try await VerifiedGaiaCatalog.verify(directory: gaiaDirectory, source: source,
                    previous: verifiedGaia, service: service)
                try Task.checkCancellation()
            }
            if let sha = report?.sourceSHA ?? verifiedGaia?.sourceSHA { args += ["--expected-sha", sha] }
            let response = try await service.runCLI(arguments: args), value = try await decode(response.standardOutput, directory: folder)
            if let verifiedGaia, value.sourceSHA != verifiedGaia.sourceSHA || value.catalog.sha != verifiedGaia.catalogSHA {
                throw VerifiedGaiaCatalog.failure("Source or catalog changed after verification.")
            }
            guard value.options == requested, URL(fileURLWithPath: value.source).resolvingSymlinksInPath() == source,
                  report == nil || report?.sourceSHA == value.sourceSHA else { throw ProcessingServiceError.invalidReport(command: "spcc") }
            let rendered = try images(folder, report: value), previous = output
            report = value; output = folder; beforeImage = rendered.0; afterImage = rendered.1
            acceptedProfile = profile; acceptedCatalog = catalog
            profileName = value.profile.name
            if let previous, previous.deletingLastPathComponent() == root { try? FileManager.default.removeItem(at: previous) }
        } catch {
            if gaiaDirectory != nil && !Task.isCancelled { acceptedCatalog = nil }
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
    func open(_ folder: URL) async throws {
        guard !busy else { throw ProcessingServiceError.invalidArguments("Spectral calibration is busy.") }; busy = true; defer { busy = false }
        let response = try await service.runCLI(arguments: ["spcc-inspect", "--recipe", folder.appendingPathComponent("recipe.txt").path])
        let value = try await decode(response.standardOutput, directory: folder), rendered = try images(folder, report: value)
        source = URL(fileURLWithPath: value.source).resolvingSymlinksInPath(); settings = value.options; report = value; output = folder
        profile = folder.appendingPathComponent("profile.txt").resolvingSymlinksInPath(); catalog = folder.appendingPathComponent("catalog.txt").resolvingSymlinksInPath()
        // A saved SPCC recipe carries its own verified dependencies.
        gaiaDirectory = nil; verifiedGaia = nil
        acceptedProfile = profile; acceptedCatalog = catalog; beforeImage = rendered.0; afterImage = rendered.1
        profileName = value.profile.name
    }
    /// Save by replaying the reviewed snapshots. CLI verifies source, options,
    /// every dependency and every product, including rejected-review reports.
    func save(to folder: URL) async throws -> URL? {
        guard !busy, isCurrent, let output, let report, !FileManager.default.fileExists(atPath: folder.path) else { throw ProcessingServiceError.invalidArguments("Update the spectral review and choose a new output directory.") }
        busy = true; defer { busy = false }
        let response = try await service.runCLI(arguments: ["spcc-replay", "--recipe", output.appendingPathComponent("recipe.txt").path,
                                                           "--expected-sha", report.sourceSHA, "--output-dir", folder.path])
        let value = try await decode(response.standardOutput, directory: folder)
        guard value.source == report.source, value.sourceSHA == report.sourceSHA, value.options == report.options,
              value.profile.sha == report.profile.sha, value.catalog.sha == report.catalog.sha, value.fit.valid == report.fit.valid else {
            throw ProcessingServiceError.invalidReport(command: "spcc-replay")
        }
        return value.fit.valid ? folder.appendingPathComponent("calibrated.fits") : nil
    }
    func export(to file: URL) async throws {
        guard !busy, isCurrent, let output, let report, report.fit.valid, !FileManager.default.fileExists(atPath: file.path) else { throw ProcessingServiceError.invalidArguments("A validated current spectral review and new output file are required for export.") }
        busy = true; defer { busy = false }
        _ = try await service.runCLI(arguments: ["spcc-export", "--recipe", output.appendingPathComponent("recipe.txt").path,
                                               "--expected-sha", report.sourceSHA, "--output", file.path])
        try Task.checkCancellation()
    }
}
