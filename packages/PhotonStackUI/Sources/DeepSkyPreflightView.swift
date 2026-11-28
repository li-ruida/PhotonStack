import Foundation
import PhotonStackProcessing
import SwiftUI

struct DeepSkyPreflightView: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var expanded = false
    @State private var plan: DeepSkyResourcePlan?
    @State private var completedRequest: Request?
    @State private var refresh = 0
    @State private var checking = false
    @State private var error: String?
    private var chinese: Bool { model.language == .simplifiedChinese }
    struct Request: Equatable {
        let recipe: String?
        let destination: URL
        let refresh: Int

        init?(expanded: Bool, destination: URL, refresh: Int, recipe: @autoclosure () -> String?) {
            guard expanded else { return nil }
            self.destination = destination
            self.refresh = refresh
            self.recipe = recipe()
        }
    }
    var body: some View {
        // The full-workflow estimate opens every input header. The closed
        // popover must not construct a recipe or start any of that I/O.
        let destination = model.deepSkyWorkingDirectory
        let request = Request(expanded: expanded && !model.isProcessing, destination: destination,
                              refresh: refresh, recipe: try? model.deepSkyRecipeText())
        let currentPlan = expanded ? (completedRequest == request ? plan : nil) : plan
        let issues = currentPlan.map { $0.issues.count + ($0.diskSpaceNeedsAttention ? 1 : 0) } ?? (error == nil ? 0 : 1)
        Button { expanded.toggle() } label: {
            HStack(spacing: 5) {
                Label(chinese ? "预检" : "Preflight", systemImage: issues > 0 ? "exclamationmark.triangle" : "checklist")
                if issues > 0 { Text("\(issues)").monospacedDigit() }
            }
            .foregroundStyle(issues > 0 ? PhotonStackTheme.warning : PhotonStackTheme.textPrimary)
        }
        .disabled(model.isProcessing || model.lightAssets.isEmpty)
        .help(model.isProcessing ? (chinese ? "任务进行中" : "A task is running") :
              model.lightAssets.isEmpty ? (chinese ? "请先导入亮场" : "Import light frames first") :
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
                }
                // Keep the viewport stable while the short loading message is
                // replaced by the estimate. A maxHeight alone lets the popover
                // retain its initial one-line viewport and clip the statistics.
                .frame(height: 240)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("deep-sky.preflight.content")
                Divider()
                HStack(alignment: .center) {
                    Text((chinese ? "工作目录：" : "Work directory: ") + destination.path)
                        .font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).help(destination.path)
                    Spacer(minLength: 8)
                    Button(chinese ? "重新检查" : "Check again") { refresh += 1 }
                        .disabled(checking || request?.recipe == nil)
                        .help(checking ? (chinese ? "正在读取文件头" : "Reading headers") :
                              request?.recipe == nil ? (chinese ? "处理参数尚未就绪或需要修正" : "Settings are not ready or need correction") :
                              (chinese ? "重新读取文件头与可用空间" : "Read headers and available space again"))
                        .accessibilityIdentifier("deep-sky.preflight-refresh")
                }
            }.padding(16).frame(width: 460)
                .onExitCommand { expanded = false }
        }
        .background { ReviewPopoverEscapeGuard(isPresented: $expanded).frame(width: 0, height: 0) }
        .task(id: request) {
            guard let request, let recipe = request.recipe else { checking = false; return }
            guard completedRequest != request else { checking = false; return }
            checking = true; completedRequest = nil; plan = nil; error = nil
            do {
                try await Task.sleep(for: .milliseconds(350))
                let value = try await model.inspectDeepSkyResources(recipe: recipe, destination: request.destination)
                try Task.checkCancellation()
                plan = value; completedRequest = request; checking = false
            } catch is CancellationError {
                // A replacement task owns loading; closing retains only completed snapshots.
            } catch {
                guard !Task.isCancelled else { return }
                self.error = chinese ? "暂时无法估算资源：\(model.processingErrorMessage(error))" : "Resource estimate unavailable: \(model.processingErrorMessage(error))"
                completedRequest = request; checking = false
            }
        }
        .onChange(of: model.project.id) { _, _ in invalidate() }
        .onChange(of: model.project.assets) { _, _ in invalidate() }
        .onChange(of: model.project.deepSkySettings?.values) { _, _ in invalidate() }
        .onChange(of: model.project.deepSkySettings?.overrides) { _, _ in invalidate() }
        .onChange(of: destination) { _, _ in invalidate() }
        .onChange(of: model.isProcessing) { _, busy in if busy { expanded = false } }
    }

    private func invalidate() {
        plan = nil; completedRequest = nil; error = nil
        // If open, restart even when a changed asset does not alter the recipe text.
        refresh += 1
    }

    private func summary(plan: DeepSkyResourcePlan?, request: Request?) -> String {
        guard let request else { return chinese ? "展开检查文件头与磁盘空间" : "Expand to check headers and disk space" }
        if let plan {
            if !plan.issues.isEmpty { return chinese ? "\(plan.issues.count) 项需要检查" : "\(plan.issues.count) items to review" }
            return chinese ? "规划空间约 \(bytes(plan.plannedDiskBytes)) · 可用 \(bytes(plan.availableBytes))"
                : "Plan ≈ \(bytes(plan.plannedDiskBytes)) · \(bytes(plan.availableBytes)) available"
        }
        if checking { return chinese ? "正在读取文件头…" : "Reading headers…" }
        if request.recipe == nil { return chinese ? "处理参数尚未就绪或需要修正" : "Settings are not ready or need correction" }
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
