import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

struct DeepSkyPreflightView: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var expanded = false
    @State private var inspection: DeepSkyResourcePlan?
    @State private var completedRequest: Request?
    @State private var lastAttempt: Request?
    @State private var refresh = 0
    @State private var checking = false
    @State private var error: String?
    @State private var viewportHeight: CGFloat = 128
    private var chinese: Bool { model.language == .simplifiedChinese }
    struct Request: Equatable, Sendable {
        let projectID: UUID
        let schema: DeepSkySchema?
        let assets: [PhotonStackAsset]
        let settings: DeepSkySettings
        let destination: URL
        let backend: DeepSkyComputeBackend
        let refresh: Int

        init(project: PhotonStackProject, schema: DeepSkySchema?, destination: URL, refresh: Int,
             backend: DeepSkyComputeBackend = .automatic) {
            projectID = project.id
            self.schema = schema
            assets = project.assets
            var parameters = project.deepSkySettings ?? DeepSkySettings()
            parameters.lastReport = nil
            settings = parameters
            self.destination = destination
            self.backend = backend
            self.refresh = refresh
        }

        func debouncesChanges(after previous: Self?) -> Bool {
            guard let previous else { return false }
            return previous != self && previous.projectID == projectID && previous.refresh == refresh && previous.schema != nil
        }

        // Run fresh path resolution on the generic executor. The main actor
        // only takes a value snapshot, even for projects on external volumes.
        nonisolated func prepareRecipe() async throws -> String {
            try Task.checkCancellation()
            guard let schema else { throw DeepSkyRecipeError.unsupportedVersion }
            let lights = assets.compactMap { $0.role == .light ? $0.originalURL : nil }
            let recipe = try settings.includingCalibrationAssets(assets).recipe(schema: schema, inputs: lights)
            try Task.checkCancellation()
            return recipe
        }

        @MainActor
        func inspect(after previous: Self?, using check: (String, URL) async throws -> DeepSkyResourcePlan) async throws -> DeepSkyResourcePlan {
            // Coalesce automatic edits. Opening and explicitly refreshing
            // the popover should start the header check immediately.
            if debouncesChanges(after: previous) { try await Task.sleep(for: .milliseconds(350)) }
            let recipe = try await prepareRecipe()
            try Task.checkCancellation()
            let plan = try await check(recipe, destination)
            try Task.checkCancellation()
            return plan
        }
    }
    var body: some View {
        // The full-workflow estimate opens every input header. The closed
        // popover must not construct a recipe or start any of that I/O.
        let destination = model.deepSkyWorkingDirectory
        let configuration = Request(project: model.project, schema: model.deepSkySchema, destination: destination,
                                    refresh: refresh, backend: model.computeBackend)
        let request = expanded && !model.isProcessing ? configuration : nil
        let currentPlan = completedRequest == configuration ? inspection : nil
        let issues = currentPlan.map { $0.issues.count + ($0.diskSpaceNeedsAttention ? 1 : 0) }
            ?? (completedRequest == configuration && error != nil ? 1 : 0)
        let hasLights = model.project.assets.contains { $0.role == .light }
        Button { expanded.toggle() } label: {
            HStack(spacing: 5) {
                Label(chinese ? "预检" : "Preflight", systemImage: issues > 0 ? "exclamationmark.triangle" : "checklist")
                if issues > 0 { Text("\(issues)").monospacedDigit() }
            }
            .foregroundStyle(issues > 0 ? PhotonStackTheme.warning : PhotonStackTheme.textPrimary)
        }
        .disabled(model.isProcessing || !hasLights)
        .help(model.isProcessing ? (chinese ? "任务进行中" : "A task is running") :
              !hasLights ? (chinese ? "请先导入亮场" : "Import light frames first") :
              (chinese ? "检查文件头与磁盘空间；徽标为最近检查的快照" : "Check headers and disk space; the badge reflects the last check"))
        .accessibilityIdentifier("deep-sky.preflight")
        .popover(isPresented: $expanded, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(chinese ? "完整堆栈资源估算" : "Full workflow estimate").font(.headline)
                    Spacer()
                    if checking { ProgressView().controlSize(.small) }
                }
                if let error, !checking, completedRequest == request {
                    StatusBanner(kind: .warning, message: error, chinese: chinese)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let plan = currentPlan {
                            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                                GridRow {
                                    metric(chinese ? "已统计的原片大小" : "Source files checked", value: bytes(plan.sourceBytes), identifier: "source")
                                    metric(chinese ? "临时文件估算" : "Temporary estimate", value: bytes(plan.temporaryBytes), identifier: "temporary")
                                }
                                GridRow {
                                    metric(chinese ? "结果文件估算" : "Estimated output size", value: bytes(plan.productBytes), identifier: "output")
                                    metric(chinese ? "磁盘可用" : "Disk available", value: bytes(plan.availableBytes), identifier: "available")
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            if let execution = plan.executionPlan {
                                Text(execution.summary(chinese: chinese))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("deep-sky.preflight-execution")
                            }
                            if plan.streaming == true {
                                Text(chinese ? "逐帧合并，临时估算已排除整组配准副本。" :
                                     "Streaming integration. No full registered sequence is included in temporary storage.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if plan.monoProducts == true {
                                Text(chinese ? "已计入单色科学母片和覆盖图。" :
                                     "Output includes a monochrome science master and coverage map.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(chinese
                                ? "已读取 \(plan.inspectedCount) / \(plan.lightCount + plan.calibrationCount) 个文件头；容量为此次检查的快照。"
                                : "Read \(plan.inspectedCount) / \(plan.lightCount + plan.calibrationCount) headers; capacity is a snapshot from this check.")
                                .foregroundStyle(.secondary).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("deep-sky.preflight.completed")
                            DisclosureGroup(chinese ? "关于此估算" : "About this estimate") {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(chinese
                                        ? "堆栈主要缓冲区约 \(bytes(plan.stackBufferBytes))；筛片采样图约 \(bytes(plan.assessmentSampleBytes))。解码、配准、背景拟合及降噪还需要额外内存。"
                                        : "Main stack buffers ≈ \(bytes(plan.stackBufferBytes)); assessment samples ≈ \(bytes(plan.assessmentSampleBytes)). Decoding, registration, background fitting and denoising require additional memory.")
                                    Text(chinese
                                        ? "覆盖分析、堆栈及后期全流程，非单独分析或复用母片的需求。按全部亮场、未裁切尺寸，含 10% 余量及 64 MiB 保留。文件头检查不代表像素解码或校准匹配已通过；实际占用可能变化。"
                                        : "Covers analysis, stacking and finishing, not analysis alone or master reuse. Uses all lights and uncropped dimensions, with 10% headroom and a 64 MiB reserve. Headers do not verify pixel decoding or calibration compatibility; actual usage can vary.")
                                }.foregroundStyle(.secondary).padding(.top, 6)
                            }
                            .accessibilityIdentifier("deep-sky.preflight.method")
                            if plan.diskSpaceNeedsAttention {
                                Label(chinese ? "可用空间低于完整流程规划值，请在完整堆栈前整理空间或更换项目位置。" : "Available space is below the full-workflow estimate. Free space or move the project before a full stack.", systemImage: "externaldrive.badge.exclamationmark")
                                    .foregroundStyle(PhotonStackTheme.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            ForEach(Array(plan.issues.enumerated()), id: \.offset) { _, issue in
                                Label(issueText(issue), systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(PhotonStackTheme.warning).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .help(issue.path + "\n" + issue.message)
                            }
                        } else {
                            Text(summary(plan: nil, request: request)).foregroundStyle(.secondary)
                        }
                    }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { geometry in
                            min(240, max(128, ceil(geometry.size.height)))
                        } action: { viewportHeight = $0 }
                }
                // Reserve space for the metrics before the header check finishes.
                // A maximum alone lets AppKit retain the one-line loading height.
                .frame(height: viewportHeight)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("deep-sky.preflight.content")
                Divider()
                HStack(alignment: .center) {
                    Text((chinese ? "工作目录：" : "Work directory: ") + destination.path)
                        .font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).help(destination.path)
                    Spacer(minLength: 8)
                    Button(chinese ? "重新检查" : "Check again") { refresh += 1 }
                        .disabled(checking || request?.schema == nil)
                        .help(checking ? (chinese ? "正在读取文件头" : "Reading headers") :
                              request?.schema == nil ? (chinese ? "处理参数尚未就绪或需要修正" : "Settings are not ready or need correction") :
                              (chinese ? "重新读取文件头与可用空间" : "Read headers and available space again"))
                        .accessibilityIdentifier("deep-sky.preflight-refresh")
                }
            }.padding(16).frame(width: 460)
                .onExitCommand { expanded = false }
        }
        .background { ReviewPopoverEscapeGuard(isPresented: $expanded).frame(width: 0, height: 0) }
        .task(id: request) {
            guard let request, request.schema != nil else { lastAttempt = nil; checking = false; return }
            let previous = lastAttempt
            lastAttempt = request
            guard completedRequest != request else { checking = false; return }
            checking = true; completedRequest = nil; inspection = nil; error = nil
            do {
                let value = try await request.inspect(after: previous) { recipe, destination in
                    try await model.inspectDeepSkyResources(recipe: recipe, destination: destination, backend: request.backend)
                }
                try Task.checkCancellation()
                inspection = value; completedRequest = request; checking = false
            } catch is CancellationError {
                // A replacement task owns loading; closing retains only completed snapshots.
            } catch {
                guard !Task.isCancelled else { return }
                self.error = chinese ? "暂时无法估算资源：\(model.processingErrorMessage(error))" : "Resource estimate unavailable: \(model.processingErrorMessage(error))"
                completedRequest = request; checking = false
            }
        }
        .onChange(of: configuration) { _, updated in
            if let completedRequest, completedRequest != updated {
                self.completedRequest = nil; inspection = nil; error = nil
            }
        }
        .onChange(of: model.isProcessing) { _, busy in if busy { expanded = false } }
    }

    private func summary(plan: DeepSkyResourcePlan?, request: Request?) -> String {
        guard let request else { return chinese ? "展开检查文件头与磁盘空间" : "Expand to check headers and disk space" }
        if let plan {
            if !plan.issues.isEmpty { return chinese ? "\(plan.issues.count) 项需要检查" : "\(plan.issues.count) items to review" }
            return chinese ? "规划空间约 \(bytes(plan.plannedDiskBytes)) · 可用 \(bytes(plan.availableBytes))"
                : "Plan ≈ \(bytes(plan.plannedDiskBytes)) · \(bytes(plan.availableBytes)) available"
        }
        if checking { return chinese ? "正在读取文件头…" : "Reading headers…" }
        if request.schema == nil { return chinese ? "处理参数尚未就绪或需要修正" : "Settings are not ready or need correction" }
        return chinese ? "资源估算待检查" : "Resource estimate pending"
    }

    private func bytes(_ value: UInt64?) -> String {
        guard let value else { return chinese ? "未知" : "Unknown" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
    private func metric(_ title: String, value: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
                .accessibilityIdentifier("deep-sky.preflight.metric.\(identifier)")
        }
    }
    private func issueText(_ issue: DeepSkyResourcePlan.Issue) -> String {
        let name = issue.path.isEmpty ? "" : URL(fileURLWithPath: issue.path).lastPathComponent + ": "
        guard chinese else { return name + issue.message }
        let text = switch issue.code {
        case "InputMissing": "尚无亮场"
        case "InputUnavailable": "文件不可读取"
        case "HeaderUnavailable": "无法读取图像尺寸"
        case "DuplicateInput": "素材在亮场或校准组中重复"
        case "GeometryMismatch": "图像尺寸不一致，请检查素材分组"
        case "DestinationUnavailable": "无法查询工作盘容量"
        case "SensorStorageUnestimated": "传感器纹理校正需要额外缓存，完整空间需求尚无法估算"
        case "EstimateOverflow": "素材规模超出可估算范围"
        default: issue.message
        }
        return name + text
    }
}

extension DeepSkyResourcePlan.Execution {
    func summary(chinese: Bool) -> String {
        func name(_ backend: Backend) -> String { backend == .metal ? "Metal" : "CPU" }
        var stages: [String] = []
        if deviceUnavailable { stages.append(chinese ? "Metal 不可用" : "Metal unavailable") }
        if let registrationBackend {
            stages.append(chinese ? "预计用 \(name(registrationBackend)) 配准" : "Planned \(name(registrationBackend)) registration")
        }
        if let combinePreference {
            stages.append(chinese ? "优先用 \(name(combinePreference)) 合成" : "Prefer \(name(combinePreference)) for integration")
        }
        switch analysisCache {
        case .eligible:
            stages.append(chinese ? "分析缓存通过校验后可复用" : "Analysis reuse requires validation")
        case .metalRegistration:
            stages.append(chinese ? "Metal 路径需要重新分析" : "Metal requires fresh analysis")
        case .incompatibleRecipe:
            stages.append(chinese ? "当前配方需要重新分析" : "This recipe requires fresh analysis")
        }
        return stages.joined(separator: " · ")
    }
}
