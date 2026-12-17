import SwiftUI
import PhotonStackAppCore
#if os(macOS)
import AppKit
#endif

@MainActor
struct WorkflowLibrarySheet: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @ObservedObject var batch: WorkflowBatchRun
    @Binding var presented: Bool
    let repository: WorkflowRepository
    @State private var workflows: [ReusableWorkflow] = []
    @State private var selection: UUID?
    @State private var name = ""
    @State private var redetect = false
    @State private var draft: ReusableWorkflow?
    @State private var folders: [URL] = []
    @State private var output: URL?
    @State private var checks: [String] = []
    @State private var ready = false
    @State private var busy = false
    @State private var error: String?
    @State private var resume: WorkflowJournal.Resume?
    @State private var confirmDelete = false
    @State private var creating = false
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var selected: ReusableWorkflow? { workflows.first { $0.id == selection } }
    private var locked: Bool { busy || model.hasActiveProcessing || batch.isRunning }
    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var lockedHelp: String { t("任务进行中，请等待或取消运行", "A task is running; wait or cancel it") }

    var body: some View {
        ToolSheetShell(id: "workflow-library", title: t("工作流库", "Workflow library"),
                       chinese: chinese, busy: busy, onClose: { presented = false }, header: { EmptyView() }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    librarySection
                    if !creating {
                        HStack {
                            Button(t("核验并继续原任务…", "Verify & resume a run…")) { chooseRun() }
                                .disabled(locked).accessibilityIdentifier("workflow.resume")
                            if batch.isRunning && selected == nil {
                                Button(t("取消运行", "Cancel run")) { model.cancelCurrentTask() }
                            }
                            Text(t("打开上次输出目录，跳过已核验项。", "Open a run folder and skip verified results."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if creating {
                        captureSection
                    }
                    if !creating, let workflow = selected {
                        Divider()
                        stepSummary(workflow)
                        targetSection(workflow)
                    }
                    if !batch.items.isEmpty { runSection }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if let error = error ?? batch.error ?? model.errorMessage {
                    StatusBanner(kind: .error, message: localizedWorkflowMessage(error), chinese: chinese)
                }
                HStack {
                    if busy || batch.isRunning { ProgressView().controlSize(.small) }
                    Spacer()
                    workflowActions
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .task { await load() }
        .task(id: selected?.combinesFrames) {
            if selected?.combinesFrames == true { await model.loadDeepSkySchema() }
        }
        .onChange(of: selection) { _, _ in ready = false; checks = []; creating = false }
        .confirmationDialog(t("继续原工作流？", "Resume this workflow?"),
            isPresented: Binding(get: { resume != nil }, set: { if !$0 { resume = nil } }), presenting: resume) { run in
            Button(t("核验并继续", "Verify & resume")) {
                model.startReusableWorkflowBatch(batch, workflow: run.workflow, folders: run.journal.folders,
                                                 output: run.root, resuming: true)
            }
        } message: { run in
            Text("\(run.workflow.name) · \(run.items.count) " + t("项。核验原片、校准与成片摘要。失败或成片被改动的任务将另存重跑，原片变更时停止该项。", "jobs. Check sources, calibration and exports. Retry failed or edited exports in new folders. Changed inputs block their jobs."))
        }
        .confirmationDialog(t("删除这个已保存的工作流？", "Delete this saved workflow?"), isPresented: $confirmDelete) {
            Button(t("删除工作流", "Delete workflow"), role: .destructive) {
                guard let selected else { return }
                perform {
                    workflows = try await repository.remove(id: selected.id)
                    selection = workflows.first?.id
                }
            }
        } message: { Text(t("只删除工作流，保留照片和处理结果。", "Only the workflow is deleted. Photos and results are kept.")) }
    }

    @ViewBuilder private var workflowActions: some View {
        if creating {
                    Button(t("读取步骤", "Read steps")) {
                        perform { draft = try await model.captureReusableWorkflow(name: name, redetectSelections: redetect) }
                    }.toolPrimaryAction(when: draft == nil).disabled(locked || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help(locked ? lockedHelp : name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? t("请输入工作流名称", "Enter a workflow name") : t("读取已应用的调整", "Read applied edits") + (draft == nil ? t("（Return）", " (Return)") : ""))
            if let draft {
                        Button(t("保存工作流", "Save workflow")) {
                            perform {
                                workflows = try await repository.save(draft)
                                selection = draft.id
                                self.draft = nil
                                creating = false
                            }
                        }.toolPrimaryAction().disabled(locked)
                            .help(locked ? lockedHelp : t("保存工作流（Return）", "Save workflow (Return)"))
            }
        } else if let workflow = selected {
                Button(t("检查目标", "Check targets")) {
                    perform {
                        let targets = folders
                        let language = model.language
                        let photoUnit = t("张照片", "photos")
                        let result = await Task.detached {
                            targets.map { folder -> (String, Bool) in
                                do {
                                    let plan = try WorkflowInputPlan.inspect(folder: folder, workflow: workflow)
                                    return ("✓ \(plan.title): \(plan.lights.count) \(photoUnit)", true)
                                } catch { return ("✕ \(folder.lastPathComponent): \(language.localizedMessage(error.localizedDescription))", false) }
                            }
                        }.value
                        checks = result.map(\.0)
                        ready = !result.isEmpty && result.contains { $0.1 }
                    }
                }.toolPrimaryAction(when: !ready).disabled(locked || folders.isEmpty)
                    .help(locked ? lockedHelp : folders.isEmpty ? t("请先选择目标文件夹", "Choose target folders first") : t("检查目标是否可处理", "Check whether targets can be processed") + (!ready ? t("（Return）", " (Return)") : ""))
                Button(t("批量运行", "Run workflow")) {
                    guard let output else { return }
                    error = nil
                    model.startReusableWorkflowBatch(batch, workflow: workflow, folders: folders, output: output)
                }.toolPrimaryAction(when: ready).disabled(locked || !ready || output == nil)
                    .help(locked ? lockedHelp : !ready ? t("请先检查目标文件夹", "Check target folders first") : output == nil ? t("请选择输出位置", "Choose an output location") : t("批量运行（Return）", "Run workflow (Return)"))
                if batch.isRunning { Button(t("取消运行", "Cancel run")) { model.cancelCurrentTask() } }

        }
    }

    private var captureSection: some View {
        InspectorSection(id: "workflow.capture", title: t("保存当前步骤", "Save current steps"), chinese: chinese) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField(t("工作流名称", "Workflow name"), text: $name)
                        .accessibilityIdentifier("workflow.name")

                }
                Toggle(t("重新检测航迹和云雾", "Redetect trails and clouds"), isOn: $redetect)
                    .font(.callout)
                if let draft {
                    stepSummary(draft)

                }
            }.padding(6)
        }
        .disabled(locked).help(locked ? lockedHelp : "")
        .onChange(of: name) { _, _ in draft = nil }
        .onChange(of: redetect) { _, _ in draft = nil }
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(creating ? t("取消新建", "Cancel new workflow") : t("新建工作流", "New workflow")) { creating.toggle() }
                    .disabled(locked).accessibilityIdentifier("workflow.new").help(locked ? lockedHelp : t("从已应用调整创建工作流", "Create a workflow from applied edits"))
                Spacer()
                Button(t("导入工作流…", "Import workflow…")) { importWorkflow() }.disabled(locked).help(locked ? lockedHelp : t("导入已保存的工作流文件", "Import a saved workflow file"))
                Button(t("导出工作流…", "Export workflow…")) { exportWorkflow() }.disabled(locked || selected == nil || creating)
                    .help(locked ? lockedHelp : creating ? t("请先完成或取消新建", "Finish or cancel the new workflow first") : selected == nil ? t("请选择工作流", "Select a workflow") : t("导出所选工作流", "Export selected workflow"))
                Button(t("删除", "Delete"), role: .destructive) { confirmDelete = true }.disabled(locked || selected == nil || creating)
                    .help(locked ? lockedHelp : creating ? t("请先完成或取消新建", "Finish or cancel the new workflow first") : selected == nil ? t("请选择工作流", "Select a workflow") : t("删除所选工作流，保留原片和结果", "Delete selected workflow, retaining originals and results"))
            }
            if workflows.isEmpty {
                if !creating {
                    ContentUnavailableView(t("暂无工作流", "No saved workflows"), systemImage: "point.3.connected.trianglepath.dotted")
                        .frame(maxWidth: .infinity)
                }
            } else if !creating {
                Picker(t("已保存", "Saved"), selection: $selection) {
                    ForEach(workflows) { workflow in Text(workflow.name).tag(Optional(workflow.id)) }
                }.disabled(locked).accessibilityIdentifier("workflow.selection").help(locked ? lockedHelp : t("选择已保存的工作流", "Select a saved workflow"))
            }
        }
    }

    private func stepSummary(_ workflow: ReusableWorkflow) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if workflow.steps.first?.isFITSReviewCopy == true {
                Label(t("逐张 FITS 后期 · 只处理 FITS 文件", "Per-image finishing · FITS files only"), systemImage: "photo")
            } else {
                Label(workflow.combinesFrames ? t("整组堆栈 + 后期 · 每个文件夹生成一张结果", "Stack + finish · One result per folder") : t("逐张后期 · 每张照片生成独立结果", "Per-image finishing · One result per photo"),
                      systemImage: workflow.combinesFrames ? "photo.stack" : "photo")
            }
            ForEach(Array(workflow.steps.enumerated()), id: \.offset) { index, step in
                DisclosureGroup("\(index + 1). \(step.title(chinese: chinese))") {
                    if let decode = step.fitsReviewDecode {
                        Group {
                            LabeledContent(t("去马赛克", "Demosaic"), value: decode.debayer == "on" ? decode.demosaic : t("关闭", "Off"))
                            LabeledContent(t("红绿蓝增益", "RGB gains"), value: decode.gains)
                            LabeledContent(t("边缘", "Edges"), value: step.parameters["trimCoverage"] == "full"
                                ? t("按新图裁去覆盖不足的区域", "Trim incomplete coverage on each target") : t("保留", "Keep"))
                        }.font(.caption)
                    } else {
                        parameterRows(step)
                    }
                }
            }
            Label(t("全分辨率 TIFF", "Full-resolution TIFF"), systemImage: "square.and.arrow.up")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(workflow.notices, id: \.self) {
                Text(localizedWorkflowMessage($0)).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(10).background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func parameterRows(_ step: WorkflowStep) -> some View {
        ForEach((step.deepSkyValues ?? step.parameters).keys.sorted(), id: \.self) { key in
            HStack(alignment: .top) {
                let field = model.deepSkySchema?.fields.first { $0.key == key }
                Text(field.map { chinese ? $0.chineseLabel : $0.label }
                     ?? model.language.parameterTitle(key, kind: step.kind)).foregroundStyle(.secondary)
                Spacer()
                let value = (step.deepSkyValues ?? step.parameters)[key] ?? ""
                if field?.type == "bool" || ["true", "false"].contains(value) {
                    Text(["on", "true"].contains(value) ? t("开启", "On") : t("关闭", "Off"))
                } else if let field, field.type == "choice" {
                    Text(model.language.deepSkyChoiceTitle(value, field: field))
                } else {
                    Text(model.language.parameterOption(value, key: key, kind: step.kind)).textSelection(.enabled)
                }
            }.font(.caption)
        }
    }

    private func targetSection(_ workflow: ReusableWorkflow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("处理目标", "Targets")).font(.headline)
            HStack {
                Button(t("选择目标文件夹…", "Choose target folders…")) { chooseFolders() }.disabled(locked)
                    .help(locked ? lockedHelp : t("每个文件夹一个目标。读取 lights 子目录（若存在），否则读取文件夹顶层。校准帧放在 darks / biases / flats 子目录。", "One folder per target. Reads lights if present, otherwise the folder's top level. Place calibration frames in darks / biases / flats."))
                if !folders.isEmpty {
                    Text(t("\(folders.count) 个", "\(folders.count) selected")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(t("选择输出位置…", "Choose output location…")) { chooseOutput() }.disabled(locked).help(locked ? lockedHelp : t("选择输出位置", "Choose output location"))
            }
            ForEach(folders, id: \.self) { Text($0.path).font(.caption).textSelection(.enabled) }
            if let output { Text(t("输出：", "Output: ") + output.path).font(.caption).textSelection(.enabled) }
            ForEach(Array(checks.enumerated()), id: \.offset) { _, text in Text(text).font(.caption) }
            if ready { Text(t("无法处理的目标会记为失败，其余继续。每次运行新建目录，不覆盖已有结果。", "Invalid targets are reported as failures; other targets continue. Each run creates a new directory.")).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var runSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("运行结果", "Run results")).font(.headline)
                Spacer()
                if let directory = batch.outputDirectory {
                    Button(t("打开结果目录", "Open results")) {
                        #if os(macOS)
                        NSWorkspace.shared.open(directory)
                        #endif
                    }
                }
            }
            let succeeded = batch.items.filter { $0.status == .succeeded }.count
            let failed = batch.items.filter { $0.status == .failed }.count
            Text(t("共 \(batch.items.count) 项 · 已完成 \(succeeded) · 失败 \(failed)", "\(batch.items.count) jobs · \(succeeded) completed · \(failed) failed"))
                .font(.caption).foregroundStyle(.secondary)
            if batch.reusedCount > 0 {
                Text(t("已核验并跳过 \(batch.reusedCount) 项", "\(batch.reusedCount) verified and skipped")).font(.caption)
            }
            ForEach(batch.items) { item in
                HStack(alignment: .top) {
                    Image(systemName: item.status == .succeeded ? "checkmark.circle.fill" : item.status == .failed ? "exclamationmark.triangle" : "circle")
                        .foregroundStyle(item.status == .failed ? PhotonStackTheme.error : Color.secondary)
                    VStack(alignment: .leading) {
                        Text(item.title)
                        Text("\(model.language.processingStatusName(item.status)) · \(localizedWorkflowMessage(item.message))")
                            .font(.caption).foregroundStyle(.secondary)
                        if item.status == .running {
                            Text(t("步骤 \(min(item.completedSteps + 1, batch.stepCount)) / \(batch.stepCount)", "Step \(min(item.completedSteps + 1, batch.stepCount)) / \(batch.stepCount)"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if item.status == .running { ProgressView().controlSize(.small) }
                    if let result = item.output {
                        Button(t("显示成片", "Reveal result")) {
                            #if os(macOS)
                            NSWorkspace.shared.activateFileViewerSelecting([result])
                            #endif
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        do {
            workflows = try await repository.load()
            selection = selection ?? workflows.first?.id
        } catch { self.error = error.localizedDescription }
    }

    private func localizedWorkflowMessage(_ message: String) -> String {
        model.language.localizedMessage(message)
    }
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await action() } catch { self.error = error.localizedDescription }
        }
    }
    private func chooseRun() {
        #if os(macOS)
        let panel = NativeFilePanels.makeImportFolderPanel(message: t("选择含 session.json 和 workflow.json 的上次运行目录。", "Choose a previous run containing session.json and workflow.json."))
        guard panel.runModal() == .OK, let root = panel.url else { return }
        perform {
            let identity = try await model.workflowEngineIdentity()
            resume = try await WorkflowJournal.open(root, engine: identity)
        }
        #endif
    }
    private func chooseFolders() {
        #if os(macOS)
        if let urls = NativeFilePanels.workflowTargetFolders(message: t("选择一组或多组新目标照片所在的文件夹", "Select folders containing new target photos")) {
            folders = urls; ready = false; checks = []
        }
        #endif
    }
    private func chooseOutput() {
        #if os(macOS)
        if let url = NativeFilePanels.openBatchOutputDirectory(message: t("选择输出位置，每次运行将新建子目录", "Choose a location for a new run directory")) { output = url }
        #endif
    }
    private func importWorkflow() {
        #if os(macOS)
        guard let url = NativeFilePanels.openCurvePresetLibraryURL(message: t("导入工作流 JSON", "Import workflow JSON")) else { return }
        perform {
            let workflow = try await repository.importWorkflow(from: url)
            workflows = try await repository.load()
            selection = workflow.id
        }
        #endif
    }
    private func exportWorkflow() {
        #if os(macOS)
        guard let selected, let url = NativeFilePanels.exportWorkflowURL(message: t("导出可复用工作流（不含原片路径）", "Export a portable workflow without source paths")) else { return }
        perform {
            try await model.exportReusableWorkflow(selected, to: url, repository: repository)
        }
        #endif
    }
}

extension PhotonStackWorkspaceModel {
    func exportReusableWorkflow(_ workflow: ReusableWorkflow, to url: URL, repository: WorkflowRepository) async throws {
        try validateExportDestination(url, includesSidecar: false)
        try await repository.exportWorkflow(workflow, to: url)
    }
}

extension WorkflowStep {
    func title(chinese: Bool) -> String {
        if let mode = fitsPreviewMode { return (chinese ? "16 位显示副本 · " : "16-bit display copy · ") + mode.title(chinese: chinese) }
        if let values = deepSkyValues {
            let stack = chinese ? "筛片 → 校准 → 配准 → 堆栈" : "Analyze → calibrate → register → stack"
            return values["develop.enabled"] == "off" ? stack : stack + (chinese ? " → 深空后期" : " → develop")
        }
        return (chinese ? AppLanguage.simplifiedChinese : .english).processingOperationName(kind)
    }
}
