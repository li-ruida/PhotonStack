import PhotonStackAppCore
import SwiftUI

struct DeepSkyReviewFrameDetail: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let frame: DeepSkyReport.Frame
    let reference: DeepSkyReport.Frame?
    let evidence: DeepSkyReviewEvidence.FrameEvidence
    let previewHeight: CGFloat
    let hasPrevious: Bool
    let hasNext: Bool
    let navigate: (Int) -> Void
    @SceneStorage("review.detail.reasons.expanded") private var reasonsExpanded = false
    @SceneStorage("review.detail.observations.expanded") private var observationsExpanded = false
    @SceneStorage("review.detail.measurements.expanded") private var measurementsExpanded = false
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header.id("review.detail.top")
                    DeepSkyFramePreview(model: model, frame: frame, reference: reference)
                        .frame(height: previewHeight)
                    metrics
                    decision
                    if !evidence.reasons.isEmpty {
                        DisclosureGroup(isExpanded: $reasonsExpanded) {
                            evidenceItems(evidence.reasons)
                        } label: {
                            Text(exclusionHeading + " · " + evidenceCount(evidence.reasons.count))
                                .font(.callout).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityIdentifier("review.detail.reasons")
                    }
                    if !evidence.warnings.isEmpty {
                        DisclosureGroup(isExpanded: $observationsExpanded) {
                            evidenceItems(evidence.warnings)
                        } label: {
                            Text((chinese ? "观测提醒 · " : "Observations · ") + evidenceCount(evidence.warnings.count))
                                .font(.callout).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityIdentifier("review.detail.observations")
                    }
                    measurements
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 4)
            }
            .onChange(of: frame.input) { _, _ in proxy.scrollTo("review.detail.top", anchor: .top) }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("#\(frame.index + 1)  " + URL(fileURLWithPath: frame.input).lastPathComponent)
                .font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled).help(frame.input)
                .accessibilityIdentifier("review.detail.filename")
            Spacer(minLength: 0)
            Button { navigate(-1) } label: {
                Image(systemName: "chevron.up").frame(minWidth: 22, minHeight: 22)
            }
            .keyboardShortcut(.upArrow, modifiers: .option).disabled(!hasPrevious)
            .accessibilityLabel(chinese ? "上一帧" : "Previous frame")
            .help(hasPrevious ? (chinese ? "上一帧（⌥↑）" : "Previous frame (⌥↑)")
                  : (chinese ? "已是列表第一帧" : "Already at the first listed frame"))
            Button { navigate(1) } label: {
                Image(systemName: "chevron.down").frame(minWidth: 22, minHeight: 22)
            }
            .keyboardShortcut(.downArrow, modifiers: .option).disabled(!hasNext)
            .accessibilityLabel(chinese ? "下一帧" : "Next frame")
            .help(hasNext ? (chinese ? "下一帧（⌥↓）" : "Next frame (⌥↓)")
                  : (chinese ? "已是列表最后一帧" : "Already at the last listed frame"))
        }
        .buttonStyle(.bordered).controlSize(.small)
    }

    private var exclusionHeading: String {
        if !frame.usable { return chinese ? "不可用依据" : "Unusable-frame evidence" }
        if evidence.kept || evidence.decision == .manuallyExcluded || evidence.decision == .recordedExcluded {
            return chinese ? "引擎建议排除的依据" : "Engine exclusion evidence"
        }
        return chinese ? "整帧排除依据" : "Whole-frame exclusion evidence"
    }

    private func evidenceCount(_ count: Int) -> String {
        chinese ? "\(count) 条依据" : "\(count) evidence entries"
    }

    private var decision: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(evidence.decisionTitle, systemImage: !frame.usable ? "exclamationmark.octagon" :
                        evidence.kept ? "checkmark.circle.fill" : "minus.circle.fill")
                    .font(.callout.weight(.semibold)).foregroundStyle(!frame.usable ? PhotonStackTheme.error :
                        evidence.kept ? PhotonStackTheme.success : PhotonStackTheme.warning)
                if frame.reference {
                    Label(chinese ? "参考帧" : "Reference frame", systemImage: "star")
                        .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                }
            }
            Text(evidence.decisionDetail).font(.caption)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .accessibilityIdentifier("review.detail.decision")
    }

    private var metrics: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 8) {
            metric("FWHM", frame.reviewFWHM.map { String(format: "%.2f", $0) } ?? "—",
                   unit: "px", id: "fwhm", codes: ["broad-stars"])
            metric(chinese ? "偏心率" : "Eccentricity", frame.reviewEccentricity.map { String(format: "%.3f", $0) } ?? "—",
                   id: "eccentricity", codes: ["elongated-stars", "elongated-stars-absolute"])
            metric(chinese ? "噪声倍率" : "Noise ratio", frame.reviewNoiseRatio.map { String(format: "%.2f", $0) } ?? "—",
                   unit: "×", id: "noise", codes: ["high-noise"])
            metric(chinese ? "有效覆盖" : "Coverage", frame.reviewCoverage.map { String(format: "%.1f", $0 * 100) } ?? "—",
                   unit: "%", id: "coverage", codes: ["low-coverage"])
            metric(chinese ? "星点检测" : "Star detections", DeepSkyReview.starCountText(frame), id: "stars", codes: ["few-stars"],
                   additionalHelp: DeepSkyReview.starCountHelp(frame, chinese: chinese))
            metric(chinese ? "匹配星对" : "Matched pairs", frame.reference ? "—" : "\(frame.matches)", id: "matches", codes: ["RegistrationRejected"])
            if let validation = frame.distortionValidation, validation.edgePatches >= 20 {
                metric(chinese ? "边缘配准通过率" : "Edge alignment agreement",
                       String(format: "%.0f", validation.edgePatchAgreement * 100),
                       unit: "%", id: "edge-alignment", codes: ["RegistrationRejected"],
                       additionalHelp: chinese ? "边缘抽查中，重合的星点图块所占比例。" : "Share of sampled edge star patches that agree after registration.")
            }
            if let validation = frame.distortionValidation, validation.edgeStars > 0 {
                metric(chinese ? "边缘星位误差 P90" : "Edge star error P90",
                       String(format: "%.2f", validation.edgeP90), unit: "px", id: "edge-residual",
                       codes: ["RegistrationRejected"],
                       additionalHelp: chinese ? "使用未参与拟合的边缘星点测量。" : "Measured on edge stars reserved from the fit.")
            }
            if frame.selected, let weight = frame.integrationWeight, weight < 0.995 {
                metric(chinese ? "入栈权重" : "Stack weight", String(format: "%.2f", weight),
                       unit: "×", id: "integration-weight", codes: [])
            }
        }
        .accessibilityIdentifier("review.detail.metrics")
    }

    private func metric(_ title: String, _ value: String, unit: String = "", id: String,
                        codes: Set<String>, additionalHelp: String = "") -> some View {
        // Color only already-recorded evidence. Never compare historical
        // measurements with the current editable recipe's thresholds.
        let items = (evidence.reasons + evidence.warnings).filter { codes.contains($0.code) }
        let status: MetricStatus = value != "—" && !items.isEmpty ? .warning : .normal
        let description = items.map { [$0.title, $0.detail].filter { !$0.isEmpty }.joined(separator: ": ") }.joined(separator: "\n")
        return MetricBadge(label: title, value: value, unit: unit, chinese: chinese, status: status)
            .accessibilityValue(([value, unit] + items.map(\.title)).filter { !$0.isEmpty }.joined(separator: ", "))
            .help([description, additionalHelp].filter { !$0.isEmpty }.joined(separator: "\n"))
            .accessibilityIdentifier("review.metric." + id)
    }

    private func evidenceItems(_ items: [DeepSkyReviewEvidence.Item]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.callout.weight(.medium))
                    if !item.detail.isEmpty {
                        Text(item.detail).font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .help(item.code)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private var measurementDetailCount: Int {
        (frame.fwhmEstimator == "native-gaussian-v1" || frame.starsMeasured ? 1 : 0)
            + (frame.temporalAvailable ? 1 : 0) + (frame.stackComparedSamples > 0 ? 1 : 0)
    }

    private var measurements: some View {
        DisclosureGroup(isExpanded: $measurementsExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if frame.fwhmEstimator == "native-gaussian-v1" {
                    Text(chinese ? "原尺寸高斯拟合 · \(frame.starShapeCount ?? 0) 颗有效星形样本" :
                            "Native Gaussian fits · \(frame.starShapeCount ?? 0) star-shape samples")
                } else if frame.starsMeasured {
                    Text(chinese ? "历史星宽估计；重新分析可获取原尺寸测量。" : "Historical width estimate. Analyze again for a native measurement.")
                }
                if frame.temporalAvailable {
                    Text(String(format: chinese ? "正残差 %.3f%% · 负残差 %.3f%%" : "Positive residual %.3f%% · negative %.3f%%",
                                frame.positiveFraction * 100, frame.negativeFraction * 100))
                }
                if frame.stackComparedSamples > 0 {
                    Text(chinese ? "高侧 / 低侧像素样本剔除 · \(frame.rejectedHighSamples) / \(frame.rejectedLowSamples)" :
                            "Rejected high / low pixel samples · \(frame.rejectedHighSamples) / \(frame.rejectedLowSamples)")
                }
                if measurementDetailCount == 0 {
                    Text(chinese ? "报告未提供额外测量详情" : "No additional measurement details in this report")
                }
            }
            .font(.caption).monospacedDigit().textSelection(.enabled).padding(.vertical, 4)
        } label: {
            Text((chinese ? "测量与像素剔除 · " : "Measurements & pixel rejection · ")
                 + (chinese ? "\(measurementDetailCount) 条记录" : "\(measurementDetailCount) records"))
                .font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("review.detail.measurements")
    }
}
