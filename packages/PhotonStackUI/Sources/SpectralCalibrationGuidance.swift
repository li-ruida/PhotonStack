import Foundation
import PhotonStackAppCore
import SwiftUI

/// Only the active rendered transfer can say that the canvas is calibrated.
/// A file name or a successful fit in a different sheet is not sufficient.
enum SpectralFinishingAction: Equatable {
    case offerCalibration, continueEditing, none

    init(appearance: FITSReviewAppearance?) {
        guard let appearance, appearance != .saved else {
            self = .none
            return
        }
        self = appearance.isSpectrallyCalibrated ? .continueEditing : .offerCalibration
    }
}

/// Keep the provenance claim independent of the outcome of the stellar fit.
enum SpectralResponseDescription {
    static func quality(_ quality: String, chinese: Bool) -> String {
        switch quality {
        case "measured": chinese ? "配置声明为实测响应" : "Declared measured response"
        case "synthetic": chinese ? "模拟响应" : "Synthetic response"
        case "approximate": chinese ? "近似响应" : "Approximate response"
        default: chinese ? "响应来源待确认" : "Unverified response"
        }
    }

    static func white(_ name: String, chinese: Bool) -> String {
        (chinese ? "白参考 · " : "White reference · ") + name
    }

    static func filterNotice(chinese: Bool) -> String {
        chinese ? "已计入滤镜透过曲线。只能校准通带内的星色，无法恢复宽带颜色或绝对发射线通量。"
            : "The filter transmission is included. Star colors are calibrated within the passbands. Broadband colors and absolute line fluxes cannot be recovered."
    }
}

struct SpectralResponseLabel: View {
    let profile: SpectralProfileMetadata
    let chinese: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(profile.name).font(.callout.weight(.medium)).lineLimit(2).help(profile.name)
            Label(SpectralResponseDescription.quality(profile.quality, chinese: chinese),
                  systemImage: profile.quality == "measured" ? "waveform.path" : "info.circle")
                .foregroundStyle(profile.quality == "measured" ? Color.secondary : PhotonStackTheme.warning)
                .accessibilityIdentifier("spcc.response.quality")
            Text(SpectralResponseDescription.white(profile.whiteName, chinese: chinese))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("spcc.response.white")
            if profile.mode == "filtered" {
                Text(SpectralResponseDescription.filterNotice(chinese: chinese))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(PhotonStackTheme.warning)
                    .accessibilityIdentifier("spcc.response.filtered")
            }
        }
        .font(.caption)
        .textSelection(.enabled)
    }
}

enum SpectralReviewGuidance: Equatable {
    case chooseMaster, chooseProfile, chooseCatalog, checkSettings, ready, outdated, failed, passed

    init(source: URL, hasProfile: Bool, hasCatalog: Bool, validSettings: Bool, passed: Bool?, current: Bool) {
        if !validSettings {
            self = .checkSettings
        } else if let passed {
            self = current ? (passed ? .passed : .failed) : .outdated
        } else if AssetKind.detect(from: source) != .fits {
            self = .chooseMaster
        } else if !hasProfile {
            self = .chooseProfile
        } else if !hasCatalog {
            self = .chooseCatalog
        } else {
            self = .ready
        }
    }

    func message(chinese: Bool) -> String {
        switch self {
        case .chooseMaster:
            chinese ? "请选择带天球坐标的线性 RGB FITS 母片。" : "Choose a solved linear RGB FITS master."
        case .chooseProfile:
            chinese ? "先选择与相机和滤镜相匹配的响应配置，确认白参考。" : "Choose a response for your camera and filter, then check its white reference."
        case .chooseCatalog:
            chinese ? "获取 Gaia 光谱星表，或打开与天区和拍摄日期匹配的本地星表。" : "Get Gaia spectra or open a local catalog for this field and observation date."
        case .checkSettings:
            chinese ? "请检查孔径半径、背景环和质量设置。" : "Check the aperture radius, sky annulus and quality settings."
        case .ready:
            chinese ? "可开始校准。部分恒星将单独用于验证，不参与增益拟合。" : "Ready to calibrate. Some stars are reserved for an independent check of the fitted gains."
        case .outdated:
            chinese ? "当前显示上次的检查结果。设置已更改，请重新校准。" : "Showing the last review. Settings have changed. Run calibration again."
        case .failed:
            chinese ? "本次检查未通过。可保存检查记录，或根据剔除原因调整后重试。" : "The fit did not pass. Save the review or check rejected stars and try again."
        case .passed:
            chinese ? "「保存并使用」会打开校准后的线性 FITS。在「基础」中按当前预览开始后期，即可继续调色。"
                : "Save & use opens a calibrated linear FITS. In Basic, choose Edit from current preview to continue grading."
        }
    }

    static func explanation(for reason: String, chinese: Bool) -> String {
        guard chinese else { return reason }
        switch reason {
        case "At least 12 fitting and 6 held-out stars are required":
            return "可用恒星不足，至少需要 12 颗拟合星和 6 颗独立验证星。请核对星表的天区与拍摄日期。"
        case "Too few robust fitting stars":
            return "剔除离群星后，拟合星少于 12 颗。请检查饱和、近邻和信噪比。"
        case "Instrument color ratio is not representable":
            return "通道比值超出计算范围。请检查 RGB 通道和设备响应。"
        case "White-normalized channel gain is outside 0.05..20":
            return "按白参考归一化后的通道增益超出 0.05–20。请检查响应配置和白参考。"
        case "Held-out stars must cover at least four image regions":
            return "独立验证星需覆盖至少 4 个区域。请检查星表是否覆盖整幅图像。"
        case "Held-out colors do not support the selected spectral response and a single multiplicative calibration":
            return "独立验证星的颜色残差超过限值。请检查设备响应、通道对应关系和孔径。"
        default:
            return reason
        }
    }
}
