import AppKit
import SwiftUI
import PhotonStackAppCore

struct WorkspaceRecoveryView: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var showing = false
    var body: some View {
        Button(model.language == .simplifiedChinese ? "检查项目依赖…" : "Check project dependencies…") {
            showing = true
        }
        .accessibilityIdentifier("workspace.storage.dependencies")
        .sheet(isPresented: $showing) { RecoverySheet(model: model) }
    }
}

private struct RecoverySheet: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var report: ProjectRecovery?
    @State private var inventory: ProjectInventory?
    @State private var action: Task<Void, Never>?
    @State private var notice: String?
    @State private var error: String?
    @State private var proposal: ProjectRecovery.Proposal?
    @State private var scanID = UUID()
    @State private var generation = 0

    private var chinese: Bool { model.language == .simplifiedChinese }
    private func bytes(_ size: Int64) -> String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(chinese ? "项目依赖与版本" : "Project files and revisions").font(.title2.bold())
                Spacer()
                if action != nil { ProgressView().controlSize(.small) }
                Button(chinese ? "重新检查" : "Refresh") { scanID = UUID() }.disabled(action != nil)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let report {
                        Text(chinese ? "按首次需要的环节统计，每个文件只计一次。大小为逻辑字节，未检查图像内容。" : "Each file is counted once at the earliest stage that needs it. Logical file sizes only. Contents have not been verified.")
                            .foregroundStyle(.secondary)
                        ForEach(ProjectRecovery.Purpose.allCases, id: \.rawValue) { group in
                            category(group, report.files.filter { $0.purpose == group })
                        }
                        Divider()
                        HStack {
                            Button(chinese ? "按摘要查找缺片…" : "Find missing files by digest…") { findFiles() }
                            Menu(chinese ? "备份素材…" : "Back up assets…") {
                                Button(chinese ? "仅 SPCC 成果、证据和解算母片" : "SPCC products, evidence and solved masters only") { backup(report, all: false) }
                                    .disabled(report.calibrated.isEmpty)
                                Button(chinese ? "所有导入素材和 SPCC 证据" : "All imported assets and SPCC evidence") { backup(report, all: true) }
                                    .disabled(model.project.assets.isEmpty)
                            }
                            .fixedSize()
                        }.disabled(action != nil || model.hasActiveProcessing)
                        Text(chinese ? "选择原片所在文件夹或由本项目创建的可信备份。仅重连 SHA-256 匹配的失联素材。没有摘要的素材可逐张指定。" : "Select an originals folder or a trusted backup of this project. Only offline assets matching SHA-256 can be reconnected here. Relink unsigned assets individually.")
                            .foregroundStyle(.secondary)
                    }
                    if let inventory {
                        Divider()
                        Text(chinese ? "项目包 · 已保存 \(inventory.revisionCount) 版" : "Project package · \(inventory.revisionCount) saved revisions").font(.headline)
                        Text(chinese ? "共引用 \(inventory.liveCount) 个可用文件，占 \(bytes(inventory.liveBytes))。其中 \(bytes(inventory.historicalBytes)) 仅历史版本使用。" : "Saved revisions use \(inventory.liveCount) available files, \(bytes(inventory.liveBytes)) in total. History alone needs \(bytes(inventory.historicalBytes)).")
                        if !inventory.missing.isEmpty { paths(inventory.missing, title: chinese ? "包内缺失" : "Missing from package") }
                        if !inventory.unreferenced.isEmpty {
                            paths(inventory.unreferenced, title: (chinese ? "未被已保存版本引用 · " : "Outside saved revisions · ") + bytes(inventory.unreferencedBytes))
                        }
                        Button(chinese ? "整理已保存版本到新项目包…" : "Copy saved revisions into a new package…") { compact() }
                            .disabled(action != nil || model.hasActiveProcessing || !inventory.missing.isEmpty)
                        Text(chinese ? "复制全部已保存版本并核验产物，外链原片仍需单独备份。源项目保持原样。" : "Copies all saved revisions and verifies products. Back up external sources separately. The original package stays intact.")
                            .foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let notice { Text(notice).textSelection(.enabled) }
            HStack {
                Spacer()
                if action != nil { Button(chinese ? "取消任务" : "Cancel task") { action?.cancel() } }
                Button(chinese ? "完成" : "Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(action != nil)
            }
        }.padding(20).frame(width: 580, height: 495)
        .interactiveDismissDisabled(action != nil)
        .task(id: scanID) { refresh() }
        .onDisappear { action?.cancel() }
        .confirmationDialog(chinese ? "确认批量重连" : "Confirm relinking", isPresented: Binding(
            get: { proposal != nil }, set: { if !$0 { proposal = nil } }
        ), presenting: proposal) { plan in
            Button(chinese ? "重连 \(plan.changes.count) 份素材" : "Relink \(plan.changes.count) files") { apply(plan) }
        } message: { plan in
            Text(chinese ? "共缺失 \(plan.missing) 份，摘要匹配 \(plan.changes.count) 份。将更新引用，并清除旧的预览撤销记录和叠加报告。" : "\(plan.changes.count) of \(plan.missing) missing assets match. Updating the paths clears preview undo history and the previous stack report.")
        }
    }

    @ViewBuilder private func category(_ purpose: ProjectRecovery.Purpose, _ files: [ProjectRecovery.File]) -> some View {
        let title = (chinese ? ["浏览成果", "继续精修", "从原片重算"] : ["View results", "Continue editing", "Rebuild from originals"])[purpose.rawValue]
        let missing = files.filter { $0.size == nil }.map(\.url)
        HStack {
            Text(title).font(.headline)
            Spacer()
            Text(chinese ? "\(files.count - missing.count) / \(files.count) 可用" : "\(files.count - missing.count) / \(files.count) available")
            Text(bytes(files.compactMap(\.size).reduce(0, +))).monospacedDigit().frame(width: 100, alignment: .trailing)
        }
        if !missing.isEmpty { paths(missing, title: chinese ? "缺失或无法读取" : "Missing or unreadable") }
    }

    private func paths(_ files: [URL], title: String) -> some View {
        DisclosureGroup("\(title) (\(files.count))") {
            LazyVStack(alignment: .leading) {
                ForEach(files, id: \.path) { Text($0.path).font(.caption).textSelection(.enabled) }
            }
        }
    }

    private func start(_ operation: @MainActor @escaping () async throws -> Void) {
        guard action == nil else { return }
        error = nil
        notice = nil
        action = Task {
            defer { action = nil }
            do { try await operation() }
            catch is CancellationError { notice = chinese ? "已取消" : "Cancelled" }
            catch { self.error = error.localizedDescription }
        }
    }

    private func refresh() {
        start {
            inventory = nil
            report = nil
            let project = model.project, preview = model.previewURL
            generation = model.projectChangeGeneration
            report = try await Self.work { try ProjectRecovery(project, preview: preview) }
            if let folder = model.currentProjectDirectory, folder.pathExtension.lowercased() == ProjectRepository.packageExtension {
                inventory = try await model.projectRepository.inventory(in: folder, projectID: project.id)
            }
        }
    }

    private func backup(_ current: ProjectRecovery, all: Bool) {
        guard let directory = NativeFilePanels.importAssetFolderURL(message: chinese ? "选择新备份的存放位置" : "Choose a parent folder for the new backup") else { return }
        start {
            guard model.projectChangeGeneration == generation else { throw CocoaError(.fileReadUnknown) }
            let project = model.project
            let saved = try await Self.work { try current.backup(project, to: directory, includeOriginals: all) }
            notice = saved.path
            NSWorkspace.shared.activateFileViewerSelecting([saved])
        }
    }

    private func compact() {
        guard let source = model.currentProjectDirectory,
              let url = NativeFilePanels.saveProjectDirectory(message: chinese ? "指定未占用的新项目包名称" : "Choose a new, unused package name") else { return }
        start {
            try await model.projectRepository.copySavedRevisions(from: source, projectID: model.project.id, to: url)
            notice = url.path
        }
    }

    private func findFiles() {
        guard let directory = NativeFilePanels.importAssetFolderURL(message: chinese ? "选择原片目录或本项目的可信备份" : "Select originals or a trusted backup") else { return }
        start {
            let project = model.project
            generation = model.projectChangeGeneration
            let plan = try await Self.work { try ProjectRecovery.propose(project, folder: directory) }
            if plan.changes.isEmpty { notice = chinese ? "未找到摘要匹配的失联素材。" : "No missing assets matched by digest." }
            else { proposal = plan }
        }
    }

    private func apply(_ plan: ProjectRecovery.Proposal) {
        start {
            let current = try await Self.work {
                plan.versions.allSatisfy { FileVersionStamp($0.key.path) == $0.value }
                    && plan.changes.keys.allSatisfy { FileVersionStamp($0.path) == nil }
            }
            guard current, generation == model.projectChangeGeneration, !model.hasActiveProcessing else {
                throw CocoaError(.fileReadUnknown)
            }
            model.applyVerifiedRecovery(plan)
            scanID = UUID()
        }
    }

    private static func work<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

extension PhotonStackWorkspaceModel {
    func applyVerifiedRecovery(_ plan: ProjectRecovery.Proposal) {
        cancelMetadataRefresh()
        cancelRawPreviewUpdate()
        project = plan.updated
        for i in batchQueue.indices {
            if let value = plan.changes[batchQueue[i].inputURL] { batchQueue[i].inputURL = value }
            if let url = batchQueue[i].outputURL, let value = plan.changes[url] { batchQueue[i].outputURL = value }
        }
        syncProjectBatchQueue()
        if let url = previewURL, let replacement = plan.changes[url] { previewURL = replacement }
        histogram = nil
        curveReferenceHistogram = nil
        clearPreviewHistory()
        clearEditGraphHistory()
        triggerAutosave()
    }
}
