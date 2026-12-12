import SwiftUI

/// A reusable inspector card. Its stable ID scopes expansion to the current scene.
struct InspectorSection<Content: View, Actions: View>: View {
    let title: String
    let chinese: Bool
    let summary: String?
    let collapsible: Bool
    private let content: Content
    private let actions: Actions
    @SceneStorage private var isExpanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    init(id: String, title: String, chinese: Bool, summary: String? = nil,
         initiallyExpanded: Bool = true, collapsible: Bool = true,
         @ViewBuilder actions: () -> Actions, @ViewBuilder content: () -> Content) {
        self.title = title
        self.chinese = chinese
        self.summary = summary
        self.collapsible = collapsible
        self.actions = actions()
        self.content = content()
        _isExpanded = SceneStorage(wrappedValue: initiallyExpanded, "inspector.section.\(id).expanded")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: PhotonStackTheme.Spacing.small) {
                if collapsible {
                    Button { isExpanded.toggle() } label: {
                        HStack(alignment: .firstTextBaseline, spacing: PhotonStackTheme.Spacing.small) {
                            heading
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isExpanded)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 22)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title)
                    .accessibilityValue(isExpanded ? (chinese ? "已展开" : "Expanded") : (chinese ? "已折叠" : "Collapsed"))
                    .accessibilityHint(isExpanded ? (chinese ? "折叠此组" : "Collapse this section") : (chinese ? "展开此组" : "Expand this section"))
                    .help(isExpanded ? (chinese ? "折叠此组" : "Collapse section") : (chinese ? "展开此组" : "Expand section"))
                } else {
                    heading.frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                }
                actions
                    .controlSize(.small)
            }
            .foregroundStyle(PhotonStackTheme.textSecondary)

            CollapsibleInspectorContent(isExpanded: !collapsible || isExpanded) {
                content
            }
        }
        .padding(PhotonStackTheme.Spacing.card)
        .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card)
                .strokeBorder(PhotonStackTheme.hairline, lineWidth: displayScale >= 2 ? 0.5 : 1)
                .allowsHitTesting(false)
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: PhotonStackTheme.Spacing.xxs) {
            Text(chinese ? title : title.uppercased())
                .font(PhotonStackTheme.Typography.sectionTitle(chinese: chinese))
                .tracking(chinese ? 0 : 0.7)
                .fixedSize(horizontal: false, vertical: true)
            if collapsible && !isExpanded, let summary, !summary.isEmpty {
                Text(summary)
                    .font(PhotonStackTheme.Typography.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension InspectorSection where Actions == EmptyView {
    init(id: String, title: String, chinese: Bool, summary: String? = nil,
         initiallyExpanded: Bool = true, collapsible: Bool = true,
         @ViewBuilder content: () -> Content) {
        self.init(id: id, title: title, chinese: chinese, summary: summary,
                  initiallyExpanded: initiallyExpanded, collapsible: collapsible,
                  actions: { EmptyView() }, content: content)
    }
}

/// Shared with the existing inspector groups so their measured-height transition
/// and accessibility behavior stay identical when adopting InspectorSection.
struct CollapsibleInspectorContent<Content: View>: View {
    let isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @State private var measuredHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var groupAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.15) }

    var body: some View {
        // The content remains mounted when collapsed, but its intrinsic width
        // must not widen the entire inspector. Measure height using the actual
        // column width while the GeometryReader owns horizontal sizing.
        GeometryReader { column in
            VStack(alignment: .leading, spacing: 16) {
                content()
            }
            .padding(.top, 12)
            .frame(width: column.size.width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .preference(key: InspectorContentHeightKey.self, value: proxy.size.height)
                }
            }
        }
        .onPreferenceChange(InspectorContentHeightKey.self) { height in
            guard abs(measuredHeight - height) > 0.5 else {
                return
            }
            measuredHeight = height
        }
        .frame(height: isExpanded ? measuredHeight : 0, alignment: .top)
        .opacity(isExpanded ? 1 : 0)
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(isExpanded == false)
        .animation(groupAnimation, value: isExpanded)
    }
}

private struct InspectorContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct InspectorSectionPreview: View {
    let chinese: Bool
    @State private var exposure = 0.25
    var body: some View {
        VStack(spacing: 8) {
            InspectorSection(id: "preview.basic.\(chinese)", title: chinese ? "基础" : "Basic", chinese: chinese) {
                Button {} label: { Image(systemName: "arrow.counterclockwise").frame(width: 22, height: 22) }
                    .buttonStyle(.plain)
                    .help(chinese ? "重置基础参数" : "Reset basic adjustments")
                    .accessibilityLabel(chinese ? "重置基础参数" : "Reset basic adjustments")
            } content: {
                ParameterRow(title: chinese ? "曝光" : "Exposure", value: $exposure, range: -5...5,
                             resetValue: 0, resetLabel: chinese ? "重置" : "Reset")
            }
            InspectorSection(id: "preview.evidence.\(chinese)", title: chinese ? "筛片依据" : "Review evidence", chinese: chinese,
                             summary: chinese ? "3 条依据" : "3 evidence entries", initiallyExpanded: false) {
                Text(chinese ? "星点宽度高于复查阈值。" : "Star width exceeds the review threshold.")
                    .font(PhotonStackTheme.Typography.secondary)
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(PhotonStackTheme.chrome)
    }
}

#Preview("Inspector · English · Dark") { InspectorSectionPreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Inspector · English · Light") { InspectorSectionPreview(chinese: false).preferredColorScheme(.light) }
#Preview("检查器分组 · 中文 · 暗房") { InspectorSectionPreview(chinese: true).preferredColorScheme(.dark) }
#Preview("检查器分组 · 中文 · 浅色") { InspectorSectionPreview(chinese: true).preferredColorScheme(.light) }
