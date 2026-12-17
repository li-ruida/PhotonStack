#if os(macOS)
import AppKit
import CoreImage
import Darwin
import ImageIO
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

enum NativePreviewZoom {
    static func scrollMagnification(pixelMagnification: Double, backingScale: Double) -> Double {
        pixelMagnification / validScale(backingScale)
    }

    static func pixelMagnification(scrollMagnification: Double, backingScale: Double) -> Double {
        scrollMagnification * validScale(backingScale)
    }

    /// A preview can be an integer-rounded reduction of the same field.
    /// Keep the astronomical target under the viewport center when its
    /// raster size changes. Crops and rotations have no such mapping.
    static func replacementOrigin(visible rect: CGRect, from old: CGSize, to new: CGSize) -> CGPoint {
        guard old.width > 0, old.height > 0, new.width > 0, new.height > 0 else { return rect.origin }
        let x = new.width / old.width, y = new.height / old.height
        guard abs(old.height * x - new.height) <= max(1, x) ||
                abs(old.width * y - new.width) <= max(1, y) else { return rect.origin }
        return CGPoint(x: rect.midX * x - rect.width / 2, y: rect.midY * y - rect.height / 2)
    }

    private static func validScale(_ scale: Double) -> Double {
        scale.isFinite && scale > 0 ? scale : 1
    }
}

final class NativePreviewScrollView: NSScrollView {
    var backingPropertiesChanged: (() -> Void)?
    var userMagnificationChanged: ((Double) -> Void)?
    var viewportLaidOut: (() -> Void)?

    override func layout() {
        super.layout()
        viewportLaidOut?()
        (documentView as? NativePreviewImageView)?.refreshViewport()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        (documentView as? NativePreviewImageView)?.refreshViewport()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        backingPropertiesChanged?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        backingPropertiesChanged?()
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        userMagnificationChanged?(Double(magnification))
    }

    override func smartMagnify(with event: NSEvent) {
        super.smartMagnify(with: event)
        userMagnificationChanged?(Double(magnification))
    }
}

enum NativePreviewResolution: Hashable {
    case native
    case viewport(Int)
    case subsampled(divisor: Int)

    static func forZoom(_ magnification: Double) -> Self {
        guard magnification.isFinite, magnification > 0, magnification <= 0.5 else { return .native }
        // Round up to a resolution tier. Pinching within a tier reuses the
        // pixels, and the bitmap has at least one sample per screen pixel.
        let exponent = min(30, Int(floor(-log2(magnification))))
        return .subsampled(divisor: 1 << exponent)
    }

    func pixelLimit(sourceDimension: Int) -> Int {
        switch self {
        case .native: return sourceDimension
        case .viewport(let limit): return min(sourceDimension, limit)
        case .subsampled(let divisor): return Int(ceil(Double(sourceDimension) / Double(divisor)))
        }
    }
}

struct NativePreviewFrame {
    let pixels: CGImage
    let sourceSize: CGSize
}

enum NativePreviewImageDecoder {
    private static let displayContext = CIContext(options: [.cacheIntermediates: false])
    static func decodeCGImage(contentsOf url: URL) -> CGImage? {
        decode(contentsOf: url, resolution: .native)?.pixels
    }

    static func decode(contentsOf url: URL, resolution: NativePreviewResolution) -> NativePreviewFrame? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let maximumDimension = resolution.pixelLimit(sourceDimension: max(width, height))
        let rotated = (5...8).contains((properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        func frame(_ image: CGImage) -> NativePreviewFrame? {
            guard let pixels = displayImage(from: image) else { return nil }
            let size = width > 0 && height > 0
                ? CGSize(width: rotated ? height : width, height: rotated ? width : height)
                : CGSize(width: pixels.width, height: pixels.height)
            return NativePreviewFrame(pixels: pixels, sourceSize: size)
        }
        if maximumDimension > 0 {
            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) {
                return frame(image)
            }
        }

        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else {
            return nil
        }
        return frame(image)
    }

    private static func displayImage(from image: CGImage) -> CGImage? {
        guard image.bitsPerComponent > 8 else {
            return image
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let input = CIImage(cgImage: image)
        return displayContext.createCGImage(
            input,
            from: input.extent,
            format: .RGBA8,
            colorSpace: colorSpace
        )
    }
}

typealias PreviewFileVersion = FileVersionStamp

// A serial actor keeps ImageIO/CI work off the main actor and bounds both
// concurrent decoding and retained pixels. The workspace shares one loader
// across its native view lifetimes; independent tools retain their own loader.
actor NativePreviewImageLoader {
    private struct Entry {
        let frame: NativePreviewFrame
        let version: PreviewFileVersion
        var cost: Int { frame.pixels.bytesPerRow * frame.pixels.height }
    }
    private struct Key: Hashable {
        let url: URL
        let resolution: NativePreviewResolution
    }
    private var pressureMonitor: PreviewMemoryMonitor?
    private var underPressure = false

    func setMemoryPressure(_ active: Bool) {
        underPressure = active
        if active {
            entries.removeAll()
            order.removeAll()
        }
    }

    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []
    private let byteLimit = NativePreviewImageLoader.cacheByteLimit(physicalMemory: ProcessInfo.processInfo.physicalMemory)

    // Keep one native 61 MP RGBA8 preview on smaller machines, and two on
    // larger machines. Clamp in UInt64 before converting to a byte count.
    static func cacheByteLimit(physicalMemory: UInt64) -> Int {
        let minimum: UInt64 = 256 * 1024 * 1024
        let maximum: UInt64 = 512 * 1024 * 1024
        let budget = physicalMemory / 64
        return Int(min(maximum, max(minimum, budget)))
    }

    func load(_ url: URL) throws -> CGImage? {
        try loadFrame(url, resolution: .native)?.pixels
    }

    func loadFrame(_ url: URL, resolution: NativePreviewResolution) throws -> NativePreviewFrame? {
        try Task.checkCancellation()
        if pressureMonitor == nil {
            pressureMonitor = PreviewMemoryMonitor { [weak self] active in
                Task {
                    await self?.setMemoryPressure(active)
                    if active { await EngineCurvePreview.clearCachedSourceAsync() }
                }
            }
        }
        let key = Key(url: url, resolution: resolution)
        guard let version = PreviewFileVersion(url.path) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if let entry = entries[key], entry.version == version {
            order.removeAll { $0 == key }; order.append(key)
            return entry.frame
        }
        guard let frame = NativePreviewImageDecoder.decode(contentsOf: url, resolution: resolution) else { return nil }
        try Task.checkCancellation()
        guard version == PreviewFileVersion(url.path) else { return nil }
        let entry = Entry(frame: frame, version: version)
        entries.removeValue(forKey: key); order.removeAll { $0 == key }
        if !underPressure, entry.cost <= byteLimit {
            entries[key] = entry; order.append(key)
            while order.count > 2 || entries.values.reduce(0, { $0 + $1.cost }) > byteLimit {
                entries.removeValue(forKey: order.removeFirst())
            }
        }
        return frame
    }
}

// At native size and above, show the actual source samples. NSImageView's
// default interpolation otherwise blends even an integer 2x enlargement.
// Keep the normal smooth downsampling when fitting a larger image to a window.
final class NativePreviewImageView: NSImageView {
    weak var canvasInteraction: CanvasInteractionController? {
        didSet {
            if (oldValue == nil) != (canvasInteraction == nil) { prepareViewport() }
        }
    }
    var displayedPixels: CGImage? {
        didSet { if oldValue !== displayedPixels { prepareViewport() } }
    }
    // Live previews already supply a bounded bitmap. Keep one drawing path
    // across slider pauses instead of swapping to a new Metal layer after 55 ms.
    var isLivePreview = false
    private var pressureMonitor: PreviewMemoryMonitor?
    private var underPressure = false

    func setMemoryPressure(_ active: Bool) {
        guard active != underPressure else { return }
        underPressure = active
        prepareViewport()
    }

    private var viewport: MetalPreviewViewport?
    private var upload: Task<Void, Never>?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        prepareViewport()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshViewport()
    }

    private func prepareViewport() {
        upload?.cancel()
        upload = nil
        viewport?.removeFromSuperview()
        viewport = nil
        needsDisplay = true
        guard !isLivePreview, window != nil, canvasInteraction != nil, alignmentStars.isEmpty,
              let pixels = displayedPixels, max(pixels.width, pixels.height) >= 1024 else { return }
        if pressureMonitor == nil {
            pressureMonitor = PreviewMemoryMonitor { [weak self] active in
                MainActor.assumeIsolated { self?.setMemoryPressure(active) }
            }
        }
        guard !underPressure else { return }
        upload = Task { [weak self] in
            // Avoid an upload for each intermediate frame during rapid selection.
            try? await Task.sleep(for: .milliseconds(55))
            guard !Task.isCancelled, let source = await PreviewTextureLoader.shared.prepare(pixels),
                  !Task.isCancelled, let self, self.displayedPixels === pixels else { return }
            let view = MetalPreviewViewport(source: source)
            self.viewport = view
            self.addSubview(view)
            self.refreshViewport()
            self.needsDisplay = true
        }
    }

    func refreshViewport() {
        guard let viewport else { return }
        guard let scroll = enclosingScrollView,
              let region = PreviewViewportRegion(bounds: bounds, visible: visibleRect, flipped: isFlipped,
                                                 scale: scroll.magnification * (window?.backingScaleFactor ?? 1)) else {
            if !viewport.isHidden { viewport.isHidden = true; needsDisplay = true }
            return
        }
        if viewport.isHidden {
            viewport.isHidden = false
            viewport.needsDisplay = true
            needsDisplay = true
        }
        viewport.update(region, nearest: usesNearestNeighbor)
    }
    var doubleClick: (() -> Void)?
    private var pointerTracking: NSTrackingArea?
    private var lastSampleTime: TimeInterval = 0
    private var dragOrigin: (point: NSPoint, scroll: NSPoint)?

    override var acceptsFirstResponder: Bool { canvasInteraction != nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        guard canvasInteraction != nil else { pointerTracking = nil; return }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
        pointerTracking = tracking
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard event.timestamp - lastSampleTime > 1.0 / 30.0,
              let controller = canvasInteraction, let pixels = displayedPixels,
              bounds.width > 0, bounds.height > 0 else { return }
        lastSampleTime = event.timestamp
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { controller.pixel = nil; return }
        let normalizedX = (point.x - bounds.minX) / bounds.width
        let normalizedY = isFlipped ? (point.y - bounds.minY) / bounds.height : 1 - (point.y - bounds.minY) / bounds.height
        let x = min(pixels.width - 1, max(0, Int(normalizedX * Double(pixels.width))))
        let y = min(pixels.height - 1, max(0, Int(normalizedY * Double(pixels.height))))
        guard let sample = pixels.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        var rgba = [UInt8](repeating: 0, count: 4)
        let sampled = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard sampled else { return }
        controller.pixel = CanvasPixelReading(x: min(Int(bounds.width) - 1, Int(normalizedX * bounds.width)),
                                             y: min(Int(bounds.height) - 1, Int(normalizedY * bounds.height)),
                                             red: Int(rgba[0]), green: Int(rgba[1]), blue: Int(rgba[2]))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        canvasInteraction?.pixel = nil
    }

    var samplePoint: ((CGPoint) -> Void)? {
        didSet {
            if (samplePoint == nil) != (oldValue == nil) { window?.invalidateCursorRects(for: self) }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if samplePoint != nil { addCursorRect(visibleRect, cursor: .crosshair) }
    }

    override func mouseDown(with event: NSEvent) {
        if canvasInteraction != nil { window?.makeFirstResponder(self) }
        guard let samplePoint, image != nil else {
            if canvasInteraction != nil, event.clickCount == 2 { doubleClick?(); return }
            if canvasInteraction != nil, let scroll = enclosingScrollView {
                dragOrigin = (event.locationInWindow, scroll.contentView.bounds.origin)
                return
            }
            super.mouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return }
        let y = (point.y - bounds.minY) / bounds.height
        samplePoint(CGPoint(x: (point.x - bounds.minX) / bounds.width, y: isFlipped ? y : 1 - y))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOrigin, let scroll = enclosingScrollView else { super.mouseDragged(with: event); return }
        let scale = max(scroll.magnification, 0.0001)
        let delta = NSPoint(x: (event.locationInWindow.x - dragOrigin.point.x) / scale,
                            y: (event.locationInWindow.y - dragOrigin.point.y) / scale)
        scroll.contentView.scroll(to: NSPoint(x: dragOrigin.scroll.x - delta.x, y: dragOrigin.scroll.y - delta.y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if dragOrigin != nil { dragOrigin = nil; return }
        super.mouseUp(with: event)
    }

    var alignmentStars: [CGPoint] = [] {
        didSet {
            if alignmentStars.isEmpty != oldValue.isEmpty { prepareViewport() }
            if alignmentStars != oldValue { needsDisplay = true }
        }
    }

    var usesNearestNeighbor = false {
        didSet {
            guard usesNearestNeighbor != oldValue else { return }
            layer?.magnificationFilter = usesNearestNeighbor ? .nearest : .linear
            layer?.minificationFilter = usesNearestNeighbor ? .nearest : .linear
            refreshViewport()
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let context = NSGraphicsContext.current
        let previousInterpolation = context?.imageInterpolation
        if usesNearestNeighbor { context?.imageInterpolation = .none }
        defer {
            if let previousInterpolation { context?.imageInterpolation = previousInterpolation }
        }
        if viewport?.isHidden != false { super.draw(dirtyRect) }
        guard image != nil else { return }
        let magnification = enclosingScrollView?.magnification ?? 1
        let zoom = magnification.isFinite && magnification > 0 ? magnification : 1
        let matte = NSBezierPath(rect: bounds.insetBy(dx: 0.5 / zoom, dy: 0.5 / zoom))
        matte.lineWidth = 1 / zoom
        PhotonStackTheme.nsCanvasMatte.setStroke()
        matte.stroke()
        guard !alignmentStars.isEmpty else { return }
        let radius = 4.5 / zoom
        let path = NSBezierPath()
        for star in alignmentStars {
            let center = CGPoint(x: star.x * bounds.width, y: (isFlipped ? star.y : 1 - star.y) * bounds.height)
            let ring = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
            if dirtyRect.intersects(ring) { path.appendOval(in: ring) }
        }
        path.lineWidth = 3 / zoom
        NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5).setStroke()
        path.stroke()
        path.lineWidth = 1 / zoom
        PhotonStackTheme.nsOverlayStar.setStroke()
        path.stroke()
    }
}

struct NativeImagePreview: NSViewRepresentable {
    @Environment(\.canvasBackground) private var canvasBackground
    @Environment(\.canvasInteraction) private var canvasInteraction
    @Environment(\.canvasProvenance) private var canvasProvenance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let url: URL
    @Binding var magnification: Double
    @Binding var fitToWindow: Bool
    var decodedImage: CGImage? = nil
    var decodedSize: CGSize? = nil
    var isLiveTone = false
    var samplePoint: ((CGPoint) -> Void)? = nil
    var centerFirstImage = false
    var alignmentStars: [CGPoint] = []

    func makeNSView(context: Context) -> NSScrollView {
        let imageView = NativePreviewImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.wantsLayer = true
        imageView.layerContentsRedrawPolicy = .onSetNeedsDisplay

        let scrollView = NativePreviewScrollView()
        scrollView.contentView = CenteringClipView()
        scrollView.drawsBackground = true
        scrollView.backgroundColor = PhotonStackTheme.canvasNSColor(for: canvasBackground)
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 8.0
        scrollView.magnification = 1.0
        scrollView.documentView = imageView

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        scrollView.backgroundColor = PhotonStackTheme.canvasNSColor(for: canvasBackground)
        (context.coordinator.imageView as? NativePreviewImageView)?.samplePoint = samplePoint
        (context.coordinator.imageView as? NativePreviewImageView)?.alignmentStars = alignmentStars
        context.coordinator.centerFirstImage = centerFirstImage
        context.coordinator.canvasInteraction = canvasInteraction
        context.coordinator.provenance = canvasProvenance
        context.coordinator.animateReplacement = canvasInteraction != nil && !reduceMotion
        if let imageView = context.coordinator.imageView as? NativePreviewImageView {
            if imageView.canvasInteraction !== canvasInteraction {
                imageView.canvasInteraction = canvasInteraction
                imageView.updateTrackingAreas()
            }
            imageView.doubleClick = { canvasInteraction?.actions?.toggleZoom() }
        }
        if let canvasInteraction {
            canvasInteraction.nativeOwner = ObjectIdentifier(context.coordinator)
            canvasInteraction.beginNativePeek = { [weak coordinator = context.coordinator] in
                coordinator?.beginPeek(magnification: magnification, fit: fitToWindow) { zoom, fit in
                    self.magnification = zoom; self.fitToWindow = fit
                }
            }
            canvasInteraction.endNativePeek = { [weak coordinator = context.coordinator] in
                coordinator?.endPeek { zoom, fit in self.magnification = zoom; self.fitToWindow = fit }
            }
        }
        if let nativeScrollView = scrollView as? NativePreviewScrollView {
            nativeScrollView.viewportLaidOut = { [weak coordinator = context.coordinator] in
                coordinator?.centerInitialImageIfNeeded()
                if self.fitToWindow, self.decodedImage == nil, let coordinator, let scrollView = coordinator.scrollView {
                    let resolution = NativePreviewResolution.viewport(Coordinator.previewPixelLimit(in: scrollView))
                    if coordinator.resolution != resolution {
                        coordinator.updateImage(self.url, resolution: resolution)
                    }
                }
            }
            nativeScrollView.backingPropertiesChanged = { [weak coordinator = context.coordinator] in
                coordinator?.applyZoom(
                    magnification: self.magnification,
                    fitToWindow: self.fitToWindow,
                    updateMagnification: { self.magnification = $0 }
                )
            }
            nativeScrollView.userMagnificationChanged = { [weak scrollView, weak coordinator = context.coordinator] value in
                guard let scrollView else { return }
                coordinator?.cancelDeferredFitZoom()
                coordinator?.imageView?.needsDisplay = true
                self.fitToWindow = false
                self.magnification = NativePreviewZoom.pixelMagnification(
                    scrollMagnification: value,
                    backingScale: Coordinator.backingScale(for: scrollView)
                )
            }
        }
        (context.coordinator.imageView as? NativePreviewImageView)?.isLivePreview = isLiveTone
        context.coordinator.imageLoaded = { [weak coordinator = context.coordinator] in
            coordinator?.applyZoom(magnification: self.magnification, fitToWindow: self.fitToWindow,
                                   updateMagnification: { self.magnification = $0 })
        }
        let resolution: NativePreviewResolution = if decodedImage != nil { .native }
            else if fitToWindow { .viewport(Coordinator.previewPixelLimit(in: scrollView)) }
            else { .forZoom(magnification) }
        if context.coordinator.url != url || context.coordinator.decodedImage !== decodedImage ||
            context.coordinator.resolution != resolution {
            context.coordinator.updateImage(url, decodedImage: decodedImage, decodedSize: decodedSize,
                                            resolution: resolution)
        }

        context.coordinator.applyZoom(
            magnification: magnification,
            fitToWindow: fitToWindow,
            updateMagnification: { value in
                self.magnification = value
            }
        )
        if fitToWindow {
            context.coordinator.scheduleDeferredFitZoom(
                magnification: magnification,
                updateMagnification: { value in
                    self.magnification = value
                }
            )
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        (coordinator.imageView as? NativePreviewImageView)?.displayedPixels = nil
        coordinator.canvasInteraction?.detachNative(owner: ObjectIdentifier(coordinator))
        coordinator.cancelImageLoad()
        coordinator.cancelDeferredFitZoom()
        coordinator.imageLoaded = nil
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(imageLoader: canvasInteraction?.imageLoader ?? NativePreviewImageLoader())
    }

    @MainActor final class Coordinator {
        weak var imageView: NSImageView?
        weak var scrollView: NSScrollView?
        var url: URL?
        var decodedImage: CGImage?
        var resolution: NativePreviewResolution = .native
        private var displayedURL: URL?
        var naturalImageSize: CGSize = .zero
        var centerFirstImage = false
        weak var canvasInteraction: CanvasInteractionController?
        var provenance: CanvasHUDInfo?
        var animateReplacement = false
        private var savedPeek: (zoom: Double, fit: Bool, scrollZoom: CGFloat, origin: NSPoint)?
        private var needsInitialCenter = false
        private var deferredFitZoomScheduled = false
        private var fitZoomGeneration = 0

        private let imageLoader: NativePreviewImageLoader
        private var imageTask: Task<Void, Never>?
        private var imageGeneration = 0
        var imageLoaded: (() -> Void)?

        init(imageLoader: NativePreviewImageLoader = NativePreviewImageLoader()) {
            self.imageLoader = imageLoader
        }

        func beginPeek(magnification: Double, fit: Bool, update: (Double, Bool) -> Void) {
            guard savedPeek == nil, let scrollView, let imageView, imageView.image != nil else { return }
            cancelDeferredFitZoom()
            savedPeek = (magnification, fit, scrollView.magnification, scrollView.contentView.bounds.origin)
            let pointer = imageView.convert(scrollView.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            let anchor = imageView.visibleRect.contains(pointer) ? pointer : scrollView.contentView.bounds.center
            update(1, false)
            scrollView.setMagnification(CGFloat(NativePreviewZoom.scrollMagnification(pixelMagnification: 1,
                                                                                     backingScale: Self.backingScale(for: scrollView))), centeredAt: anchor)
            (imageView as? NativePreviewImageView)?.usesNearestNeighbor = true
        }

        func endPeek(update: (Double, Bool) -> Void) {
            guard let savedPeek else { return }
            self.savedPeek = nil
            update(savedPeek.zoom, savedPeek.fit)
            guard let scrollView else { return }
            scrollView.magnification = savedPeek.scrollZoom
            scrollView.contentView.scroll(to: savedPeek.origin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            (imageView as? NativePreviewImageView)?.usesNearestNeighbor = savedPeek.zoom >= 1
        }

        func cancelImageLoad() {
            imageGeneration &+= 1
            imageTask?.cancel()
            imageTask = nil
        }

        static func previewPixelLimit(in view: NSScrollView) -> Int {
            let pixels = max(view.bounds.width, view.bounds.height) * backingScale(for: view)
            // Quantization avoids decoding again for every point of a resize.
            return max(512, Int(ceil(pixels / 256)) * 256)
        }

        func updateImage(_ newURL: URL, decodedImage: CGImage? = nil, decodedSize: CGSize? = nil,
                         resolution: NativePreviewResolution = .native) {
            cancelImageLoad()
            let sourceChanged = url != newURL
            url = newURL
            self.resolution = resolution
            self.decodedImage = decodedImage
            let provenance = self.provenance
            if let image = decodedImage {
                let size = decodedSize ?? CGSize(width: image.width, height: image.height)
                setImage(NativePreviewFrame(pixels: image, sourceSize: size), from: newURL, provenance: provenance)
                imageLoaded?()
                return
            }
            // Main-canvas processing keeps the previous image until replacement
            // pixels arrive. Other previews retain their original clear-on-load.
            if sourceChanged && canvasInteraction == nil {
                imageView?.image = nil
                (imageView as? NativePreviewImageView)?.displayedPixels = nil
            }
            let interaction = canvasInteraction
            let owner = ObjectIdentifier(self)
            Task { @MainActor [weak interaction] in
                guard interaction?.nativeOwner == owner else { return }
                interaction?.loading = true
                interaction?.loadFailure = nil
            }
            let generation = imageGeneration
            let loader = imageLoader
            imageTask = Task { [weak self] in
                guard let frame = try? await loader.loadFrame(newURL, resolution: resolution) else {
                    guard !Task.isCancelled, let self, generation == self.imageGeneration else { return }
                    self.canvasInteraction?.loading = false
                    self.canvasInteraction?.loadFailure = newURL.lastPathComponent
                    return
                }
                guard !Task.isCancelled, let self, generation == self.imageGeneration else { return }
                self.setImage(frame, from: newURL, provenance: provenance)
                self.imageLoaded?()
            }
        }

        @MainActor
        private func setImage(_ frame: NativePreviewFrame, from source: URL, provenance: CanvasHUDInfo?) {
            let previousVisibleRect = scrollView?.contentView.bounds
            let previousSize = naturalImageSize
            let nextSize = frame.sourceSize
            if centerFirstImage && previousSize == .zero { needsInitialCenter = true }
            let sizeChanged = abs(previousSize.width - nextSize.width) > 0.5 || abs(previousSize.height - nextSize.height) > 0.5

            if animateReplacement, displayedURL != source, imageView?.image != nil {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = 0.15
                imageView?.layer?.add(transition, forKey: kCATransition)
            } else {
                imageView?.layer?.removeAnimation(forKey: kCATransition)
            }
            displayedURL = source
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                imageView?.image = NSImage(cgImage: frame.pixels, size: nextSize)
            }
            naturalImageSize = nextSize
            (imageView as? NativePreviewImageView)?.displayedPixels = frame.pixels
            let interaction = canvasInteraction
            let owner = ObjectIdentifier(self)
            Task { @MainActor [weak interaction] in
                guard let interaction, interaction.nativeOwner == owner else { return }
                if interaction.imageSize != nextSize { interaction.imageSize = nextSize }
                if interaction.displayedInfo != provenance { interaction.displayedInfo = provenance }
                interaction.pixel = nil
                if interaction.loading { interaction.loading = false }
                if interaction.loadFailure != nil { interaction.loadFailure = nil }
            }

            if sizeChanged || imageView?.frame.size == .zero {
                let width = max(naturalImageSize.width, 1)
                let height = max(naturalImageSize.height, 1)
                imageView?.frame = CGRect(x: 0, y: 0, width: width, height: height)
                if let previousVisibleRect, let scrollView {
                    let origin = NativePreviewZoom.replacementOrigin(visible: previousVisibleRect, from: previousSize, to: nextSize)
                    let clip = scrollView.contentView
                    let proposed = CGRect(origin: origin, size: clip.bounds.size)
                    clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
                    scrollView.reflectScrolledClipView(clip)
                }
            }
            (imageView as? NativePreviewImageView)?.refreshViewport()
            imageView?.needsDisplay = true
        }

        @MainActor
        func applyZoom(magnification: Double, fitToWindow: Bool, updateMagnification: @MainActor @escaping (Double) -> Void) {
            if fitToWindow == false {
                cancelDeferredFitZoom()
            }
            guard let scrollView else {
                return
            }

            // The document uses one point per source pixel. NSScrollView zoom
            // operates in points, while the toolbar reports physical screen pixels.
            let scale = Self.backingScale(for: scrollView)
            let fitted = fittedMagnification(in: scrollView)
            let minimum = min(0.1, NativePreviewZoom.pixelMagnification(scrollMagnification: fitted, backingScale: scale))
            scrollView.minMagnification = CGFloat(NativePreviewZoom.scrollMagnification(pixelMagnification: minimum, backingScale: scale))
            scrollView.maxMagnification = CGFloat(NativePreviewZoom.scrollMagnification(pixelMagnification: 8, backingScale: scale))
            let target = fitToWindow
                ? NativePreviewZoom.pixelMagnification(scrollMagnification: fitted, backingScale: scale)
                : magnification
            let clamped = min(max(target, minimum), 8)
            (imageView as? NativePreviewImageView)?.usesNearestNeighbor = clamped >= 1
            let scrollTarget = NativePreviewZoom.scrollMagnification(pixelMagnification: clamped, backingScale: scale)
            if abs(Double(scrollView.magnification) - scrollTarget) > 0.0001 {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    scrollView.setMagnification(CGFloat(scrollTarget), centeredAt: scrollView.contentView.bounds.center)
                }
                imageView?.needsDisplay = true
            }

            if abs(magnification - clamped) > 0.001 {
                // A queued fit from imageLoaded must not undo a newer pinch or zoom command.
                let generation = fitZoomGeneration
                Task { @MainActor [weak self, weak scrollView] in
                    guard let self, generation == self.fitZoomGeneration, let scrollView,
                          abs(Double(scrollView.magnification) - scrollTarget) < 0.0001 else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        updateMagnification(clamped)
                    }
                }
            }
            centerInitialImageIfNeeded()
        }

        /// Layout may arrive after the decoded image. Consume this request once,
        /// so later image switches, viewport changes and user pans never recenter.
        func centerInitialImageIfNeeded() {
            guard needsInitialCenter, let scrollView, naturalImageSize.width > 0, naturalImageSize.height > 0,
                  scrollView.contentSize.width > 0, scrollView.contentSize.height > 0 else { return }
            needsInitialCenter = false
            let visible = scrollView.contentView.bounds.size
            scrollView.contentView.scroll(to: NSPoint(x: (naturalImageSize.width - visible.width) / 2,
                                                     y: (naturalImageSize.height - visible.height) / 2))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        @MainActor
        static func backingScale(for view: NSView) -> Double {
            Double(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
        }

        @MainActor
        func cancelDeferredFitZoom() {
            fitZoomGeneration &+= 1
            deferredFitZoomScheduled = false
        }

        @MainActor
        func scheduleDeferredFitZoom(magnification: Double, updateMagnification: @MainActor @escaping (Double) -> Void) {
            guard deferredFitZoomScheduled == false else {
                return
            }
            deferredFitZoomScheduled = true
            let generation = fitZoomGeneration
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard generation == fitZoomGeneration else { return }
                deferredFitZoomScheduled = false
                applyZoom(
                    magnification: magnification,
                    fitToWindow: true,
                    updateMagnification: updateMagnification
                )
            }
        }

        @MainActor
        private func fittedMagnification(in scrollView: NSScrollView) -> Double {
            guard naturalImageSize.width > 0, naturalImageSize.height > 0 else {
                return 1.0
            }

            let visibleSize = scrollView.contentSize
            guard visibleSize.width > 0, visibleSize.height > 0 else {
                return 1.0
            }

            let horizontalScale = visibleSize.width / naturalImageSize.width
            let verticalScale = visibleSize.height / naturalImageSize.height
            return Double(min(horizontalScale, verticalScale))
        }
    }

    final class CenteringClipView: NSClipView {
        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
            var rect = super.constrainBoundsRect(proposedBounds)
            guard let documentView else {
                return rect
            }

            let documentFrame = documentView.frame
            if documentFrame.width < bounds.width {
                rect.origin.x = (documentFrame.width - bounds.width) / 2.0
            }
            if documentFrame.height < bounds.height {
                rect.origin.y = (documentFrame.height - bounds.height) / 2.0
            }
            return rect
        }
    }
}

private extension CGRect {
    var center: CGPoint {
        CGPoint(x: midX, y: midY)
    }
}
#endif
