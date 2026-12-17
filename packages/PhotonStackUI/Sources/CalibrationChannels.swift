import SwiftUI
import PhotonStackProcessing

extension EnvironmentValues {
    @Entry var calibrationWorkspace: PhotonStackWorkspaceModel? = nil
}

extension ChannelCompositionSession {
    nonisolated static func verifyBatchInputs(_ inputs: [ChannelMaster]) async throws {
        for master in inputs {
            if let digest = master.batchDigest,
               try CalibrationLibrary.fileDigest(URL(fileURLWithPath: master.path)) != digest {
                throw ProcessingServiceError.invalidArguments("The selected batch master has changed. Reopen its verified batch.")
            }
        }
    }
}

struct CalibrationChannel: Identifiable, Sendable {
    let id: Int
    let title, filter, target, path, digest: String
    let count: Int
    let panel: String?

    var symbol: String? {
        let code = filter.uppercased().filter { $0.isLetter || $0.isNumber }
        switch code {
        case "HΑ", "HA", "HALPHA": return "Ha"
        case "OIII", "O3": return "OIII"
        case "SII", "S2": return "SII"
        case "L", "LUMINANCE": return "L"
        case "R", "RED": return "R"
        case "G", "GREEN": return "G"
        case "B", "BLUE": return "B"
        default: return nil
        }
    }
    static func choices(in batch: CalibrationBatch) -> [Self] {
        batch.items.compactMap { item in
            let key = "result/stack-mono.fits"
            guard item.status == "complete", let attempt = item.attempt,
                  let digest = item.products[key], item.products["result/stack-mono-coverage.fits"] != nil,
                  let target = item.target, let filter = item.filter else { return nil }
            let path = URL(fileURLWithPath: batch.directory).appendingPathComponent(attempt + "/" + key)
            return Self(id: item.id, title: item.title, filter: filter, target: target, path: path.path,
                        digest: digest, count: item.count, panel: item.panel)
        }
    }
    static func compatible(_ channels: [Self]) -> Bool {
        (1...16).contains(channels.count) && Set(channels.map(\.target)).count == 1 &&
            Set(channels.map(\.path)).count == channels.count && Set(channels.map(\.panel)).count == 1
    }
}

extension CalibrationLibrary {
    func channelChoices(in directory: URL) async throws -> [CalibrationChannel] {
        let choices = CalibrationChannel.choices(in: try await inspectBatch(directory))
        for i in stride(from: 0, to: choices.count, by: 256) {
            let group = Array(choices[i..<min(i + 256, choices.count)])
            let urls = group.map { URL(fileURLWithPath: $0.path) }
            for (entry, image) in zip(group, try await CalibrationAcquisition.inspect(urls, service: service)) {
                guard image.channels == 1, image.bitpix == -32, image.sha == entry.digest,
                      image.text["object"] == entry.target, image.text["filter"] == entry.filter,
                      image.text["sampling"] == "mono", image.text["domain"] == "linear" else {
                    throw fail("The verified science plane does not match the saved filter and target.")
                }
            }
        }
        return choices
    }
}

extension ChannelCompositionSession {
    @discardableResult
    func useBatchChannels(_ channels: [CalibrationChannel]) throws -> ChannelPreset {
        guard CalibrationChannel.compatible(channels) else {
            throw ProcessingServiceError.invalidArguments("Select 1–16 stacks of the same target.")
        }
        let symbols = channels.compactMap(\.symbol)
        let inputs = channels.enumerated().map { i, channel in
            var name = "M\(i + 1)"
            if let symbol = channel.symbol, symbols.filter({ $0 == symbol }).count == 1 { name = symbol }
            return ChannelMaster(name: name, path: channel.path, batchDigest: channel.digest)
        }
        let preset = ChannelPreset.allCases.first {
            $0 != .custom && Set($0.symbols) == Set(inputs.map(\.name))
        } ?? .custom
        newComposition()
        masters = inputs
        if preset == .custom {
            // Never assign unknown filters to scientific RGB channels by guess.
            expressions = ["", "", ""]
        } else { apply(preset) }
        registration.reference = masters.first?.name ?? ""
        return preset
    }
}

struct CalibrationChannelPicker: View {
    let directory: URL
    let library: CalibrationLibrary
    let zh: Bool
    let select: ([CalibrationChannel]) throws -> Void
    @State private var channels: [CalibrationChannel] = []
    @State private var selected: Set<Int> = []
    @State private var error: String?
    @State private var loading = true
    @Environment(\.dismiss) private var dismiss
    private var selection: [CalibrationChannel] { channels.filter { selected.contains($0.id) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(zh ? "从分栈结果选择单色母片" : "Choose mono stacks").font(.headline)
            Text(zh ? "只列出已核验的线性单色母片。请选同一天区、同一面板的 1 至 16 组，下一步配准。"
                    : "Only verified linear mono stacks are listed. Select 1–16 from the same field and panel, then register them.")
                .font(.callout).foregroundStyle(.secondary)
            if loading { ProgressView(zh ? "正在核验分栈结果…" : "Verifying stacks…") }
            else if let error { Text(error).textSelection(.enabled) }
            else if channels.isEmpty {
                Text(zh ? "没有可用的单色母片。需重新堆栈同滤镜的已校准 MONO 帧，关闭 Drizzle。" : "No mono product. Restack calibrated MONO exposures of one filter with Drizzle off.")
            } else {
                List(channels) { channel in
                    Toggle(isOn: Binding(get: { selected.contains(channel.id) }, set: {
                        if $0 { selected.insert(channel.id) } else { selected.remove(channel.id) }
                    })) {
                        Text("#\(channel.id + 1) · \(channel.title) · \(channel.count) " + (zh ? "帧" : "frames"))
                            .help(channel.path)
                    }.toggleStyle(.checkbox)
                }.frame(minHeight: 130, maxHeight: 320)
            }
            HStack {
                Button(zh ? "取消" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(zh ? "载入并检查配准" : "Load for registration") {
                    do { try select(selection) } catch { self.error = error.localizedDescription }
                }.disabled(!CalibrationChannel.compatible(selection)).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 550)
            .task {
                defer { loading = false }
                do {
                    channels = try await library.channelChoices(in: directory)
                    if CalibrationChannel.compatible(channels), Set(channels.map(\.filter)).count == channels.count {
                        selected = Set(channels.map(\.id))
                    }
                } catch { self.error = error.localizedDescription }
            }
    }
}

struct CalibrationChannelSheet: View {
    let directory: URL
    @ObservedObject var workspace: PhotonStackWorkspaceModel
    @StateObject private var session = ChannelCompositionSession()
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss
    private var zh: Bool { workspace.language == .simplifiedChinese }
    var body: some View {
        if loaded {
            VStack(alignment: .leading, spacing: 10) {
                Text(zh ? "单色母片配准与合色" : "Register and compose mono stacks").font(.headline)
                Text(zh ? "结果将添加到当前工作区。更改天区、曝光或滤镜时请检查配准和强度。" : "Results are added to the current workspace. Check alignment and intensities across filters and exposures.").font(.callout)
                ScrollView { ChannelCompositionControl(model: workspace, session: session).padding(4) }
                if let error = workspace.errorMessage { Text(error).lineLimit(3).textSelection(.enabled) }
                HStack {
                    if workspace.hasActiveProcessing {
                        ProgressView().controlSize(.small)
                        Button(zh ? "停止" : "Stop") { workspace.cancelCurrentTask() }
                    }
                    Spacer()
                    Button(zh ? "关闭" : "Close") { dismiss() }.disabled(workspace.hasActiveProcessing)
                }
            }.padding(20).frame(width: 590, height: 590)
             .interactiveDismissDisabled(workspace.hasActiveProcessing)
        } else {
            CalibrationChannelPicker(directory: directory, library: workspace.calibrationLibrary, zh: zh) {
                try session.useBatchChannels($0)
                loaded = true
            }
        }
    }
}
