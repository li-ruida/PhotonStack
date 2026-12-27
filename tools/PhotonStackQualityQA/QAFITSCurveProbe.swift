import AppKit
import CryptoKit
import PhotonStackAppCore
import PhotonStackUI

extension QAAutomation {
    /// Rendering integration evidence, not a test of the curve algorithm or
    /// scientific image quality. The AX driver first opens the real Curves tab.
    func verifyFITSCurve(window: NSWindow, output: URL, name: String) async throws -> [String: Any] {
        #if DEBUG || PHOTONSTACK_QA
        guard let source = model.currentInputURL, ["fit", "fits", "fts"].contains(source.pathExtension.lowercased()),
              window.attachedSheet == nil else { throw failure("FITS curve probe needs the main scientific canvas") }
        let assets = model.project.assets
        let projectID = model.project.id
        // The scientific canvas is read-only. Exercise the same explicit 16-bit
        // display copy as the editor, then verify transient edits on that copy.
        let originalBytes = try Data(contentsOf: source)
        let originalOperations = model.project.editGraph.operations
        await model.createFITSReviewCopy()
        guard let input = model.currentInputURL, input.pathExtension == "tiff", input != source,
              model.project.editGraph.operations.count == originalOperations.count + 1,
              model.project.editGraph.operations.last?.isFITSReviewCopy == true else {
            throw failure(model.errorMessage ?? "FITS review copy was not created")
        }
        try await settle(window: window, needsImage: true)
        let operations = model.project.editGraph.operations
        let previewURL = model.previewURL
        func checkUnchanged() throws {
            guard try Data(contentsOf: source) == originalBytes, model.currentInputURL == input, model.previewURL == previewURL,
                  model.project.id == projectID, model.project.assets == assets,
                  model.project.editGraph.operations == operations else {
                throw failure("Interactive FITS curve changed the input, preview URL, assets, or edit graph")
            }
        }
        let previewProvenance = configuration.language == .simplifiedChinese ? "调整预览" : "Adjustment preview"
        let points = [CurveEditorPoint(input: 0, output: 0),
                      CurveEditorPoint(input: 0.5, output: 0.8),
                      CurveEditorPoint(input: 1, output: 1)]
        let reportURL = output.appendingPathComponent(name + ".fits-curve.json")
        var report: [String: Any] = [
            "passed": false, "scope": "Native FITS display copy, curve rendering and non-destructive reset; not scientific quality evidence",
            "pixelHashFormat": "SHA256 of width x height followed by normalized sRGB RGBA8 pixels",
            "sourceFITS": source.path, "inputURL": input.path, "previewURL": previewURL?.path ?? NSNull(),
            "assetIDs": assets.map { $0.id.uuidString }, "editOperationCount": operations.count,
            "curve": points.map { ["input": $0.input, "output": $0.output] }
        ]
        let before = try await waitForCurveCanvas(window: window, stage: "initial display copy") {
            !$0.provenance.isEmpty && $0.provenance != previewProvenance
        }
        try checkUnchanged()
        try capture(window, to: output.appendingPathComponent(name + "-before.png"))
        report["before"] = before.evidence
        try writeJSON(report, to: reportURL)

        model.scheduleCurvePreview(points: points)
        let after = try await waitForCurveCanvas(window: window, stage: "curve display") {
            $0.sha256 != before.sha256 && $0.provenance == previewProvenance
        }
        try checkUnchanged()
        try capture(window, to: output.appendingPathComponent(name + "-after.png"))
        report["after"] = after.evidence
        try writeJSON(report, to: reportURL)

        model.resetCurveEditor()
        let reverted = try await waitForCurveCanvas(window: window, stage: "reset to the initial display copy") {
            $0.sha256 == before.sha256 && $0.provenance == before.provenance
        }
        try checkUnchanged()
        try capture(window, to: output.appendingPathComponent(name + "-reverted.png"))
        report["reverted"] = reverted.evidence
        report["passed"] = true
        report["nativePixelsChanged"] = true
        report["nativePixelsRestored"] = true
        report["inputPreviewAssetsAndHistoryUnchanged"] = true
        try writeJSON(report, to: reportURL)
        return report
        #else
        throw failure("FITS curve inspection requires an instrumented QA build")
        #endif
    }

    #if DEBUG || PHOTONSTACK_QA
    private struct CurveCanvasSample {
        let sha256: String
        let provenance: String
        let width: Int
        let height: Int
        var evidence: [String: Any] {
            ["nativePixelSHA256": sha256, "displayProvenance": provenance, "width": width, "height": height]
        }
    }

    private func waitForCurveCanvas(window: NSWindow, stage: String,
                                    accepts: (CurveCanvasSample) -> Bool) async throws -> CurveCanvasSample {
        var previous: CurveCanvasSample?
        var consecutiveMatches = 0
        for _ in 0..<300 {
            window.contentView?.layoutSubtreeIfNeeded()
            let state = PhotonStackWorkspaceUIInspection.snapshot(in: window)
            if !model.hasActiveProcessing, state["canvasLoading"] as? Bool == false,
               let image = PhotonStackWorkspaceUIInspection.displayedImage(in: window) {
                let sample = CurveCanvasSample(sha256: try nativePixelHash(image),
                                               provenance: state["displayProvenance"] as? String ?? "",
                                               width: image.width, height: image.height)
                if accepts(sample) {
                    consecutiveMatches = previous?.sha256 == sample.sha256 && previous?.provenance == sample.provenance
                        ? consecutiveMatches + 1 : 1
                    // Include the image replacement fade and asynchronous HUD
                    // provenance commit in the settled checkpoint.
                    if consecutiveMatches >= 4 { return sample }
                } else { consecutiveMatches = 0 }
                previous = sample
            } else { consecutiveMatches = 0 }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("Timed out waiting for \(stage); last provenance: \(previous?.provenance ?? "none"); \(model.errorMessage ?? "no model error")")
    }

    private func nativePixelHash(_ image: CGImage) throws -> String {
        let bytesPerRow = image.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard rendered else { throw failure("Could not normalize native canvas pixels") }
        var hash = SHA256()
        hash.update(data: Data("\(image.width)x\(image.height):".utf8))
        hash.update(data: Data(pixels))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
