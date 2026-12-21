import PhotonStackAppCore
import AppKit
import SwiftUI

struct WorkspaceToolbar: ToolbarContent {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let finishingRequested: Bool
    let focusMode: Bool
    let showStepTitles: Bool
    @State private var showSERImport = false
    @State private var showXisfExchange = false
    @State private var mosaicProducts = (preview: false, result: false)
    let onNewProject: () -> Void
    let onImportFiles: () -> Void
    let onImportFolder: () -> Void
    let onOpenProject: () -> Void
    let onSaveProject: () -> Void
    let onExport: () -> Void
    let onOpenWorkflows: () -> Void
    let onOpenCalibrationLibrary: () -> Void
    let onSelectWorkflow: (Bool) -> Void
    let onSelectJourney: (WorkspaceJourneyStep) -> Void
    let onMosaicImport: () -> Void
    let onMosaicInspect: () -> Void
    let onMosaicFinish: () -> Void
    let onMosaicExport: () -> Void

    private var chinese: Bool { model.language == .simplifiedChinese }
    // The title bar needs room for both a truncated project name and a
    // descriptive primary action in the minimum-width English window.
    private var compactMenus: Bool { !showStepTitles && !chinese && !model.project.assets.isEmpty }
    private var journey: WorkspaceJourneyPresentation {
        WorkspaceJourneyPresentation(model: model, finishingRequested: finishingRequested)
    }
    private var mosaic: MosaicJourneyPresentation {
        MosaicJourneyPresentation(model: model, finishingRequested: finishingRequested, products: mosaicProducts)
    }
    private var mosaicInputs: MosaicJourneyInputs? {
        guard model.usesMosaicWorkflow else { return nil }
        return MosaicJourneyInputs(projectID: model.project.id, panels: model.mosaicAssets,
            settings: model.mosaicStitchParameters, previewWidth: model.parameters.mosaicPreviewWidth,
            reportURL: model.mosaicQualityReportSourceURL, resultID: model.latestMosaicOperation?.id)
    }

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.requestBlankWorkspace() } label: {
                Label(chinese ? "新建空白工作区" : "New Blank Workspace", systemImage: "doc.badge.plus")
            }
            .labelStyle(.iconOnly)
            .keyboardShortcut("n", modifiers: [.command])
            .accessibilityIdentifier("workspace.newBlank")
            .help(taskHelp(chinese ? "新建空白工作区 (⌘N)" : "New Blank Workspace (⌘N)"))
            .disabled(model.hasActiveProcessing)
            projectMenu
                .task(id: model.usesMosaicWorkflow) {
                    if !model.usesMosaicWorkflow { await model.loadDeepSkySchema() }
                }
                // Preserve the existing input-triggered signature check. Progress
                // and ordinary body evaluations never read mosaic product files.
                .onChange(of: mosaicInputs, initial: true) { _, value in
                    guard let value else { return }
                    mosaicProducts = model.mosaicJourneyProducts(for: value.panels)
                }
            importMenu
        }
        if !model.project.assets.isEmpty && !focusMode {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    workflowMenu
                    if model.usesMosaicWorkflow {
                        JourneyStepStrip(current: mosaic.step, chinese: chinese, showTitles: showStepTitles, identifier: "journey.mosaic-step",
                            title: { $0.title(chinese: chinese) }, completed: mosaic.completed,
                            unavailable: mosaic.unavailable, help: mosaic.help, onSelect: selectMosaicStep)
                    } else {
                        JourneyStepStrip(current: journey.state.step, chinese: chinese, showTitles: showStepTitles, identifier: "journey.step",
                            title: { $0.title(chinese: chinese) }, completed: journey.state.completed,
                            unavailable: journey.unavailable, help: journey.help, onSelect: onSelectJourney)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if !model.project.assets.isEmpty {
                primaryAction
            }
        }
    }

    @MainActor
    private func openRevision() async {
        guard let directory = NativeFilePanels.openProjectDirectory(message: model.localized(.openProjectMessage)) else { return }
        do {
            let entries = try await ProjectRepository().history(in: directory)
            let alert = NSAlert()
            alert.messageText = chinese ? "打开历史版本副本" : "Open a revision as a copy"
            guard !entries.isEmpty else {
                alert.informativeText = chinese ? "这个项目没有保存的版本。" : "This project has no saved revisions."
                alert.runModal()
                return
            }
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 336, height: 26))
            for entry in entries {
                let mode = entry.automatic ? (chinese ? "自动" : "Auto") : (chinese ? "手动" : "Manual")
                let date = entry.date.formatted(date: .abbreviated, time: .standard)
                picker.addItem(withTitle: "#\(entry.id)  \(date)  \(mode)")
            }
            alert.accessoryView = picker
            alert.addButton(withTitle: chinese ? "打开副本" : "Open Copy")
            alert.addButton(withTitle: chinese ? "取消" : "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn, entries.indices.contains(picker.indexOfSelectedItem) else { return }
            model.openRevisionCopy(from: directory, revision: entries[picker.indexOfSelectedItem].id)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private var projectMenu: some View {
        Menu {
            Button(action: onNewProject) {
                Label(model.localized(.newProject), systemImage: "doc.badge.plus")
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .accessibilityIdentifier("workspace.newProject")
            .disabled(model.hasActiveProcessing)
            .help(taskHelp(model.localized(.newProject) + " (⇧⌘N)"))

            Button(action: onOpenProject) {
                Label(model.localized(.openAction), systemImage: "folder")
            }
            .keyboardShortcut("o", modifiers: [.command])
            .disabled(model.hasActiveProcessing)
            .help(taskHelp(model.localized(.openAction) + " (⌘O)"))

            if !model.recentProjects.isEmpty {
                Menu(chinese ? "最近项目" : "Recent projects") {
                    ForEach(model.recentProjects) { recent in
                        Button(recent.name) { model.openRecentProject(recent) }
                            .help(taskHelp(recent.directory.path))
                            .disabled(model.hasActiveProcessing)
                    }
                }
            }

            Button(action: onSaveProject) {
                Label(model.localized(.saveAction), systemImage: "square.and.arrow.down")
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(model.hasActiveProcessing)
            .help(taskHelp(model.localized(.saveAction) + " (⌘S)"))

            Button(chinese ? "另存为项目包…" : "Save Project As…") {
                if let url = NativeFilePanels.saveProjectDirectory(message: model.localized(.saveProjectMessage)) {
                    model.startSaveProject(to: url)
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(model.hasActiveProcessing)
            .accessibilityIdentifier("workspace.savePackage")

            Button(chinese ? "打开历史版本副本…" : "Open Revision as Copy…") {
                Task { await openRevision() }
            }
            .disabled(model.hasUnsavedChanges || model.hasActiveProcessing)
            .accessibilityIdentifier("workspace.openRevision")

            Button(action: onExport) {
                Label(chinese ? "导出…" : "Export…", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("finish.tab.export")
            .disabled(model.hasActiveProcessing || !model.canRequestImageExport)
            .help(model.canRequestImageExport
                  ? (chinese ? "设置格式与导出选项" : "Choose format and export options")
                  : model.hasActiveProcessing ? (chinese ? "任务进行中" : "A task is running")
                  : (chinese ? "请先应用当前调整，并确认图像与编辑历史可用" : "Apply current adjustments and check the image and edit history"))

            Divider()
            Button(action: onOpenWorkflows) {
                Label(model.localized(.workflowsAction), systemImage: "point.3.connected.trianglepath.dotted")
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
            .accessibilityIdentifier("workspace.workflows")
            .help(model.localized(.workflowsHelp) + " (⌥⌘W)")

            Button(action: onOpenCalibrationLibrary) {
                Label(chinese ? "校准库" : "Calibration", systemImage: "externaldrive")
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .accessibilityIdentifier("workspace.calibration")
            .disabled(model.hasActiveProcessing)
            .help(taskHelp((chinese ? "打开校准库" : "Open calibration library") + " (⌥⌘C)"))

            Divider()
            imageToolsMenu
            if let directory = model.currentProjectDirectory {
                Divider()
                Button(role: .destructive) {
                    model.pendingProjectDeletion = RecentProject(name: model.project.name, directory: directory)
                } label: {
                    Label(chinese ? "删除当前项目…" : "Delete Current Project…", systemImage: "trash")
                }
                .disabled(model.hasActiveProcessing)
                .accessibilityIdentifier("workspace.deleteProject")
            }
        } label: {
            if compactMenus { Text(model.localized(.projectMenu)) }
            else { Label(model.localized(.projectMenu), systemImage: "folder") }
        }
        .labelStyle(.titleAndIcon)
        .frame(minWidth: compactMenus ? 64 : 84)
        .fixedSize(horizontal: true, vertical: false)
        .help(model.localized(.projectMenu))
        .accessibilityIdentifier("workspace.projectMenu")
    }

    private var imageToolsMenu: some View {
        Menu(chinese ? "图像工具" : "Image tools") {
            Button { model.startInspectSelectedAsset() } label: {
                Label(model.localized(.inspectAction), systemImage: "info.circle")
            }
            .disabled(!canInspectAsset)
            .help(inspectHelp(model.localized(.inspectAction)))

            if model.latestDeepSkyResultURL == nil {
                Button { model.startBuildPreview() } label: {
                    Label(model.localized(.sourcePreviewAction), systemImage: "photo")
                }
                .accessibilityLabel("\(model.localized(.sourcePreviewAction)): \(model.selectedAsset?.displayName ?? model.localized(.sourcePreviewAction))")
                .disabled(!canInspectAsset)
                .help(inspectHelp(model.localized(.sourcePreviewAction)))
            }

            Divider()
            Button { model.startAutoStretchPreview() } label: {
                Label(model.localized(.autoStretchAction), systemImage: "sun.max")
            }
            .accessibilityIdentifier("adjustments.auto-stretch")
            .disabled(!model.canProcessCurrentInput || model.isProcessing || model.editGraphNeedsReplay)
            .help(model.isProcessing ? (chinese ? "任务进行中" : "A task is running.")
                : model.editGraphNeedsReplay ? model.localized(.editGraphNeedsReplay)
                : !model.canProcessCurrentInput ? (chinese ? "请先选择可读取的图像。" : "Select an available image first.")
                : model.localized(.autoStretchHelp))
        }
    }

    private var canInspectAsset: Bool {
        model.selectedAsset != nil && !model.selectedAssetIsMissing && !model.isProcessing
    }

    private func inspectHelp(_ available: String) -> String {
        if model.isProcessing { return chinese ? "任务进行中" : "A task is running." }
        if model.selectedAsset == nil { return chinese ? "请先选择素材。" : "Select an asset first." }
        if model.selectedAssetIsMissing { return chinese ? "请先重新链接缺失的素材。" : "Relink the missing asset first." }
        return available
    }

    private var importMenu: some View {
        Menu {
            Button(action: onImportFiles) {
                Label(model.localized(.importFilesAction), systemImage: "photo.on.rectangle.angled")
            }
            .keyboardShortcut("i", modifiers: [.command])
            .help(model.localized(.importFilesAction) + " (⌘I)")

            Button(action: onImportFolder) {
                Label(model.localized(.importFolderAction), systemImage: "folder.badge.plus")
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .help(model.localized(.importFolderAction) + " (⇧⌘I)")

            Button(chinese ? "导入 SER 视频…" : "Import SER video…") { showSERImport = true }
                .accessibilityIdentifier("workspace.import-ser")
            Button(chinese ? "XISF 文件交换…" : "XISF exchange…") { showXisfExchange = true }
                .accessibilityIdentifier("workspace.xisf")
        } label: {
            if compactMenus { Text(model.localized(.importAction)) }
            else { Label(model.localized(.importAction), systemImage: "plus") }
        }
        .labelStyle(.titleAndIcon)
        // Leave native CJK popup labels room for title, symbol and disclosure.
        .frame(minWidth: compactMenus ? 64 : 84)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(model.hasActiveProcessing)
        .help(taskHelp(model.localized(.importAction) + " (⌘I / ⇧⌘I)"))
        .accessibilityIdentifier("workspace.import")
        .sheet(isPresented: $showSERImport) { SerImportView(model: model) }
        .sheet(isPresented: $showXisfExchange) { XisfExchangeView(model: model) }
    }

    private var workflowMenu: some View {
        Menu {
            Picker(chinese ? "工作流" : "Workflow", selection: Binding(
                get: { model.usesMosaicWorkflow }, set: { onSelectWorkflow($0) }
            )) {
                Text(chinese ? "一键成片" : "Stack & finish").tag(false)
                Text(chinese ? "天区拼接" : "Sky mosaic").tag(true)
            }
            .pickerStyle(.inline)

            if !model.usesMosaicWorkflow {
                if journey.state.lightCount >= 3, !journey.state.resultCurrent, !finishingRequested {
                    Divider()
                    Button(chinese ? "立即分析并堆栈" : "Analyze and stack now") { model.startDeepSkyWorkflow(analyzeOnly: false) }
                        .accessibilityIdentifier("journey.stack-and-finish")
                        .help(chinese ? "按当前设置完成分析与堆栈。" : "Analyze and stack with the current settings.")
                }
                if journey.state.step != .finish, model.canProcessCurrentInput {
                    Button(chinese ? "直接后期" : "Edit current image") { onSelectJourney(.finish) }
                        .help(chinese ? "跳过筛片与堆栈，调整当前图像；适合已堆好的成片。" : "Skip stacking and edit the current image, for existing masters or single photos.")
                        .accessibilityIdentifier("journey.edit-current")
                }
                if journey.excludedCount > 0 {
                    Button(chinese ? "查看排除的 \(journey.excludedCount) 张" : "View \(journey.excludedCount) excluded") {
                        NotificationCenter.default.post(name: .photonStackOpenDeepSky, object: DeepSkyReviewFilter.excluded)
                    }
                    .accessibilityIdentifier("journey.review-excluded")
                    .help(chinese ? "打开筛片，查看完整排除依据。" : "Open review to inspect all exclusion evidence.")
                }
            }
        } label: {
            if compactMenus { Text(model.usesMosaicWorkflow ? "Mosaic" : "Stack") }
            else { Text(model.usesMosaicWorkflow ? (chinese ? "天区拼接" : "Sky mosaic") : (chinese ? "一键成片" : "Stack & finish")) }
        }
        .frame(minWidth: compactMenus ? 66 : 84)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(model.hasActiveProcessing)
        .help(taskHelp(chinese ? "切换工作流或选择当前阶段操作。" : "Switch workflow or choose an action for the current stage."))
        .accessibilityIdentifier("journey.workflow")
    }

    @ViewBuilder
    private var primaryAction: some View {
        if model.hasActiveProcessing {
            if model.workerControls.available {
                let paused = model.workerControls.pauseRequested
                Button {
                    model.workerControls.togglePause()
                } label: {
                    Label(paused ? (chinese ? "继续" : "Resume") : (chinese ? "暂停" : "Pause"),
                          systemImage: paused ? "play.fill" : "pause.fill")
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("workspace.worker.pause")
                .help(paused ? (chinese ? "继续处理" : "Resume processing")
                      : (chinese ? "在下一个进度检查点暂停" : "Pause at the next progress checkpoint"))
            }
            Button(chinese ? "取消" : "Cancel") { model.cancelCurrentTask() }
                .disabled(!model.canCancel)
                .help(model.canCancel
                    ? (chinese ? "取消当前任务。" : "Cancel the current task.")
                    : (chinese ? "当前阶段无法取消，请等待任务完成。" : "This stage cannot be cancelled; wait for the task to finish."))
        } else if let missing = model.missingOriginal(for: model.currentInputURL) {
            WorkspacePrimaryToolbarButton(title: chinese ? "重新链接原片…" : "Relink original…",
                enabled: model.canModifyProcessingConfiguration,
                help: missing.originalURL.path, identifier: "journey.relink") {
                presentRelinkPanel(for: missing, model: model)
            }
        } else if model.usesMosaicWorkflow {
            WorkspacePrimaryToolbarButton(title: mosaic.primaryTitle,
                enabled: !mosaic.unavailable(mosaic.step), help: mosaic.primaryHelp,
                identifier: mosaic.primaryIdentifier, action: { selectMosaicStep(mosaic.step) })
        } else {
            WorkspacePrimaryToolbarButton(title: journey.primaryTitle,
                enabled: !journey.unavailable(journey.state.next), help: journey.primaryHelp,
                identifier: "journey.next", action: { onSelectJourney(journey.state.next) })
        }
    }

    private func selectMosaicStep(_ step: MosaicJourneyStep) {
        mosaic.select(step, onImport: onMosaicImport, onInspect: onMosaicInspect,
            onFinish: onMosaicFinish, onExport: onMosaicExport)
    }

    private func taskHelp(_ available: String) -> String {
        model.hasActiveProcessing ? (chinese ? "任务进行中" : "A task is running.") : available
    }
}

/// Keep the primary action inside a SwiftUI group. Extracting an NSButton
/// directly as an NSToolbarItem can replace its target/action during updates.
private struct WorkspacePrimaryToolbarButton: View {
    let title: String
    let enabled: Bool
    let help: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                Text(title)
                    .fontWeight(.medium)
                    .padding(.horizontal, 11)
                    .frame(height: 25)
                    .foregroundStyle(.white)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.control))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(!enabled)
            .help(help)
            .accessibilityIdentifier(identifier)
        }
    }
}
