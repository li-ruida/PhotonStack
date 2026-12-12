import PhotonStackAppCore
import SwiftUI

struct StackModeControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var presented = false
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        Button { presented.toggle() } label: {
            Label(chinese ? "堆栈模式" : "Stack mode", systemImage: "square.3.layers.3d")
        }
        .disabled(model.isProcessing || model.deepSkySchema == nil)
        .help(model.isProcessing ? (chinese ? "任务进行中" : "A task is running") :
              model.deepSkySchema == nil ? (chinese ? "正在读取处理参数" : "Loading processing settings") :
              (chinese ? "选择堆栈方式与对齐设置" : "Choose stack method and alignment settings"))
        .accessibilityIdentifier("stack-mode.popover")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            settings.padding(16).frame(width: 400)
                .onExitCommand { presented = false }
        }
        .background { ReviewPopoverEscapeGuard(isPresented: $presented).frame(width: 0, height: 0) }
        .onChange(of: model.isProcessing) { _, busy in if busy { presented = false } }
    }

    @ViewBuilder private var settings: some View {
        if let schema = model.deepSkySchema,
           let field = schema.fields.first(where: { $0.key == "stack.method" }) {
            let settings = model.displayedDeepSkySettings
            let selection = settings.effectiveValue(field.key, schema: schema)
            VStack(alignment: .leading, spacing: 12) {
                Picker(chinese ? "堆栈模式" : "Stack mode", selection: Binding(
                    get: { selection }, set: { model.setDeepSkyValue($0, for: field.key) }
                )) {
                    ForEach(field.choices, id: \.self) { choice in
                        Text(StackMethod(rawValue: choice).map { model.language.stackMethodName($0) } ?? choice).tag(choice)
                    }
                }.accessibilityIdentifier("stack-mode.quick-picker")
                let alignment = settings.effectiveValue("registration.mode", schema: schema)
                Text((chinese ? "对齐：" : "Alignment: ") +
                     (AlignmentMethod(rawValue: alignment).map { model.language.alignmentMethodName($0) } ?? alignment))
                    .font(.callout).foregroundStyle(.secondary)
                Button(chinese ? "应用星轨合成设置" : "Set up star-trail composition") {
                    model.configureStarTrailComposition()
                }.accessibilityIdentifier("stack-mode.star-trails")
                    .help(chinese ? "最大值、不对齐、不归一化、不自动筛片。保留手动筛片与后期参数；不会自动去飞机线。" : "Maximum, no alignment, normalization or automatic selection. Manual decisions and finishing settings remain; does not remove aircraft lights.")
                if settings.effectiveValue("stack.cfa-drizzle", schema: schema) == "on" {
                    Text(chinese ? "CFA Drizzle 已启用。选择其他合成方式或畸变配准会关闭 Drizzle。" : "CFA Drizzle is enabled. Choosing another stack method or distortion registration turns it off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup(chinese ? "关于堆栈模式" : "About stack modes") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let method = StackMethod(rawValue: selection) {
                            Text(method.explanation(chinese: chinese))
                        }
                        Text(chinese ? "不兼容的 MAD、剔除图、权重和独立噪声估计会随模式关闭。" : "Incompatible MAD, maps, weights and independent noise estimates are switched off.")
                    }.font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                }
            }.disabled(model.isProcessing)
        }
    }
}
