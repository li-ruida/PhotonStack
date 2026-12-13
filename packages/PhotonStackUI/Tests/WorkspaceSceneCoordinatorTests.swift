#if os(macOS)
import Foundation
import Observation
import Testing
import os
import PhotonStackAppCore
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
#endif
