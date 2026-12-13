#if os(macOS)
import Foundation
import Observation
import Testing
import os
import PhotonStackAppCore
import PhotonStackProcessing
@testable import PhotonStackUI

@Test @MainActor func sceneIgnoresCompletionFromInterruptedWindowGeneration() async throws {
    let scene = WorkspaceSceneCoordinator()
    let (stream, release) = AsyncStream<Void>.makeStream()
    var retired = false
    scene.launch({ for await _ in stream {} }, onIdle: { retired = true })
    let old = try #require(scene.foreground)
    scene.interrupt()
    let (replacement, complete) = AsyncStream<Void>.makeStream()
    defer { complete.finish() }
    scene.launch({ for await _ in replacement {} }, onIdle: {})
    let active = try #require(scene.foreground)
    release.finish()
    await old.value
    #expect(!scene.available)
    #expect(!retired)
    complete.finish()
    await active.value
    #expect(scene.available)
}

@Test @MainActor func observationOnlyInvalidatesConsumersOfTheChangedField() {
    let scene = WorkspaceSceneCoordinator()
    let changes = OSAllocatedUnfairLock(initialState: 0)
    withObservationTracking {
        _ = scene.canvas.previewURL
        _ = scene.library.selectedAssetID
    } onChange: {
        changes.withLock { $0 += 1 }
    }
    for index in 0...100 {
        scene.jobs.update(Double(index) / 100, message: "working")
        scene.canvas.detectedStarCount = index
    }
    #expect(changes.withLock { $0 } == 0)
    scene.library.selectedAssetID = UUID()
    #expect(changes.withLock { $0 } == 1)
}

@Test @MainActor func historyTrimsOldEntriesAndDiscardsAbandonedRedo() throws {
    let store = WorkspaceHistoryStore(capacity: 2)
    func state() -> EditGraphHistoryState {
        EditGraphHistoryState(editGraph: EditGraph(), previewOperationID: UUID(), layers: [], activeLayerID: nil)
    }
    let a = state(), b = state(), c = state(), d = state()
    for item in [a,b,b,c] { store.record(item) }
    #expect(store.undoStack == [b,c])
    #expect(store.undo(current: d) == c)
    #expect(store.redo(current: c) == d)
    #expect(store.undo(current: d) == c)
    store.record(c)
    #expect(!store.canRedo)
    store.clearEdits()
    #expect(!store.canUndo)
}

@Test @MainActor func finderOpenRoutesPackagesThroughProjectTransitions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let package = root.appendingPathComponent("Observation.photonstack", isDirectory: true)
    let project = PhotonStackProject(name: "Saved")
    try await ProjectRepository().save(project, to: package)
    let model = PhotonStackWorkspaceModel(autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: root.appendingPathComponent("no-worker")),
        previewDirectory: root.appendingPathComponent("preview"))
    #expect(!model.importAssets(from: [package]))
    await model.activeTask?.value
    #expect(model.project.id == project.id)
    #expect(model.project.assets.isEmpty)
    #expect(!model.importAssets(from: [package, root.appendingPathComponent("frame.fit")]))
    #expect(model.errorMessage != nil)
    #expect(model.project.id == project.id)
}
@Test @MainActor func completedStackAvailabilityRechecksFilesAndIgnoresUnrelatedMissingAssets() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = ["first.fit", "second.fit", "unused.fit", "result.tiff"].map { root.appendingPathComponent($0) }
    for url in files { try Data([1]).write(to: url) }
    var project = PhotonStackProject(name: "Completed stack")
    project.assets = files.prefix(3).map { PhotonStackAsset(originalURL: $0, kind: .fits) }
    let operation = EditOperation(kind: .stack, parameters: [
        "mode": "deepSkyRecipe", "output": files[3].path,
        "calibrationLightIDs": project.assets.prefix(2).map(\.id.uuidString).joined(separator: ","),
        "inputPath.0": files[0].path, "inputPath.1": files[1].path
    ])
    project.appendOperation(operation)
    project.workspaceState = ProjectWorkspaceState(selectedAssetID: project.assets[0].id, previewURL: files[3],
        previewOperationID: operation.id, editGraphNeedsReplay: false, canvasMode: .sourcePreview)
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: root.appendingPathComponent("no-worker")),
        previewDirectory: root.appendingPathComponent("previews"))
    #expect(model.canExportCurrentImage)
    try FileManager.default.removeItem(at: files[2])
    #expect(model.canExportCurrentImage)
    try FileManager.default.removeItem(at: files[1])
    #expect(!model.canExportCurrentImage)
    #expect(model.exportBlockingMissingAsset?.id == project.assets[1].id)
    try Data([1]).write(to: files[1])
    #expect(model.canExportCurrentImage)
}
#endif
