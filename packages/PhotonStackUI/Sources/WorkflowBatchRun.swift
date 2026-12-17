import Foundation
import Combine
import PhotonStackAppCore

public struct WorkflowRunItem: Identifiable, Codable, Sendable {
    public var id = UUID()
    public var folder: URL
    public var inputs: [URL]
    public var status: ProcessingJobStatus = .queued
    public var completedSteps = 0
    public var message = ""
    public var output: URL?
    public var directory: URL?
    var sources: [WorkflowJournal.Source]?
    var products: [WorkflowJournal.Export]?
    var checksum: String?
    public var title: String { inputs.count == 1 ? inputs[0].lastPathComponent : folder.lastPathComponent }

    func directoryName(index: Int) -> String {
        let stem = inputs.count == 1 ? inputs[0].deletingPathExtension().lastPathComponent : folder.lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = String(String.UnicodeScalarView(stem.unicodeScalars.filter { allowed.contains($0) }.prefix(40)))
        return String(format: "%04d", index + 1) + "-" + (safe.isEmpty ? "target" : safe) + "-" + id.uuidString.prefix(8)
    }
}

/// Lifecycle is owned by the workspace's cancellable foreground task, including quit guards.
@MainActor
public final class WorkflowBatchRun: ObservableObject {
    @Published public private(set) var items: [WorkflowRunItem] = []
    @Published public private(set) var isRunning = false
    @Published public private(set) var outputDirectory: URL?
    @Published public private(set) var error: String?
    @Published public private(set) var stepCount = 0
    @Published public private(set) var reusedCount = 0
    public init() {}

    public typealias Executor = @MainActor (WorkflowInputPlan, [URL], URL, @MainActor (Int, String) -> Void) async throws -> URL

    public func run(workflow: ReusableWorkflow, folders: [URL], output: URL, resuming: Bool = false,
                    engineIdentity: String? = nil, execute: Executor) async throws {
        guard !isRunning else { throw WorkflowError("工作流正在运行 / Workflow is already running") }
        try workflow.validate()
        guard !folders.isEmpty, folders.count <= 100, folders.allSatisfy(\.isFileURL), output.isFileURL else { throw WorkflowError("请选择 1–100 个目标文件夹和输出位置 / Choose target folders and output location") }
        let folders = Set(folders.map { PhotonStackProject.assetIdentityPath(for: $0) })
            .sorted().map { URL(fileURLWithPath: $0, isDirectory: true) }
        let base = output.resolvingSymlinksInPath().standardizedFileURL
        let root = resuming ? base : base.appendingPathComponent("PhotonStack-Workflow-\(UUID().uuidString)", isDirectory: true)
        if !resuming { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
        let lock = try CalibrationBatchLock(root)
        defer { withExtendedLifetime(lock) {} }
        let engine = engineIdentity ?? PhotonStackBuildIdentity.current.cacheIdentity
        error = nil
        reusedCount = 0
        isRunning = true
        defer { isRunning = false }
        let journal: WorkflowJournal
        if resuming {
            let saved = try await WorkflowJournal.open(root, engine: engine)
            guard saved.workflow == workflow, saved.journal.folders == folders else {
                throw WorkflowError("原工作流或目标目录已改变 / Original workflow or target folders changed")
            }
            journal = saved.journal
            items = saved.items
        } else {
            let recipe = try JSONEncoder().encode(workflow)
            try recipe.write(to: root.appendingPathComponent("workflow.json"), options: .atomic)
            journal = .init(schema: 1, path: root.path, workflowSHA: WorkflowJournal.digest(recipe), engine: engine, folders: folders)
            try JSONEncoder().encode(journal).write(to: root.appendingPathComponent("session.json"), options: .atomic)
            items = []
        }
        outputDirectory = root
        stepCount = workflow.steps.count + 1
        var plans: [URL: WorkflowInputPlan] = [:]
        var unavailable = Set<URL>()
        do {
            for folder in folders {
                try Task.checkCancellation()
                let prior = resuming ? items.indices.filter { items[$0].folder == folder } : []
                do {
                    let plan = try await WorkflowInputPlan.inspectAsync(folder: folder, workflow: workflow)
                    plans[folder] = plan
                    let groups = workflow.combinesFrames ? [plan.lights] : plan.lights.map { [$0] }
                    if prior.isEmpty {
                        items += groups.map { WorkflowRunItem(folder: folder, inputs: $0) }
                    } else if prior.count == 1, let i = prior.first, items[i].inputs.isEmpty {
                        items[i] = WorkflowRunItem(folder: folder, inputs: groups[0])
                        items += groups.dropFirst().map { WorkflowRunItem(folder: folder, inputs: $0) }
                    } else if prior.map({ items[$0].inputs }) != groups {
                        throw WorkflowError("原始帧或顺序已更改，请新建运行。 / Input list or order changed. Start a new run.")
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    unavailable.insert(folder)
                    if prior.isEmpty { items.append(WorkflowRunItem(folder: folder, inputs: [], status: .failed, message: error.localizedDescription)) }
                    for i in prior { items[i].status = .failed; items[i].message = error.localizedDescription }
                }
            }
            // Bind every role and its exact order before dispatching any job.
            for index in items.indices where !unavailable.contains(items[index].folder) {
                try Task.checkCancellation()
                guard let plan = plans[items[index].folder] else { throw WorkflowError("目标绑定丢失 / Missing target binding") }
                do {
                    let roles = try await WorkflowJournal.sources(plan, inputs: items[index].inputs)
                    if let previous = items[index].sources, roles != previous {
                        throw WorkflowError("原片或校准帧内容已变，请还原或新建运行。 / Source or calibration changed. Restore it or start a new run.")
                    }
                    items[index].sources = roles
                    if resuming, let output = items[index].output, let dir = items[index].directory,
                       let expected = items[index].checksum, let stored = items[index].products,
                       try journal.checksum(items[index], products: stored) == expected,
                       let products = try? await WorkflowJournal.exports(output, in: dir, root: root),
                       products == stored {
                        items[index].status = .succeeded
                        items[index].message = "已核验并跳过 / Verified and skipped"
                        reusedCount += 1
                        continue
                    }
                    try Task.checkCancellation()
                    // Never reopen an old directory for writing, even after a
                    // crash or when an edited export no longer verifies.
                    items[index] = WorkflowRunItem(folder: plan.folder, inputs: items[index].inputs, sources: roles)
                } catch is CancellationError { throw CancellationError() }
                catch { items[index].status = .failed; items[index].message = error.localizedDescription }
            }
            try persist(root: root)
            for index in items.indices where items[index].status == .queued {
                try Task.checkCancellation()
                guard let plan = plans[items[index].folder] else { throw WorkflowError("目标绑定丢失 / Missing target binding") }
                let directory = root.appendingPathComponent(items[index].directoryName(index: index), isDirectory: true)
                items[index].directory = directory
                items[index].status = .running
                try checkpoint(index, root: root)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    let inputs = items[index].inputs
                    let result = try await execute(plan, inputs, directory) { step, message in
                        self.items[index].completedSteps = step
                        self.items[index].message = message
                    }
                    // A published export must receive a durable receipt even if
                    // cancellation arrives while the last bytes are verified.
                    let (sources, products) = try await Task.detached {
                        let sources = try await WorkflowJournal.sources(plan, inputs: inputs)
                        let products = try await WorkflowJournal.exports(result, in: directory, root: root)
                        return (sources, products)
                    }.value
                    guard items[index].sources == sources else { throw WorkflowError("运行期间原片已改变 / Source changed while processing") }
                    items[index].output = result
                    items[index].products = products
                    items[index].checksum = try journal.checksum(items[index], products: products)
                    items[index].status = .succeeded
                    items[index].completedSteps = workflow.steps.count + 1
                    items[index].message = "完成 / Completed"
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if Task.isCancelled { throw CancellationError() }
                    items[index].status = .failed
                    items[index].message = error.localizedDescription
                }
                try checkpoint(index, root: root)
            }
            try persist(root: root)
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled
            for index in items.indices where items[index].status == .queued || items[index].status == .running {
                items[index].status = cancelled ? .cancelled : .failed
                items[index].message = cancelled ? "已取消 / Cancelled" : error.localizedDescription
            }
            self.error = cancelled ? nil : error.localizedDescription
            if Set(items.map(\.folder)) == Set(folders) { try? persist(root: root) }
            throw error
        }
    }

    private func checkpoint(_ i: Int, root: URL) throws {
        // Avoid rewriting the complete source list twice per task in large runs.
        if items.count <= 64 { try persist(root: root); return }
        try JSONEncoder().encode(items[i]).write(to: root.appendingPathComponent("task-\(i).json"), options: .atomic)
    }

    private func persist(root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(items)
        guard data.count <= 256 * 1024 * 1024 else { throw WorkflowError("请减少单次任务数量 / Too many tasks in one run") }
        try data.write(to: root.appendingPathComponent("run.json"), options: .atomic)
    }
}
