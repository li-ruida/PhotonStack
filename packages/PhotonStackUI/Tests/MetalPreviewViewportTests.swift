#if os(macOS)
import AppKit
import MetalKit
import Testing
@testable import PhotonStackUI

@Test func viewportClipsAgainstImageAndUsesBackingPixels() throws {
    let bounds = CGRect(x: 0, y: 0, width: 40000, height: 32000)
    let visible = CGRect(x: -25, y: 24000, width: 4025, height: 4000)
    let sample = try #require(PreviewViewportRegion(bounds: bounds, visible: visible, flipped: false, scale: 0.5))
    #expect(sample.pixels == CGSize(width: 2000, height: 2000))
    #expect(sample.uv == SIMD4<Float>(0, 0.125, 0.1, 0.125))
    #expect(PreviewViewportRegion(bounds: bounds, visible: visible, flipped: true, scale: 1)?.uv.y == 0.75)
    #expect(PreviewViewportRegion(bounds: bounds, visible: .zero, flipped: true, scale: 1) == nil)
    #expect(PreviewViewportRegion(bounds: bounds, visible: bounds, flipped: true, scale: 2) == nil)
}

@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
func viewportSamplesOriginalCornersAndBuildsMips() async throws {
    let bytes: [UInt8] = [255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255]
    let image = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent))
    let prepared = await PreviewTextureLoader.shared.prepare(image)
    let source = try #require(prepared)
    #expect(source.texture.mipmapLevelCount == 2)
    let bounds = CGRect(x: 0, y: 0, width: 2, height: 2)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 2, height: 2, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .renderTarget
    let target = try #require(source.texture.device.makeTexture(descriptor: descriptor))
    for (visible, expected) in [(bounds, [UInt8](arrayLiteral: 0,0,255,255, 0,255,0,255, 255,0,0,255, 255,255,255,255)),
                                (CGRect(x: 1, y: 0, width: 1, height: 1), [UInt8](repeating: 255, count: 16))] {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].storeAction = .store
        let window = try #require(PreviewViewportRegion(bounds: bounds, visible: visible, flipped: false, scale: 1))
        let command = try #require(source.render(pass: pass, region: window, nearest: true))
        await command.completed()
        #expect(command.status == .completed)
        var data = [UInt8](repeating: 0, count: 16)
        target.getBytes(&data, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0)
        #expect(data == expected)
    }
}

@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
@MainActor func viewportDetachesOnSourceAndOverlayChanges() async throws {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let scroll = NativePreviewScrollView(frame: window.contentView!.bounds)
    let view = NativePreviewImageView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let interaction = CanvasInteractionController()
    scroll.documentView = view
    window.contentView = scroll
    view.canvasInteraction = interaction
    let context = try #require(CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 4096,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    view.displayedPixels = context.makeImage()
    let end = ContinuousClock.now + .seconds(3)
    while view.subviews.isEmpty && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    let viewport = try #require(view.subviews.first as? MetalPreviewViewport)
    #expect(viewport.hitTest(CGPoint(x: 50, y: 50)) == nil)
    #expect(viewport.frame.width <= 640)
    let original = view.displayedPixels
    view.setMemoryPressure(true)
    #expect(view.subviews.isEmpty)
    #expect(view.displayedPixels === original)
    view.setMemoryPressure(false)
    let restored = ContinuousClock.now + .seconds(3)
    while view.subviews.isEmpty && ContinuousClock.now < restored { try await Task.sleep(for: .milliseconds(20)) }
    #expect(view.subviews.first is MetalPreviewViewport)
    view.alignmentStars = [CGPoint(x: 0.5, y: 0.5)]
    #expect(view.subviews.isEmpty)
    view.alignmentStars = []
    view.displayedPixels = nil
    try await Task.sleep(for: .milliseconds(100))
    #expect(view.subviews.isEmpty)
}
#endif
