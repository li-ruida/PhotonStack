import Foundation
import PhotonStackAppCore

/// A workspace preference, independent of transient comparison gestures.
enum FITSPreviewMode: String, CaseIterable {
    case neutral, auto, linear, structure, spectral, spcc
    case spectralStructure = "spectral-structure"

    var requiresSpectralRecipe: Bool { self == .spectral || self == .spectralStructure || self == .spcc }
    var emphasizesStructure: Bool { self == .structure || self == .spectralStructure }
    var renderVersion: Int { emphasizesStructure ? 4 : 2 }
    var displayCacheKey: String { "\(rawValue)-v\(renderVersion)" }

    func supportsRenderVersion(_ recorded: String?) -> Bool {
        // Old display copies replay their recorded transfer, even when the
        // same FITS file now uses a newer transfer for a fresh preview.
        recorded == String(renderVersion) || (emphasizesStructure && (recorded == "2" || recorded == "3"))
    }

    var usesLinearReview: Bool { self == .neutral || self == .spectral || emphasizesStructure }
    var availableModes: [Self] {
        requiresSpectralRecipe ? [.spectral, .spectralStructure, .spcc] : [.neutral, .structure, .auto, .linear]
    }
    var comparison: Self {
        switch self {
        case .neutral: .auto
        case .auto, .linear, .structure: .neutral
        case .spectral: .spcc
        case .spcc, .spectralStructure: .spectral
        }
    }

    func title(chinese: Bool) -> String {
        switch self {
        case .structure: chinese ? "突出主体" : "Emphasize structure"
        case .spectralStructure: chinese ? "SPCC · 突出主体" : "SPCC · Emphasize structure"
        case .neutral: chinese ? "中和拉伸" : "Neutral stretch"
        case .auto: chinese ? "自动拉伸" : "Auto stretch"
        case .linear: chinese ? "无拉伸" : "Unstretched"
        case .spectral: chinese ? "SPCC · 保留星色" : "SPCC · Preserve star colors"
        case .spcc: chinese ? "SPCC · 审查拉伸" : "SPCC · Review stretch"
        }
    }

    func detail(chinese: Bool) -> String {
        switch self {
        case .neutral:
            chinese ? "校正背景、拉伸亮度，降噪时保护星点。仅改变显示效果，线性数据保持不变。"
                : "Correct the background, stretch luminance and protect stars during noise reduction. Linear data stays intact."
        case .auto:
            chinese ? "自动拉伸亮度，保留背景色偏，便于检查渐变。"
                : "Stretch the image while retaining the background color for checking gradients."
        case .linear:
            chinese ? "按显示范围查看，跳过自动拉伸。微弱细节可能难以辨认。"
                : "Map to the display range without auto stretch. Faint structure may be hard to see."
        case .structure:
            chinese ? "增强星云细节，兼顾星点轮廓，不做星色校准。背景校正可能削弱大范围微光，可切换到自动拉伸复查。"
                : "Emphasize diffuse detail while preserving star profiles, without color calibration. Check faint extended light in Auto stretch, as sky correction can attenuate it."
        case .spectralStructure:
            chinese ? "沿用校准增益，增强尘带细节，兼顾星点轮廓和星色。背景校正可能削弱大范围微光，可用审查拉伸复查。"
                : "Keep calibrated gains and emphasize dust while preserving star profiles and colors. Check faint extended light in Review stretch, as sky correction can attenuate it."
        case .spectral:
            chinese ? "保留校准增益，只在显示副本上降噪和拉伸。背景校正可能削弱大范围微光，可用审查拉伸复查。"
                : "Keep calibrated gains. Denoise and stretch the display copy. Check faint extended light in Review stretch, as sky correction can attenuate it."
        case .spcc:
            chinese ? "使用校准窗口的共同亮度尺度，便于复查星色。这些预览均已校准。"
                : "Use the shared scale from the calibration review. All previews include the calibration."
        }
    }
}

/// The engine may choose a fallback for a sparse field, or use an appearance
/// already saved in the file. Keep the applied transfer with its pixels.
enum FITSReviewAppearance: Equatable {
    case review(FITSPreviewMode)
    case saved, spectral, spectralStructure, spcc

    var isSpectrallyCalibrated: Bool { self == .spectral || self == .spectralStructure || self == .spcc }

    init(report: [String: Any], requested: FITSPreviewMode) {
        if report["command"] as? String == "spcc-preview" || report["appliedMode"] as? String == "spcc" {
            self = .spcc
        } else if report["appliedMode"] as? String == "spectral" {
            self = .spectral
        } else if report["appliedMode"] as? String == FITSPreviewMode.spectralStructure.rawValue {
            self = .spectralStructure
        } else if let value = report["appliedMode"] as? String {
            self = value == "saved" ? .saved : .review(FITSPreviewMode(rawValue: value) ?? requested)
        } else {
            self = .review(requested)
        }
    }

    var identifier: String {
        switch self {
        case .review(let mode): mode.rawValue
        case .saved: "saved"
        case .spectral: "spectral"
        case .spectralStructure: FITSPreviewMode.spectralStructure.rawValue
        case .spcc: "spcc"
        }
    }

    func title(chinese: Bool) -> String {
        switch self {
        case .review(let mode): mode.title(chinese: chinese)
        case .saved: chinese ? "已保存的显示效果" : "Saved appearance"
        case .spectralStructure: FITSPreviewMode.spectralStructure.title(chinese: chinese)
        case .spectral: FITSPreviewMode.spectral.title(chinese: chinese)
        case .spcc: FITSPreviewMode.spcc.title(chinese: chinese)
        }
    }
}

/// Shared by the export sheet and the transaction. Generated linear products
/// have a fixed output policy. An explicit standalone conversion retains the
/// user's input value setting. Other edits and layer replay use the usual path.
struct WorkspaceFITSExport: Equatable {
    enum Transfer: Equatable {
        case review(FITSPreviewMode)
        case scientific
        case normalized
    }

    let source: URL
    let isMaster: Bool
    let mode: FITSPreviewMode
    let transfer: Transfer

    init(source: URL, isMaster: Bool, outputIsFITS: Bool, values: FITSValueMode, mode: FITSPreviewMode) {
        self.source = source
        self.isMaster = isMaster
        self.mode = mode
        if isMaster {
            transfer = outputIsFITS ? .scientific : .review(mode)
        } else if values == .scientific {
            transfer = .scientific
        } else {
            transfer = outputIsFITS ? .normalized : .review(mode)
        }
    }

    var effectiveValues: FITSValueMode { transfer == .scientific ? .scientific : .display }
}

extension PhotonStackWorkspaceModel {
    // Calibrated appearances are a separate preference. Switching to a
    // new uncalibrated source must never carry over a calibration or its label.
    func fitsReviewMode(for source: URL?) -> FITSPreviewMode {
        guard let source, AssetKind.detect(from: source) == .fits,
              SpectralCalibrationDisplayPreview.recipe(for: source) != nil else { return fitsMode }
        return spectralMode.requiresSpectralRecipe ? spectralMode : .spectral
    }

    func hasAlternateFITSReview(_ source: URL) -> Bool {
        // Consult the selected mode even during an alternate preview hold.
        guard let key = canvas.displayedFITSReview, key.input == source.path else { return false }
        let mode = fitsReviewMode(for: source)
        switch canvas.reviews.cachedAppearance(source, model: self, mode: mode) {
        case .review: return true
        case .spectral, .spectralStructure, .spcc: return mode.requiresSpectralRecipe
        case .saved, nil: return false
        }
    }

    func fitsExportPlan(outputIsFITS: Bool) -> WorkspaceFITSExport? {
        guard !editGraphNeedsReplay else { return nil }
        if let master = visibleScientificMaster {
            return WorkspaceFITSExport(source: master, isMaster: true, outputIsFITS: outputIsFITS,
                                       values: exportOptions.fitsValueMode, mode: fitsReviewMode(for: master))
        }
        guard selectedAsset?.kind == .fits, isShowingSelectedOriginal,
              let input = currentInputURL, !canReplayFullResolutionForExport else { return nil }
        let mode = fitsReviewMode(for: input)
        return WorkspaceFITSExport(source: input, isMaster: mode.requiresSpectralRecipe, outputIsFITS: outputIsFITS,
                                   values: exportOptions.fitsValueMode, mode: mode)
    }
}
