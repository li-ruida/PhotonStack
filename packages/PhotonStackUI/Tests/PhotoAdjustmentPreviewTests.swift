import CoreGraphics
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@MainActor
private final class ScriptedPhotoRenderer: PhotoAdjustmentPreviewRendering {
    let pixel: CGImage
    var onRender: ((URL, PhotoAdjustments, PhotoClippingWarnings, Bool) throws -> Void)?

    init() throws {
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        pixel = try #require(context.makeImage())
    }

    func preview(input: URL, adjustments: PhotoAdjustments, warnings: PhotoClippingWarnings,
                 preciseWarnings: Bool) async throws -> (image: CGImage, sourceSize: CGSize) {
        try onRender?(input, adjustments, warnings, preciseWarnings)
        return (pixel, CGSize(width: 1, height: 1))
    }
}

@MainActor
private func waitForPhotoPreview(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition())
}

@Test @MainActor func photoPreviewKeepsDisplayingFramesDuringContinuousEdits() async throws {
    let renderer = try ScriptedPhotoRenderer()
    let preview = PhotoAdjustmentPreview(renderer: renderer)
    defer { renderer.onRender = nil; preview.clear() }
    let input = URL(fileURLWithPath: "/drag.png")
    var settings = PhotoAdjustments()
    settings[.contrast] = 0.2
    var rendered = [Double]()
    var published = [Double]()
    let observation = preview.$frame.compactMap { $0?.settings[.exposure] }.sink { published.append($0) }
    defer { observation.cancel() }
    renderer.onRender = { _, values, _, precise in
        #expect(!precise)
        let exposure = values[.exposure]
        rendered.append(exposure)
        if exposure < 3 {
            // Two slider events arrive before this frame completes. Only
            // the latest pending request should reach the renderer.
            for offset in [0.5, 1.0] {
                settings[.exposure] = exposure + offset
                preview.schedule(input: input, settings: settings)
            }
        }
    }
    preview.schedule(input: input, settings: settings)
    try await waitForPhotoPreview { preview.frame?.settings[.exposure] == 3 }
    #expect(rendered == [0, 1, 2, 3])
    #expect(published == rendered)
}

private enum PhotoRequestChange: CaseIterable { case input, warnings, staleError, clear }

@Test(arguments: PhotoRequestChange.allCases)
@MainActor private func photoPreviewDropsSupersededModesAndErrors(_ change: PhotoRequestChange) async throws {
    let renderer = try ScriptedPhotoRenderer()
    let preview = PhotoAdjustmentPreview(renderer: renderer)
    defer { renderer.onRender = nil; preview.clear() }
    let input = URL(fileURLWithPath: "/a.png")
    let nextInput = change == .input ? URL(fileURLWithPath: "/b.png") : input
    var final = PhotoAdjustments()
    final[.exposure] = 1
    var published = [Double]()
    var errors = [String]()
    let frames = preview.$frame.compactMap { $0?.settings[.exposure] }.sink { published.append($0) }
    let messages = preview.$errorMessage.compactMap { $0 }.sink { errors.append($0) }
    defer { frames.cancel(); messages.cancel() }
    renderer.onRender = { _, values, _, _ in
        if values[.exposure] == 0 {
            if change == .clear { preview.clear() }
            preview.schedule(input: nextInput, settings: final)
            if change == .staleError { throw CocoaError(.fileReadCorruptFile) }
        }
    }
    preview.schedule(input: input, settings: PhotoAdjustments(), warnings: change == .warnings ? .highlights : [])
    try await waitForPhotoPreview { preview.frame?.settings == final }
    #expect(preview.frame?.input == nextInput)
    #expect(published == [1])
    #expect(errors.isEmpty)
}
