import CryptoKit
import Darwin
import Foundation
import PhotonStackAppCore

/// Verify a completed full-resolution result against its recipe, sources,
/// report and developed image. Processing reuse also requires the current
/// engine/app/backend; exporting a recorded result preserves its original pixels.
/// Older runs without this receipt deliberately rebuild on export.
public enum DeepSkyResultReuse {
    public static let receiptFileName = "app-result-reuse.json"

    public enum ValidationMode: Sendable {
        /// Reprocessing may reuse only the current implementation and backend.
        case currentEngine
        /// Export the recorded, verified image even after an app/engine update.
        /// Recipe, source identity/content, report and output checks remain strict.
        case recordedExport
    }

    struct Source: Codable, Equatable, Sendable {
        /// Keep the recipe's logical location: a symlink or one of its parent
        /// directories can be retargeted while the old resolved file survives.
        let path: String
        let resolvedPath: String
        let sha256: String
    }

    struct Prepared: Sendable {
        let buildIdentity: String
        var computeBackend: DeepSkyComputeBackend? = nil
        let engineSHA256: String
        var recipe: String
        let sources: [Source]

        func preservesStack(from previousRecipe: String) -> Bool {
            let prior = DeepSkyGraph(recipe: previousRecipe, policy: .receipt)
            return DeepSkyGraph(recipe: recipe, policy: .receipt).matches(.stack, in: prior)
        }
    }

    /// Ephemeral evidence held only across this invocation of the trusted CLI.
    /// It is never decoded from a saved report or receipt.
    struct PendingRun: Sendable {
        let buildIdentity: String
        let engineSHA256: String
        let engine: SourceGeneration
        let inputs: [String]
        let sources: [SourceGeneration]
    }

    struct SourceGeneration: Sendable {
        let path: String
        let resolvedPath: String
        // C++ fs::canonical retains /private/var, while Foundation standardizes
        // that spelling to /var. Keep the engine's POSIX identity separately
        // from the existing Foundation path used by receipts and digest caches.
        let canonicalPath: String
        let version: FileVersion
    }

    static func prepareRun(recipe: String, paths: [String], inputs: [String],
                           buildIdentity: String, engine: URL) throws -> PendingRun {
        let logicalPaths = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }).sorted()
        let logicalInputs = inputs.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard !logicalPaths.isEmpty, logicalPaths.count <= DeepSkyLightLimit.maximumSources,
              !logicalInputs.isEmpty, logicalInputs.count <= DeepSkyLightLimit.maximum,
              Set(logicalInputs).count == logicalInputs.count,
              Set(logicalInputs).isSubset(of: Set(logicalPaths)),
              try inputPaths(inRecipe: recipe).map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) == logicalInputs,
              Set(try sourcePaths(inRecipe: recipe).map { URL(fileURLWithPath: $0).standardizedFileURL.path }) == Set(logicalPaths)
        else { throw DeepSkyRecipeError.invalidReport }
        let sourceGenerations = try logicalPaths.map(captureGeneration)
        let byPath = Dictionary(uniqueKeysWithValues: sourceGenerations.map { ($0.path, $0.resolvedPath) })
        guard Set(logicalInputs.compactMap { byPath[$0] }).count == logicalInputs.count else {
            throw DeepSkyRecipeError.invalidReport
        }
        let engineGeneration = try captureGeneration(engine.standardizedFileURL.path)
        let engineSHA256 = try digest(URL(fileURLWithPath: engineGeneration.resolvedPath))
        try verifyGeneration(engineGeneration)
        return PendingRun(buildIdentity: buildIdentity, engineSHA256: engineSHA256, engine: engineGeneration,
                          inputs: logicalInputs, sources: sourceGenerations)
    }

    /// Reuse only hashes returned by this completed run, after proving that all
    /// logical paths and file generations are unchanged since before it started.
    /// Older engines and modes without hashes retain independent content reads.
    static func completeRun(_ pending: PendingRun, report: DeepSkyReport,
                            fallbackDigest: (@Sendable (URL) throws -> String)? = nil) async throws -> Prepared {
        try report.validate()
        let recipeSources = try sourcePaths(inRecipe: report.recipe)
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let recipeInputs = try inputPaths(inRecipe: report.recipe)
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard report.success, !report.analysisOnly,
              Set(recipeSources) == Set(pending.sources.map(\.path)),
              recipeInputs == pending.inputs, report.frames.count == pending.inputs.count else {
            throw DeepSkyRecipeError.invalidReport
        }
        try verifyGeneration(pending.engine)
        for source in pending.sources { try verifyGeneration(source) }
        let byPath = Dictionary(uniqueKeysWithValues: pending.sources.map { ($0.path, $0) })
        var hashes: [String: String] = [:]
        for frame in report.frames {
            guard pending.inputs.indices.contains(frame.index),
                  let source = byPath[pending.inputs[frame.index]],
                  frame.input == source.canonicalPath,
                  frame.bytes == UInt64(source.version.size),
                  source.version.modifiedTicks == frame.modifiedTicks else { throw DeepSkyRecipeError.invalidReport }
            if let hash = frame.sha256, !hash.isEmpty {
                guard validSHA256(hash), hashes.updateValue(hash, forKey: source.resolvedPath) == nil else {
                    throw DeepSkyRecipeError.invalidReport
                }
            }
        }
        let engineHashes = hashes
        let workers = min(4, pending.sources.count)
        let fingerprints = try await withThrowingTaskGroup(of: [(Int, Source)].self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var batch: [(Int, Source)] = []
                    for i in stride(from: worker, to: pending.sources.count, by: workers) {
                        try Task.checkCancellation()
                        let source = pending.sources[i]
                        let hash: String
                        if let recorded = engineHashes[source.resolvedPath] { hash = recorded }
                        else {
                            let url = URL(fileURLWithPath: source.resolvedPath)
                            hash = try fallbackDigest?(url) ?? digest(url)
                        }
                        guard validSHA256(hash) else { throw DeepSkyRecipeError.invalidReport }
                        try verifyGeneration(source)
                        batch.append((i, Source(path: source.path, resolvedPath: source.resolvedPath, sha256: hash)))
                    }
                    return batch
                }
            }
            var all: [(Int, Source)] = []
            for try await batch in group { all += batch }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        // Recheck after every fallback read, before seeding the process-local
        // cache that publish/export use. Cache hits still verify the generation.
        for source in pending.sources { try verifyGeneration(source) }
        try verifyGeneration(pending.engine)
        for (source, fingerprint) in zip(pending.sources, fingerprints) {
            digestCache.insert(fingerprint.sha256, source.resolvedPath, source.version)
        }
        return Prepared(buildIdentity: pending.buildIdentity, engineSHA256: pending.engineSHA256,
                        recipe: report.recipe, sources: fingerprints)
    }

    private static func validSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func captureGeneration(_ path: String) throws -> SourceGeneration {
        try Task.checkCancellation()
        let logical = URL(fileURLWithPath: path)
        let resolved = logical.resolvingSymlinksInPath().standardizedFileURL.path
        guard let canonical = realpath(resolved, nil) else { throw DeepSkyRecipeError.inputsChanged }
        defer { free(canonical) }
        let canonicalPath = String(cString: canonical)
        let fd = open(canonicalPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DeepSkyRecipeError.inputsChanged }
        defer { close(fd) }
        var opened = stat(), named = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG, opened.st_size >= 0,
              lstat(canonicalPath, &named) == 0, FileVersion(opened) == FileVersion(named),
              logical.resolvingSymlinksInPath().standardizedFileURL.path == resolved else {
            throw DeepSkyRecipeError.inputsChanged
        }
        return SourceGeneration(path: path, resolvedPath: resolved, canonicalPath: canonicalPath, version: FileVersion(opened))
    }

    private static func verifyGeneration(_ source: SourceGeneration) throws {
        let current = try captureGeneration(source.path)
        guard current.resolvedPath == source.resolvedPath, current.canonicalPath == source.canonicalPath,
              current.version == source.version else {
            throw DeepSkyRecipeError.inputsChanged
        }
    }

    struct VerifiedSources: Sendable {
        var computeBackend: DeepSkyComputeBackend? = nil
        let buildIdentity: String
        let engineSHA256: String
        let sources: [Source]
        let reportSHA256: String
    }

    private struct Receipt: Codable {
        var version = 2
        let buildIdentity: String
        var computeBackend: DeepSkyComputeBackend? = nil
        let engineSHA256: String
        let recipe: String
        let sources: [Source]
        let reportSHA256: String
        let outputPath: String
        let outputSHA256: String
    }

    static func prepare(_ inspected: DeepSkyInspectedRecipe, buildIdentity: String, engine: URL) async throws -> Prepared {
        var paths = inspected.inputs
        for key in ["calibration.darks", "calibration.biases", "calibration.flats"] {
            paths += try quotedPaths(inspected.values[key] ?? "")
        }
        return try await prepare(recipe: inspected.recipe, paths: paths, buildIdentity: buildIdentity, engine: engine)
    }

    static func prepare(recipe: String, paths: [String], buildIdentity: String, engine: URL,
                        verified: VerifiedSources? = nil) async throws -> Prepared {
        let logicalPaths = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }).sorted()
        guard !logicalPaths.isEmpty, logicalPaths.count <= DeepSkyLightLimit.maximumSources else { throw DeepSkyRecipeError.invalidReport }
        let fingerprints: [Source]
        if let verified, verified.sources.map(\.path) == logicalPaths {
            fingerprints = verified.sources
        } else {
            fingerprints = try await sources(logicalPaths)
        }
        return Prepared(buildIdentity: buildIdentity, engineSHA256: try digest(engine.resolvingSymlinksInPath()),
                        recipe: recipe, sources: fingerprints)
    }

    static func publish(_ prepared: Prepared, report: DeepSkyReport, reportURL: URL,
                        verifiedAfterRun: VerifiedSources? = nil) async throws {
        // Non-canonical historical finish recipes may remain usable, but must
        // not receive a receipt claiming an exact canonical recipe match.
        guard report.recipe == prepared.recipe else { return }
        guard report.success, !report.analysisOnly else { throw DeepSkyRecipeError.invalidReport }
        if verifiedAfterRun?.sources != prepared.sources,
           try await sources(prepared.sources.map(\.path)) != prepared.sources {
            throw DeepSkyRecipeError.inputsChanged
        }
        let output = URL(fileURLWithPath: report.developed).standardizedFileURL
        let receipt = Receipt(buildIdentity: prepared.buildIdentity, computeBackend: prepared.computeBackend, engineSHA256: prepared.engineSHA256, recipe: report.recipe,
            sources: prepared.sources, reportSHA256: try digest(reportURL),
            outputPath: output.path, outputSHA256: try digest(output))
        try JSONEncoder().encode(receipt).write(to: reportURL.deletingLastPathComponent().appendingPathComponent(receiptFileName), options: .atomic)
    }

    /// Only a managed product directory can relocate a recorded output.
    /// The immutable report, source hashes and image hashes are still checked.
    private static func packagedOutput(_ output: URL, reportURL: URL, receipt: Receipt) -> Bool {
        let parent = output.deletingLastPathComponent().standardizedFileURL
        let products = parent.deletingLastPathComponent()
        let database = products.deletingLastPathComponent().appendingPathComponent(ProjectRepository.databaseName)
        return UUID(uuidString: parent.lastPathComponent) != nil && products.lastPathComponent == "Products"
            && FileManager.default.fileExists(atPath: database.path)
            && reportURL.standardizedFileURL.path == parent.appendingPathComponent("app-report.json").path
            && URL(fileURLWithPath: receipt.outputPath).lastPathComponent == output.lastPathComponent
    }

    private static func matchesReport(_ original: DeepSkyReport, current: DeepSkyReport,
                                      reportURL: URL, receipt: Receipt) throws -> Bool {
        guard receipt.outputPath == URL(fileURLWithPath: original.developed).standardizedFileURL.path else { return false }
        if original == current { return true }
        let developed = URL(fileURLWithPath: current.developed)
        guard packagedOutput(developed, reportURL: reportURL, receipt: receipt),
              try digest(developed) == receipt.outputSHA256,
              let masterDigest = original.masterSHA256,
              try digest(URL(fileURLWithPath: current.master)) == masterDigest else { return false }
        var mapped = original
        // All scientific fields, inputs, roles, transforms and digests must
        // match. Only generated artifact locations may have changed.
        mapped.master = current.master
        mapped.backgroundMaster = current.backgroundMaster
        mapped.developed = current.developed
        mapped.rejectionHigh = current.rejectionHigh
        mapped.rejectionLow = current.rejectionLow
        mapped.noiseReference = current.noiseReference
        mapped.noiseReferenceManifest = current.noiseReferenceManifest
        mapped.noiseReferenceInputs = current.noiseReferenceInputs
        mapped.monoMaster = current.monoMaster
        mapped.monoCoverage = current.monoCoverage
        mapped.drizzleWeights = current.drizzleWeights
        mapped.drizzleProvenance = current.drizzleProvenance
        mapped.sensorPatternReport = current.sensorPatternReport
        return mapped == current
    }

    public static func validatedOutput(reportURL: URL, recipe: String, output: URL, buildIdentity: String, engine: URL,
                                       computeBackend: DeepSkyComputeBackend? = nil,
                                       validationMode: ValidationMode = .currentEngine) async throws -> URL? {
        do {
            let receiptURL = reportURL.deletingLastPathComponent().appendingPathComponent(receiptFileName)
            let receiptData = try boundedReceipt(receiptURL)
            let receipt = try JSONDecoder().decode(Receipt.self, from: receiptData)
            guard receipt.version == 2, receipt.recipe == recipe else { return nil }
            if validationMode == .currentEngine {
                guard computeBackend == nil || computeBackend == (receipt.computeBackend ?? .automatic),
                      receipt.buildIdentity == buildIdentity,
                      try digest(engine.resolvingSymlinksInPath()) == receipt.engineSHA256 else { return nil }
            }
            guard receipt.outputPath == output.standardizedFileURL.path ||
                  packagedOutput(output, reportURL: reportURL, receipt: receipt),
                  !receipt.sources.isEmpty, receipt.sources.count <= DeepSkyLightLimit.maximumSources,
                  Set(receipt.sources.map(\.path)).count == receipt.sources.count,
                  try digest(reportURL) == receipt.reportSHA256,
                  try await sources(receipt.sources.map(\.path)) == receipt.sources,
                  try digest(output) == receipt.outputSHA256 else { return nil }
            return output
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Missing, stale, corrupt or historical receipts are cache misses.
            return nil
        }
    }

    /// Finishing uses the scientific master, not the old developed image or old
    /// engine. Keep source provenance enforceable across build/finishing changes.
    /// Nil denotes a legacy run without the v2 content/target evidence.
    static func validateSourcesForRefinish(report: DeepSkyReport, reportURL: URL) async throws -> VerifiedSources? {
        let receiptURL = reportURL.deletingLastPathComponent().appendingPathComponent(receiptFileName)
        guard FileManager.default.fileExists(atPath: receiptURL.path) else { return nil }
        let data = try boundedReceipt(receiptURL)
        struct Version: Decodable { let version: Int }
        let version = try JSONDecoder().decode(Version.self, from: data).version
        if version == 1 { return nil }
        guard version == 2 else { throw DeepSkyRecipeError.invalidReport }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.recipe == report.recipe,
              !receipt.sources.isEmpty, receipt.sources.count <= DeepSkyLightLimit.maximumSources,
              Set(receipt.sources.map(\.path)).count == receipt.sources.count,
              try digest(reportURL) == receipt.reportSHA256,
              try matchesReport(JSONDecoder().decode(DeepSkyReport.self, from: boundedReceipt(reportURL, limit: 32 * 1_024 * 1_024)),
                                current: report, reportURL: reportURL, receipt: receipt) else {
            throw DeepSkyRecipeError.invalidReport
        }
        let verified = VerifiedSources(computeBackend: receipt.computeBackend, buildIdentity: receipt.buildIdentity, engineSHA256: receipt.engineSHA256,
            sources: receipt.sources, reportSHA256: receipt.reportSHA256)
        try await revalidateSourcesForRefinish(verified, reportURL: reportURL)
        return verified
    }

    /// Hold the preflight evidence through the run. Removing, replacing or
    /// downgrading its receipt cannot silently weaken the postflight check.
    static func revalidateSourcesForRefinish(_ verified: VerifiedSources, reportURL: URL) async throws {
        guard try digest(reportURL) == verified.reportSHA256 else { throw DeepSkyRecipeError.invalidReport }
        do {
            guard try await sources(verified.sources.map(\.path)) == verified.sources else { throw DeepSkyRecipeError.inputsChanged }
        } catch is CancellationError { throw CancellationError() }
        catch { throw DeepSkyRecipeError.inputsChanged }
    }

    /// Canonical recipes quote each input and quote the calibration path list a
    /// second time. Reuse this parser for protecting export destinations as well.
    public static func sourcePaths(inRecipe recipe: String, requiringCanonicalLines: Bool = false) throws -> [String] {
        try parseSourcePaths(inRecipe: recipe, requiringCanonicalLines: requiringCanonicalLines, includingCalibration: true)
    }

    static func inputPaths(inRecipe recipe: String) throws -> [String] {
        try parseSourcePaths(inRecipe: recipe, requiringCanonicalLines: false, includingCalibration: false)
    }

    private static func parseSourcePaths(inRecipe recipe: String, requiringCanonicalLines: Bool,
                                         includingCalibration: Bool) throws -> [String] {
        guard recipe.hasPrefix("PHOTONSTACK_DEEP_SKY_RECIPE 1\n") else { throw DeepSkyRecipeError.invalidText }
        var result: [String] = []
        for line in recipe.split(separator: "\n").dropFirst() {
            guard let separator = line.firstIndex(where: { $0.isWhitespace }), separator != line.startIndex else {
                if requiringCanonicalLines { throw DeepSkyRecipeError.invalidText }
                continue
            }
            let key = line[..<separator]
            let source = key == "input" || ["calibration.darks", "calibration.biases", "calibration.flats"].contains(String(key))
            guard source || requiringCanonicalLines else { continue }
            let outer = try quotedPaths(String(line[line.index(after: separator)...]), allowEmpty: true)
            guard outer.count == 1 else { throw DeepSkyRecipeError.invalidText }
            guard source else { continue }
            if key == "input" {
                guard !outer[0].isEmpty else { throw DeepSkyRecipeError.invalidText }
                result.append(outer[0])
            } else if includingCalibration { result += try quotedPaths(outer[0]) }
        }
        return result
    }

    public static func calibrationSourcePaths(values: [String: String]) throws -> [String] {
        try ["calibration.darks", "calibration.biases", "calibration.flats"].flatMap { try quotedPaths(values[$0] ?? "") }
    }

    private static func boundedReceipt(_ url: URL, limit: Int = 16 * 1_024 * 1_024) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw DeepSkyRecipeError.invalidReport }
        return data
    }

    private static func sources(_ paths: [String]) async throws -> [Source] {
        let workers = min(4, paths.count)
        let groups = try await withThrowingTaskGroup(of: [(Int, Source)].self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var results: [(Int, Source)] = []
                    for i in stride(from: worker, to: paths.count, by: workers) {
                        let path = paths[i]
                        let logical = URL(fileURLWithPath: path)
                        let resolved = logical.resolvingSymlinksInPath().standardizedFileURL
                        let hash = try digest(resolved)
                        guard logical.resolvingSymlinksInPath().standardizedFileURL == resolved else {
                            throw DeepSkyRecipeError.inputsChanged
                        }
                        results.append((i, Source(path: path, resolvedPath: resolved.path, sha256: hash)))
                    }
                    return results
                }
            }
            var results: [(Int, Source)] = []
            for try await batch in group { results += batch }
            return results
        }
        return groups.sorted { $0.0 < $1.0 }.map(\.1)
    }

    struct FileVersion: Equatable, Sendable {
        let device: dev_t, inode: ino_t, size: off_t
        let modifiedSeconds: Int, modifiedNanos: Int, changedSeconds: Int, changedNanos: Int

        var modifiedTicks: Int64? {
            let (seconds, overflow) = Int64(modifiedSeconds).multipliedReportingOverflow(by: 1_000_000_000)
            let (ticks, nanosOverflow) = seconds.addingReportingOverflow(Int64(modifiedNanos))
            return overflow || nanosOverflow ? nil : ticks
        }

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanos = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanos = value.st_ctimespec.tv_nsec
        }
    }

    // Reuse digests computed here or by this invocation of the trusted CLI only
    // for the held regular-file generation. Saved receipts cannot seed this cache.
    private final class DigestCache: @unchecked Sendable {
        let lock = NSLock()
        private var entries: [String: (FileVersion, String)] = [:]

        func value(_ path: String, _ version: FileVersion) -> String? {
            lock.withLock {
                guard let (saved, digest) = entries[path], saved == version else { return nil }
                return digest
            }
        }

        func insert(_ digest: String, _ path: String, _ version: FileVersion) {
            lock.withLock {
                if entries.count >= 8192 && entries[path] == nil { entries.removeAll(keepingCapacity: true) }
                entries[path] = (version, digest)
            }
        }
    }
    private static let digestCache = DigestCache()

    private static func digest(_ url: URL) throws -> String {
        try Task.checkCancellation()
        let path = url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DeepSkyRecipeError.invalidReport }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else {
            throw DeepSkyRecipeError.invalidReport
        }
        let version = FileVersion(opened)
        func verify() throws {
            var named = stat(), current = stat()
            guard lstat(path, &named) == 0, fstat(fd, &current) == 0,
                  FileVersion(named) == version, FileVersion(current) == version else {
                throw DeepSkyRecipeError.inputsChanged
            }
        }
        if let saved = digestCache.value(path, version) {
            try verify()
            return saved
        }
        var hash = SHA256()
        while let data = try file.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        try verify()
        digestCache.insert(digest, path, version)
        return digest
    }

    static func quotedPaths(_ text: String, allowEmpty: Bool = false) throws -> [String] {
        var index = text.startIndex
        var result: [String] = []
        while index < text.endIndex {
            while index < text.endIndex, text[index].isWhitespace { text.formIndex(after: &index) }
            if index == text.endIndex { break }
            guard text[index] == "\"" else { throw DeepSkyRecipeError.invalidReport }
            text.formIndex(after: &index)
            var path = "", closed = false
            while index < text.endIndex {
                let character = text[index]; text.formIndex(after: &index)
                if character == "\"" { closed = true; break }
                if character == "\\" {
                    guard index < text.endIndex else { throw DeepSkyRecipeError.invalidReport }
                    path.append(text[index]); text.formIndex(after: &index)
                } else { path.append(character) }
            }
            guard closed, allowEmpty || !path.isEmpty else { throw DeepSkyRecipeError.invalidReport }
            result.append(path)
        }
        return result
    }
}
