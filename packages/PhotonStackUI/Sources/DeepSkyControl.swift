import AppKit
import PhotonStackAppCore
import SwiftUI
import UniformTypeIdentifiers

struct DeepSkyControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    var context = "inspector"
    private var chinese: Bool { model.language == .simplifiedChinese }
    var body: some View {
        Button {
            NotificationCenter.default.post(name: .photonStackOpenDeepSky, object: nil)
        } label: {
            Label(chinese ? "深空筛片与堆栈" : "Deep Sky Assessment & Stack", systemImage: "line.3.horizontal.decrease.circle")
        }
        .accessibilityIdentifier("deep-sky.open.\(context)")

    }
}

struct DeepSkyRecipeSheet: View {
    @AppStorage(DeepSkyLightLimit.key) private var configuredLimit = DeepSkyLightLimit.defaultValue
    private var lightLimit: Int { DeepSkyLightLimit.normalized(configuredLimit) }
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var presented: Bool
    @Binding var reviewFilter: DeepSkyReviewFilter?
    var onImport: () -> Void
    @State private var expandedSettings: Set<String> = ["selection", "stack"]
    @State private var tab = 1
    @State private var reviewQuery = ""
    @State private var openingScope: DeepSkyReviewOpeningScope
    @State private var checkingSchema = true
    @State private var protectionPresented = false
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var report: DeepSkyReport? { model.project.deepSkySettings?.lastReport }
    init(model: PhotonStackWorkspaceModel, presented: Binding<Bool>, reviewFilter: Binding<DeepSkyReviewFilter?>,
         onImport: @escaping () -> Void) {
        self.model = model
        _presented = presented
        _reviewFilter = reviewFilter
        self.onImport = onImport
        _openingScope = State(initialValue: DeepSkyReviewOpeningScope(settings: model.displayedDeepSkySettings))
    }

    private func selectTab(_ destination: Int) {
        guard destination != tab else { return }
        // Clear native control/field focus while the old page is still enabled.
        // Disabling a focused native control during a SwiftUI environment update
        // can recursively ask FocusBridge for another key view.
        if let keyWindow = NSApp?.keyWindow {
            let window = keyWindow.attachedSheet ?? keyWindow
            window.makeFirstResponder(nil)
        }
        tab = destination
    }

    private var processingPresentation: DeepSkyProcessingPresentation {
        DeepSkyProcessingPresentation(job: model.jobs.last(where: { $0.status == .running }),
            message: model.progressMessage, fraction: model.progressFraction, chinese: chinese)
    }
    var body: some View {
        let lightCount = model.lightAssets.count
        let settings = model.project.deepSkySettings ?? DeepSkySettings()
        let reportIsCurrent = model.journeyAnalysisIsCurrent
        let resultIsCurrent = model.journeyResultIsCurrent
        let canReview = reportIsCurrent || report.map {
            !$0.success && $0.errorCode == "SelectionNeedsReview" && $0.frames.contains(where: \.usable) &&
                model.deepSkyRecipeMatch(for: $0).analysis
        } == true
        let plannedCount = canReview ? DeepSkyReview.keptCount(report?.frames ?? [], settings: settings) : lightCount
        let minimumKept = DeepSkyReview.minimumKept(settings: settings, count: lightCount)
        let tooFew = plannedCount < minimumKept
        ToolSheetShell(id: "deep-sky", title: chinese ? "深空筛片与堆栈" : "Deep Sky Assessment & Stack",
                       size: .review, chinese: chinese, onClose: { presented = false }) {
            HStack(spacing: 12) {
                Picker(chinese ? "工作区" : "Workspace", selection: Binding(get: { tab }, set: { selectTab($0) })) {
                    Text(chinese ? "审片" : "Review").tag(1)
                    Text(chinese ? "参数" : "Settings").tag(0)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 280)
                    .help(chinese ? "排除只跳过本次堆栈，原片保留" : "Exclusion skips this stack; original files are retained")
                Spacer(minLength: 8)
                if let schema = model.deepSkySchema {
                    if schema.fields.contains(where: { $0.key == "develop.enabled" }) {
                        Toggle(chinese ? "堆栈后显影" : "Develop after stacking", isOn: Binding(
                            get: { settings.effectiveValue("develop.enabled", schema: schema) == "on" },
                            set: { model.setDeepSkyValue($0 ? "on" : "off", for: "develop.enabled") }
                        ))
                        .toggleStyle(.switch).controlSize(.small).fixedSize()
                        .disabled(model.hasActiveProcessing)
                        .accessibilityIdentifier("deep-sky.develop-enabled")
                        .help(chinese ? "关闭时仅裁边并生成原色预览，保留完整线性母片。" :
                              "Off keeps the full linear master and renders a cropped preview without adjustments.")
                    }
                    SkyProfileControl(model: model, schema: schema)
                }
                StackModeControl(model: model)
                DeepSkyPreflightView(model: model).disabled(lightCount > lightLimit)
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
            if resultIsCurrent && !model.isProcessing, let report {
                DeepSkyResultReviewView(report: report, chinese: chinese, viewImage: {
                    model.showLatestDeepSkyResult()
                    presented = false
                }, editFinishing: {
                    expandedSettings = ["background", "denoise", "develop"]
                    selectTab(0)
                }, reviewFrames: {
                    reviewQuery = ""
                    reviewFilter = report.frames.contains(where: DeepSkyReview.attention) ? .attention : .all
                    selectTab(1)
                })
                .accessibilityIdentifier("deep-sky.stack-complete")
            }
            ZStack {
                reviewContent(reportIsCurrent: reportIsCurrent, canReview: canReview, settings: settings)
                    .opacity(tab == 1 ? 1 : 0)
                    .allowsHitTesting(tab == 1)
                    .disabled(tab != 1)
                    .accessibilityHidden(tab != 1)
                if tab == 0 { settingsContent }
            }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
            if model.isProcessing && (report != nil || tab == 0) {
                DeepSkyProcessingView(presentation: processingPresentation, compact: true)
            }
            if lightCount > lightLimit && !model.isProcessing {
                HStack {
                    Label(DeepSkyLightLimit.message(count: lightCount, limit: lightLimit, chinese: chinese),
                          systemImage: "exclamationmark.triangle").foregroundStyle(PhotonStackTheme.warning)
                    if lightCount <= DeepSkyLightLimit.maximum {
                        SettingsLink { Text(chinese ? "打开设置" : "Open Settings") }
                    }
                }
            } else if let error = model.errorMessage {
                StatusBanner(kind: .error, message: model.localizedMessage(error), chinese: chinese)
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    recipeControls(plannedCount: plannedCount, minimumKept: minimumKept)
                    Spacer(minLength: 8)
                    previousResultControls(resultIsCurrent: resultIsCurrent)
                    runControls(reportIsCurrent: reportIsCurrent, resultIsCurrent: resultIsCurrent,
                                plannedCount: plannedCount, tooFew: tooFew)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    HStack {
                        recipeControls(plannedCount: plannedCount, minimumKept: minimumKept)
                        Spacer(minLength: 8)
                        previousResultControls(resultIsCurrent: resultIsCurrent)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        runControls(reportIsCurrent: reportIsCurrent, resultIsCurrent: resultIsCurrent,
                                    plannedCount: plannedCount, tooFew: tooFew)
                    }
                }
            }
            }
        }
            .task {
                await model.loadDeepSkySchema()
                if !Task.isCancelled { checkingSchema = false }
            }
            .sheet(isPresented: $protectionPresented) {
                if let report { BackgroundProtectionEditor(model: model, report: report) }
            }
    }

    @ViewBuilder private func recipeControls(plannedCount: Int, minimumKept: Int) -> some View {
        Menu {
            Button(chinese ? "导入参数…" : "Import settings…") { importRecipe() }
            Button(chinese ? "导出参数…" : "Export settings…") { exportRecipe() }
            Divider()
            Button(chinese ? "恢复默认处理参数" : "Reset processing settings") { model.resetDeepSkySettings() }
        } label: {
            Text(chinese ? "参数文件" : "Settings file")
                .foregroundStyle(colorScheme == .dark ? PhotonStackTheme.canvasTextPrimary : Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0.85))
        }
        .disabled(model.isProcessing)
        .help(model.isProcessing ? (chinese ? "任务进行中" : "A task is running") : (chinese ? "导入、导出或恢复处理参数" : "Import, export or reset processing settings"))
        .fixedSize()
        if plannedCount < minimumKept {
            Text(chinese ? "当前保留 \(plannedCount) 张，至少需要 \(minimumKept) 张。请增加保留的亮场。" : "\(plannedCount) kept; at least \(minimumKept) required. Add or restore light frames.")
                .font(.caption).foregroundStyle(PhotonStackTheme.warning)
        }
    }

    @ViewBuilder private func previousResultControls(resultIsCurrent: Bool) -> some View {
        if model.latestDeepSkyResultURL != nil && !resultIsCurrent {
            ResultComparisonControl(model: model, context: "deep-sky")
            Button(chinese ? "查看堆栈结果" : "View stack result") {
                model.showLatestDeepSkyResult()
                presented = false
            }
            .accessibilityIdentifier("deep-sky.show-result")
            .disabled(!model.canModifyProcessingConfiguration)
            .help(!model.canModifyProcessingConfiguration ? (chinese ? "工作区正忙，请等待当前任务完成" : "The workspace is busy; wait for the current task") : (chinese ? "查看已生成的成图" : "View the generated result"))
        }
    }

    @ViewBuilder private func runControls(reportIsCurrent: Bool, resultIsCurrent: Bool,
                                          plannedCount: Int, tooFew: Bool) -> some View {
        if model.isProcessing {
            Button(chinese ? "取消处理" : "Cancel") { model.cancelCurrentTask() }
        } else {
            if model.canRefinishDeepSkyMaster {
                Button(chinese ? "从母片更新结果" : "Reprocess master") { model.startRefinishDeepSkyMaster() }
                    .accessibilityIdentifier("deep-sky.refinish")
                    .help(chinese ? "复用线性母片，只更新裁边、背景、降噪和显影；素材和堆栈参数必须保持一致。" : "Reuse the linear master for crop, background, denoising and development. Inputs and stack settings must match.")
            }
            if reportIsCurrent {
                Button(chinese ? "重新分析" : "Analyze again") { analyze() }
                    .contextMenu {
                        Button(chinese ? "跳过缓存，重新分析" : "Analyze without cache") {
                            analyze(forceFresh: true)
                        }
                    }
                    .disabled(model.lightAssets.count < 3 || model.lightAssets.count > lightLimit || model.deepSkySchema == nil)
                    .help(model.lightAssets.count < 3 ? (chinese ? "请先导入至少三张亮场" : "Import at least three light frames") : model.deepSkySchema == nil ? (chinese ? "请等待处理参数读取完成" : "Wait for processing settings to load") : (chinese ? "重新分析当前素材" : "Analyze current inputs again"))
                if resultIsCurrent {
                    Button(chinese ? "下一步：后期调整" : "Next: finish image") {
                        model.showLatestDeepSkyResult()
                        presented = false
                        NotificationCenter.default.post(name: .photonStackOpenFinishing, object: nil)
                    }.toolPrimaryAction()
                        .accessibilityIdentifier("deep-sky.continue-finishing")
                } else {
                    Button(chinese ? "确认并堆栈 \(plannedCount) 张" : "Confirm & stack \(plannedCount) frames") {
                        selectTab(1); model.startDeepSkyWorkflow(analyzeOnly: false)
                    }
                    .toolPrimaryAction()
                    .accessibilityIdentifier("deep-sky.confirm-stack")
                    .contextMenu {
                        Button(chinese ? "跳过缓存，完整堆栈" : "Stack without analysis cache") {
                            selectTab(1); model.startDeepSkyWorkflow(analyzeOnly: false, forceFresh: true)
                        }
                    }
                    .disabled(model.deepSkySchema == nil || tooFew || model.lightAssets.count > lightLimit)
                    .help(model.deepSkySchema == nil ? (chinese ? "请等待处理参数读取完成" : "Wait for processing settings to load") : tooFew ? (chinese ? "保留帧数不足，请增加保留的亮场" : "Too few frames kept; keep more light frames") : (chinese ? "按当前标记运行（Return）；引擎会重新核验质量。" : "Run with current decisions (Return); the engine rechecks quality."))
                }
            } else {
                Button(chinese ? "开始分析照片" : "Analyze photos") { analyze() }
                    .toolPrimaryAction()
                    .disabled(model.lightAssets.count < 3 || model.lightAssets.count > lightLimit || model.deepSkySchema == nil)
                    .accessibilityIdentifier("deep-sky.analyze")
                    .help(model.lightAssets.count < 3 ? (chinese ? "请先导入至少三张亮场" : "Import at least three light frames") : model.deepSkySchema == nil ? (chinese ? "请等待处理参数读取完成" : "Wait for processing settings to load") : (chinese ? "开始分析照片（Return）" : "Analyze photos (Return)"))
            }
        }
    }

    private func analyze(forceFresh: Bool = false) {
        selectTab(1)
        reviewQuery = ""
        openingScope = DeepSkyReviewOpeningScope(settings: model.deepSkySettings)
        reviewFilter = nil
        model.startDeepSkyWorkflow(analyzeOnly: true, forceFresh: forceFresh)
    }

    private func selectedReviewFilter(report: DeepSkyReport, current: Bool) -> Binding<DeepSkyReviewFilter> {
        let filter = openingScope.filter(report: report, isCurrent: current, requested: reviewFilter)
        return Binding(get: { filter }, set: { reviewFilter = $0 })
    }

    private var settingsContent: some View {
        DeepSkySettingsView(model: model, expandedGroups: $expandedSettings,
                            onEditProtection: { protectionPresented = true })
    }

    @ViewBuilder private func reviewContent(reportIsCurrent: Bool, canReview: Bool, settings: DeepSkySettings) -> some View {
        VStack(alignment: .leading, spacing: 10) {
                if report != nil && model.deepSkySchema == nil && checkingSchema {
                    ProgressView().accessibilityLabel(chinese ? "读取筛片设置" : "Loading selection settings")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let report {
                    if report.frames.contains(where: { $0.starsMeasured && $0.fwhmEstimator != "native-gaussian-v1" }) {
                        Label(chinese ? "星点测量已升级；重新分析可更新星宽、模糊程度和参考帧建议。" : "Star measurements have improved. Analyze again to update widths, blur checks and reference-frame recommendations.", systemImage: "viewfinder")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !reportIsCurrent {
                        let status: String = if canReview {
                            chinese ? "保留帧数未达最低要求。可调整标记后重新分析。" : "Too few frames were kept. Adjust the decisions and analyze again."
                        } else if !report.success {
                            chinese ? "上次处理未完成。下方保留了当时的报告，请修正问题后重新分析。" : "The previous run did not finish. Review its report, correct the problem and analyze again."
                        } else {
                            chinese ? "素材或分析参数已变化。下方显示上次筛片记录，重新分析后可修改标记。" : "Inputs or analysis settings changed. This is the previous selection. Analyze again to edit decisions."
                        }
                        Label(status, systemImage: "arrow.clockwise.circle")
                            .font(.caption).foregroundStyle(PhotonStackTheme.warning)
                    } else if report.success, !report.analysisOnly,
                              !model.deepSkyRecipeMatch(for: report).result {
                        Label(model.canRefinishDeepSkyMaster
                            ? (chinese ? "修整参数已变化；筛片仍有效。点击“从母片重新显影”生成新成片，当前显示仍是上次结果。" : "Finishing settings changed; frame review is still valid. Reprocess the master to update the displayed result.")
                            : (chinese ? "当前选择或参数尚未生成成片，显示的仍是上次结果。" : "Current decisions have not been rendered; the displayed image is the previous result."), systemImage: "photo.badge.arrow.down")
                            .font(.caption).foregroundStyle(PhotonStackTheme.warning)
                            .accessibilityIdentifier("deep-sky.result-outdated")
                    }
                    if !report.success { Text(report.message).font(.caption).foregroundStyle(PhotonStackTheme.error).lineLimit(2) }
                    if DeepSkyReview.hasRecordedSelection(report) {
                        DeepSkyReviewView(model: model, report: report, settings: settings, reportIsCurrent: canReview,
                                          filter: selectedReviewFilter(report: report, current: canReview), query: $reviewQuery)
                    } else {
                        Text(chinese ? "没有可核实的逐帧筛片决定。" : "No frame selection decisions were recorded.")
                            .font(.callout)
                        List(report.frames.filter { !$0.input.isEmpty }) { frame in
                            HStack {
                                Text(URL(fileURLWithPath: frame.input).lastPathComponent)
                                Spacer()
                                if !frame.errorCode.isEmpty {
                                    Text(DeepSkyReview.reason(frame.errorCode, chinese: chinese)).foregroundStyle(.secondary)
                                }
                            }
                        }.listStyle(.inset)
                    }
                } else if model.isProcessing {
                    VStack {
                        Spacer()
                        DeepSkyProcessingView(presentation: processingPresentation)
                        Spacer()
                    }.frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 16) {
                        Spacer()
                        Image(systemName: "photo.on.rectangle.angled").font(.largeTitle).foregroundStyle(.secondary)
                        let count = model.lightAssets.count
                        Text(chinese ? "待分析 · \(count) 张亮场" : "\(count) light frames to analyze")
                            .font(.title3.weight(.semibold))
                            .accessibilityIdentifier("deep-sky.input-summary")
                        if let schema = model.deepSkySchema {
                            let fields = ["registration.mode", "stack.method"].compactMap { key in
                                schema.fields.first { $0.key == key }.map {
                                    model.language.deepSkyChoiceTitle(settings.effectiveValue(key, schema: schema), field: $0)
                                }
                            }
                            Text(fields.joined(separator: " · ")).foregroundStyle(.secondary)
                        }
                        if count >= 3 {
                            Text(chinese ? "先检查星点和配准质量，再确认入栈名单。原片会保留。" :
                                "Review star quality and alignment before confirming the stack. Originals are kept.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if model.lightAssets.count < 3 {
                            Button(chinese ? "导入亮场文件夹…" : "Import light folder…", action: onImport)
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("deep-sky.import-lights")
                                .disabled(model.isProcessing)
                            Text(chinese ? "至少需要 3 张亮场。" : "At least 3 light frames are required.").font(.caption)
                        }
                        Spacer()
                    }.frame(maxWidth: .infinity)
                }
        }
    }

    private func importRecipe() {
        guard !model.isProcessing else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.plainText]; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model.startImportDeepSkyRecipe(from: url) }
    }
    private func exportRecipe() {
        guard !model.isProcessing else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "deep-sky-recipe.txt"; panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            model.exportDeepSkyRecipe(to: url)
        }
    }
}
