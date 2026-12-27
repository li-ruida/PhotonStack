import Foundation
import PhotonStackEngineBridge

/// Map the existing argument protocol to the shared scheduling and output rules.
/// No child process, file I/O or hardware probing is needed to describe a job.
struct ProcessingTask: Sendable {
    let work: ProcessingScheduler.Work
    let ownsOutput: Bool
    let requiresNewDestination: Bool
    let pauseAtCheckpoints: Bool

    init(_ arguments: [String]) {
        // Large stack commands can contain thousands of paths. Only scan the
        // switches that can refine this specific command's execution policy.
        let command = arguments.first ?? ""
        var options = PhotonStackTaskOptions()
        switch command {
        case "deep-sky":
            // Preflight inspects a proposed destination without starting a
            // writer. It must remain available while a sequence is paused.
            var flags = arguments.dropFirst().makeIterator()
            while let flag = flags.next() {
                if flag == "--preflight" {
                    options.outputDirectory = 0
                    break
                }
                if flag == "--analyze-only" { continue }
                if flag == "--output-dir" { options.outputDirectory = 1 }
                if flag == "--recipe" { options.recipe = 1 }
                _ = flags.next() // A path can itself be named "--preflight".
            }
        case "convert": options.fitsOriginal = arguments.contains("--fits-original") ? 1 : 0
        case "develop": options.statisticsReference = arguments.contains("--statistics-reference") ? 1 : 0
        case "artifacts": options.cleanSequence = arguments.dropFirst().first == "clean-sequence" ? 1 : 0
        default: break
        }
        let task = photonstack_describe_task_v1(command, options)
        switch task.work {
        case PHOTONSTACK_INTERACTIVE: work = .interactive
        case PHOTONSTACK_REVIEW: work = .review
        case PHOTONSTACK_SEQUENCE: work = .sequence
        default: work = .image
        }
        ownsOutput = task.output == PHOTONSTACK_WORKFLOW_OWNED
        requiresNewDestination = task.output == PHOTONSTACK_CREATE_ONLY
        pauseAtCheckpoints = task.pauseAtCheckpoints != 0
    }
}

/// App-wide admission across workspaces. Heavy jobs can each use the engine's
/// full CPU pool, Metal device and spill volume. Reserve a separate bounded
/// lane for metadata and viewport work, even while a long job is paused.
actor ProcessingScheduler {
    static let shared = ProcessingScheduler()

    enum Work: Sendable {
        case interactive, review, image, sequence

        init(_ arguments: [String]) {
            self = ProcessingTask(arguments).work
        }
    }
    private struct Request {
        let id: UUID
        let work: Work
        let priority: TaskPriority
        let continuation: CheckedContinuation<UInt64?, Error>
    }

    private let imageCapacity: Int
    private let interactiveCapacity: Int
    private let memoryBudget: @Sendable () -> UInt64
    private var reserved: UInt64 = 0
    private var pending: [Request] = []
    private var reviews = 0
    private var images = 0
    private var interactive = 0
    var queuedCount: Int { pending.count }

    init(cores: Int = ProcessInfo.processInfo.activeProcessorCount,
         memory: UInt64 = ProcessInfo.processInfo.physicalMemory,
         memoryBudget: @escaping @Sendable () -> UInt64 = { photonstack_optional_memory_bytes_v1() }) {
        imageCapacity = max(1, min(6, cores / 3, Int(memory >> 32)))
        interactiveCapacity = cores >= 8 ? 2 : 1
        self.memoryBudget = memoryBudget
    }

    func run<T: Sendable>(_ work: Work, priority: TaskPriority = Task.currentPriority,
                          operation: @Sendable () async throws -> T) async throws -> T {
        try await runAdmitted(work, priority: priority) { _ in try await operation() }
    }

    /// An image worker gets its share of optional memory for its entire
    /// lifetime. Exclusive sequences can resample the full budget at each stage.
    func runAdmitted<T: Sendable>(_ work: Work, priority: TaskPriority = Task.currentPriority,
                                  operation: @Sendable (UInt64?) async throws -> T) async throws -> T {
        let id = UUID()
        try Task.checkCancellation()
        let allowance: UInt64? = try await withTaskCancellationHandler {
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
            else if work == .review { reviews -= 1 }
            else { images -= work == .sequence ? imageCapacity : 1 }
            reserved -= allowance ?? 0
            admit()
        }
        try Task.checkCancellation()
        return try await operation(allowance)
    }

    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending.remove(at: index).continuation.resume(throwing: CancellationError())
        admit()
    }

    private func admit() {
        while interactive + reviews < interactiveCapacity || interactive == 0,
              let index = pending.firstIndex(where: { $0.work == .interactive }) {
            interactive += 1
            pending.remove(at: index).continuation.resume(returning: nil)
        }
        // A full precision review may hold several linear planes. Keep a
        // metadata slot available and limit full reviews to one in flight.
        if reviews == 0, let index = pending.firstIndex(where: { $0.work == .review }) {
            reviews += 1
            pending.remove(at: index).continuation.resume(returning: nil)
        }
        // Never pass a waiting sequence with smaller jobs at the same priority.
        var snapshot: UInt64?
        while let index = pending.firstIndex(where: { $0.work == .sequence || $0.work == .image }) {
            let cost = pending[index].work == .sequence ? imageCapacity : 1
            guard images + cost <= imageCapacity else { return }
            var allowance: UInt64?
            if pending[index].work == .image {
                // Recheck on enqueue and release without polling or revoking a job.
                let budget = snapshot ?? memoryBudget()
                snapshot = budget
                let grant = photonstack_image_admission_v1(budget, reserved, UInt32(imageCapacity), UInt32(images))
                guard grant.admitted != 0 else { return }
                reserved += grant.optionalBytes
                allowance = grant.optionalBytes
            }
            images += cost
            pending.remove(at: index).continuation.resume(returning: allowance)
        }
    }
}
