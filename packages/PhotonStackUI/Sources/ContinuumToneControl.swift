import PhotonStackAppCore
import SwiftUI

struct ContinuumToneControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @SceneStorage("finish.inline.continuum-tone.expanded") private var presented = false
    @State private var settings = ContinuumToneSettings()
    @State private var curveStrength = 1.0
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var scientificInput: Bool {
        model.currentInputURL.map { AssetKind.detect(from: $0) == .fits } ?? false
    }
    var body: some View {
        DisclosureGroup(isExpanded: $presented) {
            VStack(alignment: .leading, spacing: 12) {
                DisclosureGroup(chinese ? "关于此方法" : "About this method") {
                    Text(chinese ? "分开调整平滑背景与细节。应用后可在处理历史中修改或撤销。" : "Adjust diffuse brightness and detail separately. Edit or undo the result in processing history.")
                        .font(.caption).foregroundStyle(.secondary)
                }.font(.caption)

                adjustment(chinese ? "提亮强度" : "Tone strength", value: $curveStrength, range: 0...1)
                adjustment(chinese ? "细节对比" : "Detail contrast", value: $settings.amount, range: 0...2)
                DisclosureGroup(chinese ? "高级参数" : "Advanced") {
                    VStack(alignment: .leading, spacing: 10) {
                        Stepper(chinese ? "细节半径：\(settings.fineRadius) 像素" : "Fine radius: \(settings.fineRadius) px",
                                value: $settings.fineRadius, in: 1...max(1, settings.radius - 1))
                        Stepper(chinese ? "背景半径：\(settings.radius) 像素" : "Continuum radius: \(settings.radius) px",
                                value: $settings.radius, in: min(64, settings.fineRadius + 1)...64)
                        adjustment(chinese ? "星点色彩保留" : "Star color retention", value: $settings.starChroma, range: 0...1)
                    }.font(.caption).padding(.top, 8)
                }
                HStack {
                    Button(chinese ? "重置" : "Reset") { settings = ContinuumToneSettings(); curveStrength = 1 }
                    Spacer()
                    Button(chinese ? "应用" : "Apply") {
                        model.startContinuumTonePreview(settings: settings)
                    }.buttonStyle(.bordered)
                    .disabled(!settings.isValid || !canApply)
                    .help(applyHelp)
                }
            }.padding(.top, 8)
                .disabled(!canApply)
        } label: {
            Label(chinese ? "星系层次" : "Diffuse tone", systemImage: "circle.lefthalf.filled")
                .foregroundStyle(PhotonStackTheme.textSecondary)
        }
        .accessibilityIdentifier("finish.inline.continuum-tone")
        .monospacedDigit()
        .help(applyHelp)
        .onChange(of: curveStrength) { _, value in settings.setCurveStrength(value) }
    }

    private var canApply: Bool {
        model.canModifyProcessingConfiguration && model.canProcessCurrentInput && !scientificInput
    }
    private var applyHelp: String {
        if !model.canModifyProcessingConfiguration { return chinese ? "任务进行中" : "A task is running" }
        if !model.canProcessCurrentInput { return chinese ? "请选择可读取的图像" : "Select an available image" }
        if scientificInput { return chinese ? "请先显影线性 FITS，再调整星系层次。" : "Develop linear FITS before adjusting diffuse tone." }
        if !settings.isValid { return chinese ? "请检查参数范围" : "Check the parameter ranges" }
        return chinese ? "应用到当前图像；可在历史中撤销。" : "Apply to the current image; undo in History."
    }

    private func adjustment(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        ParameterRow(title: title, value: value, range: range, continuous: true, fractionLength: 2...3)
    }
}
