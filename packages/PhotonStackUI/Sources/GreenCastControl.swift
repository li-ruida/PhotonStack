import PhotonStackAppCore
import SwiftUI

struct GreenCastControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @SceneStorage("finish.inline.green-cast.expanded") private var presented = false
    @State private var settings = GreenCastSettings()
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var scientificInput: Bool {
        ["fit", "fits", "fts"].contains(model.currentInputURL?.pathExtension.lowercased() ?? "")
    }
    var body: some View {
        DisclosureGroup(isExpanded: $presented) {
            VStack(alignment: .leading, spacing: 12) {
                DisclosureGroup(chinese ? "关于此方法" : "About this method") {
                    Text(chinese ? "调整显示色彩，不是测光校准。可在处理历史中修改或撤销。" : "Display color styling, not photometric calibration. Edit or undo it in processing history.")
                        .font(.caption).foregroundStyle(.secondary)
                }.font(.caption)

                Picker(chinese ? "作用范围" : "Scope", selection: $settings.method) {
                    Text(chinese ? "全图中性化" : "Global neutralization").tag(GreenCastSettings.Method.averageNeutral)
                    Text(chinese ? "优先背景" : "Favor background").tag(GreenCastSettings.Method.background)
                }
                adjustment(chinese ? "强度" : "Amount", value: $settings.amount)
                adjustment(chinese ? "绿色余量" : "Green allowance", value: $settings.greenThreshold)
                if settings.method == .background {
                    adjustment(chinese ? "背景亮度上限" : "Background limit", value: $settings.backgroundLimit)
                }
                Toggle(chinese ? "保留亮度" : "Preserve lightness", isOn: $settings.preserveLightness)
                HStack {
                    Button(chinese ? "重置" : "Reset") { settings = GreenCastSettings() }
                    Spacer()
                    Button(chinese ? "应用" : "Apply") {
                        model.startGreenCastPreview(settings: settings)
                    }.buttonStyle(.bordered)
                    .disabled(!settings.isValid || !canApply)
                    .help(applyHelp)
                }
            }.padding(.top, 8)
                .disabled(!canApply)
        } label: {
            Label(chinese ? "色偏调整" : "Color cast", systemImage: "eyedropper.halffull")
                .foregroundStyle(PhotonStackTheme.textSecondary)
        }
        .accessibilityIdentifier("finish.inline.green-cast")
        .monospacedDigit()
        .help(applyHelp)
    }

    private var canApply: Bool {
        model.canModifyProcessingConfiguration && model.canProcessCurrentInput && !scientificInput
    }
    private var applyHelp: String {
        if !model.canModifyProcessingConfiguration { return chinese ? "任务进行中" : "A task is running" }
        if !model.canProcessCurrentInput { return chinese ? "请选择可读取的图像" : "Select an available image" }
        if scientificInput { return chinese ? "请先显影线性 FITS，再调整显示色彩。" : "Develop linear FITS before adjusting display color." }
        if !settings.isValid { return chinese ? "请检查参数范围" : "Check the parameter ranges" }
        return chinese ? "应用到当前图像；可在历史中撤销。" : "Apply to the current image; undo in History."
    }

    private func adjustment(_ title: String, value: Binding<Double>) -> some View {
        ParameterRow(title: title, value: value, range: 0...1, continuous: true, fractionLength: 2...3)
    }
}
