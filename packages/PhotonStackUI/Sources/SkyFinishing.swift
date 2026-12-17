import Foundation
import PhotonStackAppCore
import SwiftUI

/// Display-referred edits only. Save ordinary operations with explicit values so
/// undo, export and replay never depend on a preset's future definition.
enum SkyFinishing: String, CaseIterable {
    case dust, compact, filaments, wide

    func title(_ chinese: Bool) -> String {
        switch self {
        case .dust: chinese ? "星系尘带" : "Galaxy dust lanes"
        case .compact: chinese ? "小型星云" : "Compact nebula"
        case .filaments: chinese ? "星云细丝" : "Nebula filaments"
        case .wide: chinese ? "银河暗带 · 局部对比" : "Milky Way dust · Local contrast"
        }
    }

    // A neutral v2 copy already has a measured sky, noise suppression and a
    // highlight shoulder. Shape the diffuse component in one pass instead of
    // applying the legacy four-stage stretch again to every stellar core.
    var neutralAdjustment: EditOperation {
        var tone = ContinuumToneSettings()
        tone.radius = self == .wide ? 24 : 19
        tone.fineRadius = 4
        tone.starChroma = 0.9
        switch self {
        case .dust:
            tone.amount = 0.34
            tone.curvePoints = "0:0,0.08:0.059,0.115:0.089,0.16:0.139,0.26:0.27,0.42:0.468,0.62:0.65,0.84:0.84,1:1"
        case .compact:
            tone.amount = 0.28
            tone.curvePoints = "0:0,0.08:0.067,0.128:0.089,0.2:0.18,0.37:0.41,0.6:0.66,0.83:0.84,1:1"
        case .filaments:
            tone.amount = 0.45
            tone.curvePoints = "0:0,0.075:0.062,0.115:0.097,0.15:0.148,0.22:0.276,0.32:0.42,0.52:0.608,0.8:0.84,1:1"
        case .wide:
            // Lifting the continuum also raises the sky under every star.
            // Limit the edit to the contrast between the two spatial scales.
            tone.amount = 0.27
            tone.starChroma = 1
            tone.curvePoints = "0:0,1:1"
        }
        return EditOperation(kind: .localContrast, parameters: tone.operationParameters)
    }

    var operations: [EditOperation] {
        let points: String
        let strength: Double
        let denoise: Double
        let saturation: Double
        switch self {
        case .dust:
            points = "0:0,0.045:0.051,0.09:0.128,0.18:0.29,0.4:0.54,0.7:0.79,1:1"
            strength = 0.65; denoise = 0.22; saturation = 0.24
        case .compact:
            points = "0:0,0.055:0.052,0.1:0.124,0.18:0.34,0.32:0.56,0.57:0.74,0.8:0.88,1:1"
            strength = 0.5; denoise = 0.5; saturation = 0.23
        case .filaments:
            points = "0:0,0.025:0.031,0.055:0.085,0.12:0.25,0.2:0.44,0.45:0.69,0.75:0.86,1:1"
            strength = 0.55; denoise = 0.32; saturation = 0.63
        case .wide:
            // A developed wide-field TIFF can already contain restored stars.
            // Treat imported files exactly like protected review copies.
            return [neutralAdjustment]
        }
        var contrast = ContinuumToneSettings()
        contrast.amount = strength
        contrast.radius = 16
        contrast.starChroma = 0.74
        contrast.curvePoints = "0:0,1:1"
        return [
            EditOperation(kind: .denoise, parameters: ["amount": String(denoise), "chromaAmount": "0.68", "radius": "1"]),
            EditOperation(kind: .curves, parameters: ["channel": "rgb", "points": points]),
            EditOperation(kind: .localContrast, parameters: contrast.operationParameters),
            EditOperation(kind: .colorSaturate, parameters: ["amount": String(saturation)])
        ]
    }
}

struct SkyFinishingMenu: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        if model.fitsReviewSource == nil, let input = model.currentInputURL, AssetKind.detect(from: input) == .tiff {
            let neutral = model.isNeutralFinishingBase
            Menu(neutral ? (chinese ? "天文后期预设 · 保护星点" : "Astro finishing · Protect stars")
                 : (chinese ? "天文后期预设" : "Astro finishing")) {
                presets(input: input, protected: neutral)
                if !neutral {
                    Divider()
                    Menu(chinese ? "仅增强主体，保护星点" : "Diffuse detail only · Protect stars") {
                        presets(input: input, protected: true)
                    }
                    .accessibilityIdentifier("finish.presets.protected")
                }
            }
            .disabled(!model.canExportCurrentImage || !model.canModifyProcessingConfiguration)
            .accessibilityIdentifier("finish.presets")
            .help(neutral
                ? (chinese ? "预览已经降噪。只调整弥漫结构的亮度和对比度，保留星点轮廓。" :
                    "The preview already reduced noise. Adjust diffuse tone and contrast while preserving stellar profiles.")
                : (chinese ? "「银河暗带」只调局部对比，自动保护星点。其他预设可选「仅增强主体，保护星点」。" :
                    "Milky Way dust adjusts local contrast with star protection. For other presets, choose Diffuse detail only to protect stars."))
        }
    }

    private func presets(input: URL, protected: Bool) -> some View {
        let submenu = protected && !model.isNeutralFinishingBase
        return ForEach(SkyFinishing.allCases.filter { !submenu || $0 != .wide }, id: \.self) { preset in
            Button(preset.title(chinese)) {
                model.launch { await model.applySkyFinishing(preset, to: input, protectStars: protected) }
            }
            .accessibilityIdentifier((submenu ? "finish.preset.protected." : "finish.preset.") + preset.rawValue)
        }
    }
}

extension PhotonStackWorkspaceModel {
    var isNeutralFinishingBase: Bool {
        guard let id = previewOperationID, let op = project.editGraph.operations.first(where: { $0.id == id }) else { return false }
        guard op.isEnabled, op.isFITSReviewCopy,
              let mode = FITSPreviewMode(rawValue: op.parameters["appliedMode"] ?? "") else { return false }
        return mode.usesLinearReview && mode.supportsRenderVersion(op.parameters["renderVersion"])
    }

    func applySkyFinishing(_ preset: SkyFinishing, to input: URL, protectStars: Bool = false) async {
        guard input == validatedDisplayInputURL(), AssetKind.detect(from: input) == .tiff,
              !hasPendingPhotoEdit, !editGraphNeedsReplay, !hasAmbiguousEditGraphProvenance else { return }
        let title = preset.title(language == .simplifiedChinese)
        await runJob(title: title, kind: .localContrast) {
            try FileManager.default.createDirectory(at: self.previewDirectory, withIntermediateDirectories: true)
            let steps = (protectStars || self.isNeutralFinishingBase) ? [preset.neutralAdjustment] : preset.operations
            var outputs = [URL]()
            var committed = false
            defer {
                if !committed {
                    for url in outputs { try? FileManager.default.removeItem(at: url) }
                }
            }
            for (index, step) in steps.enumerated() {
                try Task.checkCancellation()
                self.updateProgress(Double(index) / Double(steps.count), message: self.language.processingOperationName(step.kind))
                let next = try await self.applyReplayOperation(step, input: outputs.last ?? input, mode: .fullResolutionExport)
                outputs.append(next)
            }
            try Task.checkCancellation()
            guard self.currentInputURL == input else { throw CancellationError() }
            // Commit synchronously after every stage succeeded. Intermediate
            // products are retained as normal, individually undoable edits.
            var source = input
            for (step, output) in zip(steps, outputs) {
                self.setPreview(output)
                self.recordOperation(step.kind, parameters: step.parameters, outputURL: output,
                                     promoteToLayer: true, sourceURL: source)
                source = output
            }
            committed = true
            self.commitPreviewWithDeferredHistogramRefresh(source, trackHistory: false)
            return title
        }
    }
}
