import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SpectralCalibrationControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var presented = false
    private var chinese: Bool { model.language == .simplifiedChinese }
    var body: some View {
        Button { presented = true } label: {
            Label(chinese ? "校准星色（SPCC）…" : "Calibrate star colors (SPCC)…", systemImage: "star.circle")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(model.currentInputURL == nil || model.hasActiveProcessing)
        .help(chinese ? "为已定位的线性 RGB FITS 校准星色，或打开以前保存的检查结果。"
            : "Calibrate a solved linear RGB FITS or open a saved review.")
        .accessibilityIdentifier("spcc.open")
        .sheet(isPresented: $presented) {
            if let source = model.visibleScientificMaster ?? model.currentInputURL {
                SpectralCalibrationView(model: model, source: source)
            }
        }
    }
}

struct SpectralCalibrationView: View {
    private enum Anchor: Hashable { case summary, stars }
    private struct ReviewID: Equatable {
        let sourceRevision: UInt
        let output: URL?
    }

    @ObservedObject var model: PhotonStackWorkspaceModel
    @StateObject private var session: SpectralCalibrationSession
    @Environment(\.dismiss) private var dismiss
    @State private var operation: Task<Void, Never>?
    @State private var selected: String?
    @State private var before = false
    @State private var showStars = true
    @State private var filter = SpectralStarFilter.all
    @State private var review = SpectralStarReview()
    private var comparison: SpectralValidationComparison? { review.comparison }
    @State private var query = ""
    @State private var saved: URL?
    @State private var libraryPresented = false
    @State private var gaiaPresented = false
    @State private var solvePresented = false
    @State private var needsSolution = false
    @State private var field: GaiaSpectralField?
    @State private var selectedProfile: SpectralProfileMetadata?
    private var zh: Bool { model.language == .simplifiedChinese }
    private func text(_ zh: String, _ en: String) -> String { self.zh ? zh : en }
    private var locked: Bool { session.busy || operation != nil }
    private var canCompare: Bool { session.report?.fit.valid == true && session.afterImage != nil }
    private var showingBefore: Bool { before || !canCompare }
    private var guidance: SpectralReviewGuidance {
        SpectralReviewGuidance(source: session.source, hasProfile: session.profile != nil,
            hasCatalog: session.catalog != nil, validSettings: session.settings.isValid,
            passed: session.report?.fit.valid, current: session.isCurrent)
    }
    init(model: PhotonStackWorkspaceModel, source: URL) {
        self.model = model; _session = StateObject(wrappedValue: SpectralCalibrationSession(source: source))
    }
    var body: some View {
        ToolSheetShell(id: "spcc", title: text("光谱星色校准 · SPCC", "Spectral color calibration · SPCC"), size: .review, chinese: zh, busy: locked, onClose: { dismiss() }) {
            HStack {
                Label(session.source.lastPathComponent, systemImage: "doc")
                    .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(session.source.path)
                Spacer()
                Button(text("选择线性母片…", "Choose linear master…")) { chooseSource() }.disabled(locked).help(locked ? (zh ? "任务进行中，请等待或取消任务" : "A task is running; wait or cancel it") : "").accessibilityIdentifier("spcc.source")
                Button(text("打开校准结果…", "Open calibration result…")) { open() }.disabled(locked).help(locked ? (zh ? "任务进行中，请等待或取消任务" : "A task is running; wait or cancel it") : "").accessibilityIdentifier("spcc.reopen")
            }
        } content: {
            reviewColumns
        } footer: {
            reviewActions
        }
            .interactiveDismissDisabled(locked)
            .task(id: session.sourceRevision) { await inspectSource() }
            .sheet(isPresented: $solvePresented) {
                PlateSolveView(model: model, source: session.source) { solved in
                    session.chooseSource(solved)
                    selected = nil
                    saved = nil
                }
            }
            .sheet(isPresented: $libraryPresented) {
                SpectralProfileLibraryView(chinese: zh, library: SpectralProfileLibrary()) { selection in
                    selectedProfile = selection.inspection.profile
                    session.chooseProfile(selection.url, name: selection.inspection.profile.name)
                }
            }
            .sheet(isPresented: $gaiaPresented) {
                GaiaCatalogDownloadView(source: session.source, chinese: zh) { session.chooseCatalog($0, fromGaia: true); selected = nil }
            }
            .onChange(of: ReviewID(sourceRevision: session.sourceRevision, output: session.output)) { old, current in
                // Build the ranked rows once for this report. Changing display,
                // search, or exclusions must never change the paired sample.
                review = SpectralStarReview(report: session.report)
                if current.output != nil { selectedProfile = session.report?.profile }
                if old.sourceRevision != current.sourceRevision || old.output == nil || current.output == nil {
                    filter = review.initialFilter
                    query = ""
                    selected = nil
                } else if review[filter].isEmpty {
                    filter = review.initialFilter
                }
                if let selected, !review[filter].contains(where: { $0.id == selected }) {
                    self.selected = nil
                }
            }
            .onDisappear { let pending = operation; pending?.cancel(); Task { await pending?.value; session.close() } }
    }

    private var reviewColumns: some View {
        ScrollViewReader { scroll in
            ToolSheetColumns {
                preview(scroll)
            } parameters: {
                parameters(scroll)
            }
            .onChange(of: session.output) { _, output in
                if output != nil { scroll.scrollTo(Anchor.summary, anchor: .top) }
            }
        }
    }

    private func parameters(_ scroll: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let report = session.report {
                summary(report) { scope in
                    filter = scope
                    query = ""
                    showStars = true
                    selected = review[scope].first?.id
                    scroll.scrollTo(Anchor.stars, anchor: .top)
                }
                .id(Anchor.summary)
                Divider()
            }
            inputs.disabled(locked)
            if session.report != nil {
                Divider()
                starList(scroll: scroll).frame(height: 184).id(Anchor.stars)
                if let star = review.star(selected) { detail(star) }
            }
            methodNotes
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var methodNotes: some View {
        DisclosureGroup(text("关于此方法", "About this method")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(text("白参考定义哪种光谱应呈中性。请核对配置中声明的相机、滤镜与合色方式。", "The white reference defines which spectrum appears neutral. Check the profile against your camera, filters and channel mapping."))
                Text(text("用同一组未参与拟合的验证星，比较线性母片的 R/G 和 B/G 与白参考归一化后的光谱预测。显影不参与测量。",
                          "Both columns compare the same held-out stars against white-normalized spectral predictions for R/G and B/G. Measurements use the linear master before display processing."))
                Text(text("总体 RMS 是两种色比自然对数误差的均方根。P90 是每种色比绝对误差的第 90 百分位。校准按 P90 限值、样本及覆盖等条件判定。上箭头表示误差增大。",
                          "Overall RMS combines both natural-log ratio errors. P90 is the 90th percentile of each absolute log error. Acceptance uses the P90 limit, sample, coverage and other fit checks. An up arrow marks a larger error."))
                if let flux = review.flux {
                    Text(text("以 \(flux.trainingCount) 颗非验证星（含拟合离群星）估计各通道实测与预测通量的典型比例。只检查绿色通量高于这组中位数的星。三通道相对通量的中位数异常偏低时提示，保留原拟合。",
                              "The baseline uses \(flux.trainingCount) non-validation stars, including fit outliers. Stars brighter than their median green flux are flagged if their median observed-to-predicted flux across channels is unusually low. Flags leave the fit unchanged."))
                }
                Text(text("实线圈为独立验证星，虚线圈为拟合星，叉号为剔除星。点选星点查看原因。", "Solid rings mark validation stars, dashed rings mark fitting stars, and crosses mark rejections. Select a star for details."))
                Text(text("残差图中黄色为拟合星，青色为验证星，橙色为剔除星。", "In the residual plot, yellow marks fitting stars, cyan marks independent validation stars, and orange marks rejections."))
                Text(text("校准前后使用相同显示尺度。校准后的 FITS 保留线性值、负值和覆盖范围。", "Both previews share one display scale. The calibrated FITS retains linear samples, negative values and coverage."))
            }
        }.font(.caption)
    }

    private var reviewActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.sourceIsSPCCProduct && !locked {
                StatusBanner(kind: .error, message: text("当前母片已经校准。请打开完整的 SPCC 结果目录，或选择校准前的线性母片。",
                    "Already calibrated. Open the complete SPCC result folder or choose the original linear master."),
                    chinese: zh, details: session.error)
            } else if let error = session.error {
                if error.hasPrefix("Gaia snapshot verification failed") {
                    StatusBanner(kind: .error, message: text("Gaia 星表与母片不符或文件已更改。请为当前母片重新获取星表，或打开匹配的 Gaia 数据目录。",
                        "The Gaia snapshot changed or belongs to another master. Retrieve spectra for this image or reopen a matching Gaia snapshot."),
                        chinese: zh, details: error)
                } else if error.contains("requires solved ICRS WCS") {
                    StatusBanner(kind: .error, message: text("母片缺少可用的 WCS。请先点击「星图定位」保存带坐标的线性母片。",
                        "This master needs valid WCS. Use Plate solve to save a solved linear master."),
                        chinese: zh, details: error)
                } else {
                    StatusBanner(kind: .error, message: error, chinese: zh)
                }
            } else if needsSolution && !locked {
                Text(text("先定位当前母片，或选择已有天球坐标的线性 RGB FITS。", "Solve the field first or choose a linear RGB FITS with sky coordinates."))
                    .font(.callout).foregroundStyle(PhotonStackTheme.warning)
            } else if !locked {
                Text(guidance.message(chinese: zh))
                    .font(.callout)
                    .foregroundStyle(guidance == .outdated || guidance == .failed || guidance == .checkSettings
                        ? PhotonStackTheme.warning : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("spcc.next-action")
            }
            HStack(spacing: 10) {
                if locked { ToolTaskStatus(title: text("正在处理…", "Processing…"), chinese: zh) { session.cancel(); operation?.cancel() } }
                if let saved, !locked {
                    Button(text("查看保存位置", "Show saved review")) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
                Spacer()
                Button(text("校准并检查", "Calibrate & review")) { session.begin() }
                    .toolPrimaryAction(when: guidance != .passed)
                    .disabled(locked || !session.canReview || guidance == .chooseMaster || needsSolution)
                    .accessibilityIdentifier("spcc.run")
                    .help(text("使用当前设备响应、白参考和光谱星表检查星色。", "Check star colors with the chosen response, white reference and catalog."))
                Button(text("保存检查结果…", "Save review…")) { save(use: false) }
                    .disabled(locked || !session.isCurrent)
                    .accessibilityIdentifier("spcc.save")
                    .help(text("保存当前检查记录，包括未通过的原因。", "Save this review, including evidence from a failed fit."))
                Button(text("保存并使用…", "Save & use result…")) { save(use: true) }
                    .toolPrimaryAction(when: guidance == .passed)
                    .disabled(locked || guidance != .passed)
                    .help(text("保存检查记录并打开校准后的线性 FITS，原片保持不变。", "Save the review and open the calibrated linear FITS. The source stays intact."))
                    .accessibilityIdentifier("spcc.use")
            }
        }
    }

    private var starFilter: some View {
        Picker(text("星点范围", "Star group"), selection: Binding(get: { filter }, set: { scope in
            filter = scope
            query = ""
            selected = nil
        })) {
            if comparison != nil {
                Text(text("独立验证星", "Held out")).tag(SpectralStarFilter.validation)
                if comparison?.byIncrease.isEmpty == false {
                    Text(text("色比误差增大", "Higher error")).tag(SpectralStarFilter.increased)
                }
            }
            if let flux = review.flux {
                Text(text("亮星通量偏低", "Low bright-star flux") + " (\(flux.ranked.count))")
                    .tag(SpectralStarFilter.lowFlux)
                    .disabled(flux.ranked.isEmpty)
            }
            Text(text("全部", "All")).tag(SpectralStarFilter.all)
            Text(text("采用", "Used")).tag(SpectralStarFilter.used)
            Text(text("剔除", "Rejected")).tag(SpectralStarFilter.rejected)
        }
        .labelsHidden().frame(width: zh ? 144 : 180)
        .help(text("同时筛选画布标记、残差图和星表。验证统计保持不变。", "Filter markers, residuals and the list. Validation statistics stay fixed."))
        .accessibilityIdentifier("spcc.star-filter")
    }

    private func displayedStars(_ report: SpectralCalibrationReport) -> SpectralCalibrationReport {
        var display = report
        display.stars = review[filter]
        return display
    }

    @ViewBuilder private func preview(_ scroll: ScrollViewProxy) -> some View {
        if let report = session.report, let image = showingBefore ? session.beforeImage : session.afterImage {
            let displayed = displayedStars(report)
            VStack(spacing: 8) {
                HStack {
                    Picker(text("对比", "Compare"), selection: Binding(get: { showingBefore }, set: { before = $0 })) {
                        Text(text("校准前", "Before")).tag(true)
                        Text(text("校准后", "After")).tag(false)
                    }
                    .pickerStyle(.segmented).disabled(!canCompare)
                    .help(text("校准通过后，可按相同显示尺度比较。", "Compare both views at the same display scale once the fit passes."))
                    .accessibilityIdentifier("spcc.compare")
                    Toggle(text("星点", "Stars"), isOn: $showStars)
                        .toggleStyle(.button).accessibilityIdentifier("spcc.markers")
                    starFilter
                }
                SpectralCalibrationCanvas(report: displayed, image: image, showStars: showStars,
                    selected: Binding(get: { selected }, set: { id in
                        selected = id
                        if id != nil {
                            query = ""
                            scroll.scrollTo(Anchor.stars, anchor: .top)
                        }
                    }))
                if report.fit.valid, displayed.stars.contains(where: { $0.residual != nil }) {
                    SpectralResidualPlot(report: displayed, before: showingBefore, selected: selected).frame(height: 115)
                }
            }
        } else {
            ContentUnavailableView {
                Label(text("用恒星光谱校准星色", "Calibrate color from stellar spectra"), systemImage: "star.circle")
            } description: {
                VStack(spacing: 10) {
                    if let field {
                        Text(String(format: "ICRS  ·  RA %.4f°  ·  Dec %+.4f°", field.ra, field.dec))
                            .monospacedDigit().accessibilityIdentifier("spcc.coordinates")
                    } else {
                        Text(text("使用未拉伸的线性 RGB FITS。若缺少天球坐标（WCS），可在此定位，保存后将自动选用带坐标的副本。",
                            "Use an unstretched linear RGB FITS. If WCS is missing, solve it here. The saved copy becomes the calibration input."))
                        Button(text("星图定位…", "Plate solve…")) { solvePresented = true }
                            .disabled(locked || guidance == .chooseMaster)
                            .accessibilityIdentifier("spcc.solve")
                    }
                    Text(text("检查设备响应与白参考，用与拍摄日期匹配的光谱星表校准。通过检查后，可保留校准母片并继续调色。",
                        "Check the response and white reference, then use a catalog matched to the observation date. After review, keep the calibrated master and continue grading."))
                }.frame(maxWidth: 430)
            }
            .accessibilityIdentifier("spcc.guide")
        }
    }

    private var inputs: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text("设备响应与白参考", "System response & white reference")).font(.callout.weight(.semibold))
            HStack {
                Button(text("从配置库选择…", "Response library…")) { libraryPresented = true }
                    .accessibilityIdentifier("spcc.library.open")
                Button(text("打开配置文件…", "Open profile…")) { chooseData(profile: true) }
                    .accessibilityIdentifier("spcc.profile")
            }
            if let profile = session.isCurrent ? session.report?.profile : selectedProfile {
                SpectralResponseLabel(profile: profile, chinese: zh).help(session.profile?.path ?? "")
            } else if let url = session.profile {
                Text(url.lastPathComponent).font(.caption).lineLimit(1).help(url.path)
            } else {
                Text(text("白参考决定哪种光谱呈中性。请选择匹配相机和滤镜的配置。", "The white reference sets neutral color. Match the profile to your camera and filter."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text(text("光谱星表", "Spectral catalog")).font(.callout.weight(.semibold))
            HStack {
                Button(text("获取 Gaia 星表…", "Get Gaia spectra…")) { gaiaPresented = true }
                    .disabled(needsSolution || guidance == .chooseMaster)
                    .accessibilityIdentifier("spcc.gaia.open")
                Button(text("打开本地星表…", "Open catalog…")) { chooseData(profile: false) }
                    .accessibilityIdentifier("spcc.catalog")
            }
            if let url = session.catalog {
                Text(url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle).help(url.path)
            } else {
                Text(text("使用拍摄时的星位。已有同一天区和日期的星表可离线使用。",
                    "Use positions at the observation date. A matching local catalog works offline."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            DisclosureGroup(text("孔径与质量设置", "Aperture & quality")) {
                VStack(spacing: 5) {
                    number(text("孔径半径 (px)", "Aperture radius (px)"), \.radius, "radius")
                    number(text("背景内半径", "Sky inner radius"), \.skyInner, "sky-inner")
                    number(text("背景外半径", "Sky outer radius"), \.skyOuter, "sky-outer")
                    number(text("最低单通道信噪比", "Minimum channel SNR"), \.minSNR, "snr")
                    number(text("饱和值（0 = 未知）", "Saturation (0 = unknown)"), \.saturation, "saturation")
                }.padding(.top, 5)
            }.font(.caption)
            if !session.settings.excluded.isEmpty {
                Button(text("取消全部排除", "Clear exclusions")) { session.settings.excluded = [] }
            }
        }
    }
    private func number(_ title: String, _ key: WritableKeyPath<SpectralCalibrationSettings, Double>, _ id: String) -> some View {
        HStack { Text(title); Spacer(); TextField(title, value: Binding(get: { session.settings[keyPath: key] }, set: { session.settings[keyPath: key] = $0 }), format: .number.precision(.fractionLength(0...3))).frame(width: 75).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).accessibilityIdentifier("spcc."+id) }
    }
    private func summary(_ r: SpectralCalibrationReport, select: @escaping (SpectralStarFilter) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !session.isCurrent {
                Label(text("上次检查 · 设置已更改", "Last review · Settings changed"), systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(PhotonStackTheme.warning)
            } else if r.fit.valid {
                Label(text("独立验证通过", "Held-out validation passed"), systemImage: "checkmark.circle")
                    .foregroundStyle(PhotonStackTheme.success)
            } else {
                Label(text("校准未通过", "Calibration did not pass"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(PhotonStackTheme.warning)
            }
            Text(text("独立验证 \(r.fit.validation) 颗 · 拟合 \(r.fit.training) 颗 · 覆盖 \(r.fit.regions)/16 区",
                      "Held out \(r.fit.validation) · Fit \(r.fit.training) · Regions \(r.fit.regions)/16"))
                .font(.caption).monospacedDigit()
            if r.fit.valid {
                if let comparison {
                    SpectralValidationSummary(comparison: comparison, p90Limit: r.options.maxValidationLogError,
                                              chinese: zh, select: select)
                } else {
                    Text(text("缺少完整的验证星残差，无法逐星比较。", "Incomplete held-out residuals. Paired comparison unavailable."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(text("RGB 增益 ", "RGB gains ") + triplet(r.fit.gains)).font(.caption).monospacedDigit()
                Text(text("验证结果取决于设备响应和白参考。", "Accuracy depends on the response and white reference."))
                    .font(.caption).foregroundStyle(.secondary)
                if r.options.saturation == 0 {
                    Text(text("未指定饱和值。原帧中的亮星可能已饱和，叠加后的峰值未必能反映这一点。",
                              "No saturation limit was set. Peaks in the stack can hide bright stars that saturated in the original frames."))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("spcc.validation.saturation")
                }
            } else {
                Text(SpectralReviewGuidance.explanation(for: r.fit.reason, chinese: zh))
                    .font(.caption).foregroundStyle(PhotonStackTheme.warning).textSelection(.enabled)
            }
            if r.fit.validation > 0 && (!r.fit.valid || comparison == nil) {
                Text(text("验证星绝对对数残差 P90", "Held-out absolute log residual · P90"))
                    .font(.caption.weight(.medium))
                HStack {
                    Text("R/G " + residual(r.fit.validationP90[0]))
                    Text("B/G " + residual(r.fit.validationP90[2]))
                    Spacer(minLength: 4)
                    Text(text("限值 ", "Limit ") + residual(r.options.maxValidationLogError))
                }.font(.caption).monospacedDigit().textSelection(.enabled)
            }
            if let flux = review.flux, !flux.ranked.isEmpty {
                Button(text("亮星通量偏低 · \(flux.ranked.count) 颗", "Low bright-star flux · \(flux.ranked.count)")) {
                    select(.lowFlux)
                }
                .controlSize(.small)
                .help(text("定位低于预期比例最大的星。仅供排查，保留原拟合。", "Inspect the largest flux deficit. The fit is unchanged."))
                .accessibilityIdentifier("spcc.validation.low-flux")
            }
            if let model = r.profile.narrowband {
                Text(model.title(chinese: zh) + text(" · 名义通带近似。可在校准星色后继续进行 HOO 或 SHO 调色。",
                    " · Approximate passbands. You can still grade an HOO or SHO palette after calibration."))
                    .font(.caption).foregroundStyle(PhotonStackTheme.warning)
                Text(zip(model.centers, model.widths).map { String(format: "%.2f / %.2f nm", $0.0, $0.1) }.joined(separator: " · "))
                    .font(.caption2).monospacedDigit()
            }
            DisclosureGroup(text("检查所用的响应与星表", "Response & catalog used in review")) {
                VStack(alignment: .leading, spacing: 4) {
                    SpectralResponseLabel(profile: r.profile, chinese: zh)
                    Text(r.catalog.name + String(format:" · J%.5f", r.catalog.epoch))
                    Text(r.profile.provenance)
                    Text(r.profile.whiteProvenance)
                    Text(r.catalog.provenance)
                    Text(r.profile.license)
                    Text(r.profile.whiteLicense)
                    Text(r.catalog.license)
                    Text(String(format: text("孔径颜色差 ≤ %.3f · 光谱误差 ≤ %.3f", "Δ aperture ≤ %.3f · Spectral error ≤ %.3f"),
                                r.options.maxApertureColorChange, r.options.maxRelativeSpectralError))
                }.font(.caption2).textSelection(.enabled)
            }.font(.caption)
        }
        .font(.callout.weight(.semibold))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("spcc.validation")
    }

    private func residual(_ value: Double?) -> String {
        value.map { String(format: "%.4f", $0) } ?? "—"
    }
    private func starList(scroll: ScrollViewProxy) -> some View {
        let group = review[filter]
        let rows = query.isEmpty ? group : group.filter { $0.id.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 5) {
            HStack {
                TextField(text("搜索星表 ID", "Search catalog ID"), text: $query).textFieldStyle(.roundedBorder).accessibilityIdentifier("spcc.search")
                Text("\(rows.count)/\(group.count)").font(.caption).foregroundStyle(.secondary)
                Button(text("返回概览", "Overview")) { scroll.scrollTo(Anchor.summary, anchor: .top) }
                    .controlSize(.small)
            }
            ScrollViewReader { list in
                List(rows, selection: $selected) { star in
                    starRow(star).tag(star.id)
                }
                .listStyle(.bordered).frame(minHeight: 110).accessibilityIdentifier("spcc.stars")
                .onChange(of: selected) { _, id in
                    if let id { list.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    private func starRow(_ star: SpectralCalibrationReport.Star) -> some View {
        HStack {
            Circle().fill(spectralStarColor(star)).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(star.id).font(.caption).lineLimit(1)
                Text(spectralStarStatus(star.status, chinese: zh)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if filter == .lowFlux, let deficit = review.flux?.deficitPercent[star.id] {
                Text(String(format: "−%.1f%%", deficit)).font(.caption).monospacedDigit()
            } else if let measurement = comparison?.byID[star.id] {
                let change = filter == .increased
                let value = change ? measurement.largestIncrease : measurement.rms.after
                Text((change ? "+" : "RMS ") + SpectralErrorGrid.number(value))
                    .font(.caption2).monospacedDigit()
                    .help(change ? text("单个色比误差的最大增量", "Largest increase in either ratio error")
                                : text("校准后的总体 RMS", "Post-calibration RMS"))
            }
            if session.settings.excluded.contains(star.id) { Image(systemName: "minus.circle").foregroundStyle(PhotonStackTheme.warning) }
        }
    }
    private func triplet(_ values: [Double?]) -> String { values.map { $0.map { String(format:"%.4g",$0) } ?? "—" }.joined(separator: " / ") }
    private func detail(_ s: SpectralCalibrationReport.Star) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(s.id).font(.caption.bold()).textSelection(.enabled)
            Text(spectralStarStatus(s.status, chinese: zh)).font(.caption)
            if let deficit = review.flux?.deficitPercent[s.id] {
                Text(String(format: text("亮星通量偏低 · 低于预期 %.1f%%", "Bright-star flux · %.1f%% below expectation"), deficit))
                    .font(.caption.bold()).foregroundStyle(PhotonStackTheme.warning)
                Text(text("可能与原帧饱和、恒星变光或背景估计有关。仅供排查，不自动排除。",
                          "Possible causes include saturation, variability and background error. This flag does not exclude the star."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let measurement = comparison?.byID[s.id] {
                SpectralErrorGrid(overall: measurement.rms, red: measurement.red, blue: measurement.blue,
                                  redP90: nil, blueP90: nil, chinese: zh)
                    .accessibilityIdentifier("spcc.validation.star")
            }
            if s.photometry.valid {
                Text("SNR RGB " + triplet(s.photometry.snr)).font(.caption2).monospacedDigit()
                if let residual = s.residual { Text(text("对数残差 ", "Log residual ")+triplet(residual)).font(.caption2).monospacedDigit() }
                Text(text("扩大孔径颜色差 ", "Expanded-aperture color change ")+triplet(s.apertureColorChange)).font(.caption2)
            }
            Toggle(text("手动排除此星", "Exclude this star"), isOn: Binding(get: { session.settings.excluded.contains(s.id) }, set: { session.exclude(s.id, $0) })).disabled(locked || !session.canExclude).help(text("任务结束且有可编辑的当前星点证据后可排除", "Exclusions require editable current star evidence and no active task")).font(.caption).accessibilityIdentifier("spcc.exclude")
        }
    }
    private func inspectSource() async {
        let source = session.source
        field = nil
        needsSolution = false
        guard session.report == nil else { return }
        if let recipe = SpectralCalibrationDisplayPreview.recipe(for: source) {
            // Reopen the original inputs and the exact review, never calibrate
            // an already multiplied product a second time.
            do { try await session.open(recipe.deletingLastPathComponent()) }
            catch { if !Task.isCancelled { session.error = error.localizedDescription } }
            return
        }
        guard guidance != .chooseMaster else { return }
        do {
            let result = try await GaiaSpectralField.read(source, service: model.processingService)
            if !Task.isCancelled, source == session.source { field = result }
        } catch {
            // The Gaia service also has a field-size limit. An external catalog
            // remains usable outside that limit, so only block a missing WCS.
            if !Task.isCancelled, source == session.source {
                needsSolution = error.localizedDescription.contains("A solved RA/DEC TAN")
            }
        }
    }

    private func chooseSource() {
        let p = NSOpenPanel(); p.allowedContentTypes = [UTType(filenameExtension:"fits") ?? .data, UTType(filenameExtension:"fit") ?? .data]
        if p.runModal() == .OK, let url = p.url { session.chooseSource(url); selected = nil; saved = nil }
    }
    private func chooseData(profile: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.message = profile
            ? text("选择 PhotonStack 光谱响应配置 profile.txt", "Choose a PhotonStack response profile.txt")
            : text("选择与拍摄日期匹配的光谱星表 catalog.txt", "Choose a spectral catalog.txt propagated to the observation epoch")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !profile {
            session.chooseCatalog(url)
            selected = nil
            return
        }
        session.chooseProfile(url)
        selectedProfile = nil
        // Show the same provenance as the library for a standalone profile.
        // The subsequent fit still reads and verifies the actual inputs.
        operation = Task {
            defer { operation = nil }
            do {
                let inspection = try await SpectralProfileInspection.read(url, service: model.processingService)
                try Task.checkCancellation()
                selectedProfile = inspection.profile
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { session.error = error.localizedDescription }
            }
        }
    }
    private func folder() -> URL? { let p = NSOpenPanel(); p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true; return p.runModal() == .OK ? p.url : nil }
    private func open() {
        guard let folder = folder() else { return }; operation = Task { defer { operation = nil }; do { try await session.open(folder); session.error = nil; selected = nil; saved = nil } catch is CancellationError { } catch { if !Task.isCancelled { session.error = error.localizedDescription } } }
    }
    private func save(use: Bool) {
        guard let parent = folder() else { return }; let destination = parent.appendingPathComponent("SPCC-"+UUID().uuidString.prefix(8))
        let projectID = model.project.id
        operation = Task {
            defer { operation = nil }
            do {
                let image = try await session.save(to: destination)
                try Task.checkCancellation()
                guard model.project.id == projectID else { return }
                saved = destination; session.error = nil
                if use, let image {
                    model.spectralMode = .spectral
                    model.showDerivedImage(image)
                    dismiss()
                }
            } catch is CancellationError { } catch { if !Task.isCancelled { session.error = error.localizedDescription } }
        }
    }
}
