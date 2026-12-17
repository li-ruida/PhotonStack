import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

/// Keep a real workspace job alive while a file disappears. The service policy
/// counter observes entry into the actual input-file check, not a test copy of
/// the eligibility expression. No image decoder, external CLI or UI is started.
@Test @MainActor func busyExportEligibilitySkipsFileChecksAndRechecksAfterCancellation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BusyExport-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("original.fits")
    try Data([0]).write(to: input)
    var project = PhotonStackProject(name: "Busy export eligibility")
    project.assets = [PhotonStackAsset(originalURL: input, kind: .fits)]
    let service = ExportFileCheckProbe()
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
        processingService: service, previewDirectory: root.appendingPathComponent("previews"))
    try #require(model.canExportCurrentImage)
    try #require(service.filePolicyReadCount > 0)

    model.startRunConsoleCommand("inspect original.fits")
    defer { model.cancelCurrentTask() }
    let startedDeadline = ContinuousClock.now + .seconds(3)
    while !model.isProcessing && ContinuousClock.now < startedDeadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(model.isProcessing)
    try FileManager.default.removeItem(at: input)
    service.resetFilePolicyReads()
    // No suspension here: only the eligibility getter can change the counter.
    for _ in 0..<10 { #expect(!model.canExportCurrentImage) }
    #expect(service.filePolicyReadCount == 0)

    model.cancelCurrentTask()
    let stoppedDeadline = ContinuousClock.now + .seconds(3)
    while model.isProcessing && ContinuousClock.now < stoppedDeadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(!model.isProcessing)
    service.resetFilePolicyReads()
    #expect(!model.canExportCurrentImage)
    #expect(service.filePolicyReadCount > 0)
    // Busy short-circuiting must not persist a stale availability result.
    try Data([0]).write(to: input)
    #expect(model.canExportCurrentImage)
}

private final class ExportFileCheckProbe: ProcessingService, @unchecked Sendable {
    private let lock = NSLock()
    private var filePolicyReads = 0
    var filePolicyReadCount: Int { lock.withLock { filePolicyReads } }
    func resetFilePolicyReads() { lock.withLock { filePolicyReads = 0 } }
    var requiresExistingInputFiles: Bool {
        lock.withLock { filePolicyReads += 1; return true }
    }
    func runCLI(arguments: [String]) async throws -> ProcessingCommandResult {
        try await Task.sleep(for: .seconds(30))
        return ProcessingCommandResult(command: arguments, exitCode: 0, standardOutput: "", standardError: "")
    }
    // Other operations are deliberately unavailable; the test never invokes
    // processing to observe this synchronous presentation-only contract.
    func inspect(_ asset: PhotonStackAsset) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func convert(input: URL, output: URL, options: ExportOptions, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func createMaster(output: URL, method: StackMethod, inputs: [URL], rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func calibrate( light: URL, output: URL, dark: URL?, bias: URL?, flat: URL?, darkBiasState: CalibrationBiasState, flatBiasState: CalibrationBiasState, rawOptions: RawProcessingOptions ) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func quality(input: URL) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func register(reference: URL, moving: URL, output: URL, alignment: AlignmentMethod) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func registerBatch(reference: URL, inputs: [URL], outputDirectory: URL, alignment: AlignmentMethod, outputFormat: String) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func stack(inputs: [URL], output: URL, method: StackMethod, alignment: AlignmentMethod) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func mosaic( inputs: [URL], output: URL, overlapPixels: Int, projection: MosaicProjection, layout: MosaicLayoutMode, alignment: MosaicAlignmentMode, blendMode: MosaicBlendMode, exposureMatching: Bool, adaptiveBackground: Bool, columns: Int, previewWidth: Int? ) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func makePreview(input: URL, output: URL, width: Int, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func makeCurvePreview( input: URL, output: URL, width: Int, rawOptions: RawProcessingOptions, points: [(Double, Double)], channel: CurveChannel ) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func adjustRawPreview(input: URL, output: URL, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func histogram(input: URL, bins: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func background( input: URL, output: URL, model: String, mode: String, strength: Double, preserveBrightness: Bool, protectBrightTargets: Bool ) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func detectClouds(input: URL) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func removeClouds(input: URL, output: URL, selectedIndices: [Int]?, strength: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func normalize(input: URL, output: URL, targetBackground: Double, targetScale: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func curves(input: URL, output: URL, points: [(Double, Double)], channel: CurveChannel) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func curves(input: URL, output: URL, points: [(Double, Double)], channel: CurveChannel, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func autoStretch(input: URL, output: URL, targetBackground: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func localContrast(input: URL, output: URL, amount: Double, radius: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func denoise(input: URL, output: URL, amount: Double, chromaAmount: Double, radius: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func sharpen(input: URL, output: URL, amount: Double, radius: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func deconvolve(input: URL, output: URL, iterations: Int, radius: Int, sigma: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func colorNeutralize(input: URL, output: URL, strength: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func colorSaturate(input: URL, output: URL, amount: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func removeGreenCast(input: URL, output: URL, amount: Double, backgroundLimit: Double) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func detectStars(input: URL, sigmaThreshold: Double, minPeak: Double, maxStars: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func createStarMask(input: URL, output: URL, radius: Int, largeRadius: Int, layered: Bool, sigmaThreshold: Double, minPeak: Double, maxStars: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func reduceStars(input: URL, output: URL, amount: Double, profileAware: Bool, edgeAware: Bool) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func reduceComa(input: URL, output: URL, amount: Double, radius: Int, eccentricity: Double, edgeAware: Bool) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func detectArtifacts(input: URL) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func removeArtifacts(input: URL, output: URL, selectedIndices: [Int]?, removeAirplanes: Bool, removeDrones: Bool, removeSatellites: Bool, removeMeteors: Bool) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func cleanArtifactSequence(inputs: [URL], outputDirectory: URL, outputFormat: String, minWeight: Double, recurrenceThreshold: Int) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func extractMeteors(input: URL, output: URL) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func restoreMeteors(base: URL, source: URL, output: URL) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func drizzle(inputs: [URL], output: URL, scale: Int, pixfrac: Double, alignment: AlignmentMethod) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
    func runWorkflow(_ workflow: URL) async throws -> ProcessingCommandResult { throw ProcessingServiceError.executableNotFound }
}
