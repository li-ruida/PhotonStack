import Foundation
import Observation

/// One lifetime per editor window. Tokens prevent completions from a closed
/// project from clearing tasks or accepting progress in its replacement.
@MainActor @Observable
final class WorkspaceSceneCoordinator {
    let library = WorkspaceLibraryStore()
    let canvas = WorkspaceCanvasStore()
    let jobs = WorkspaceJobStore()
    let history = WorkspaceHistoryStore()
    let controls = WorkspaceWorkerControls()

    private(set) var foreground: Task<Void, Never>?
    private(set) var batch: Task<Void, Never>?
    private(set) var batchGeneration = 0
    @ObservationIgnored private var foregroundGeneration = 0

    var available: Bool {
        foreground == nil && batch == nil && !jobs.foregroundTaskRequested && !jobs.isProcessing && !jobs.isBatchRunning
    }

    func launch(_ operation: @escaping @MainActor () async -> Void, onIdle: @escaping @MainActor () -> Void) {
        guard available else { return }
        foregroundGeneration += 1
        let generation = foregroundGeneration
        jobs.foregroundTaskRequested = true
        foreground = Task { @MainActor in
            // A normal early cancel must still enter the job ledger. Only a
            // retired window generation may silently discard the operation.
            guard generation == foregroundGeneration else { return }
            await operation()
            guard generation == foregroundGeneration else { return }
            foreground = nil
            if !jobs.isProcessing { jobs.canCancel = false }
            jobs.foregroundTaskRequested = false
            onIdle()
        }
    }

    func startBatch(_ operation: @escaping @MainActor (Int) async -> Void) {
        guard batch == nil else { return }
        batchGeneration += 1
        let token = batchGeneration
        jobs.isBatchRunning = true
        jobs.isBatchPaused = false
        jobs.isProcessing = true
        jobs.canCancel = true
        batch = Task { @MainActor in
            guard token == self.batchGeneration else { return }
            await operation(token)
        }
    }

    func finishBatch(generation: Int) {
        guard generation == batchGeneration else { return }
        jobs.isBatchRunning = false
        jobs.isBatchPaused = false
        batch = nil
        jobs.refreshActivity()
    }

    func cancel() {
        foreground?.cancel()
        batch?.cancel()
        controls.reset()
    }

    func interrupt() {
        cancel()
        foregroundGeneration += 1
        batchGeneration += 1
        foreground = nil
        batch = nil
        jobs.interrupt()
    }
}
