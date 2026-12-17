import PhotonStackProcessing
import SwiftUI

/// Keep one render in flight and only the newest pending slider position.
/// Publishing through the canvas overlay leaves history, layers and export untouched.
@MainActor
final class LiveTonePreview: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    private var pending: TonePreviewSettings?
    private var worker: Task<Void, Never>?
    private var renderer: EngineTonePreview?
    private var source: URL?
    private var canvas: URL?
    var active: Bool { renderer != nil }

    func request(_ settings: TonePreviewSettings, model: PhotonStackWorkspaceModel) {
        guard model.canModifyProcessingConfiguration, model.canProcessCurrentInput,
              !model.editGraphNeedsReplay, let input = model.currentInputURL else {
            if model.committedExportChoice != nil { return }
            cancel(model)
            return
        }
        let linear = settings.source(input: input, master: model.visibleScientificMaster)
        if source != linear || canvas != input {
            model.cancelCurvePreview()
        }
        guard model.stageAdjustment(.tone(settings), source: linear) else { return }
        if source != linear || canvas != input {
            source = linear
            canvas = input
            renderer = EngineTonePreview()
        }
        pending = settings
        guard worker == nil, let renderer else { return }
        busy = true
        error = nil
        worker = Task { [weak model] in
            defer {
                if self.renderer === renderer {
                    self.worker = nil
                    self.busy = false
                }
            }
            while !Task.isCancelled, let request = pending {
                pending = nil
                do {
                    let frame = try await renderer.frame(input: linear, settings: request)
                    guard !Task.isCancelled, self.renderer === renderer, let model,
                          model.currentInputURL == input, request.source(input: input, master: model.visibleScientificMaster) == linear,
                          (model.canModifyProcessingConfiguration || model.committedExportChoice != nil),
                          model.validatePendingAdjustment() else { return }
                    model.interactiveCurve.frame = .init(input: input, image: frame.image, file: nil, sourceSize: frame.size)
                    if pending != nil { try await Task.sleep(for: .milliseconds(16)) }
                } catch {
                    guard !Task.isCancelled, self.renderer === renderer, let model else { return }
                    if pending != nil { continue }
                    model.interactiveCurve.frame = nil
                    let message = error.localizedDescription
                    self.error = model.language == .simplifiedChinese && message.contains("eight usable stars")
                        ? "可用恒星不足 8 颗，请关闭恒星统计白平衡后重试。" : message
                }
            }
        }
    }

    func cancel(_ model: PhotonStackWorkspaceModel) {
        guard active else { return }
        model.clearPendingValues()
        worker?.cancel()
        worker = nil
        renderer = nil
        pending = nil
        canvas = nil
        source = nil
        busy = false
        error = nil
        model.interactiveCurve.frame = nil
    }
}

struct TonePreviewStatus: View {
    @ObservedObject var preview: LiveTonePreview
    @ObservedObject var model: PhotonStackWorkspaceModel
    var body: some View {
        VStack(alignment: .leading) {
            if let error = preview.error {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if preview.active {
                HStack {
                    let zh = model.language == .simplifiedChinese
                    Text(preview.busy ? (zh ? "正在预览…" : "Rendering…") : (zh ? "实时预览" : "Live preview"))
                    Spacer()
                    Button(zh ? "取消预览" : "Cancel preview") { preview.cancel(model) }
                }
            }
        }
        .font(.caption)
    }
}
