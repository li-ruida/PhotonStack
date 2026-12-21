import Foundation
import CryptoKit
import PhotonStackAppCore

/// The workflow remains portable. All local bindings are in its run folder.
/// Reopening a run never accepts edited paths to choose a write destination.
struct WorkflowJournal: Codable, Sendable {
    struct Source: Codable, Sendable, Equatable {
        let role: String
        let file: URL
        let sha256: String
    }
    struct Export: Codable, Sendable, Equatable {
        let name, sha256: String
    }
    struct Resume: Sendable {
        let root: URL
        let journal: WorkflowJournal
        let workflow: ReusableWorkflow
        let items: [WorkflowRunItem]
    }
    let schema: Int
    let path: String
    let workflowSHA: String
    let engine: String
    let folders: [URL]

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func regular(_ file: URL) throws {
        let properties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
            throw WorkflowError("记录或成片不是普通文件 / Invalid receipt or output file")
        }
    }
    static func read(_ file: URL, limit: Int) throws -> Data {
        try regular(file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw WorkflowError("记录过大或为空 / Invalid journal size")
        }
        return data
    }
    static func open(_ root: URL, engine: String) async throws -> Resume {
        let bad = WorkflowError("任务记录不完整、已移动或配方已更改，请新建一次运行。 / Incomplete, moved or edited run. Start a new run.")
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        guard root.isFileURL, FileManager.default.fileExists(atPath: root.appendingPathComponent("session.json").path) else {
            throw WorkflowError("此目录没有续跑凭据。旧版可导入 workflow.json 新建运行。 / No resume session. For legacy runs, import workflow.json and start a new run.")
        }
        let decoder = JSONDecoder()
        let journal = try decoder.decode(Self.self, from: read(root.appendingPathComponent("session.json"), limit: 1024 * 1024))
        let recipe = try read(root.appendingPathComponent("workflow.json"), limit: 16 * 1024 * 1024)
        guard journal.schema == 1, journal.path == root.path, digest(recipe) == journal.workflowSHA,
              (1...100).contains(journal.folders.count), Set(journal.folders).count == journal.folders.count,
              journal.folders.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") }) else { throw bad }
        guard journal.engine == engine else { throw WorkflowError("程序或计算后端已更改，请新建运行。 / Engine or backend changed. Start a new run.") }
        let workflow = try decoder.decode(ReusableWorkflow.self, from: recipe)
        try workflow.validate()
        var items = try decoder.decode([WorkflowRunItem].self, from: read(root.appendingPathComponent("run.json"), limit: 256 * 1024 * 1024))
        guard (1...200_000).contains(items.count), Set(items.map(\.id)).count == items.count,
              Set(items.map(\.folder)) == Set(journal.folders) else { throw bad }
        if items.count > 64 {
            for i in items.indices {
                let file = root.appendingPathComponent("task-\(i).json")
                if FileManager.default.fileExists(atPath: file.path) {
                    let latest = try decoder.decode(WorkflowRunItem.self, from: read(file, limit: 32 * 1024 * 1024))
                    if latest.id == items[i].id, latest.folder == items[i].folder, latest.inputs == items[i].inputs {
                        items[i] = latest
                    }
                }
            }
        }
        for (i, item) in items.enumerated() {
            guard item.inputs.count <= DeepSkyLightLimit.maximum, item.inputs.allSatisfy(\.isFileURL) else { throw bad }
            if let directory = item.directory {
                let expected = root.appendingPathComponent(item.directoryName(index: i), isDirectory: true)
                guard directory.isFileURL, directory.standardizedFileURL.path == expected.path else { throw bad }
            }
            if let output = item.output {
                guard let directory = item.directory, output.isFileURL,
                      output.standardizedFileURL.deletingLastPathComponent().path == directory.path else { throw bad }
            }
            if item.status == .succeeded {
                guard item.output != nil, item.checksum != nil, item.sources != nil else { throw bad }
            }
        }
        return Resume(root: root, journal: journal, workflow: workflow, items: items)
    }

    static func sources(_ plan: WorkflowInputPlan, inputs: [URL]) async throws -> [Source] {
        var result: [Source] = []
        let roles = [("lights", inputs)] + WorkflowCalibrationRole.allCases.map { ($0.rawValue, plan.calibration[$0, default: []]) }
        for (role, urls) in roles {
            for url in urls {
                try Task.checkCancellation()
                try regular(url)
                result.append(.init(role: role, file: url, sha256: try CalibrationLibrary.fileDigest(url)))
            }
        }
        return result
    }

    static func exports(_ output: URL, in directory: URL, root: URL) async throws -> [Export] {
        try collectExports(output, in: directory, root: root)
    }

    private static func collectExports(_ output: URL, in directory: URL, root: URL) throws -> [Export] {
        let bad = WorkflowError("输出文件无效 / Invalid output")
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        guard output.isFileURL, resolved.path == directory.standardizedFileURL.path,
              resolved.deletingLastPathComponent().path == root.path,
              output.standardizedFileURL.deletingLastPathComponent().path == resolved.path else { throw bad }
        try regular(output)
        var products = [Export(name: output.lastPathComponent, sha256: try CalibrationLibrary.fileDigest(output))]
        // Keep the engine's real selection, reference and processing decisions
        // inspectable. Check the compact reports, not disposable previews.
        let cache = directory.appendingPathComponent("processing", isDirectory: true)
        if cache.resolvingSymlinksInPath().path == cache.path,
           let paths = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: [.isRegularFileKey],
                                                       options: [.skipsHiddenFiles]) {
            for case let file as URL in paths where ["app-report.json", "report.json", "recipe.txt"].contains(file.lastPathComponent) {
                try regular(file)
                guard file.resolvingSymlinksInPath().path.hasPrefix(resolved.path + "/") else { throw bad }
                products.append(Export(name: String(file.path.dropFirst(resolved.path.count + 1)), sha256: try CalibrationLibrary.fileDigest(file)))
            }
        }
        return products.sorted { $0.name < $1.name }
    }

    func checksum(_ item: WorkflowRunItem, products: [Export]) throws -> String {
        struct Receipt: Encodable {
            let session: WorkflowJournal
            let item: UUID
            let sources: [Source]
            let exports: [Export]
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try Self.digest(encoder.encode(Receipt(session: self, item: item.id, sources: item.sources ?? [], exports: products)))
    }
}
