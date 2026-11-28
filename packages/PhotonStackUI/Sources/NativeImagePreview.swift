#if os(macOS)
import AppKit
import CoreImage
import ImageIO
import PhotonStackAppCore
import SwiftUI

enum NativePreviewZoom {
    static func scrollMagnification(pixelMagnification: Double, backingScale: Double) -> Double {
        pixelMagnification / validScale(backingScale)
    }

    static func pixelMagnification(scrollMagnification: Double, backingScale: Double) -> Double {
        scrollMagnification * validScale(backingScale)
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

enum NativePreviewImageDecoder {
    private static let displayContext = CIContext(options: [.cacheIntermediates: false])
    static func decodeCGImage(contentsOf url: URL, maximumPixelSize: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let maximumDimension = min(max(width, height), maximumPixelSize ?? Int.max)
        if maximumDimension > 0 {
            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) {
                return displayImage(from: image)
            }
        }

        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else {
            return nil
        }
        return displayImage(from: image)
    }

    static func sourceSize(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        let rotated = (5...8).contains((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        return rotated ? CGSize(width: height.intValue, height: width.intValue)
                       : CGSize(width: width.intValue, height: height.intValue)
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

// A serial actor keeps ImageIO/CI work off the main actor and bounds both
// concurrent decoding and retained pixels. The cache dies with its preview.
actor NativePreviewImageLoader {
    private struct Entry {
        let image: CGImage
        let modified: Date
        let size: Int
        var cost: Int { image.bytesPerRow * image.height }
    }
    private struct Key: Hashable {
        let url: URL
        let maximumPixelSize: Int?
    }
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []
    // Keep one native 61 MP RGBA8 preview on smaller machines, and two on
    // larger machines. Entry count and byte cost still bound retained memory.
    private let byteLimit = Int(min(512 * 1024 * 1024,
                                   max(256 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 64)))

    func sourceSize(_ url: URL) -> CGSize? { NativePreviewImageDecoder.sourceSize(at: url) }

    func load(_ url: URL, maximumPixelSize: Int? = nil) throws -> CGImage? {
        try Task.checkCancellation()
        let key = Key(url: url, maximumPixelSize: maximumPixelSize)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let modified = attributes[.modificationDate] as? Date ?? .distantPast
        let size = attributes[.size] as? Int ?? 0
        if let entry = entries[key], entry.modified == modified, entry.size == size {
            order.removeAll { $0 == key }; order.append(key)
            return entry.image
        }
        guard let image = NativePreviewImageDecoder.decodeCGImage(contentsOf: url, maximumPixelSize: maximumPixelSize) else { return nil }
        try Task.checkCancellation()
        let entry = Entry(image: image, modified: modified, size: size)
        entries.removeValue(forKey: key); order.removeAll { $0 == key }
        if entry.cost <= byteLimit {
            entries[key] = entry; order.append(key)
            while order.count > 2 || entries.values.reduce(0, { $0 + $1.cost }) > byteLimit {
                entries.removeValue(forKey: order.removeFirst())
            }
        }
        return image
    }
}

// At native size and above, show the actual source samples. NSImageView's
// default interpolation otherwise blends even an integer 2x enlargement.
// Keep the normal smooth downsampling when fitting a larger image to a window.
final class NativePreviewImageView: NSImageView {
    weak var canvasInteraction: CanvasInteractionController?
    var displayedPixels: CGImage?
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
        didSet { if alignmentStars != oldValue { needsDisplay = true } }
    }

    var usesNearestNeighbor = false {
        didSet {
            guard usesNearestNeighbor != oldValue else { return }
            layer?.magnificationFilter = usesNearestNeighbor ? .nearest : .linear
            layer?.minificationFilter = usesNearestNeighbor ? .nearest : .linear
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
        super.draw(dirtyRect)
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
                    let limit = Coordinator.previewPixelLimit(in: scrollView)
                    if coordinator.maximumPixelSize != limit {
                        coordinator.updateImage(self.url, maximumPixelSize: limit)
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
        context.coordinator.imageLoaded = { [weak coordinator = context.coordinator] in
            coordinator?.applyZoom(magnification: self.magnification, fitToWindow: self.fitToWindow,
                                   updateMagnification: { self.magnification = $0 })
        }
        let maximumPixelSize = decodedImage == nil && fitToWindow ? Coordinator.previewPixelLimit(in: scrollView) : nil
        if context.coordinator.url != url || context.coordinator.decodedImage !== decodedImage ||
            context.coordinator.maximumPixelSize != maximumPixelSize {
            context.coordinator.updateImage(url, decodedImage: decodedImage, decodedSize: decodedSize,
                                            maximumPixelSize: maximumPixelSize)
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
        coordinator.canvasInteraction?.detachNative(owner: ObjectIdentifier(coordinator))
        coordinator.cancelImageLoad()
        coordinator.cancelDeferredFitZoom()
        coordinator.imageLoaded = nil
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor final class Coordinator {
        weak var imageView: NSImageView?
        weak var scrollView: NSScrollView?
        var url: URL?
        var decodedImage: CGImage?
        var maximumPixelSize: Int?
        var naturalImageSize: CGSize = .zero
        var centerFirstImage = false
        weak var canvasInteraction: CanvasInteractionController?
        var provenance: CanvasHUDInfo?
        var animateReplacement = false
        private var savedPeek: (zoom: Double, fit: Bool, scrollZoom: CGFloat, origin: NSPoint)?
        private var needsInitialCenter = false
        private var deferredFitZoomScheduled = false
        private var fitZoomGeneration = 0

        private let imageLoader = NativePreviewImageLoader()
        private var imageTask: Task<Void, Never>?
        private var imageGeneration = 0
        var imageLoaded: (() -> Void)?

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
                         maximumPixelSize: Int? = nil) {
            cancelImageLoad()
            let sourceChanged = url != newURL
            url = newURL
            self.maximumPixelSize = maximumPixelSize
            self.decodedImage = decodedImage
            let provenance = self.provenance
            if let image = decodedImage {
                setImage(NSImage(cgImage: image, size: decodedSize ?? CGSize(width: image.width, height: image.height)), provenance: provenance)
                imageLoaded?()
                return
            }
            // Main-canvas processing keeps the previous image until replacement
            // pixels arrive. Other previews retain their original clear-on-load.
            if sourceChanged && canvasInteraction == nil { imageView?.image = nil }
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
                guard let image = try? await loader.load(newURL, maximumPixelSize: maximumPixelSize) else {
                    guard !Task.isCancelled, let self, generation == self.imageGeneration else { return }
                    self.canvasInteraction?.loading = false
                    self.canvasInteraction?.loadFailure = newURL.lastPathComponent
                    return
                }
                let sourceSize = await loader.sourceSize(newURL) ?? CGSize(width: image.width, height: image.height)
                guard !Task.isCancelled, let self, generation == self.imageGeneration else { return }
                self.setImage(NSImage(cgImage: image, size: sourceSize), provenance: provenance)
                self.imageLoaded?()
            }
        }

        @MainActor
        func setImage(_ image: NSImage, provenance: CanvasHUDInfo? = nil) {
            let previousVisibleRect = scrollView?.contentView.bounds
            let previousSize = naturalImageSize
            let nextSize = image.size
            if centerFirstImage && previousSize == .zero { needsInitialCenter = true }
            let sizeChanged = abs(previousSize.width - nextSize.width) > 0.5 || abs(previousSize.height - nextSize.height) > 0.5

            if animateReplacement, imageView?.image != nil {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = 0.15
                imageView?.layer?.add(transition, forKey: "canvas-image-replacement")
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                imageView?.image = image
            }
            naturalImageSize = nextSize
            (imageView as? NativePreviewImageView)?.displayedPixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let interaction = canvasInteraction
            let owner = ObjectIdentifier(self)
            Task { @MainActor [weak interaction] in
                guard interaction?.nativeOwner == owner else { return }
                interaction?.imageSize = nextSize
                interaction?.displayedInfo = provenance
                interaction?.pixel = nil
                interaction?.loading = false
                interaction?.loadFailure = nil
            }

            if sizeChanged || imageView?.frame.size == .zero {
                let width = max(naturalImageSize.width, 1)
                let height = max(naturalImageSize.height, 1)
                imageView?.frame = CGRect(x: 0, y: 0, width: width, height: height)
                if let previousVisibleRect {
                    scrollView?.contentView.scroll(to: previousVisibleRect.origin)
                    scrollView?.reflectScrolledClipView(scrollView?.contentView ?? NSClipView())
                }
            }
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
            scrollView.minMagnification = CGFloat(NativePreviewZoom.scrollMagnification(pixelMagnification: 0.1, backingScale: scale))
            scrollView.maxMagnification = CGFloat(NativePreviewZoom.scrollMagnification(pixelMagnification: 8, backingScale: scale))
            let target = fitToWindow
                ? NativePreviewZoom.pixelMagnification(scrollMagnification: fittedMagnification(in: scrollView), backingScale: scale)
                : magnification
            let clamped = min(max(target, 0.1), 8)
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
                Task { @MainActor in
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
