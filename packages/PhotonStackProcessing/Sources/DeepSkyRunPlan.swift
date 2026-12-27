import Foundation
import PhotonStackAppCore

/// Immutable worker preferences for one run. The engine resolves the device
/// and the stage-specific backend, including automatic promotion.
package struct DeepSkyWorkers: Sendable {
    package let backend: DeepSkyComputeBackend
    let analysis: Int
    let stack: Int

    package init(backend: DeepSkyComputeBackend, analysis: Int = 0, stack: Int = 0) {
        self.backend = backend
        self.analysis = analysis
        self.stack = stack
    }
}

/// The app decides which products are required. Only the engine may admit a
/// measurement checkpoint. Only a verified receipt may bypass a replay.
package struct DeepSkyRunPlan: Sendable {
    package enum Product: Sendable { case assessment, stack }
    package enum ReplayProduct: Sendable {
        case scientificMaster
        case developed(DeepSkyResultReuse.ValidationMode)
    }
    package enum Replay: Sendable {
        case verified(URL)
        case rebuild(DeepSkyRunPlan)
    }
    private enum Source: Sendable {
        case lights(Product, DeepSkyWorkers, candidate: URL?)
        case master(DeepSkyReport)
    }

    package let output: URL
    private let recipe: String
    private let source: Source
    private let buildIdentity: String?

    package static func lights(_ product: Product, in root: URL, recipe: String, workers: DeepSkyWorkers,
                               previous: String?, buildIdentity: String, forceFresh: Bool = false) async throws -> Self {
        let directory = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: workers.backend,
                                                             previous: previous, forceFresh: forceFresh)
        return Self(output: directory.output, recipe: recipe, source: .lights(product, workers, candidate: directory.candidate),
                    buildIdentity: product == .stack ? buildIdentity : nil)
    }

    // The displayed match is an availability hint. Rebuild it from the live
    // recipe for an action, then validate master and sources in finishDeepSky.
    package static func canFinish(_ previous: DeepSkyReport, stackMatches: @autoclosure () -> Bool,
                                  independentNoise: Bool) -> Bool {
        guard previous.success, !previous.analysisOnly, !previous.master.isEmpty,
              FileManager.default.fileExists(atPath: previous.master),
              !independentNoise || (previous.noiseReferencePaths.count == 3 &&
                previous.noiseReferencePaths.allSatisfy({ FileManager.default.fileExists(atPath: $0) })) else { return false }
        return stackMatches()
    }

    package static func refinish(in root: URL, recipe: String, previous: DeepSkyReport,
                                 independentNoise: Bool, buildIdentity: String) -> Self? {
        guard canFinish(previous, stackMatches: DeepSkyRecipeMatch(current: recipe, previous: previous.recipe).stack,
                        independentNoise: independentNoise) else { return nil }
        return Self(output: root.appendingPathComponent("deep-sky-finish-\(UUID().uuidString)"),
                    recipe: recipe, source: .master(previous), buildIdentity: buildIdentity)
    }

    package static func replay(_ product: ReplayProduct, in root: URL, recipe: String, report: String?, output: String?,
                               workers: DeepSkyWorkers, buildIdentity: String,
                               using service: any ProcessingService) async throws -> Replay {
        try Task.checkCancellation()
        if case .developed(let mode) = product, let report, let output,
           let verified = try await service.reusableDeepSkyResult(
            reportURL: URL(fileURLWithPath: report), recipe: recipe, output: URL(fileURLWithPath: output),
            buildIdentity: buildIdentity, computeBackend: workers.backend, validationMode: mode) {
            return .verified(verified)
        }
        // A developed TIFF cannot satisfy a scientific input. Rebuild the
        // recorded full recipe, never the open project's current master.
        return .rebuild(Self(output: root.appendingPathComponent("replay-deep-sky-\(UUID().uuidString)"),
                             recipe: recipe, source: .lights(.stack, workers, candidate: nil), buildIdentity: nil))
    }

    package func execute(using service: any ProcessingService) async throws -> DeepSkyReport {
        try Task.checkCancellation()
        let root = output.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("recipe-\(UUID().uuidString).txt")
        try recipe.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        switch source {
        case .lights(let product, let workers, let candidate):
            return try await service.deepSky(recipe: file, outputDirectory: output, analyzeOnly: product == .assessment,
                analysisWorkers: workers.analysis, stackWorkers: workers.stack, computeBackend: workers.backend,
                buildIdentity: buildIdentity, analysisCache: candidate)
        case .master(let previous):
            return try await service.finishDeepSky(recipe: file, master: URL(fileURLWithPath: previous.master),
                                                  outputDirectory: output, previous: previous, buildIdentity: buildIdentity)
        }
    }
}
