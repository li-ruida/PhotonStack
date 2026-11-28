import SwiftUI

/// Presentation severity only; thresholds are supplied by the scientific caller.
enum MetricStatus: Equatable {
    case normal, warning, error

    static func assessing(value: Double?, warningThreshold: Double? = nil,
                          errorThreshold: Double? = nil) -> MetricStatus {
        guard let value, value.isFinite else { return .normal }
        if let errorThreshold, value > errorThreshold { return .error }
        if let warningThreshold, value > warningThreshold { return .warning }
        return .normal
    }

    var color: Color {
        switch self {
        case .normal: PhotonStackTheme.textPrimary
        case .warning: PhotonStackTheme.warning
        case .error: PhotonStackTheme.error
        }
    }

    var symbol: String? {
        switch self {
        case .normal: nil
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    func label(chinese: Bool) -> String {
        switch self {
        case .normal: ""
        case .warning: chinese ? "超过复查阈值" : "Exceeds review threshold"
        case .error: chinese ? "超过错误阈值" : "Exceeds error threshold"
        }
    }
}

struct MetricRow: View {
    let label: String
    let value: String
    var unit = ""
    var chinese = false
    var status: MetricStatus = .normal
    /// Set the same minimum across rows for a stable trailing unit column.
    var unitColumnWidth: CGFloat = 32

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: PhotonStackTheme.Spacing.small) {
            Text(label)
                .foregroundStyle(PhotonStackTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: PhotonStackTheme.Spacing.small)
            MetricValue(value: value, unit: unit, status: status, unitColumnWidth: unitColumnWidth)
        }
        .font(PhotonStackTheme.Typography.secondary)
        .frame(minHeight: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(label)
        .accessibilityValue([value, unit, status.label(chinese: chinese)].filter { !$0.isEmpty }.joined(separator: ", "))
        .help(status.label(chinese: chinese))
    }
}

struct MetricBadge: View {
    let label: String
    let value: String
    var unit = ""
    var chinese = false
    var status: MetricStatus = .normal

    var body: some View {
        VStack(alignment: .trailing, spacing: PhotonStackTheme.Spacing.xs) {
            Text(label)
                .font(PhotonStackTheme.Typography.secondary)
                .foregroundStyle(PhotonStackTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            MetricValue(value: value, unit: unit, status: status, unitColumnWidth: 0)
                .font(PhotonStackTheme.Typography.body)
        }
        .padding(PhotonStackTheme.Spacing.small)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.control))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(label)
        .accessibilityValue([value, unit, status.label(chinese: chinese)].filter { !$0.isEmpty }.joined(separator: ", "))
        .help(status.label(chinese: chinese))
    }
}

private struct MetricValue: View {
    let value: String
    let unit: String
    let status: MetricStatus
    let unitColumnWidth: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: PhotonStackTheme.Spacing.xs) {
            if let symbol = status.symbol {
                Image(systemName: symbol)
                    .foregroundStyle(status.color)
                    .accessibilityHidden(true)
            }
            Text(value)
                .monospaced()
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .foregroundStyle(status.color)
                .fixedSize(horizontal: true, vertical: false)
            if !unit.isEmpty || unitColumnWidth > 0 {
                Text(unit)
                    .monospaced()
                    .foregroundStyle(PhotonStackTheme.textSecondary)
                    .frame(minWidth: unitColumnWidth, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

private struct MetricRowPreview: View {
    let chinese: Bool
    var body: some View {
        VStack(spacing: 8) {
            MetricRow(label: "FWHM", value: "3.42", unit: "px", chinese: chinese)
            MetricRow(label: chinese ? "偏心率" : "Eccentricity", value: "0.67", chinese: chinese,
                      status: .assessing(value: 0.67, warningThreshold: 0.6))
            MetricRow(label: chinese ? "背景噪声" : "Background noise", value: "128.4", unit: "ADU", chinese: chinese,
                      status: .assessing(value: 128.4, warningThreshold: 80, errorThreshold: 120))
        }
        .padding(12).frame(width: 320).background(PhotonStackTheme.chrome)
    }
}

private struct MetricBadgePreview: View {
    let chinese: Bool
    var body: some View {
        HStack(spacing: 8) {
            MetricBadge(label: "FWHM", value: "3.42", unit: "px", chinese: chinese)
            MetricBadge(label: chinese ? "偏心率" : "Eccentricity", value: "0.67", chinese: chinese, status: .warning)
            MetricBadge(label: chinese ? "噪声" : "Noise", value: "128.4", unit: "ADU", chinese: chinese, status: .error)
        }
        .padding(12).frame(width: 420).background(PhotonStackTheme.chrome)
    }
}

#Preview("Metric row · English · Dark") { MetricRowPreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Metric row · English · Light") { MetricRowPreview(chinese: false).preferredColorScheme(.light) }
#Preview("指标行 · 中文 · 暗房") { MetricRowPreview(chinese: true).preferredColorScheme(.dark) }
#Preview("指标行 · 中文 · 浅色") { MetricRowPreview(chinese: true).preferredColorScheme(.light) }
#Preview("Metric badge · English · Dark") { MetricBadgePreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Metric badge · English · Light") { MetricBadgePreview(chinese: false).preferredColorScheme(.light) }
#Preview("指标徽标 · 中文 · 暗房") { MetricBadgePreview(chinese: true).preferredColorScheme(.dark) }
#Preview("指标徽标 · 中文 · 浅色") { MetricBadgePreview(chinese: true).preferredColorScheme(.light) }
