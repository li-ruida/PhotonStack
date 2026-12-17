import Foundation
import PhotonStackAppCore
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum LayerStackPreviewError: LocalizedError {
    case noVisibleLayers
    case cannotReadLayer(String)
    case cannotReadMask(String)
    case cannotRender

    var errorDescription: String? {
        switch self {
        case .noVisibleLayers:
            return "没有可预览的可见图层 / No visible layers with preview images"
        case let .cannotReadLayer(name):
            return "无法读取图层图像 / Could not read layer image\n\(name)"
        case let .cannotReadMask(name):
            return "无法读取图层蒙版 / Could not read mask for layer\n\(name)"
        case .cannotRender:
            return "无法生成图层合成预览 / Could not render layer stack preview"
        }
    }
}

enum MaskEditingError: LocalizedError {
    case cannotReadMask
    case cannotRenderMask
    case cannotEncodeStrokes
    case cannotDecodeStrokes

    var errorDescription: String? {
        switch self {
        case .cannotReadMask:
            return "无法读取图层蒙版 / Could not read the layer mask"
        case .cannotRenderMask:
            return "无法生成调整后的蒙版 / Could not render the edited layer mask"
        case .cannotEncodeStrokes:
            return "无法保存蒙版笔迹 / Could not save layer mask brush strokes"
        case .cannotDecodeStrokes:
            return "无法读取已保存的蒙版笔迹 / Could not read saved layer mask brush strokes"
        }
    }
}

actor LayerPreviewWorker {
    func render(_ body: @Sendable () throws -> Void) throws {
        try Task.checkCancellation()
        try body()
    }
}

enum LayerRenderer {
    private static let layerContext = CIContext(options: [.workingColorSpace: NSNull()])

    /// Encode a bounded mask thumbnail as red with per-pixel coverage. A
    /// black pixel must be transparent even on opaque AppKit backing layers.
    static func brushOverlay(_ mask: CGImage) -> CGImage? {
        let source = CIImage(cgImage: mask)
        let zero = CIVector(x: 0, y: 0, z: 0, w: 0)
        let overlay = source.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": zero, "inputGVector": zero, "inputBVector": zero,
            "inputAVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputBiasVector": CIVector(x: 1, y: 0, z: 0, w: 0)
        ])
        return layerContext.createCGImage(overlay, from: source.extent, format: .RGBA8,
                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    static func renderLayerStack(
        layers: [ProcessingLayer],
        output: URL,
        format: CIFormat,
        layerInputURLs: [ProcessingLayer.ID: URL] = [:],
        maskInputURLs: [ProcessingLayer.ID: URL] = [:]
    ) throws {
        let compositableLayers = layers.filter { $0.kind != .mask }
        guard let firstLayer = compositableLayers.first,
              let firstURL = layerInputURLs[firstLayer.id] ?? firstLayer.inputURL
        else {
            throw LayerStackPreviewError.noVisibleLayers
        }
        guard var composite = CIImage(contentsOf: firstURL, options: [.applyOrientationProperty: true]) else {
            throw LayerStackPreviewError.cannotReadLayer(firstLayer.name)
        }
        let extent = composite.extent
        composite = try preparedLayerImage(
            composite,
            layer: firstLayer,
            extent: extent,
            maskInputURLs: maskInputURLs
        )

        for layer in compositableLayers.dropFirst() {
            guard let inputURL = layerInputURLs[layer.id] ?? layer.inputURL else {
                throw LayerStackPreviewError.cannotReadLayer(layer.name)
            }
            guard var foreground = CIImage(contentsOf: inputURL, options: [.applyOrientationProperty: true]) else {
                throw LayerStackPreviewError.cannotReadLayer(layer.name)
            }

            foreground = try preparedLayerImage(
                foreground,
                layer: layer,
                extent: extent,
                maskInputURLs: maskInputURLs
            )

            composite = blend(foreground: foreground, over: composite, mode: layer.blendMode)
                .cropped(to: extent)
        }

        let context = layerContext
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw LayerStackPreviewError.cannotRender
        }
        try AtomicLocalImageWriter.write(
            to: output,
            validate: { AtomicLocalImageWriter.hasCompleteRenderedImageHeader($0) }
        ) { temporaryOutput in
            try context.writePNGRepresentation(
                of: composite,
                to: temporaryOutput,
                format: format,
                colorSpace: colorSpace
            )
        }
    }

    static func renderEmptyLayerStack(sourceURL: URL, output: URL, format: CIFormat) throws {
        guard let source = CIImage(contentsOf: sourceURL, options: [.applyOrientationProperty: true]) else {
            throw LayerStackPreviewError.cannotReadLayer(sourceURL.lastPathComponent)
        }
        let transparent = CIImage(color: .clear).cropped(to: source.extent)
        let context = layerContext
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw LayerStackPreviewError.cannotRender
        }
        try AtomicLocalImageWriter.write(
            to: output,
            validate: { AtomicLocalImageWriter.hasCompleteRenderedImageHeader($0) }
        ) { temporaryOutput in
            try context.writePNGRepresentation(
                of: transparent,
                to: temporaryOutput,
                format: format,
                colorSpace: colorSpace
            )
        }
    }

    private static func preparedLayerImage(
        _ inputImage: CIImage,
        layer: ProcessingLayer,
        extent: CGRect,
        maskInputURLs: [ProcessingLayer.ID: URL]
    ) throws -> CIImage {
        let layerExtent = inputImage.extent
        var prepared = inputImage.cropped(to: extent)
        if layer.maskArtifactID != nil {
            guard let maskURL = maskInputURLs[layer.id],
                  let maskImage = CIImage(contentsOf: maskURL, options: [.applyOrientationProperty: true])
            else {
                throw LayerStackPreviewError.cannotReadMask(layer.name)
            }
            let opaqueBlack = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
                .cropped(to: extent)
            var fittedMask = image(maskImage, fittedTo: layerExtent)
                .composited(over: opaqueBlack)
                .cropped(to: extent)
            if layer.parameters["maskInverted"] == "true" {
                fittedMask = fittedMask.applyingFilter("CIColorInvert")
            }
            let featherFraction = ProcessingLimits.normalizedFinite(
                layer.parameters["maskFeatherFraction"].flatMap(Double.init) ?? 0,
                in: 0...0.1,
                fallback: 0
            )
            if featherFraction > 0 {
                let radius = min(layerExtent.width, layerExtent.height) * featherFraction
                fittedMask = fittedMask
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: extent)
            }
            let density = ProcessingLimits.normalizedFinite(
                layer.parameters["maskDensity"].flatMap(Double.init) ?? 1,
                in: 0...1,
                fallback: 1
            )
            if density < 0.9999 {
                let densityValue = CGFloat(density)
                let bias = CGFloat(1 - density)
                fittedMask = fittedMask.applyingFilter(
                    "CIColorMatrix",
                    parameters: [
                        "inputRVector": CIVector(x: densityValue, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: densityValue, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: densityValue, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                        "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
                    ]
                )
            }
            let transparent = CIImage(color: .clear).cropped(to: extent)
            prepared = prepared.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: transparent,
                    kCIInputMaskImageKey: fittedMask,
                ]
            )
            .cropped(to: extent)
        }
        return image(prepared, applyingOpacity: layer.opacity)
    }

    static func renderMaskBrushStrokes(
        _ strokes: [MaskBrushStroke],
        input: URL,
        output: URL
    ) throws {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                  kCGImageSourceShouldCache: true,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: image.width,
                  height: image.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw MaskEditingError.cannotReadMask
        }

        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let minimumDimension = min(width, height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        context.setShouldAntialias(true)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)

        for stroke in strokes where stroke.points.isEmpty == false && stroke.opacity > 0 {
            let points = stroke.points.map { point in
                CGPoint(
                    x: CGFloat(point.x) * width,
                    y: (1 - CGFloat(point.y)) * height
                )
            }
            let diameter = max(1, CGFloat(stroke.diameterFraction) * minimumDimension)
            let color = CGColor(
                gray: stroke.mode == .reveal ? 1 : 0,
                alpha: CGFloat(stroke.opacity)
            )
            context.setBlendMode(.normal)
            context.setFillColor(color)
            context.setStrokeColor(color)
            context.setLineWidth(diameter)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            if points.count == 1, let point = points.first {
                context.fillEllipse(in: CGRect(
                    x: point.x - diameter * 0.5,
                    y: point.y - diameter * 0.5,
                    width: diameter,
                    height: diameter
                ))
            } else {
                context.addLines(between: points)
                context.strokePath()
            }
        }

        guard let editedImage = context.makeImage() else {
            throw MaskEditingError.cannotRenderMask
        }

        try AtomicLocalImageWriter.write(
            to: output,
            validate: { AtomicLocalImageWriter.hasCompleteRenderedImageHeader($0) }
        ) { temporaryOutput in
            guard let destination = CGImageDestinationCreateWithURL(
                temporaryOutput as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                throw MaskEditingError.cannotRenderMask
            }
            CGImageDestinationAddImage(destination, editedImage, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw MaskEditingError.cannotRenderMask
            }
        }
    }

    static func encodeMaskBrushStrokes(_ strokes: [MaskBrushStroke]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(strokes)
        guard let text = String(data: data, encoding: .utf8) else {
            throw MaskEditingError.cannotEncodeStrokes
        }
        return text
    }

    static func decodeMaskBrushStrokes(_ parameters: [String: String]) throws -> [MaskBrushStroke] {
        guard let text = parameters["brushStrokes"] else {
            return []
        }
        guard let data = text.data(using: .utf8) else {
            throw MaskEditingError.cannotDecodeStrokes
        }
        do {
            return try JSONDecoder().decode([MaskBrushStroke].self, from: data)
        } catch {
            throw MaskEditingError.cannotDecodeStrokes
        }
    }

    private static func image(_ inputImage: CIImage, fittedTo extent: CGRect) -> CIImage {
        let sourceExtent = inputImage.extent
        guard sourceExtent.width > 0, sourceExtent.height > 0 else {
            return inputImage.cropped(to: extent)
        }
        return inputImage
            .transformed(by: CGAffineTransform(translationX: -sourceExtent.minX, y: -sourceExtent.minY))
            .transformed(by: CGAffineTransform(
                scaleX: extent.width / sourceExtent.width,
                y: extent.height / sourceExtent.height
            ))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
    }

    private static func image(_ image: CIImage, applyingOpacity opacity: Double) -> CIImage {
        image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: min(max(opacity, 0.0), 1.0)),
            ]
        )
    }

    private static func blend(foreground: CIImage, over background: CIImage, mode: ProcessingLayerBlendMode) -> CIImage {
        let filterName: String
        switch mode {
        case .normal:
            filterName = "CISourceOverCompositing"
        case .screen:
            filterName = "CIScreenBlendMode"
        case .lighten:
            filterName = "CILightenBlendMode"
        case .multiply:
            filterName = "CIMultiplyBlendMode"
        case .overlay:
            filterName = "CIOverlayBlendMode"
        }
        return foreground.applyingFilter(filterName, parameters: [kCIInputBackgroundImageKey: background])
    }
}
