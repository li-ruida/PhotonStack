import PhotonStackAppCore
import SwiftUI

struct DisplayGridControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @SceneStorage("finish.inline.display-grid.expanded") private var presented = false
    @State private var settings = DisplayGridSettings()
    private var chinese: Bool { model.language == .simplifiedChinese }
    var body: some View {
        DisclosureGroup(isExpanded: $presented) {
            VStack(alignment: .leading, spacing: 12) {
                DisclosureGroup(chinese ? "关于此方法" : "About this method") {
                    Text(chinese ? "减轻 TIFF、PNG 中的细纹。可能损失细节，可在历史中撤销。" : "For developed TIFF or PNG images. Reduces grid patterns but may soften the finest real detail. Adjust or undo it in processing history.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.font(.caption)

                ParameterRow(title: chinese ? "强度" : "Amount", value: $settings.amount,
                             range: 0...1, continuous: true, resetValue: DisplayGridSettings().amount,
                             resetLabel: chinese ? "重置" : "Reset", fractionLength: 2...3)
                HStack {
                    Button(chinese ? "重置" : "Reset") { settings = DisplayGridSettings() }
                    Spacer()
                    Button(chinese ? "应用" : "Apply") {
                        model.startDisplayGridPreview(settings: settings)
                    }.buttonStyle(.bordered)
                    .disabled(!settings.isValid || !canApply)
                    .help(applyHelp)
                }
            }.padding(.top, 8)
                .disabled(!canApply)
        } label: {
            Label(chinese ? "细纹抑制" : "Reduce grid", systemImage: "square.grid.3x3")
                .foregroundStyle(PhotonStackTheme.textSecondary)
        }
        .accessibilityIdentifier("finish.inline.display-grid")
        .monospacedDigit()
        .help(applyHelp)
    }
    private var canApply: Bool {
        model.canModifyProcessingConfiguration && model.canProcessCurrentInput && model.currentInputURL.map(DisplayGridSettings.supports) == true
    }
    private var applyHelp: String {
        if !model.canModifyProcessingConfiguration { return chinese ? "任务进行中" : "A task is running" }
        if !model.canProcessCurrentInput { return chinese ? "请选择可读取的图像" : "Select an available image" }
        if !(model.currentInputURL.map(DisplayGridSettings.supports) == true) { return chinese ? "请选择支持的已显影图像。" : "Select a supported developed image." }
        if !settings.isValid { return chinese ? "请检查参数范围" : "Check the parameter ranges" }
        return chinese ? "应用到当前图像；可在历史中撤销。" : "Apply to the current image; undo in History."
    }


}
