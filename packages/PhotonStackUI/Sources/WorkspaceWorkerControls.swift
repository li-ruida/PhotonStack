import Observation
import PhotonStackProcessing

@MainActor @Observable
final class WorkspaceWorkerControls {
    private var active: WorkerPauseControl?
    private(set) var pauseRequested = false
    var available: Bool { active != nil }

    func togglePause() {
        guard let active else { return }
        let next = !pauseRequested
        pauseRequested = active.requestPause(next) && next
    }

    func reset() {
        active?.requestPause(false)
        active = nil
        pauseRequested = false
    }

    func run<T: Sendable>(_ body: @MainActor () async throws -> T) async throws -> T {
        let control = WorkerPauseControl()
        active = control
        pauseRequested = false
        defer {
            if active === control { reset() }
        }
        return try await WorkerPauseControl.$current.withValue(control) {
            try await body()
        }
    }
}
