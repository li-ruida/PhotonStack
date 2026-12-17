import PhotonStackAppCore
import SwiftUI

enum WorkspaceJourneyStep: Int, CaseIterable {
    case importPhotos, review, stack, finish, export

    func title(chinese: Bool) -> String {
        switch self {
        case .importPhotos: chinese ? "导入照片" : "Import"
        case .review: chinese ? "分析与筛片" : "Review"
        case .stack: chinese ? "堆栈" : "Stack"
        case .finish: chinese ? "后期调整" : "Finish"
        case .export: chinese ? "导出成片" : "Export"
        }
    }
}

/// Derived from real outputs, never persisted as a second source of workflow truth.
struct WorkspaceJourneyState {
    var lightCount: Int
    var analysisCurrent: Bool
    var resultCurrent: Bool
    var finishingRequested: Bool

    var step: WorkspaceJourneyStep {
        if finishingRequested || resultCurrent { return .finish }
        if lightCount < 3 { return .importPhotos }
        return analysisCurrent ? .stack : .review
    }

    var next: WorkspaceJourneyStep {
        step == .finish ? .export : (step == .stack ? .review : step)
    }

    static func lastImageExport(in jobs: [ProcessingJob]) -> URL? {
        jobs.last { $0.title == "Export Image" && $0.status == .succeeded && $0.outputURL != nil }?.outputURL
    }

    func completed(_ step: WorkspaceJourneyStep) -> Bool {
        switch step {
        case .importPhotos: lightCount >= 3
        case .review: analysisCurrent
        case .stack: resultCurrent
        case .finish, .export: false // Editing and exporting are explicit user choices.
        }
    }
}

extension PhotonStackWorkspaceModel {
    var journeyAnalysisIsCurrent: Bool {
        guard let report = project.deepSkySettings?.lastReport, report.success else { return false }
        return deepSkyRecipeMatch(for: report).analysis
    }

    var journeyResultIsCurrent: Bool {
        guard let report = project.deepSkySettings?.lastReport,
              report.success, !report.analysisOnly, latestDeepSkyResultURL != nil else { return false }
        return deepSkyRecipeMatch(for: report).result
    }

    var journeyKeptCount: Int {
        guard journeyAnalysisIsCurrent, let report = project.deepSkySettings?.lastReport else { return lightAssets.count }
        return DeepSkyReview.keptCount(report.frames, settings: displayedDeepSkySettings)
    }
}

/// Both workflows use the same navigation, completion markers and keyboard-accessible actions.
struct JourneyStepStrip<Step: CaseIterable & Hashable & RawRepresentable>: View where Step.RawValue == Int {
    let current: Step
    let chinese: Bool
    let showTitles: Bool
    let identifier: String
    @State private var hovered: Step?
    let title: (Step) -> String
    let completed: (Step) -> Bool
    let unavailable: (Step) -> Bool
    let help: (Step) -> String
    let onSelect: (Step) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(Step.allCases), id: \.self) { step in
                let active = current == step
                let disabled = unavailable(step)
                let showTitle = active || showTitles
                Button { onSelect(step) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: !active && completed(step) ? "checkmark.circle.fill" : "\(step.rawValue + 1).circle")
                            .font(.system(size: 14, weight: .medium))
                        if showTitle {
                            Text(title(step)).fontWeight(active ? .semibold : .regular).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, showTitle ? 7 : 0)
                    .frame(minWidth: 28, minHeight: 26)
                    .foregroundStyle(active ? PhotonStackTheme.accent : Color.primary)
                    .background(active ? PhotonStackTheme.accentSubtle : Color.clear, in: Capsule())
                    .background(hovered == step && !disabled ? Color.primary.opacity(0.08) : .clear, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hovered = step } else if hovered == step { hovered = nil }
                }
                .help(help(step))
                .accessibilityIdentifier("\(identifier).\(step.rawValue)")
                .accessibilityLabel(title(step))
                .accessibilityValue(current == step ? (chinese ? "当前阶段" : "Current step")
                    : completed(step) ? (chinese ? "已完成" : "Completed") : "")
                .disabled(disabled)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Presentation derived from the existing workflow state; no new workflow truth is persisted.
@MainActor
struct WorkspaceJourneyPresentation {
    let model: PhotonStackWorkspaceModel
    let state: WorkspaceJourneyState
    private var chinese: Bool { model.language == .simplifiedChinese }
    init(model: PhotonStackWorkspaceModel, finishingRequested: Bool) {
        self.model = model
        state = WorkspaceJourneyState(lightCount: model.lightAssets.count,
            analysisCurrent: model.journeyAnalysisIsCurrent, resultCurrent: model.journeyResultIsCurrent,
            finishingRequested: finishingRequested)
    }

    func unavailable(_ step: WorkspaceJourneyStep) -> Bool {
        if model.hasActiveProcessing { return true }
        switch step {
        case .importPhotos, .review: return false // Review also offers to import missing lights.
        case .stack: return state.lightCount < 3
        case .finish: return !model.canProcessCurrentInput
        case .export: return !model.canRequestImageExport
        }
    }

    var primaryTitle: String {
        switch state.step {
        case .importPhotos: chinese ? "继续导入照片…" : "Add photos…"
        case .review: chinese ? "分析与筛片…" : "Analyze & review…"
        case .stack: chinese ? "确认筛片并堆栈…" : "Review & stack…"
        case .finish, .export: model.exportActionTitle
        }
    }

    var excludedCount: Int {
        guard state.step == .stack, let report = model.project.deepSkySettings?.lastReport else { return 0 }
        return report.frames.count - DeepSkyReview.keptCount(report.frames, settings: model.displayedDeepSkySettings)
    }

    func help(_ step: WorkspaceJourneyStep) -> String {
        if model.hasActiveProcessing { return chinese ? "任务进行中" : "A task is running." }
        if unavailable(step) {
            switch step {
            case .stack: return chinese ? "请先导入至少 3 张同一天体的亮场。" : "Import at least 3 lights of one target first."
            case .finish: return chinese ? "请先选择可读取的图像。" : "Select an available image first."
            case .export: return chinese ? "当前图像尚未就绪，无法导出。" : "The current image is not ready to export."
            case .importPhotos, .review: break
            }
        }
        switch step {
        case .importPhotos: return (chinese ? "导入照片" : "Import photos") + " (⌘I)"
        case .review: return (chinese ? "打开分析与筛片工作流" : "Open analysis and review") + " (⇧⌘D)"
        case .stack: return chinese ? "打开工作流，检查筛片结果并确认堆栈。" : "Open the workflow to review frames and confirm stacking."
        case .finish: return chinese ? "调整当前图像；保留原片。" : "Edit the current image while keeping the original."
        case .export: return model.exportActionTitle + " · " + model.exportSourceTitle
        }
    }

    var primaryHelp: String {
        [help(state.next), statusTitle, statusDetail].compactMap { $0 }.joined(separator: "\n")
    }

    private var statusTitle: String? {
        if model.hasActiveProcessing { return chinese ? "正在处理…" : "Processing…" }
        if state.step == .finish { return nil }
        let lights = chinese ? "\(state.lightCount) 张亮场" : "\(state.lightCount) lights"
        guard calibrationCount > 0 else { return lights }
        return lights + (chinese ? " · \(calibrationCount) 张校准帧" : " · \(calibrationCount) calibration frames")
    }

    private var calibrationCount: Int { model.darkAssets.count + model.flatAssets.count + model.biasAssets.count }

    private var statusDetail: String? {
        if model.hasActiveProcessing { return model.progressMessage }
        if state.step == .finish {
            if model.editGraphNeedsReplay { return model.localized(.editGraphNeedsReplay) }
            if model.latestDeepSkyResultURL != nil && !state.resultCurrent {
                return chinese ? "当前显示上次成片。素材或参数已变更，请重新筛片并堆栈。" : "Inputs or settings changed; this is the previous result. Review and stack again to update it."
            }
            return nil
        }
        if state.lightCount < 3 { return chinese ? "堆栈至少需要 3 张同一天体的亮场。" : "Stacking needs at least 3 lights of one target." }
        if state.step == .stack, let report = model.deepSkySettings.lastReport {
            let kept = DeepSkyReview.keptCount(report.frames, settings: model.deepSkySettings)
            return chinese ? "保留 \(kept) 张 · 排除 \(report.frames.count - kept) 张" : "\(kept) kept · \(report.frames.count - kept) excluded"
        }
        return nil
    }
}
