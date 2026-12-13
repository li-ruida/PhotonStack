import Foundation

/// App-wide admission across workspaces. Heavy jobs can each use the engine's
/// full CPU pool, Metal device and spill volume. Reserve a separate bounded
/// lane for metadata and viewport work, even while a long job is paused.
actor ProcessingScheduler {
    static let shared = ProcessingScheduler()

    enum Work: Sendable {
        case interactive, image, sequence

        init(_ arguments: [String]) {
            switch arguments.first {
            case "preview", "review-preview", "inspect", "ser-inspect", "histogram", "version", "--version":
                self = .interactive
            case "deep-sky":
                self = arguments.contains("--output-dir") ? .sequence : .interactive
            case "artifacts":
                self = arguments.dropFirst().first == "clean-sequence" ? .sequence : .image
            case "stack", "drizzle", "register-batch", "mosaic", "master", "calibration-run",
                 "calibration-resume", "sensor-master-build", "sensor-master-replay", "time-series",
                 "frequency-stack", "run", "ser-extract", "narrowband-stack":
                self = .sequence
            default:
                self = .image
            }
        }
    }
    private struct Request {
        let id: UUID
        let work: Work
        let priority: TaskPriority
        let continuation: CheckedContinuation<Void, Error>
    }

    private let imageCapacity: Int
    private let interactiveCapacity: Int
    private var pending: [Request] = []
    private var images = 0
    private var interactive = 0
    var queuedCount: Int { pending.count }

    init(cores: Int = ProcessInfo.processInfo.activeProcessorCount,
         memory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        imageCapacity = max(1, min(6, cores / 3, Int(memory >> 32)))
        interactiveCapacity = cores >= 8 ? 2 : 1
    }

    func run<T: Sendable>(_ work: Work, priority: TaskPriority = Task.currentPriority,
                          operation: @Sendable () async throws -> T) async throws -> T {
        let id = UUID()
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let request = Request(id: id, work: work, priority: priority, continuation: continuation)
                let index = pending.firstIndex { $0.priority < priority } ?? pending.endIndex
                pending.insert(request, at: index)
                admit()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        defer {
            if work == .interactive { interactive -= 1 }
            else { images -= work == .sequence ? imageCapacity : 1 }
            admit()
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending.remove(at: index).continuation.resume(throwing: CancellationError())
        admit()
    }

    private func admit() {
        while interactive < interactiveCapacity,
              let index = pending.firstIndex(where: { $0.work == .interactive }) {
            interactive += 1
            pending.remove(at: index).continuation.resume()
        }
        // Never pass a waiting sequence with smaller jobs at the same priority.
        while let index = pending.firstIndex(where: { $0.work != .interactive }) {
            let cost = pending[index].work == .sequence ? imageCapacity : 1
            guard images + cost <= imageCapacity else { return }
            images += cost
            pending.remove(at: index).continuation.resume()
        }
    }
}
