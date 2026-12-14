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
        case .wideField: tuning = ("0.084", "2.35", "1.25", "0.35", "0.35")
        }
        return ["registration.mode": self == .wideField ? "distortion" : "similarity",
                "develop.background": tuning.background, "develop.brightness": tuning.brightness,
                "develop.saturation": tuning.saturation, "background.grid-strength": tuning.grid,
                "denoise.background-strength": self == .wideField ? "0.3" : "0",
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
                Button(profile.title(chinese)) { apply(profile) }
                    .disabled(profile == .wideField && settings.effectiveValue("stack.cfa-drizzle", schema: schema) == "on")
                    .accessibilityIdentifier("deep-sky.profile." + profile.rawValue)
            }
            Divider()
            Button(chinese ? "恢复这组参数的默认值" : "Reset profile settings") { apply(nil) }
        } label: {
            Text(active?.title(chinese) ?? (chinese ? "目标预设" : "Target preset"))
        }
        .fixedSize()
        .help(chinese ? "设置配准、背景和显影参数。广角银河适合无地景的连续星空，需关闭 CFA Drizzle。" :
            "Set alignment, background and development. Wide field is for sky-only sequences with CFA drizzle off.")
        .accessibilityIdentifier("deep-sky.profile")
        .disabled(model.hasActiveProcessing)
    }

    private func apply(_ profile: SkyProfile?) {
        guard !model.hasActiveProcessing else { return }
        var settings = model.deepSkySettings
        for field in schema.fields where SkyProfile.galaxy.values[field.key] != nil {
            settings.setCompatibleValue(profile?.values[field.key] ?? field.defaultValue, for: field.key, schema: schema)
        }
        model.project.deepSkySettings = settings
        model.project.updatedAt = Date()
        model.triggerAutosave()
    }
}
