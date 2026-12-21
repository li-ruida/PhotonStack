import AppKit
import PhotonStackAppCore
import SwiftUI

struct CalibrationStackPlannerView: View {
    let library: CalibrationLibrary
    let zh: Bool
    var draft: CalibrationJobDraft?
    var sources: [CalibrationStackSource] = []
    var existing: CalibrationBatch?
    var accept: ((CalibrationStackGrouping, [CalibrationStackSource]) -> Void)?
    @State private var settings = CalibrationStackGrouping(lightLimit: DeepSkyLightLimit.current)
    @State private var additional: [CalibrationStackSource] = []
    @State private var planner: CalibrationStackPlanner?
    @State private var rows: [CalibrationStackPreview] = []
    @State private var problem: String?
    @State private var loading = true
    @State private var additionalURL: URL?
    @Environment(\.dismiss) private var dismiss

    private func t(_ zh: String, _ en: String) -> String { self.zh ? zh : en }
    private var canAccept: Bool {
        !loading && problem == nil && (existing == nil || !additional.isEmpty) &&
            (try? CalibrationStackPlanner.items(rows, settings: settings)) != nil
    }
    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker(t("日期", "Dates"), selection: $settings.night) {
                    Text(t("合并兼容夜晚", "Combine matching nights")).tag(CalibrationStackGrouping.Night.merge)
                    Text(t("按 UTC 日期", "UTC date")).tag(CalibrationStackGrouping.Night.utc)
                    Text(t("按观测夜", "Observing night")).tag(CalibrationStackGrouping.Night.observing)
                }.frame(width: 225)
                if settings.night == .observing {
                    Stepper("UTC \(String(format: "%+.2f", Double(settings.utcOffsetMinutes) / 60)) h · " + t("正午换日", "noon boundary"),
                            value: $settings.utcOffsetMinutes, in: -720...840, step: 15)
                    Spacer()
                }
                Spacer()
                if draft == nil {
                    Button(t("追加校准任务…", "Add calibration job…")) {
                        let panel = NativeFilePanels.makeImportFolderPanel(message: t("选择另一晚的校准任务文件夹，内含 job.txt。", "Choose another calibration job containing job.txt."))
                        if panel.runModal() == .OK { additionalURL = panel.url }
                    }.accessibilityIdentifier("calibration.plan-add")
                }
            }
            HStack {
                Toggle(t("母版不同分开", "Split by masters"), isOn: $settings.splitMasters)
                if draft == nil { Toggle(t("按任务分开", "Split by job"), isOn: $settings.splitJobs) }
                Toggle(t("超过 \(settings.splitLimit) 帧均分为独立栈", "Balance >\(settings.splitLimit) into separate stacks"), isOn: $settings.splitLarge)
                Toggle(t("暂存不足 3 帧的组", "Hold groups under 3"), isOn: $settings.holdShort)
            }.toggleStyle(.checkbox)
        }.disabled(loading)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("分栈预演", "Review stack plan")).font(.headline)
            Text(t("同目标、滤镜、曝光、设备和光路才能合栈。面板标签不同或解算中心相隔超过短边 15% 时分开。中心仅作预判，实际重叠与参考帧在配准后确定。",
                   "Match target, filter, exposure, sensor and optics. Separate panel IDs and solved centers >15% of the short field apart. Registration determines actual overlap and reference."))
                .font(.callout).foregroundStyle(.secondary)
            options
            if loading { ProgressView(t("正在核验帧与分组…", "Verifying exposures and groups…")) }
            if let problem { Text(problem).foregroundStyle(PhotonStackTheme.error).textSelection(.enabled) }
            if !additional.isEmpty {
                HStack {
                    Text(t("已追加 \(additional.count) 个任务", "Added \(additional.count) jobs"))
                        .help(additional.map(\.directory).joined(separator: "\n"))
                    Button(t("移除上一个", "Undo last")) {
                        additional.removeLast()
                        additionalURL = nil
                        refreshID = UUID()
                    }.disabled(loading)
                }
            }
            List(rows) { row in
                CalibrationStackPreviewRow(row: row, zh: zh, settings: settings, reused:
                    existing?.items.contains { $0.status == "complete" && $0.matches(row.item) } == true)
            }.listStyle(.bordered)
            Text(t("计划 \(rows.filter(\.valid).count) 栈 · 暂存或待调整 \(rows.filter { !$0.valid }.count) 组",
                   "\(rows.filter(\.valid).count) stacks · \(rows.filter { !$0.valid }.count) held or requiring review"))
                .font(.callout)
            if existing != nil {
                Text(t("旧记录与结果保留。输入未变的已完成组会复用，其余需重新堆栈、配准和合色。", "Old journals and results stay intact. Unchanged completed groups are reused. Restack changed groups, then repeat registration and composition."))
                    .font(.caption)
            } else if draft != nil {
                Text(t("这是校准前的估计。完成校准或保存部分进度后，可在「校准与分组堆栈」确认设置。", "Estimate before calibration. Confirm settings under Calibration and grouped stacking after saving a complete or partial job."))
                    .font(.caption)
            }
            HStack {
                Button(t("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let accept {
                    Button(existing == nil ? t("保存分栈计划…", "Save plan…") : t("保存追加计划", "Save extended plan")) {
                        accept(settings, additional)
                        dismiss()
                    }.disabled(!canAccept).keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("calibration.plan-save")
                }
            }
        }.padding(18).frame(width: 760, height: 560)
            .onAppear { if let grouping = existing?.grouping { settings = grouping } }
            .onChange(of: settings) { _, value in rows = planner?.preview(value) ?? [] }
            .onChange(of: additionalURL) { _, value in if value != nil { refreshID = UUID() } }
            .task(id: refreshID) { await refresh() }
    }
    @State private var refreshID = UUID()
    private func refresh() async {
        loading = true; problem = nil
        defer { loading = false; additionalURL = nil }
        do {
            if let draft { planner = try await library.draftPlanner(draft) }
            else {
                var candidates = additional
                if let url = additionalURL {
                    let job = try await library.inspectCalibration(url)
                    candidates.append(.init(directory: try CalibrationAcquisition.canonicalPath(url), jobSHA: job.jobSHA))
                }
                let plans = try await library.stackPlans(sources + candidates)
                planner = try CalibrationStackPlanner(plans: plans)
                additional = candidates
            }
            rows = planner?.preview(settings) ?? []
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }
}

private struct CalibrationStackPreviewRow: View {
    let row: CalibrationStackPreview
    let zh: Bool
    let settings: CalibrationStackGrouping
    let reused: Bool
    private func t(_ zh: String, _ en: String) -> String { self.zh ? zh : en }
    var body: some View {
        let count = row.rows.count
        let masterSets = Set(row.rows.map(\.masters)).count
        let jobs = Set(row.rows.map(\.job)).count
        let pixels = Double(row.a.width) * Double(row.a.height)
        let bytes = Int64(min(9e18, pixels * (Double(count) * 8 + 40)))
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let dates = row.nights.prefix(3).joined(separator: ", ") + (row.nights.count > 3 ? "…" : "")
        let mono = row.a.text["sampling"] == "mono"
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.title).font(.headline)
                Spacer()
                Text("\(count) × \(row.seconds.formatted()) s · \((row.seconds * Double(count)).formatted()) s").monospacedDigit()
            }
            Text(dates + " · " + t("\(jobs) 个任务 · \(masterSets) 套母版 · 约 \(size) · ", "\(jobs) jobs · \(masterSets) master sets · ~\(size) · ") + (mono ? "RGB + MONO" : "RGB"))
                .font(.caption).foregroundStyle(.secondary)
                .help(row.rows.prefix(12).map { $0.evidence.acquisition.path }.joined(separator: "\n"))
            if let p = row.rows.first?.evidence.pointing, p.count == 3 {
                Text(String(format: "ICRS %.5f°  %+.5f°", p[0], p[1])).font(.caption)
            } else if row.panel == nil {
                Text(t("未知指向，请核对构图；不同面板可按任务分开。", "Unknown pointing. Confirm framing or separate panels by job.")).font(.caption).foregroundStyle(PhotonStackTheme.warning)
            }
            if !row.validMetadata {
                Text(t("检查分配、缺失字段或面板标记冲突。", "Review assignments, missing metadata or conflicting panel IDs.")).foregroundStyle(PhotonStackTheme.error)
            } else if count > settings.splitLimit || count < 3 {
                Text(count < 3 ? (settings.holdShort ? t("暂存，追加观测夜后再核对", "Held until another night is added") : t("至少 3 帧，请追加或暂存", "Add more frames or hold this group (minimum 3)")) :
                    t("每栈最多 \(settings.splitLimit) 帧，可选择均分独立输出。", "Limit \(settings.splitLimit) per stack. Enable separate balanced outputs.")).foregroundStyle(PhotonStackTheme.warning)
            } else if reused { Text(t("可复用已核验的结果", "Can reuse verified result")).font(.caption) }
        }.padding(.vertical, 4)
    }
}
