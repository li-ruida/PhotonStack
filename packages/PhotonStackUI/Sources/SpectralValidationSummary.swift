import SwiftUI

/// Shared by the held-out population and one selected star. Both columns
/// always describe the linear master, regardless of the displayed stretch.
struct SpectralErrorGrid: View {
    typealias Change = SpectralValidationComparison.Change
    let overall, red, blue: Change
    let redP90, blueP90: Change?
    let chinese: Bool

    static func number(_ value: Double) -> String {
        String(format: value < 100 ? "%.4f" : "%.3g", value)
    }

    var body: some View {
        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text(chinese ? "对数误差" : "Log error")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .gridColumnAlignment(.leading)
                Text(chinese ? "校准前" : "Before")
                Text(chinese ? "校准后" : "After")
                Color.clear.frame(width: 12, height: 1)
            }
            .foregroundStyle(.secondary)
            row(chinese ? "总体 RMS" : "Overall RMS", overall)
                .fontWeight(.semibold)
            let aggregate = redP90 != nil
            row(aggregate ? "R/G RMS" : "R/G", red)
            row(aggregate ? "B/G RMS" : "B/G", blue)
            if let redP90, let blueP90 {
                Divider().gridCellUnsizedAxes(.horizontal)
                row("R/G P90", redP90)
                row("B/G P90", blueP90)
            }
        }
        .font(.caption).monospacedDigit()
        .textSelection(.enabled)
    }

    private func row(_ title: String, _ change: Change) -> some View {
        let equal = change.before == change.after
        let trend = equal ? (chinese ? "不变" : "Unchanged")
            : change.increased ? (chinese ? "误差增大" : "Higher error") : (chinese ? "误差减小" : "Lower error")
        return GridRow {
            Text(title)
            Text(Self.number(change.before)).foregroundStyle(.secondary)
            Text(Self.number(change.after))
            Image(systemName: equal ? "minus" : change.increased ? "arrow.up" : "arrow.down")
                .accessibilityLabel(trend)
        }
        .foregroundStyle(change.increased ? PhotonStackTheme.warning : Color.primary)
        .accessibilityElement(children: .combine)
        .help(trend + String(format: "  %.7g → %.7g", change.before, change.after))
    }
}

struct SpectralValidationSummary: View {
    let comparison: SpectralValidationComparison
    let p90Limit: Double
    let chinese: Bool
    let select: (SpectralStarFilter) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SpectralErrorGrid(overall: comparison.overallRMS, red: comparison.redRMS, blue: comparison.blueRMS,
                              redP90: comparison.redP90, blueP90: comparison.blueP90, chinese: chinese)
                .accessibilityIdentifier("spcc.validation.comparison")
            Text((chinese ? "越小越接近参考星色。P90 限值 " : "Lower is closer to the reference. P90 limit ") +
                 SpectralErrorGrid.number(p90Limit))
                .foregroundStyle(.secondary)
            if comparison.smallSample {
                Text(chinese ? "验证星较少，P90 取决于误差最大的两颗星。"
                    : "Small sample. The two largest errors determine P90.")
                    .foregroundStyle(PhotonStackTheme.warning)
                    .accessibilityIdentifier("spcc.validation.small-sample")
            }
            HStack(spacing: 10) {
                Button(chinese ? "定位最大误差星" : "Largest error") { select(.validation) }
                    .help(chinese ? "按校准后总体 RMS 从大到小查看验证星" : "Inspect held-out stars by descending post-calibration RMS")
                    .accessibilityIdentifier("spcc.validation.worst")
                let count = comparison.byIncrease.count
                if count > 0 {
                    Button(chinese ? "\(count) 颗色比误差增大" : "\(count) with higher error") { select(.increased) }
                        .help(chinese ? "任一色比误差上升的验证星，按增幅排序" : "Held-out stars with a larger error in either ratio, ranked by the largest increase")
                        .accessibilityIdentifier("spcc.validation.increased")
                }
            }
            .controlSize(.small)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}
