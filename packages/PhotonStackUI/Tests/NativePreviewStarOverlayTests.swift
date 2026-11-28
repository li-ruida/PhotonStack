#if os(macOS)
import AppKit
import Testing
@testable import PhotonStackUI

@Test @MainActor func nativePreviewStarRingsKeepTheirScreenStrokeAtSmallAndLargeZoom() throws {
    let source = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
        bytesPerRow: 32, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    source.setFillColor(CGColor(gray: 0.2, alpha: 1))
    source.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let image = NSImage(cgImage: try #require(source.makeImage()), size: CGSize(width: 1280, height: 1280))

    // Explicit 1x/2x raster scales keep this independent of the test machine's
    // monitor. No window, source file, or production application is involved.
    for backingScale in [1, 2] {
        let withoutStars = try renderStarRing(image: image, zoom: 1, backingScale: backingScale, showStars: false)
        #expect(withoutStars.area < 0.01)
        var measurements: [StarRingMeasurement] = []
        for zoom in [0.05, 0.5, 1.0, 2.0] {
            let ring = try renderStarRing(image: image, zoom: zoom, backingScale: backingScale)
            // The antialiased mint pixels must form a hollow 4.5pt-radius ring
            // with a roughly 1pt stroke, rather than shrinking at a 5% fit.
            #expect((4.2...4.8).contains(ring.radius))
            #expect((0.8...1.2).contains(ring.stroke))
            measurements.append(ring)
        }
        let reference = try #require(measurements.last)
        for ring in measurements {
            #expect(abs(ring.radius - reference.radius) < 0.1)
            #expect(abs(ring.stroke - reference.stroke) < 0.1)
            #expect(abs(ring.area / reference.area - 1) < 0.05)
        }
    }
}

private struct StarRingMeasurement {
    let area: Double
    let radius: Double
    let stroke: Double
}

@MainActor private func renderStarRing(image: NSImage, zoom: Double, backingScale: Int,
                                     showStars: Bool = true) throws -> StarRingMeasurement {
    let view = NativePreviewImageView(frame: CGRect(x: 0, y: 0, width: 1280, height: 1280))
    view.image = image
    view.imageScaling = .scaleProportionallyUpOrDown
    view.alignmentStars = showStars ? [CGPoint(x: 0.5, y: 0.5)] : []
    let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
    scroll.hasHorizontalScroller = false
    scroll.hasVerticalScroller = false
    scroll.allowsMagnification = true
    scroll.minMagnification = 0.01
    scroll.maxMagnification = 8
    scroll.documentView = view
    scroll.magnification = zoom
    #expect(view.enclosingScrollView === scroll)
    #expect(abs(scroll.magnification - zoom) < 1e-12)

    let side = 64 * backingScale
    let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
        bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
    // A centered 64pt viewport: the affine transform supplies the real scroll
    // scale, while production draw() obtains that zoom from its enclosing view.
    context.translateBy(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
    context.scaleBy(x: CGFloat(backingScale) * zoom, y: CGFloat(backingScale) * zoom)
    context.translateBy(x: -view.bounds.midX, y: -view.bounds.midY)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()

    let pixels = try #require(context.data).bindMemory(to: UInt8.self, capacity: side * side * 4)
    let mint = try #require(PhotonStackTheme.nsOverlayStar.usingColorSpace(.sRGB))
    let fullCoverageChroma = Double((mint.greenComponent - mint.redComponent) * mint.alphaComponent)
    #expect(fullCoverageChroma > 0)
    var area = 0.0
    var weightedRadius = 0.0
    for y in 0..<side {
        for x in 0..<side {
            let offset = (y * side + x) * 4
            // Neutral source/matte and the black outline cancel out. Green-red
            // isolates mint coverage, including fractional antialiasing pixels.
            let chroma = max(0, Double(pixels[offset + 1]) - Double(pixels[offset])) / 255
            let coverage = chroma / fullCoverageChroma
            let distance = hypot(Double(x) + 0.5 - Double(side) / 2,
                                 Double(y) + 0.5 - Double(side) / 2) / Double(backingScale)
            area += coverage
            weightedRadius += coverage * distance
        }
    }
    let radius = area > 0 ? weightedRadius / area : 0
    area /= Double(backingScale * backingScale)
    let stroke = radius > 0 ? area / (2 * .pi * radius) : 0
    return StarRingMeasurement(area: area, radius: radius, stroke: stroke)
}
#endif
