import Foundation
import Observation
import PhotonStackAppCore

@Observable @MainActor
final class WorkspaceJobStore {
    var jobs: [ProcessingJob] = []
    var isProcessing = false
    var canCancel = false
    var foregroundTaskRequested = false
    var isBatchRunning = false
    var isBatchPaused = false
    var fraction: Double?
    var message: String?
    var output = ""

    private(set) var activeJobID: UUID?

    func begin(_ job: ProcessingJob) {
        jobs.append(job)
        activeJobID = job.id
        isProcessing = true
        canCancel = true
        fraction = nil
    }

    func finish(id: UUID) {
        guard id == activeJobID else { return }
        activeJobID = nil
        refreshActivity()
    }

    func refreshActivity() {
        isProcessing = jobs.contains { $0.status == .running }
        canCancel = isProcessing
        if !isProcessing {
            fraction = nil
            message = nil
        }
    }

    func interrupt() {
        activeJobID = nil
        isProcessing = false
        foregroundTaskRequested = false
        isBatchRunning = false
        isBatchPaused = false
        canCancel = false
        fraction = nil
        message = nil

        for index in jobs.indices where jobs[index].status == .running {
            jobs[index].status = .cancelled
            jobs[index].finishedAt = Date()
            jobs[index].message = "Cancelled"
        }
    }

    func update(_ progress: Double, message: String?) {
        guard progress.isFinite else { return }
        let next = min(max(progress, 0), 1)
        if !isProcessing || next >= (fraction ?? 0) { fraction = next }
        if let message { self.message = message }
    }
}
