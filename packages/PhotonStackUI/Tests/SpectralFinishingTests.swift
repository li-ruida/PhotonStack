import Foundation
import ImageIO
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test func spectralTransferIsLimitedToIndependentlyCalibratedInputs() throws {
    #expect(FITSPreviewMode.spectral.availableModes == [.spectral, .spectralStructure, .spcc])
    #expect(FITSPreviewMode.spectralStructure.comparison == .spectral)
    #expect(FITSPreviewMode.structure.comparison == .neutral)
    #expect(FITSReviewAppearance(report: ["appliedMode": "spectral-structure"], requested: .spectral) == .spectralStructure)
    #expect(FITSReviewAppearance.spectralStructure.isSpectrallyCalibrated)
    #expect(!FITSReviewAppearance.review(.structure).isSpectrallyCalibrated)
    #expect(FITSPreviewMode.spcc.comparison == .spectral)
    #expect(FITSPreviewMode.spectral.comparison == .spcc)
    #expect(FITSPreviewMode.neutral.availableModes == [.neutral, .structure, .auto, .linear])
    #expect(FITSReviewAppearance(report: ["appliedMode": "spectral"], requested: .neutral) == .spectral)
    #expect(throws: (any Error).self) { _ = try SpectralDisplayEvidence.read([:], mode: .spectral) }
    let settings = ["mode": EditOperation.fitsReviewCopyMode, "fitsPreviewMode": "spectral", "fitsDebayer": "on",
                    "fitsDemosaic": "malvar", "fitsCFAGains": "1,1,1", "spccProfileSHA": "target",
                    "spccWhite": "Sun", "spccGains": "1.1,1,0.9", "spccCatalogSHA": "field"]
    let step = try WorkflowStep.capture(EditOperation(kind: .stretch, parameters: settings))
    #expect(step.parameters["fitsPreviewMode"] == "spectral")
    #expect(!step.parameters.keys.contains { $0.hasPrefix("spcc") })
    try ReusableWorkflow(name: "SPCC", steps: [step]).validate()
    let stack = try WorkflowStep.deepSky(values: ["develop.enabled": "off"]).step
    #expect(throws: WorkflowError.self) { try ReusableWorkflow(name: "Invalid", steps: [stack, step]).validate() }
}

@Test(.enabled(if: ["PHOTONSTACK_TEST_CLI", "PHOTONSTACK_TEST_SPCC_SOURCE", "PHOTONSTACK_TEST_SPCC_INPUT"]
    .allSatisfy { ProcessInfo.processInfo.environment[$0] != nil }), arguments: [FITSPreviewMode.spectral, .spectralStructure]) @MainActor
func spectralFinishingKeepsCalibrationAcrossReviewExportAndReplay(mode: FITSPreviewMode) async throws {
    let env = ProcessInfo.processInfo.environment
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_CLI"])))
    let input = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_SPCC_INPUT"]))
    let source = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_SPCC_SOURCE"]))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SPCC color \(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = dir.appendingPathComponent("引号 \"母片\".fits")
    try FileManager.default.copyItem(at: source, to: original)
    let session = SpectralCalibrationSession(source: original, service: service)
    defer { session.close() }
    session.chooseProfile(input.appendingPathComponent("profile.txt"))
    session.chooseCatalog(input.appendingPathComponent("catalog.txt"))
    try await session.review()
    let saved = dir.appendingPathComponent("result")
    let master = try #require(try await session.save(to: saved))
    let originalData = try Data(contentsOf: master)
    var project = PhotonStackProject(name: "Colors")
    project.addAssets(from: [master], role: .other)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        exportOptions: ExportOptions(bitDepth: .sixteen), processingService: service, previewDirectory: dir.appendingPathComponent("work"))
    model.showSelectedOriginal()
    #expect(model.exportActionTitle == "Export current image…" && model.exportSourceTitle == "Current image")
    model.fitsMode = .linear
    #expect(model.fitsReviewMode(for: original) == .linear)
    #expect(model.fitsReviewMode(for: master) == .spectral)
    model.spectralMode = mode
    #expect(model.fitsReviewMode(for: master) == mode)
    #expect(model.fitsReviewMode(for: original) == .linear)
    let store = model.canvas.reviews
    let preview = try await store.loadPreview(master.path, model: model, mode: mode)
    let key = store.key(master.path, model: model, mode: mode)
    model.canvas.displayedFITSReview = key
    #expect(preview.appearance.identifier == mode.rawValue && model.hasAlternateFITSReview(master))
    let evidence = try #require(preview.calibration)
    #expect(evidence.validation == session.report?.fit.validation)
    #expect(evidence.sourceSHA == session.report?.sourceSHA)
    #expect(evidence.quality == session.report?.profile.quality)
    let image = try #require(CGImageSourceCreateWithURL(preview.url as CFURL, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
    #expect(props[kCGImagePropertyDepth as String] as? Int == 16)
    let reference = try Data(contentsOf: preview.url)
    let comparison = try await store.loadPreview(master.path, model: model, mode: .spcc)
    #expect(comparison.appearance == .spcc)
    #expect(comparison.calibration == evidence)
    #expect(try Data(contentsOf: comparison.url) != reference)
    model.canvas.displayedFITSReview = store.key(master.path, model: model, mode: .spcc)
    #expect(!model.canCreateFITSReviewCopy)
    model.spectralMode = .spcc
    #expect(model.canCreateFITSReviewCopy)
    #expect(model.fitsExportPlan(outputIsFITS: false)?.transfer == .review(.spcc))
    model.spectralMode = mode
    let recipe = saved.appendingPathComponent("recipe.txt")
    let moved = dir.appendingPathComponent("detached.txt")
    try FileManager.default.moveItem(at: recipe, to: moved)
    for ext in ["fits", "tiff"] {
        let unverified = dir.appendingPathComponent("unverified.\(ext)")
        await model.exportCurrentImage(to: unverified)
        #expect(model.errorMessage?.contains("SPCC") == true)
        #expect(!FileManager.default.fileExists(atPath: unverified.path))
        model.errorMessage = nil
    }
    try FileManager.default.moveItem(at: moved, to: recipe)
    _ = try await store.loadPreview(master.path, model: model, mode: mode)
    let reloaded = store.key(master.path, model: model, mode: mode)
    model.canvas.displayedFITSReview = reloaded
    let display = dir.appendingPathComponent("display.tiff")
    await model.exportCurrentImage(to: display)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(try Data(contentsOf: display) == reference)
    func sidecar(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url.appendingPathExtension("photonstack.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    let metadata = try sidecar(display)
    #expect(metadata["fitsPreviewMode"] as? String == mode.rawValue)
    #expect((metadata["fitsPreview"] as? [String: Any])?["renderVersion"] as? Int == (mode == .spectralStructure ? 4 : 2))
    #expect((metadata["spcc"] as? [String: Any])?["profileSHA"] as? String == evidence.profileSHA)
    let science = dir.appendingPathComponent("science.fits")
    for _ in 0..<2 {
        await model.exportCurrentImage(to: science)
        try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
        #expect(try Data(contentsOf: science) == originalData)
        let record = try sidecar(science)
        #expect(record["fitsPreviewMode"] == nil)
        #expect((record["spcc"] as? [String: Any])?["catalogSHA"] as? String == evidence.catalogSHA)
    }
    for file in [saved.appendingPathComponent("before.tiff"), saved.appendingPathComponent("after.tiff"),
                 saved.appendingPathComponent("catalog.txt"), original] {
        #expect(throws: (any Error).self) { try model.validateExportDestination(file) }
    }
    model.canvas.displayedFITSReview = reloaded
    await model.createFITSReviewCopy()
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let copy = try #require(model.currentInputURL)
    try #require(copy != master && model.isNeutralFinishingBase)
    #expect(try Data(contentsOf: copy) == reference)
    let op = try #require(model.project.editGraph.operations.last)
    #expect(op.parameters["appliedMode"] == mode.rawValue)
    #expect(op.parameters["renderVersion"] == (mode == .spectralStructure ? "4" : "2"))
    if mode == .spectralStructure {
        try await verifyLegacyStructureCopy(model: model, master: master, copy: copy, operation: op, directory: dir)
    }
    for (k, v) in evidence.historyParameters { #expect(op.parameters[k] == v) }
    let portable = try await model.captureReusableWorkflow(name: "My star color")
    #expect(portable.steps.first?.parameters["fitsPreviewMode"] == mode.rawValue)
    #expect(portable.steps.first?.parameters["spccGains"] == nil)
    try FileManager.default.removeItem(at: copy)
    await model.replayEditGraph()
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(try Data(contentsOf: copy) == reference)
    await model.applySkyFinishing(.dust, to: copy)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(model.fullResolutionExportReplayPlan()?.operations.map(\.kind) == [.stretch, .localContrast])
    #expect(try Data(contentsOf: master) == originalData)
    let forbidden = dir.appendingPathComponent("no-calibration.tiff")
    do {
        try await model.makeDeepSkyReviewPreview(input: original, output: forbidden, mode: mode)
        Issue.record("An ordinary FITS used spectral mode")
    } catch { }
    #expect(!FileManager.default.fileExists(atPath: forbidden.path))
    // Invalidate both the cached canvas and the copy even when size/mtime are restored.
    let oldDate = try #require(FileManager.default.attributesOfItem(atPath: original.path)[.modificationDate] as? Date)
    let handle = try FileHandle(forWritingTo: original)
    try handle.write(contentsOf: Data([0]))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: original.path)
    #expect(store.cachedAppearance(master, model: model, mode: mode) == nil)
    do { _ = try await model.replayFITSReviewCopy(op, input: master); Issue.record("Stale SPCC copy replayed") }
    catch { }
}

@Test(.enabled(if: ["PHOTONSTACK_TEST_CLI", "PHOTONSTACK_TEST_WIDE_TIFF", "PHOTONSTACK_TEST_WIDE_EXPECTED"]
    .allSatisfy { ProcessInfo.processInfo.environment[$0] != nil })) @MainActor
func protectedWideFieldMatchesRenderedMaster() async throws {
    let env = ProcessInfo.processInfo.environment
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_CLI"])))
    let input = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_WIDE_TIFF"]))
    let expected = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_WIDE_EXPECTED"]))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Wide field \(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var project = PhotonStackProject(name: "Wide field")
    project.addAssets(from: [input], role: .other)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        exportOptions: ExportOptions(bitDepth: .sixteen), processingService: service, previewDirectory: dir)
    model.showSelectedOriginal()
    #expect(!model.isNeutralFinishingBase)
    // The regular menu now protects stars even on an imported TIFF.
    await model.applySkyFinishing(.wide, to: input)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let result = try #require(model.currentInputURL)
    try #require(result != input && model.project.editGraph.operations.map(\.kind) == [.localContrast])
    #expect(FileManager.default.contentsEqual(atPath: result.path, andPath: expected.path))
}
