import AppKit
import SwiftUI
import PhotonStackProcessing

struct GaiaCatalogDownloadView: View {
    let source: URL
    let chinese: Bool
    let use: (URL) -> Void
    private let service: any ProcessingService = CLIProcessingService.makeDefault()
    private let downloader = GaiaSpectralDownload()
    @Environment(\.dismiss) private var dismiss
    @State private var field: GaiaSpectralField?
    @State private var query = GaiaSpectralQuery()
    @State private var result: GaiaSpectralDownload.Result?
    @State private var progress: GaiaSpectralDownload.Progress?
    @State private var operation: Task<Void, Never>?
    @State private var error: String?
    @State private var refresh = false
    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var current: Bool { result?.manifest.field == field && result?.manifest.query == query && result != nil }
    var body: some View {
        ToolSheetShell(id: "gaia-catalog", title: t("获取 Gaia 光谱星表", "Get Gaia spectral catalog"), size: .standard, chinese: chinese, busy: operation != nil, onClose: { dismiss() }) {
            HStack {
                Spacer()
                Button(t("打开已保存数据…", "Open saved data…")) { reopen() }.disabled(operation != nil || field == nil).help(t("等待母片坐标读取完成及当前任务结束", "Wait for the master WCS to load and for the current task to finish")).accessibilityIdentifier("gaia.reopen")
            }
            Text(source.lastPathComponent).font(.caption).foregroundStyle(.secondary)
        } content: {
            ScrollView {
            VStack(alignment: .leading, spacing: 14) {
            if let field {
                Text(String(format: t("ICRS 中心 %.5f° / %+.5f° · 视场包围半径 %.3f°", "ICRS center %.5f° / %+.5f° · Field bounding radius %.3f°"), field.ra, field.dec, field.radius)).font(.caption).monospacedDigit()
            } else if operation != nil {
                Text(t("读取线性母片与天球坐标…", "Reading the linear master and WCS…")).font(.caption)
            } else {
                Text(t("需要带有效天球坐标的线性 RGB 母片。", "A linear RGB master with valid WCS is required."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 12) {
                TextField(t("拍摄时间（UTC）", "Observation time (UTC)"), text: $query.observationUTC, prompt: Text("YYYY-MM-DDTHH:mm:ss"))
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("gaia.date")
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t("最亮 G 星等", "Brightest G magnitude")).font(.caption)
                        TextField(t("最亮 G 星等", "Brightest G magnitude"), value: $query.minimumMagnitude, format: .number)
                            .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("gaia.minimum")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t("最暗 G 星等", "Faintest G magnitude")).font(.caption)
                        TextField(t("最暗 G 星等", "Faintest G magnitude"), value: $query.maximumMagnitude, format: .number)
                            .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("gaia.maximum")
                    }
                }
                Stepper(t("候选上限：\(query.maximumStars)", "Candidate limit: \(query.maximumStars)"), value: $query.maximumStars, in: 20...1000, step: 20)
                    .accessibilityIdentifier("gaia.limit")
                Toggle(t("重新联网获取（不复用缓存）", "Download fresh data (bypass cache)"), isOn: $refresh).accessibilityIdentifier("gaia.refresh")
            }.disabled(operation != nil).help(operation != nil ? t("任务进行中，请等待或取消任务", "A task is running; wait or cancel it") : "")
            Text(t("向 Gaia 查询星表和光谱，照片不上传。下载后可离线使用。", "Queries send field coordinates, magnitude limits and source IDs to ESA Gaia. Photos remain local. Original tables, spectra, query parameters and digests are saved together for offline reuse.")).font(.caption).foregroundStyle(.secondary)
            if let result {
                VStack(alignment: .leading, spacing: 5) {
                    Text(t("已保存 \(result.manifest.count) 颗光谱星 · 跳过 \(result.manifest.skipped.count) 颗", "Saved \(result.manifest.count) spectral stars · Skipped \(result.manifest.skipped.count)")).font(.subheadline.bold())
                    Text(String(format: "J%.8f · %d × 336–1020 nm", result.manifest.query.epoch ?? 0, 343)).font(.caption).monospacedDigit()
                    if result.manifest.limited { Text(t("达到候选数量上限，仅选取当前范围内较亮的恒星。可提高上限后重新下载。", "Candidate limit reached; this contains the brightest subset. Increase the limit to retrieve more.")).font(.caption).foregroundStyle(PhotonStackTheme.warning) }
                    if !result.manifest.skipped.isEmpty {
                        DisclosureGroup(t("跳过原因", "Skipped sources")) {
                            ScrollView { VStack(alignment: .leading) { ForEach(result.manifest.skipped, id: \.id) { s in Text(s.id + " · " + reason(s.reason)).font(.caption).textSelection(.enabled) } } }.frame(maxHeight: 80)
                        }.font(.caption)
                    }
                    Button(t("查看数据文件夹", "Show data folder")) { NSWorkspace.shared.activateFileViewerSelecting([result.directory]) }
                    if !current { Text(t("查询条件已改变，请重新下载或重开保存的数据。", "Query settings changed; download again or reopen saved data.")).font(.caption).foregroundStyle(PhotonStackTheme.warning) }
                }
            }
            DisclosureGroup(t("关于此方法", "About this method")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(t("填写拍摄时间（UTC），用于修正星位。只填日期时按当天 00:00 计算。", "Enter a representative observation time for this master. A date alone means midnight UTC. It propagates J2016.0 positions to the observation epoch; dates are not inferred from filenames or today's date.")).font(.caption).foregroundStyle(.secondary)
                }
            }.font(.caption)
            }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
            if let error {
                let summary = ProcessingFailureSummary.message(error, chinese: chinese)
                StatusBanner(kind: .error, message: summary, chinese: chinese, details: summary == error ? nil : error)
            }
            HStack(spacing: 10) {
                if operation != nil {
                    ProgressView().controlSize(.small)
                    if let progress {
                        VStack(alignment: .leading) {
                            Text(t("请求 \(progress.completed)/\(progress.total) · 缓存 \(progress.cacheHits)", "Requests \(progress.completed)/\(progress.total) · Cached \(progress.cacheHits)"))
                            Text(t("已接收 \(progress.receivedBytes / 1024) KB · 重试 \(progress.retries)", "Received \(progress.receivedBytes / 1024) KB · Retries \(progress.retries)"))
                        }.font(.caption).monospacedDigit()
                    }
                    Button(t("取消任务", "Cancel task")) { operation?.cancel() }.keyboardShortcut(".", modifiers: .command).accessibilityIdentifier("gaia.cancel")
                }
                Spacer()
                Button(t("查询并保存…", "Query & save…")) { download() }.disabled(operation != nil || field == nil || !query.valid).accessibilityIdentifier("gaia.download").toolPrimaryAction(when: !current)
                    .help((t("读取有效 WCS 并填写有效时间和查询条件后可下载", "Read valid WCS and enter a valid observation time and query before downloading")) + ((!current && operation == nil) ? (chinese ? "（Return）" : " (Return)") : ""))
                Button(t("使用此星表", "Use catalog")) {
                    guard let result, let field else { return }
                    perform { let checked = try await downloader.reopen(result.directory, source: source, field: field); use(checked.directory.appendingPathComponent("catalog.txt")); dismiss() }
                }.toolPrimaryAction(when: current).disabled(operation != nil || !current)
                    .help((t("下载或重开与当前查询条件一致的星表", "Download or reopen a catalog matching current query settings")) + ((current && operation == nil) ? (chinese ? "（Return）" : " (Return)") : "")).accessibilityIdentifier("gaia.use")
            }
            }
        }
            .interactiveDismissDisabled(operation != nil)
            .task { perform { field = try await GaiaSpectralField.read(source, service: service) } }
            .onDisappear { operation?.cancel() }
    }
    private func reason(_ value: String) -> String {
        switch value {
        case "proper-motion-missing": t("缺少自行", "Missing proper motion")
        case "proper-motion-outside-query-margin": t("自行超出查询边界约定", "Proper motion exceeds query margin")
        default: t("未返回光谱", "Spectrum not returned")
        }
    }
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }; error = nil
        operation = Task { defer { operation = nil }; do { try await action() } catch is CancellationError {} catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        } }
    }
    private func folder(_ message: String) -> URL? {
        let p = NSOpenPanel(); p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true; p.message = message
        return p.runModal() == .OK ? p.url : nil
    }
    private func download() {
        guard let field, let parent = folder(t("选择数据保存位置，将创建新的 Gaia 数据文件夹。", "Choose a location for a new Gaia data folder.")) else { return }
        let destination = parent.appendingPathComponent("GaiaCatalog-" + UUID().uuidString.prefix(8)), requested = query
        perform {
            result = try await downloader.download(source: source, field: field, query: requested, to: destination, refresh: refresh) { value in
                await MainActor.run { progress = value }
            }
        }
    }
    private func reopen() {
        guard let field, let directory = folder(t("选择包含 query.json 的 Gaia 数据文件夹。", "Choose a Gaia data folder containing query.json.")) else { return }
        perform { let loaded = try await downloader.reopen(directory, source: source, field: field); result = loaded; query = loaded.manifest.query }
    }
}
