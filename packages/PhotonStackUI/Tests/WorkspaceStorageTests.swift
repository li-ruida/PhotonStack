import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test @MainActor func storageCleanupProtectsImportedOriginalsAndReportProvenance() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackStorage-\(UUID().uuidString)")
    let previews = root.appendingPathComponent("previews")
    let workflow = previews.appendingPathComponent("workflow-current")
    try FileManager.default.createDirectory(at: workflow, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let selectedOriginal = root.appendingPathComponent("selected.fits")
    let importedOriginal = previews.appendingPathComponent("cache-imported-original.fits")
    let report = workflow.appendingPathComponent("report.json")
    let master = workflow.appendingPathComponent("linear.fits")
    let orphan = previews.appendingPathComponent("cache-orphan.tiff")
    let manual = previews.appendingPathComponent("manual-reference.txt")
    let retained = [(importedOriginal, Data(repeating: 1, count: 8)), (report, Data(repeating: 2, count: 4)),
                    (master, Data(repeating: 3, count: 5)), (manual, Data(repeating: 4, count: 4))]
    try Data("selected".utf8).write(to: selectedOriginal)
    for (url, bytes) in retained { try bytes.write(to: url) }
    try Data(repeating: 0, count: 7).write(to: orphan)
    var project = PhotonStackProject(name: "Storage reference protection")
    project.addAssets(from: [selectedOriginal, importedOriginal])
    project.editGraph = EditGraph(operations: [EditOperation(kind: .stack,
        parameters: ["report": report.path, "sourceMaster": master.path])])
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), previewDirectory: previews)
    let snapshot = try await model.storageSnapshot()
    #expect(snapshot.managedFileCount == 5 && snapshot.managedBytes == 28)
    #expect(snapshot.protectedFileCount == 4 && snapshot.protectedBytes == 21)
    #expect(snapshot.reclaimableFileCount == 1 && snapshot.reclaimableBytes == 7)
    let plan = try #require(await model.makePreviewCacheCleanupPlan())
    #expect(plan.fileCount == snapshot.reclaimableFileCount && plan.totalBytes == snapshot.reclaimableBytes)
    await model.clearPreviewCache(plan)
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    for (url, bytes) in retained { #expect(try Data(contentsOf: url) == bytes) }
    #expect(try Data(contentsOf: selectedOriginal) == Data("selected".utf8))
    let after = try await model.storageSnapshot()
    #expect(after.managedBytes == 21 && after.reclaimableBytes == 0)
}

@Test @MainActor func storageCleanupRevalidatesGenerationAfterConfirmation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("cache-orphan.tiff")
    try Data([1]).write(to: file)
    let model = PhotonStackWorkspaceModel(autosaveEnabled: false, processingService: UnavailableProcessingService(), previewDirectory: root)
    await model.requestPreviewCacheCleanup()
    let plan = try #require(model.pendingPreviewCacheCleanupPlan)
    try Data([2]).write(to: file, options: .atomic)
    await model.confirmPreviewCacheCleanup(plan)
    #expect(try Data(contentsOf: file) == Data([2]))
}

@Test @MainActor func storageCleanupPreservesCalibrationEvidenceAndRecipeOnlySources() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bundle = root.appendingPathComponent("workflow-spcc")
    try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let paths = ["calibrated.fits", "profile.txt", "catalog.txt", "recipe.txt", "report.json", "source-master.fits",
                 "before.tiff", "after.tiff", "response-source-license.txt"].map { bundle.appendingPathComponent($0) }
    let light = root.appendingPathComponent("cache-historical light.fits")
    let dark = root.appendingPathComponent("cache-dark.fits")
    let flat = root.appendingPathComponent("cache-historical-flat.fits")
    let orphan = root.appendingPathComponent("cache-obsolete.tiff")
    for file in paths + [dark, light, flat, orphan] { try Data([1]).write(to: file) }
    var project = PhotonStackProject()
    project.addAssets(from: [paths[0]])
    project.deepSkySettings = DeepSkySettings()
    project.deepSkySettings?.values["calibration.darks"] = "\"\(dark.path)\""
    let recipe = """
    PHOTONSTACK_DEEP_SKY_RECIPE 1
    calibration.flats "\\"\(flat.path)\\""
    input "\(light.path)"
    """
    project.editGraph = EditGraph(operations: [.init(kind: .stack, parameters: ["recipe": recipe])])
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false, processingService: UnavailableProcessingService(), previewDirectory: root)
    let plan = try #require(await model.makePreviewCacheCleanupPlan())
    #expect(plan.fileCount == 1)
    await model.clearPreviewCache(plan)
    #expect(!fm.fileExists(atPath: orphan.path))
    for file in paths + [light, flat, dark] { #expect(fm.fileExists(atPath: file.path)) }
}

@Test @MainActor func storageScanProtectsSpectralEvidenceThroughRenamedLink() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("workflow-spectral")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let science = folder.appendingPathComponent("calibrated.fits")
    let alias = root.appendingPathComponent("renamed.fits")
    for file in [science, folder.appendingPathComponent("source-master.fits"), folder.appendingPathComponent("profile.txt")] {
        try Data([7]).write(to: file)
    }
    try fm.createSymbolicLink(at: alias, withDestinationURL: science)
    let scan = try WorkspaceStorageScanner.scan(root: root, protectedPaths: [alias.path])
    #expect(scan.plan.fileCount == 0)
    #expect(scan.snapshot.protectedFileCount == 3)
}

@Test @MainActor func storageScanAndCleanupCanBeCancelled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let stress = ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_STORAGE_STRESS"] == "1"
    let count = stress ? 10_000 : 100
    defer { try? FileManager.default.removeItem(at: root) }
    try await Task.detached {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for i in 0..<count {
            try Data([5]).write(to: root.appendingPathComponent("cache-\(i).tiff"))
        }
    }.value
    let model = PhotonStackWorkspaceModel(autosaveEnabled: false, processingService: UnavailableProcessingService(), previewDirectory: root)
    let start = ContinuousClock.now
    let running = Task { @MainActor in try await model.storageSnapshot() }
    if stress { try await Task.sleep(for: .milliseconds(10)) }
    let cancelled = ContinuousClock.now
    running.cancel()
    await #expect(throws: CancellationError.self) { try await running.value }
    let end = ContinuousClock.now
    let plan = try #require(await model.makePreviewCacheCleanupPlan())
    let ready = ContinuousClock.now
    #expect(plan.fileCount == count)
    let clearing = Task { @MainActor in await model.clearPreviewCache(plan) }
    if stress { try await Task.sleep(for: .milliseconds(10)) }
    let abort = ContinuousClock.now
    clearing.cancel()
    await clearing.value
    let stopped = ContinuousClock.now
    let after = try await model.storageSnapshot()
    #expect(after.reclaimableFileCount == count)
    if stress {
        print("Storage stress \(count) • scheduled → cancel \(start.duration(to: cancelled)) • scan cancel → return \(cancelled.duration(to: end)) • plan \(end.duration(to: ready)) • cleanup cancel → return \(abort.duration(to: stopped)) • retained \(after.reclaimableFileCount)")
    }
}

@Test @MainActor func storageCleanupRechecksNewAndParkedDraftsOutsideHistory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let files = (0..<5).map { root.appendingPathComponent("cache-preview-\($0).tiff") }
    for url in files { try Data([4]).write(to: url) }
    let model = PhotonStackWorkspaceModel(autosaveEnabled: false, processingService: UnavailableProcessingService(), previewDirectory: root)
    let plan = try #require(await model.makePreviewCacheCleanupPlan())
    #expect(plan.fileCount == 5)
    func draft(_ index: Int) -> PendingAdjustment {
        let target = AdjustmentTarget(project: model.project.id, asset: nil, layer: nil, operation: nil, input: files[index])
        return PendingAdjustment(target: target, source: files[index + 1], version: nil, canvasVersion: nil,
                                 values: .photo(PhotoAdjustments()))
    }
    model.adjustments.current = draft(0)
    let parked = draft(2)
    model.adjustments.parked[parked.target] = parked
    await model.clearPreviewCache(plan)
    for url in files.prefix(4) { #expect(fm.fileExists(atPath: url.path)) }
    #expect(!fm.fileExists(atPath: files[4].path))
}
