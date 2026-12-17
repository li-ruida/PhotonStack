import PhotonStackAppCore
import SwiftUI

/// Explicit starting points. Selection, calibration, custom reference frames and
/// the linear master stay under the user's control.
enum SkyProfile: String, CaseIterable {
    case galaxy, nebula, wideField

    func title(_ chinese: Bool) -> String {
        switch self {
        case .galaxy: chinese ? "星系" : "Galaxy"
        case .nebula: chinese ? "小型星云" : "Compact nebula"
        case .wideField: chinese ? "广角银河" : "Wide-field Milky Way"
        }
    }

    var values: [String: String] {
        let tuning: (background: String, brightness: String, saturation: String, grid: String, sky: String)
        switch self {
        case .galaxy: tuning = ("0.046", "2.25", "1.35", "0.75", "0.4")
        case .nebula: tuning = ("0.065", "1.55", "1.25", "1", "0.38")
        case .wideField: tuning = ("0.108", "2.72", "1.32", "0.59", "0.33")
        }
        return ["registration.mode": self == .wideField ? "distortion" : "similarity",
                "develop.background": tuning.background, "develop.brightness": tuning.brightness,
                "develop.sky-contrast": self == .wideField ? "0.62" : "0",
                "develop.star-exposure": self == .wideField ? "0.6" : "1",
                "develop.star-restoration": self == .wideField ? "0.8" : "0",
                "develop.star-wing-recovery": self == .wideField ? "on" : "off",
                "develop.saturation": tuning.saturation, "background.grid-strength": tuning.grid,
                "denoise.background-strength": self == .wideField ? "0.6" : "0",
                "develop.lock-denoise-stretch": self == .wideField ? "on" : "off",
                "develop.sky-percentile": tuning.sky]
    }
}

struct SkyProfileControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let schema: DeepSkySchema
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        let settings = model.displayedDeepSkySettings
        let active = SkyProfile.allCases.first { profile in
            profile.values.allSatisfy { settings.effectiveValue($0.key, schema: schema) == $0.value }
        }
        Menu {
            ForEach(SkyProfile.allCases, id: \.self) { profile in
                Button(profile.title(chinese)) { model.applySkyProfile(profile) }
                    .disabled(profile == .wideField && settings.effectiveValue("stack.cfa-drizzle", schema: schema) == "on")
                    .accessibilityIdentifier("deep-sky.profile." + profile.rawValue)
            }
            Divider()
            Button(chinese ? "恢复这组参数的默认值" : "Reset profile settings") { model.applySkyProfile(nil) }
        } label: {
            Text(active?.title(chinese) ?? (chinese ? "目标预设" : "Target preset"))
        }
        .fixedSize()
        .help(active == .wideField
            ? (chinese ? "打开「堆栈后显影」可修复星点拖线和外翼。显影结果可以直接导出，按需再调整暗带局部对比。" :
                "Enable Develop after stacking to restore elongated stars and their wings. Export directly, or adjust dust lane contrast separately.")
            : (chinese ? "默认只应用配准设置。开启堆栈后显影才会应用调色。广角银河需关闭 CFA Drizzle。" :
                "Only alignment applies until development is enabled. Wide field requires CFA drizzle off."))
        .accessibilityIdentifier("deep-sky.profile")
        .disabled(model.hasActiveProcessing)
    }
}

extension PhotonStackWorkspaceModel {
    func applySkyProfile(_ profile: SkyProfile?) {
        guard !hasActiveProcessing, let schema = deepSkySchema else { return }
        var settings = deepSkySettings
        guard profile != .wideField || settings.effectiveValue("stack.cfa-drizzle", schema: schema) != "on" else { return }
        let values = profile?.values
        let keys = SkyProfile.galaxy.values.keys
        for field in schema.fields where keys.contains(field.key) {
            settings.setCompatibleValue(values?[field.key] ?? field.defaultValue, for: field.key, schema: schema)
        }
        project.deepSkySettings = settings
        project.updatedAt = Date()
        triggerAutosave()
    }
}
