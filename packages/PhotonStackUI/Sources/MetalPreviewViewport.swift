#if os(macOS)
import AppKit
import MetalKit

/// Texture coordinates refer to the display bitmap. Canvas gestures and annotations
/// remain in the original image's point space, even for a lower resolution bitmap.
struct PreviewViewportRegion: Equatable {
    let frame: CGRect
    let pixels: CGSize
    let uv: SIMD4<Float>

    init?(bounds: CGRect, visible: CGRect, flipped: Bool, scale: CGFloat) {
        let frame = visible.intersection(bounds)
        guard !frame.isEmpty, scale.isFinite, scale > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let w = (frame.width * scale).rounded(.up), h = (frame.height * scale).rounded(.up)
        guard w >= 1, h >= 1, w <= 16384, h <= 16384, w * h <= 32_000_000 else { return nil }
        self.frame = frame
        pixels = CGSize(width: w, height: h)
        let top = flipped ? frame.minY - bounds.minY : bounds.maxY - frame.maxY
        uv = SIMD4(Float((frame.minX - bounds.minX) / bounds.width), Float(top / bounds.height),
                   Float(frame.width / bounds.width), Float(frame.height / bounds.height))
    }
}

final class PreviewTexture: @unchecked Sendable {
    let texture: MTLTexture
    let pipeline: MTLRenderPipelineState
    let queue: MTLCommandQueue

    init(texture: MTLTexture, pipeline: MTLRenderPipelineState, queue: MTLCommandQueue) {
        self.texture = texture
        self.pipeline = pipeline
        self.queue = queue
    }

    func render(pass: MTLRenderPassDescriptor, region: PreviewViewportRegion, nearest: Bool,
                drawable: CAMetalDrawable? = nil) -> MTLCommandBuffer? {
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var uv = region.uv
        var sharp: UInt32 = nearest ? 1 : 0
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&uv, length: MemoryLayout.size(ofValue: uv), index: 0)
        encoder.setFragmentBytes(&sharp, length: MemoryLayout.size(ofValue: sharp), index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        if let drawable { command.present(drawable) }
        command.commit()
        return command
    }
}

/// Serialized uploads keep rapid navigation from queuing multiple full-image
/// mip chains. The viewport alone owns the finished texture.
actor PreviewTextureLoader {
    static let shared = PreviewTextureLoader()
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let device, let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "viewportVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "viewportFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }()

    func prepare(_ image: CGImage) -> PreviewTexture? {
        guard !Task.isCancelled, image.width <= 16384, image.height <= 16384,
              image.bitsPerComponent == 8, image.colorSpace?.name == CGColorSpace.sRGB,
              let device, let queue, let pipeline else { return nil }
        let budget = min(256 << 20, device.recommendedMaxWorkingSetSize / 16)
        guard image.width * image.height * 6 <= budget, !Task.isCancelled else { return nil }
        let loader = MTKTextureLoader(device: device)
        let options: [MTKTextureLoader.Option: Any] = [
            .generateMipmaps: true, .SRGB: true, .origin: MTKTextureLoader.Origin.topLeft.rawValue,
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue)
        ]
        guard let texture = try? loader.newTexture(cgImage: image, options: options),
              texture.mipmapLevelCount > 1, !Task.isCancelled else { return nil }
        return PreviewTexture(texture: texture, pipeline: pipeline, queue: queue)
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 uv; };
    vertex Vertex viewportVertex(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        return {float4(p * float2(2, -2) + float2(-1, 1), 0, 1), p};
    }
    fragment float4 viewportFragment(Vertex v [[stage_in]], texture2d<float> image [[texture(0)]],
                                     constant float4 &region [[buffer(0)]], constant uint &sharp [[buffer(1)]]) {
        constexpr sampler smoothFilter(address::clamp_to_edge, filter::linear, mip_filter::linear);
        constexpr sampler pixelFilter(address::clamp_to_edge, filter::nearest, mip_filter::none);
        float2 uv = region.xy + v.uv * region.zw;
        return sharp ? image.sample(pixelFilter, uv) : image.sample(smoothFilter, uv);
    }
    """
}

@MainActor
final class MetalPreviewViewport: MTKView {
    private let source: PreviewTexture
    private var region: PreviewViewportRegion?
    private var sharp = false

    init(source: PreviewTexture) {
        self.source = source
        super.init(frame: .zero, device: source.texture.device)
        colorPixelFormat = .bgra8Unorm_srgb
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = false
        layer?.isOpaque = false
        clearColor = MTLClearColorMake(0, 0, 0, 0)
    }

    required init(coder: NSCoder) { fatalError("Use init(source:)") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ next: PreviewViewportRegion, nearest: Bool) {
        guard region != next || sharp != nearest else { return }
        region = next
        sharp = nearest
        if frame != next.frame { frame = next.frame }
        if drawableSize != next.pixels { drawableSize = next.pixels }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let region, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              source.render(pass: pass, region: region, nearest: sharp, drawable: drawable) != nil else {
            isHidden = true
            superview?.needsDisplay = true
            return
        }
    }
}
#endif
