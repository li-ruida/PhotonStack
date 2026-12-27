import Foundation
import PhotonStackAppCore

/// Header-only planning snapshot. Estimates are not process memory limits,
/// successful pixel decoding, calibration compatibility or a disk reservation.
public struct DeepSkyResourcePlan: Decodable, Sendable {
    public struct Execution: Decodable, Sendable {
        public enum Backend: String, Decodable, Sendable { case cpu, metal }
        public enum AnalysisCache: String, Decodable, Sendable {
            case eligible, incompatibleRecipe = "incompatible-recipe", metalRegistration = "metal-registration"
        }
        let task: String
        public let requestedBackend: DeepSkyComputeBackend
        public let deviceUnavailable: Bool
        public let registrationBackend: Backend?
        public let combinePreference: Backend?
        public let analysisCache: AnalysisCache
    }
    // Workers predating execution planning return only resource estimates.
    public let executionPlan: Execution?
    public struct Issue: Decodable, Sendable {
        public let code: String
        public let path: String
        public let message: String
    }
    public let version: Int
    public let lightCount: Int
    public let calibrationCount: Int
    public let inspectedCount: Int
    public let width: UInt32
    public let height: UInt32
    public let sourceBytes: UInt64
    public let destination: String
    public let additionalSensorStorage: Bool
    public let streaming: Bool?
    public let monoProducts: Bool?
    public let temporaryBytes: UInt64?
    public let productBytes: UInt64?
    public let plannedDiskBytes: UInt64?
    public let stackBufferBytes: UInt64?
    public let assessmentSampleBytes: UInt64?
    public let availableBytes: UInt64?
    public let issues: [Issue]

    public var diskSpaceNeedsAttention: Bool {
        guard let plannedDiskBytes, let availableBytes else { return false }
        return plannedDiskBytes > availableBytes
    }

    public func validate() throws {
        if let plan = executionPlan {
            guard plan.task == "stack",
                  !(plan.deviceUnavailable || plan.requestedBackend == .cpu) ||
                    (plan.registrationBackend != .metal && plan.combinePreference != .metal && plan.analysisCache != .metalRegistration),
                  plan.registrationBackend != .metal || plan.analysisCache != .eligible else {
                throw DeepSkyRecipeError.invalidReport
            }
        }
        guard version == 1, lightCount >= 0, calibrationCount >= 0, inspectedCount >= 0,
              lightCount <= Int.max - calibrationCount,
              inspectedCount <= lightCount + calibrationCount, destination.hasPrefix("/"),
              !additionalSensorStorage || plannedDiskBytes == nil,
              plannedDiskBytes == nil || (temporaryBytes != nil && productBytes != nil && width > 0 && height > 0)
        else { throw DeepSkyRecipeError.invalidReport }
    }
}

public extension ProcessingService {
    func preflightDeepSky(recipeText: String, destination: URL, backend: DeepSkyComputeBackend = .automatic) async throws -> DeepSkyResourcePlan {
        try Task.checkCancellation()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackPreflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let recipe = scratch.appendingPathComponent("recipe.txt")
        try recipeText.write(to: recipe, atomically: true, encoding: .utf8)
        let args = try DeepSkyWorkerCommand.preflight(backend).arguments(recipe: recipe, output: destination)
        let result = try await runCLI(arguments: args)
        try Task.checkCancellation()
        guard let line = result.standardOutput.split(separator: "\n").last else { throw DeepSkyRecipeError.invalidReport }
        let plan = try JSONDecoder().decode(DeepSkyResourcePlan.self, from: Data(line.utf8))
        try plan.validate()
        guard plan.executionPlan == nil || plan.executionPlan?.requestedBackend == backend,
              URL(fileURLWithPath: plan.destination).standardizedFileURL.path == destination.standardizedFileURL.path else {
            throw DeepSkyRecipeError.invalidReport
        }
        return plan
    }
}
