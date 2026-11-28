import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SpectralCalibrationControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var presented = false
    var body: some View {
        Button(model.language == .simplifiedChinese ? "光谱星色校准（SPCC）…" : "Spectral color calibration…") { presented = true }
            .disabled(model.currentInputURL == nil || model.hasActiveProcessing)
                .help(model.language == .simplifiedChinese ? "请先选择图像，并等待当前任务结束" : "Select an image and wait for the current task to finish").accessibilityIdentifier("spcc.open")
            .sheet(isPresented: $presented) { if let source = model.currentInputURL { SpectralCalibrationView(model: model, source: source) } }
    }
}
struct SpectralCalibrationView: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @StateObject private var session: SpectralCalibrationSession
    @Environment(\.dismiss) private var dismiss
    @State private var operation: Task<Void, Never>?
    @State private var selected: String?
    @State private var before = false
    @State private var showStars = true
    @State private var filter = "all"
    @State private var query = ""
    @State private var saved: URL?
    @State private var libraryPresented = false
    @State private var gaiaPresented = false
    private var zh: Bool { model.language == .simplifiedChinese }
    private func text(_ zh: String, _ en: String) -> String { self.zh ? zh : en }
    private var locked: Bool { session.busy || operation != nil }
    private var canCompare: Bool { session.report?.fit.valid == true && session.afterImage != nil }
    private var showingBefore: Bool { before || !canCompare }
    init(model: PhotonStackWorkspaceModel, source: URL) {
        self.model = model; _session = StateObject(wrappedValue: SpectralCalibrationSession(source: source))
    }
    var body: some View {
        ToolSheetShell(id: "spcc", title: text("光谱星色校准 · SPCC", "Spectral color calibration · SPCC"), size: .review, chinese: zh, busy: locked, onClose: { dismiss() }) {
            HStack {
                Text(session.source.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button(text("选择线性母片…", "Choose linear master…")) { chooseSource() }.disabled(locked).help(locked ? (zh ? "任务进行中，请等待或取消任务" : "A task is running; wait or cancel it") : "").accessibilityIdentifier("spcc.source")
                Button(text("打开校准结果…", "Open calibration result…")) { open() }.disabled(locked).help(locked ? (zh ? "任务进行中，请等待或取消任务" : "A task is running; wait or cancel it") : "").accessibilityIdentifier("spcc.reopen")
            }
        } content: {
            ToolSheetColumns {
                preview
            } parameters: {
                VStack(alignment: .leading, spacing: 10) {
                    inputs.disabled(locked).help(locked ? (zh ? "任务进行中，请等待或取消任务" : "A task is running; wait or cancel it") : "")
                    if let r = session.report {
                        summary(r)
                        starList(r).frame(height: 220)
                        if let star = r.stars.first(where: { $0.id == selected }) { detail(star) }
                    }
                    DisclosureGroup(text("关于此方法", "About this method")) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(text("使用已解算、未拉伸的线性 RGB FITS。响应须与相机、滤镜和合色方式一致；星表坐标须对应拍摄日期。", "Use a solved, unstretched linear RGB FITS. Match the response to the camera, filter and channel mapping, and catalog positions to the observation epoch.")).font(.caption).foregroundStyle(.secondary)
                            Text(text("实线：独立留出 · 虚线：拟合 · 叉号：剔除 · 点击查看原因", "Solid: held out · Dashed: fit · Cross: rejected · Click for details")).font(.caption2).foregroundStyle(.secondary)
                            Text(text("对数颜色残差 · 黄色：拟合，青色：留出，橙色：剔除。留出星不参与增益拟合。", "Log color residuals · Yellow: fit, cyan: held out, orange: rejected. Held-out stars do not fit the gains.")).font(.caption2).foregroundStyle(.secondary)
                            Text(text("预览使用共同显示尺度；保存的科学母片保留线性值、负值和覆盖，不做拉伸。", "Previews share a display scale. Scientific masters preserve linear values, negative pixels and coverage without stretching.")).font(.caption2).foregroundStyle(.secondary)
                        }
                    }.font(.caption)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if let error = session.error { StatusBanner(kind: .error, message: error, chinese: zh) }
                if !session.isCurrent, session.report != nil { Text(text("设置已更改，请重新校准。", "Settings changed; review again.")).font(.caption).foregroundStyle(PhotonStackTheme.warning) }
                HStack(spacing: 10) {
                if locked { ToolTaskStatus(title: text("正在处理…", "Processing…"), chinese: zh) { session.cancel(); operation?.cancel() } }
                if let saved { Button(text("查看保存位置", "Show saved review")) { NSWorkspace.shared.activateFileViewerSelecting([saved]) } }
                Spacer()
                Button(text("校准并检查", "Calibrate & review")) { session.begin() }
                    .toolPrimaryAction(when: !session.isCurrent || session.report?.fit.valid != true)
                    .disabled(locked || !session.canReview).accessibilityIdentifier("spcc.run")
                    .help((text("选择有效响应和星表，任务结束后可校准", "Choose valid response and catalog files and wait for the current task")) + (((!session.isCurrent || session.report?.fit.valid != true) && !locked) ? (zh ? "（Return）" : " (Return)") : ""))
                Button(text("保存检查结果…", "Save review…")) { save(use: false) }.disabled(locked || !session.isCurrent).accessibilityIdentifier("spcc.save")
                    .help(text("完成当前设置的检查后可保存，失败证据也会保留", "Complete a review with current settings before saving; failed-fit evidence is retained"))
                Button(text("保存并使用…", "Save & use result…")) { save(use: true) }
                    .toolPrimaryAction(when: session.isCurrent && session.report?.fit.valid == true)
                    .disabled(locked || !session.isCurrent || session.report?.fit.valid != true)
                    .help((text("当前设置通过校准检查后可保存并使用", "Current settings must pass calibration checks before saving and using the result")) + ((session.isCurrent && session.report?.fit.valid == true && !locked) ? (zh ? "（Return）" : " (Return)") : "")).accessibilityIdentifier("spcc.use")
                }
            }
        }
            .interactiveDismissDisabled(locked)
            .sheet(isPresented: $libraryPresented) {
                SpectralProfileLibraryView(chinese: zh, library: SpectralProfileLibrary()) { session.chooseProfile($0.url, name: $0.inspection.profile.name) }
            }
            .sheet(isPresented: $gaiaPresented) {
                GaiaCatalogDownloadView(source: session.source, chinese: zh) { session.chooseCatalog($0); selected = nil }
            }
            .onDisappear { let pending = operation; pending?.cancel(); Task { await pending?.value; session.close() } }
    }
    private var preview: some View {
        VStack(spacing: 8) {
            HStack {
                Picker(text("对比", "Compare"), selection: Binding(get: { showingBefore }, set: { before = $0 })) {
                    Text(text("校准前", "Before")).tag(true); Text(text("校准后", "After")).tag(false)
                }.pickerStyle(.segmented).disabled(!canCompare).help(text("校准检查通过且预览就绪后可对比", "Comparison is available after calibration passes and its preview is ready")).accessibilityIdentifier("spcc.compare")
                Toggle(text("星点", "Stars"), isOn: $showStars).toggleStyle(.button).accessibilityIdentifier("spcc.markers")
            }
            if let report = session.report, let image = showingBefore ? session.beforeImage : session.afterImage {
                SpectralCalibrationCanvas(report: report, image: image, showStars: showStars, selected: $selected)
                if report.fit.valid {
                    SpectralResidualPlot(report: report, before: showingBefore, selected: selected).frame(height: 115)
                }
            } else {
                ContentUnavailableView(text("检查恒星颜色与设备响应", "Review star colors and system response"), systemImage: "star.leadinghalf.filled",
                    description: Text(text("选择离线响应配置和星表后，点击“校准并检查”。", "Choose an offline response profile and catalog, then calibrate and review."))).frame(maxHeight: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var inputs: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(text("响应配置库…", "Response library…")) { libraryPresented = true }.accessibilityIdentifier("spcc.library.open")
            HStack { Button(text("响应配置…", "Response profile…")) { chooseData(profile: true) }.accessibilityIdentifier("spcc.profile"); Text(session.profileName ?? session.profile?.lastPathComponent ?? text("未选择", "Not selected")).lineLimit(2).font(.caption).help(session.profile?.path ?? "") }
            HStack { Button(text("光谱星表…", "Spectral catalog…")) { chooseData(profile: false) }.accessibilityIdentifier("spcc.catalog"); Text(session.catalog?.lastPathComponent ?? text("未选择", "Not selected")).lineLimit(1).font(.caption) }
            Button(text("获取 Gaia 光谱星表…", "Get Gaia spectral catalog…")) { gaiaPresented = true }.accessibilityIdentifier("spcc.gaia.open")
            DisclosureGroup(text("孔径与质量设置", "Aperture & quality")) {
                VStack(spacing: 5) {
                    number(text("孔径半径 (px)", "Aperture radius (px)"), \.radius, "radius")
                    number(text("背景内半径", "Sky inner radius"), \.skyInner, "sky-inner")
                    number(text("背景外半径", "Sky outer radius"), \.skyOuter, "sky-outer")
                    number(text("最低单通道信噪比", "Minimum channel SNR"), \.minSNR, "snr")
                    number(text("饱和值（0 = 未知）", "Saturation (0 = unknown)"), \.saturation, "saturation")
                }.padding(.top, 5)
            }.font(.caption)
            HStack {
                if !session.settings.excluded.isEmpty { Button(text("取消全部排除", "Clear exclusions")) { session.settings.excluded = [] } }
            }
        }
    }
    private func number(_ title: String, _ key: WritableKeyPath<SpectralCalibrationSettings, Double>, _ id: String) -> some View {
        HStack { Text(title); Spacer(); TextField(title, value: Binding(get: { session.settings[keyPath: key] }, set: { session.settings[keyPath: key] = $0 }), format: .number.precision(.fractionLength(0...3))).frame(width: 75).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).accessibilityIdentifier("spcc."+id) }
    }
    private func summary(_ r: SpectralCalibrationReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(r.fit.valid ? text("校准检查通过", "Passed current quality limits") : text("校准检查未通过", "Calibration did not pass")).font(.subheadline.bold()).foregroundStyle(r.fit.valid ? Color.primary : PhotonStackTheme.warning)
            Text(text("拟合 \(r.fit.training) · 留出 \(r.fit.validation) · 覆盖 \(r.fit.regions)/16 区", "Fit \(r.fit.training) · Held out \(r.fit.validation) · Regions \(r.fit.regions)/16")).font(.caption)
            if r.fit.valid {
                Text("RGB " + triplet(r.fit.gains)).font(.caption).monospacedDigit()
            } else {
                Text(r.fit.reason == "Held-out colors do not support the selected spectral response and a single multiplicative calibration"
                     ? text("留出恒星的颜色残差过大，当前响应配置与统一通道增益未通过验证。", r.fit.reason)
                     : r.fit.reason).font(.caption).foregroundStyle(PhotonStackTheme.warning).textSelection(.enabled)
            }
            Text("P90 ln(R/G), ln(B/G): " + [r.fit.validationP90[0],r.fit.validationP90[2]].map { $0.map { String(format:"%.4f",$0) } ?? "—" }.joined(separator: " / ")
                 + String(format: " · ≤ %.4f", r.options.maxValidationLogError)).font(.caption2).monospacedDigit().textSelection(.enabled)
            DisclosureGroup(text("响应与来源", "Response & provenance")) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.profile.name + " · " + r.profile.quality)
                    Text(text("白参考：", "White: ")+r.profile.whiteName)
                    Text(r.catalog.name + String(format:" · J%.5f", r.catalog.epoch))
                    Text(r.profile.provenance); Text(r.profile.whiteProvenance); Text(r.catalog.provenance)
                    Text(r.profile.license); Text(r.profile.whiteLicense); Text(r.catalog.license)
                    Text(String(format: "P90 ≤ %.3f · Δ aperture ≤ %.3f · spectral error ≤ %.3f", r.options.maxValidationLogError, r.options.maxApertureColorChange, r.options.maxRelativeSpectralError))
                }.font(.caption2).textSelection(.enabled)
            }.font(.caption)
            if let model = r.profile.narrowband {
                Text(model.title(chinese: zh) + text(" · 名义通带近似；恒星平衡不等于 HOO / SHO 艺术混色。", " · Nominal passbands; stellar balance is separate from artistic HOO / SHO mixing.")).font(.caption2).foregroundStyle(PhotonStackTheme.warning)
                Text(zip(model.centers, model.widths).map { String(format: "%.2f / %.2f nm", $0.0, $0.1) }.joined(separator: " · ")).font(.caption2).monospacedDigit()
            }
            if r.profile.quality != "measured" { Text(text("当前响应为近似或模拟配置，不等同于整机实测响应。", "Approximate or synthetic response; not a measured full optical system.")).font(.caption2).foregroundStyle(PhotonStackTheme.warning) }
            Text(text("通过拟合不代表已验证仪器响应或绝对星色精度。", "Passing the fit does not verify the response or absolute color accuracy.")).font(.caption2).foregroundStyle(.secondary)
        }
    }
    private func starList(_ r: SpectralCalibrationReport) -> some View {
        let rows = r.stars.filter { (query.isEmpty || $0.id.localizedCaseInsensitiveContains(query)) && (filter == "all" || (filter == "used" ? $0.used : !$0.used)) }
        return VStack(spacing: 5) {
            HStack {
                TextField(text("搜索星表 ID", "Search catalog ID"), text: $query).textFieldStyle(.roundedBorder).accessibilityIdentifier("spcc.search")
                Picker("", selection: $filter) { Text(text("全部", "All")).tag("all"); Text(text("采用", "Used")).tag("used"); Text(text("剔除", "Rejected")).tag("rejected") }.frame(width: 90)
            }
            List(rows, selection: $selected) { star in
                HStack {
                    Circle().fill(spectralStarColor(star)).frame(width: 6, height: 6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(star.id).font(.caption).lineLimit(1)
                        Text(spectralStarStatus(star.status, chinese: zh)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if session.settings.excluded.contains(star.id) { Image(systemName: "minus.circle").foregroundStyle(PhotonStackTheme.warning) }
                }.tag(star.id)
            }.listStyle(.bordered).frame(minHeight: 110).accessibilityIdentifier("spcc.stars")
        }
    }
    private func triplet(_ values: [Double?]) -> String { values.map { $0.map { String(format:"%.4g",$0) } ?? "—" }.joined(separator: " / ") }
    private func detail(_ s: SpectralCalibrationReport.Star) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(s.id).font(.caption.bold()).textSelection(.enabled)
            Text(spectralStarStatus(s.status, chinese: zh)).font(.caption)
            if s.photometry.valid {
                Text("SNR RGB " + triplet(s.photometry.snr)).font(.caption2).monospacedDigit()
                if let residual = s.residual { Text(text("对数残差 ", "Log residual ")+triplet(residual)).font(.caption2).monospacedDigit() }
                Text(text("扩大孔径颜色差 ", "Expanded-aperture color change ")+triplet(s.apertureColorChange)).font(.caption2)
            }
            Toggle(text("手动排除此星", "Exclude this star"), isOn: Binding(get: { session.settings.excluded.contains(s.id) }, set: { session.exclude(s.id, $0) })).disabled(locked || !session.canExclude).help(text("任务结束且有可编辑的当前星点证据后可排除", "Exclusions require editable current star evidence and no active task")).font(.caption).accessibilityIdentifier("spcc.exclude")
        }
    }
    private func chooseSource() {
        let p = NSOpenPanel(); p.allowedContentTypes = [UTType(filenameExtension:"fits") ?? .data, UTType(filenameExtension:"fit") ?? .data]
        if p.runModal() == .OK, let url = p.url { session.chooseSource(url); selected = nil; saved = nil }
    }
    private func chooseData(profile: Bool) {
        let p = NSOpenPanel(); p.allowedContentTypes = [.plainText]; p.message = profile ? text("选择 PhotonStack 光谱响应配置 profile.txt", "Choose a PhotonStack response profile.txt") : text("选择传播至拍摄日期的光谱星表 catalog.txt", "Choose a spectral catalog.txt propagated to the observation epoch")
        if p.runModal() == .OK, let url = p.url { if profile { session.chooseProfile(url) } else { session.chooseCatalog(url); selected = nil } }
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
                if use, let image { model.showDerivedImage(image); dismiss() }
            } catch is CancellationError { } catch { if !Task.isCancelled { session.error = error.localizedDescription } }
        }
    }
}
