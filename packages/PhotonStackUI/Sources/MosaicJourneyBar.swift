import PhotonStackAppCore
import SwiftUI

enum MosaicJourneyStep: Int, CaseIterable {
    case importPanels, preview, build, finish, export

    func title(chinese: Bool) -> String {
        switch self {
        case .importPanels: chinese ? "导入天区" : "Import panels"
        case .preview: chinese ? "配准预览" : "Align & preview"
        case .build: chinese ? "生成拼接" : "Build mosaic"
        case .finish: chinese ? "后期调整" : "Finish"
        case .export: chinese ? "导出成片" : "Export"
        }
    }
}

/// Recheck file signatures when the selection, settings or actual products change,
/// keeping file reads out of progress updates and ordinary SwiftUI body evaluations.
struct MosaicJourneyInputs: Equatable {
    let projectID: UUID
    let panels: [PhotonStackAsset]
    let settings: [String: String]
    let previewWidth: Int
    let reportURL: URL?
    let resultID: UUID?
}

/// Shared by the native toolbar's step strip and primary action. Cached products
/// are refreshed by the toolbar only when MosaicJourneyInputs changes.
@MainActor
struct MosaicJourneyPresentation {
    let model: PhotonStackWorkspaceModel
    let finishingRequested: Bool
    let products: (preview: Bool, result: Bool)
    private var chinese: Bool { model.language == .simplifiedChinese }

    var step: MosaicJourneyStep {
        if model.hasActiveProcessing, let job = model.latestJob, job.kind == .mosaic {
            return job.title == "Mosaic Preview" ? .preview : .build
        }
        if products.preview && model.isShowingMosaicPreview { return .build }
        if products.result {
            return finishingRequested && model.isWorkingOnLatestMosaic ? .export : .finish
        }
        if !model.canRunMosaic { return .importPanels }
        return products.preview ? .build : .preview
    }

    func completed(_ candidate: MosaicJourneyStep) -> Bool {
        switch candidate {
        case .importPanels: model.canRunMosaic
        case .preview: products.preview || products.result
        case .build: products.result
        case .finish: step == .export
        case .export: false
        }
    }

    func unavailable(_ candidate: MosaicJourneyStep) -> Bool {
        if model.hasActiveProcessing { return true }
        switch candidate {
        case .importPanels: return false
        case .preview, .build: return !model.canRunMosaic
        case .finish: return !products.result && !model.isShowingMosaicResult
        case .export: return (!products.result && !model.isShowingMosaicResult) || !model.canExportCurrentImage
        }
    }

    func select(_ candidate: MosaicJourneyStep, onImport: () -> Void, onInspect: () -> Void,
                onFinish: () -> Void, onExport: () -> Void) {
        guard !unavailable(candidate) else { return }
        switch candidate {
        case .importPanels: onInspect(); onImport()
        case .preview: onInspect(); model.startRunMosaicPreview()
        case .build:
            onInspect()
            if products.result {
                model.showLatestMosaicResult()
            } else {
                model.startRunMosaic()
            }
        case .finish: onFinish()
        case .export: onExport()
        }
    }

    var primaryTitle: String {
        switch step {
        case .importPanels: chinese ? "导入天区…" : "Add panels…"
        case .preview: chinese ? "预览拼接" : "Preview mosaic"
        case .build:
            if products.result { chinese ? "查看拼接成片" : "Show full mosaic" }
            else { chinese ? "生成拼接成片" : "Build full mosaic" }
        case .finish: chinese ? "进入后期调整" : "Edit mosaic"
        case .export: chinese ? "导出成片…" : "Export image…"
        }
    }

    var primaryIdentifier: String {
        switch step {
        case .importPanels: "journey.mosaic-import"
        case .preview: "journey.mosaic-preview"
        case .build: "journey.mosaic-build"
        case .finish: "journey.mosaic-finish"
        case .export: "journey.mosaic-export"
        }
    }

    func help(_ candidate: MosaicJourneyStep) -> String {
        if model.hasActiveProcessing { return chinese ? "任务进行中" : "A task is running." }
        if unavailable(candidate) {
            switch candidate {
            case .preview, .build:
                return model.missingMosaicPanelHint ?? (chinese ? "请先添加足够的可读取天区，并检查缺失素材。" : "Add enough available panels and relink missing inputs first.")
            case .finish: return chinese ? "请先生成拼接成片。" : "Build the full mosaic first."
            case .export: return chinese ? "请先生成拼接成片，并等待当前图像就绪。" : "Build the full mosaic and wait for the current image to be ready."
            case .importPanels: break
            }
        }
        switch candidate {
        case .importPanels: return chinese ? "导入相互重叠的天区文件夹或母片。" : "Import overlapping panel folders or masters."
        case .preview: return chinese ? "计算低分辨率拼接预览，检查重叠区星点对齐。" : "Compute a preview to inspect star alignment in the overlap."
        case .build: return products.result ? (chinese ? "查看当前完整拼接成片。" : "Show the current full mosaic.") : (chinese ? "按当前天区和参数生成完整拼接。" : "Build the full mosaic with the current panels and settings.")
        case .finish: return chinese ? "调整拼接成片；保留原片。" : "Edit the mosaic while keeping the originals."
        case .export: return chinese ? "导出当前拼接成片…" : "Export the current mosaic…"
        }
    }

    var primaryHelp: String {
        let panels = model.mosaicAssets
        let frames = panels.reduce(0) { $0 + ($1.mosaicFolder?.frames.count ?? 1) }
        let counts = chinese ? "\(panels.count) 个天区 · \(frames) 帧" : "\(panels.count) panels · \(frames) frames"
        return [help(step), counts, detail].compactMap { $0 }.joined(separator: "\n")
    }

    private var detail: String? {
        if model.hasActiveProcessing {
            let progress = [model.stackingMosaicPanel, model.progressMessage].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return progress.isEmpty ? nil : progress
        }
        switch step {
        case .importPanels:
            return model.missingMosaicPanelHint ?? (chinese ? "至少需要两个相互重叠的天区。" : "At least two overlapping panels required.")
        case .preview:
            if model.latestMosaicOperation != nil {
                return chinese ? "天区或拼接设置已变化，请重新检查配准预览。" : "The panels or stitch settings have changed. Check the alignment again."
            }
            return nil
        case .build:
            if products.result {
                return nil
            }
            return chinese ? "请先检查重叠区域的星点是否对齐。" : "Check star alignment in the overlap before building."
        case .finish, .export:
            return nil
        }
    }
}
