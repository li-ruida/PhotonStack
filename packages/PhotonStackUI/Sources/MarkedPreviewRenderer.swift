import Foundation
import PhotonStackAppCore
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import CoreText

struct ArtifactMarkerLabelPlacement: Equatable {
    var rect: CGRect
    var anchor: CGPoint
    var drawsLeader: Bool
}

struct MarkerLabelLayout: Equatable {
    var placements: [Int: ArtifactMarkerLabelPlacement]
    var omittedCount: Int
    var overflowPlacement: ArtifactMarkerLabelPlacement?

    var overflowText: String? {
        guard omittedCount > 0, overflowPlacement != nil else {
            return nil
        }
        return "+\(omittedCount)"
    }
}

private struct MarkerLabelRequest {
    var index: Int
    var anchor: CGPoint
    var size: CGSize
}

private enum MarkedPreviewRenderingError: Error {
    case cannotDecodeInput
    case cannotCreateContext
    case cannotCreateDestination
    case cannotFinalizeDestination
}

enum MarkedPreviewRequest: Sendable {
    case artifact(URL, ArtifactTrailReport, Set<Int>)
    case cloud(URL, CloudRegionReport, Set<Int>)
}

actor MarkedPreviewWorker {
    private var renderer: MarkedPreviewRenderer?

    func render(_ request: MarkedPreviewRequest, directory: URL) throws -> URL? {
        try Task.checkCancellation()
        if renderer?.previewDirectory != directory { renderer = MarkedPreviewRenderer(directory: directory) }
        guard let renderer else { return nil }
        switch request {
        case let .artifact(input, report, indices):
            return try renderer.createArtifactMarkedPreview(input: input, report: report, selectedIndices: indices)
        case let .cloud(input, report, indices):
            return try renderer.createCloudMarkedPreview(input: input, report: report, selectedIndices: indices)
        }
    }
}

/// Owned by the serial marker worker; Core Graphics work and its decoded-source
/// cache stay off the main actor. Synchronous wrappers are used by rendering tests.
final class MarkedPreviewRenderer {
    let previewDirectory: URL
    private let artifactMarkerRendererRevision = "labels-v12-global-declutter-overflow-summary"
    private let cloudMarkerRendererRevision = "labels-v3-global-declutter-overflow-summary"
    init(directory: URL) { previewDirectory = directory }

    func createArtifactMarkedPreview(
        input: URL,
        report: ArtifactTrailReport,
        selectedIndices: Set<Int>
    ) throws -> URL? {
        let markerItems = report.topItems
        guard markerItems.isEmpty == false else {
            return nil
        }
        guard let base = markedPreviewImage(input),
              reportDimensionsMatch(width: base.width, height: base.height, reportWidth: report.imageWidth, reportHeight: report.imageHeight)
        else {
            throw MarkedPreviewRenderingError.cannotDecodeInput
        }

        let image = base.image
        try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        let output = previewDirectory.appendingPathComponent(
            "artifact-marked-\(artifactMarkerRendererRevision)-\(UUID().uuidString).jpg"
        )
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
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
            throw MarkedPreviewRenderingError.cannotCreateContext
        }

        let width = CGFloat(base.width)
        let height = CGFloat(base.height)
        context.scaleBy(x: CGFloat(image.width) / width, y: CGFloat(image.height) / height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let labelLayout = artifactMarkerLabelLayout(
            for: markerItems,
            selectedIndices: selectedIndices,
            imageSize: CGSize(width: width, height: height)
        )

        for item in markerItems {
            drawArtifactMarker(
                item,
                selected: selectedIndices.contains(item.index),
                imageHeight: height,
                labelPlacement: labelLayout.placements[item.index],
                in: context
            )
        }
        drawMarkerOverflowSummary(labelLayout, in: context)

        guard let markedImage = context.makeImage() else {
            throw MarkedPreviewRenderingError.cannotCreateDestination
        }

        try AtomicLocalImageWriter.write(
            to: output,
            validate: { AtomicLocalImageWriter.hasCompleteRenderedImageHeader($0) }
        ) { temporaryOutput in
            guard let destination = CGImageDestinationCreateWithURL(
                temporaryOutput as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                throw MarkedPreviewRenderingError.cannotCreateDestination
            }
            CGImageDestinationAddImage(destination, markedImage, [
                kCGImageDestinationLossyCompressionQuality: 0.95,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw MarkedPreviewRenderingError.cannotFinalizeDestination
            }
        }
        return output
    }

    func createCloudMarkedPreview(
        input: URL,
        report: CloudRegionReport,
        selectedIndices: Set<Int>
    ) throws -> URL? {
        guard report.items.isEmpty == false else {
            return nil
        }
        guard let base = markedPreviewImage(input),
              reportDimensionsMatch(width: base.width, height: base.height, reportWidth: report.imageWidth, reportHeight: report.imageHeight)
        else {
            throw MarkedPreviewRenderingError.cannotDecodeInput
        }

        let image = base.image
        try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        let output = previewDirectory.appendingPathComponent(
            "cloud-marked-\(cloudMarkerRendererRevision)-\(UUID().uuidString).jpg"
        )
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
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
            throw MarkedPreviewRenderingError.cannotCreateContext
        }

        let width = CGFloat(base.width)
        let height = CGFloat(base.height)
        context.scaleBy(x: CGFloat(image.width) / width, y: CGFloat(image.height) / height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let markerItems = report.topItems
        let labelLayout = cloudMarkerLabelLayout(
            for: markerItems,
            selectedIndices: selectedIndices,
            imageSize: CGSize(width: width, height: height)
        )

        for item in markerItems {
            drawCloudMarker(
                item,
                selected: selectedIndices.contains(item.index),
                imageHeight: height,
                labelPlacement: labelLayout.placements[item.index],
                in: context
            )
        }
        drawMarkerOverflowSummary(labelLayout, in: context)

        guard let markedImage = context.makeImage() else {
            throw MarkedPreviewRenderingError.cannotCreateDestination
        }

        try AtomicLocalImageWriter.write(
            to: output,
            validate: { AtomicLocalImageWriter.hasCompleteRenderedImageHeader($0) }
        ) { temporaryOutput in
            guard let destination = CGImageDestinationCreateWithURL(
                temporaryOutput as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                throw MarkedPreviewRenderingError.cannotCreateDestination
            }
            CGImageDestinationAddImage(destination, markedImage, [
                kCGImageDestinationLossyCompressionQuality: 0.95,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw MarkedPreviewRenderingError.cannotFinalizeDestination
            }
        }
        return output
    }

    private struct MarkedBase {
        let url: URL, modified: Date
        let size: Int64, inode: UInt64
        let width: Int, height: Int
        let image: CGImage
    }
    private var markedBase: MarkedBase?

    private func markedPreviewImage(_ url: URL) -> MarkedBase? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              let date = attrs[.modificationDate] as? Date, let size = attrs[.size] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
        if let cached = markedBase, cached.url == url, cached.modified == date,
           cached.size == size.int64Value, cached.inode == inode.uint64Value { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: min(2048, max(width, height))
              ] as CFDictionary) else { return nil }
        let rotated = (5...8).contains((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        let base = MarkedBase(url: url, modified: date, size: size.int64Value, inode: inode.uint64Value,
                              width: rotated ? height : width, height: rotated ? width : height, image: image)
        markedBase = base
        return base
    }

    private func reportDimensionsMatch(
        width: Int,
        height: Int,
        reportWidth: Int?,
        reportHeight: Int?
    ) -> Bool {
        guard let reportWidth, let reportHeight else {
            return true
        }
        return width == reportWidth && height == reportHeight
    }

    func artifactMarkerLabelPlacements(
        for items: [ArtifactTrailItem],
        selectedIndices: Set<Int>,
        imageSize: CGSize
    ) -> [Int: ArtifactMarkerLabelPlacement] {
        artifactMarkerLabelLayout(
            for: items,
            selectedIndices: selectedIndices,
            imageSize: imageSize
        ).placements
    }

    func artifactMarkerLabelLayout(
        for items: [ArtifactTrailItem],
        selectedIndices: Set<Int>,
        imageSize: CGSize
    ) -> MarkerLabelLayout {
        guard imageSize.width.isFinite,
              imageSize.height.isFinite,
              imageSize.width > 0,
              imageSize.height > 0
        else {
            return MarkerLabelLayout(placements: [:], omittedCount: 0, overflowPlacement: nil)
        }
        let pathObstacles = items.flatMap { item -> [CGRect] in
            let points = artifactMarkerPoints(item, imageHeight: imageSize.height)
            guard points.count >= 2 else {
                return []
            }
            let clearance = max(7, CGFloat(item.width) * 0.5 + 5)
            return zip(points, points.dropFirst()).map { pair in
                CGRect(
                    x: min(pair.0.x, pair.1.x),
                    y: min(pair.0.y, pair.1.y),
                    width: abs(pair.1.x - pair.0.x),
                    height: abs(pair.1.y - pair.0.y)
                ).insetBy(dx: -clearance, dy: -clearance)
            }
        }
        let requests = items.compactMap { item -> MarkerLabelRequest? in
            guard selectedIndices.contains(item.index) else {
                return nil
            }
            let points = artifactMarkerPoints(item, imageHeight: imageSize.height)
            guard points.isEmpty == false else {
                return nil
            }
            return MarkerLabelRequest(
                index: item.index,
                anchor: points[points.count / 2],
                size: artifactLabelSize(item.displayLabel, selected: true)
            )
        }
        return markerLabelLayout(
            requests: requests,
            obstacles: pathObstacles,
            imageSize: imageSize
        )
    }

    func cloudMarkerLabelPlacements(
        for items: [CloudRegionItem],
        selectedIndices: Set<Int>,
        imageSize: CGSize
    ) -> [Int: ArtifactMarkerLabelPlacement] {
        cloudMarkerLabelLayout(
            for: items,
            selectedIndices: selectedIndices,
            imageSize: imageSize
        ).placements
    }

    func cloudMarkerLabelLayout(
        for items: [CloudRegionItem],
        selectedIndices: Set<Int>,
        imageSize: CGSize
    ) -> MarkerLabelLayout {
        guard imageSize.width.isFinite,
              imageSize.height.isFinite,
              imageSize.width > 0,
              imageSize.height > 0
        else {
            return MarkerLabelLayout(placements: [:], omittedCount: 0, overflowPlacement: nil)
        }
        let obstacles = items.map {
            cloudMarkerBounds($0, imageHeight: imageSize.height)
                .insetBy(dx: -4, dy: -4)
        }
        let selectedItems = items.filter { selectedIndices.contains($0.index) }
        let unselectedItems = items.filter { selectedIndices.contains($0.index) == false }
        let requests = (selectedItems + unselectedItems).map { item in
            let selected = selectedIndices.contains(item.index)
            let bounds = cloudMarkerBounds(item, imageHeight: imageSize.height)
            return MarkerLabelRequest(
                index: item.index,
                anchor: CGPoint(x: bounds.midX, y: bounds.minY + 4),
                size: artifactLabelSize(item.displayLabel, selected: selected)
            )
        }
        return markerLabelLayout(
            requests: requests,
            obstacles: obstacles,
            imageSize: imageSize
        )
    }

    private func markerLabelLayout(
        requests: [MarkerLabelRequest],
        obstacles: [CGRect],
        imageSize: CGSize
    ) -> MarkerLabelLayout {
        var placements = markerLabelPlacements(
            requests: requests,
            obstacles: obstacles,
            imageSize: imageSize
        )
        var omittedCount = requests.count - placements.count
        guard omittedCount > 0 else {
            return MarkerLabelLayout(
                placements: placements,
                omittedCount: 0,
                overflowPlacement: nil
            )
        }

        let overflowIndex = Int.min
        while true {
            let overflowRequest = MarkerLabelRequest(
                index: overflowIndex,
                anchor: CGPoint(x: imageSize.width, y: imageSize.height),
                size: artifactLabelSize("+\(omittedCount)", selected: true)
            )
            if var overflowPlacement = markerLabelPlacements(
                requests: [overflowRequest],
                obstacles: obstacles,
                imageSize: imageSize,
                initialOccupiedRects: placements.values.map(\.rect)
            )[overflowIndex] {
                overflowPlacement.drawsLeader = false
                return MarkerLabelLayout(
                    placements: placements,
                    omittedCount: omittedCount,
                    overflowPlacement: overflowPlacement
                )
            }

            // Preserve at least one real label so the summary never replaces the
            // highest-priority candidate on a physically tiny canvas.
            guard placements.count > 1,
                  let lowestPriorityRequest = requests.reversed().first(where: {
                      placements[$0.index] != nil
                  })
            else {
                return MarkerLabelLayout(
                    placements: placements,
                    omittedCount: omittedCount,
                    overflowPlacement: nil
                )
            }
            placements.removeValue(forKey: lowestPriorityRequest.index)
            omittedCount += 1
        }
    }

    private func markerLabelPlacements(
        requests: [MarkerLabelRequest],
        obstacles: [CGRect],
        imageSize: CGSize,
        initialOccupiedRects: [CGRect] = []
    ) -> [Int: ArtifactMarkerLabelPlacement] {
        guard imageSize.width.isFinite,
              imageSize.height.isFinite,
              imageSize.width > 0,
              imageSize.height > 0
        else {
            return [:]
        }

        let imageBounds = CGRect(origin: .zero, size: imageSize)
        let margin = min(6, min(imageSize.width, imageSize.height) * 0.05)
        let insetBounds = imageBounds.insetBy(dx: margin, dy: margin)

        var occupiedRects = initialOccupiedRects
        var placements: [Int: ArtifactMarkerLabelPlacement] = [:]
        for request in requests {
            let anchor = request.anchor
            let labelSize = request.size
            let safeBounds = insetBounds.width >= labelSize.width && insetBounds.height >= labelSize.height
                ? insetBounds
                : imageBounds
            let candidates = artifactLabelCandidateRects(
                anchor: anchor,
                labelSize: labelSize,
                bounds: safeBounds,
                occupiedRects: occupiedRects
            )

            var bestRect: CGRect?
            var bestScore = CGFloat.greatestFiniteMagnitude
            for (candidateIndex, rect) in candidates.enumerated() {
                let labelOverlap = occupiedRects.reduce(CGFloat.zero) {
                    $0 + rectangleIntersectionArea($1, rect)
                }
                guard labelOverlap == 0 else {
                    continue
                }
                let obstacleOverlap = obstacles.reduce(CGFloat.zero) {
                    $0 + rectangleIntersectionArea($1, rect)
                }
                let anchorPenalty: CGFloat = rect.insetBy(dx: -2, dy: -2).contains(anchor) ? 10_000 : 0
                if obstacleOverlap == 0, anchorPenalty == 0 {
                    bestRect = rect
                    break
                }
                let distance = hypot(rect.midX - anchor.x, rect.midY - anchor.y)
                let score = obstacleOverlap * 25 + anchorPenalty +
                    distance * 0.05 + CGFloat(candidateIndex) * 0.0001
                if score < bestScore {
                    bestScore = score
                    bestRect = rect
                }
            }

            guard let rect = bestRect else {
                continue
            }
            let leaderDestination = nearestPoint(on: rect, to: anchor)
            let drawsLeader = hypot(
                leaderDestination.x - anchor.x,
                leaderDestination.y - anchor.y
            ) > 18
            placements[request.index] = ArtifactMarkerLabelPlacement(
                rect: rect,
                anchor: anchor,
                drawsLeader: drawsLeader
            )
            occupiedRects.append(rect)
        }
        return placements
    }

    private func artifactMarkerPoints(
        _ item: ArtifactTrailItem,
        imageHeight: CGFloat
    ) -> [CGPoint] {
        if item.path.count >= 2 {
            return item.path.map {
                CGPoint(x: CGFloat($0.x), y: imageHeight - CGFloat($0.y))
            }
        }
        return [
            CGPoint(x: CGFloat(item.x1), y: imageHeight - CGFloat(item.y1)),
            CGPoint(x: CGFloat(item.x2), y: imageHeight - CGFloat(item.y2)),
        ]
    }

    private func artifactLabelCandidateRects(
        anchor: CGPoint,
        labelSize: CGSize,
        bounds: CGRect,
        occupiedRects: [CGRect]
    ) -> [CGRect] {
        guard bounds.width >= labelSize.width, bounds.height >= labelSize.height else {
            return []
        }

        var candidates: [CGRect] = []
        var seenOrigins = Set<String>()
        func appendCandidate(_ origin: CGPoint) {
            let maximumX = bounds.maxX - labelSize.width
            let maximumY = bounds.maxY - labelSize.height
            let clampedOrigin = CGPoint(
                x: min(max(origin.x, bounds.minX), maximumX),
                y: min(max(origin.y, bounds.minY), maximumY)
            )
            let key = "\(Int((clampedOrigin.x * 10).rounded())):\(Int((clampedOrigin.y * 10).rounded()))"
            guard seenOrigins.insert(key).inserted else {
                return
            }
            candidates.append(CGRect(origin: clampedOrigin, size: labelSize))
        }

        for gap in [CGFloat(8), 18, 34, 58, 86, 120] {
            let origins = [
                CGPoint(x: anchor.x + gap, y: anchor.y - labelSize.height - gap),
                CGPoint(x: anchor.x + gap, y: anchor.y + gap),
                CGPoint(x: anchor.x - labelSize.width - gap, y: anchor.y - labelSize.height - gap),
                CGPoint(x: anchor.x - labelSize.width - gap, y: anchor.y + gap),
                CGPoint(x: anchor.x - labelSize.width * 0.5, y: anchor.y + gap),
                CGPoint(x: anchor.x - labelSize.width * 0.5, y: anchor.y - labelSize.height - gap),
                CGPoint(x: anchor.x + gap, y: anchor.y - labelSize.height * 0.5),
                CGPoint(x: anchor.x - labelSize.width - gap, y: anchor.y - labelSize.height * 0.5),
            ]
            for origin in origins {
                appendCandidate(origin)
            }
        }

        let spacing: CGFloat = 4
        for occupied in occupiedRects {
            let alignedY = [
                occupied.minY,
                occupied.midY - labelSize.height * 0.5,
                occupied.maxY - labelSize.height,
            ]
            for y in alignedY {
                appendCandidate(CGPoint(x: occupied.maxX + spacing, y: y))
                appendCandidate(CGPoint(x: occupied.minX - labelSize.width - spacing, y: y))
            }
            let alignedX = [
                occupied.minX,
                occupied.midX - labelSize.width * 0.5,
                occupied.maxX - labelSize.width,
            ]
            for x in alignedX {
                appendCandidate(CGPoint(x: x, y: occupied.maxY + spacing))
                appendCandidate(CGPoint(x: x, y: occupied.minY - labelSize.height - spacing))
            }
        }

        let columnCount = max(
            1,
            min(20, Int(floor((bounds.width + spacing) / (labelSize.width + spacing))))
        )
        let rowCount = max(
            1,
            min(20, Int(floor((bounds.height + spacing) / (labelSize.height + spacing))))
        )
        let horizontalSpan = max(0, bounds.width - labelSize.width)
        let verticalSpan = max(0, bounds.height - labelSize.height)
        var gridOrigins: [CGPoint] = []
        gridOrigins.reserveCapacity(columnCount * rowCount)
        for row in 0..<rowCount {
            let y = rowCount == 1
                ? bounds.midY - labelSize.height * 0.5
                : bounds.minY + verticalSpan * CGFloat(row) / CGFloat(rowCount - 1)
            for column in 0..<columnCount {
                let x = columnCount == 1
                    ? bounds.midX - labelSize.width * 0.5
                    : bounds.minX + horizontalSpan * CGFloat(column) / CGFloat(columnCount - 1)
                gridOrigins.append(CGPoint(x: x, y: y))
            }
        }
        gridOrigins.sort { left, right in
            let leftDistance = hypot(
                left.x + labelSize.width * 0.5 - anchor.x,
                left.y + labelSize.height * 0.5 - anchor.y
            )
            let rightDistance = hypot(
                right.x + labelSize.width * 0.5 - anchor.x,
                right.y + labelSize.height * 0.5 - anchor.y
            )
            if leftDistance != rightDistance {
                return leftDistance < rightDistance
            }
            if left.y != right.y {
                return left.y < right.y
            }
            return left.x < right.x
        }
        for origin in gridOrigins.prefix(80) {
            appendCandidate(origin)
        }
        return candidates
    }

    private func rectangleIntersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard intersection.isNull == false, intersection.isEmpty == false else {
            return 0
        }
        return intersection.width * intersection.height
    }

    private func nearestPoint(on rect: CGRect, to point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    private func cloudMarkerBounds(_ item: CloudRegionItem, imageHeight: CGFloat) -> CGRect {
        CGRect(
            x: CGFloat(item.x),
            y: imageHeight - CGFloat(item.y) - CGFloat(item.height),
            width: CGFloat(item.width),
            height: CGFloat(item.height)
        )
    }

    private func drawCloudMarker(
        _ item: CloudRegionItem,
        selected: Bool,
        imageHeight: CGFloat,
        labelPlacement: ArtifactMarkerLabelPlacement?,
        in context: CGContext
    ) {
        let color = CGColor(red: 0.25, green: 0.78, blue: 1.0, alpha: 1.0)
        let bounds = cloudMarkerBounds(item, imageHeight: imageHeight)
        context.saveGState()
        context.setFillColor(color.copy(alpha: selected ? 0.18 : 0.06) ?? color)
        for mask in item.maskRects {
            context.fill(CGRect(
                x: CGFloat(mask.x),
                y: imageHeight - CGFloat(mask.y) - CGFloat(mask.height),
                width: CGFloat(mask.width),
                height: CGFloat(mask.height)
            ))
        }
        context.setStrokeColor(color.copy(alpha: selected ? 0.96 : 0.28) ?? color)
        context.setLineWidth(selected ? 4.0 : 2.0)
        context.stroke(bounds)
        if let labelPlacement {
            if labelPlacement.drawsLeader {
                let destination = nearestPoint(on: labelPlacement.rect, to: labelPlacement.anchor)
                context.setStrokeColor(color.copy(alpha: selected ? 0.82 : 0.42) ?? color)
                context.setLineWidth(selected ? 1.5 : 1.0)
                context.move(to: labelPlacement.anchor)
                context.addLine(to: destination)
                context.strokePath()
            }
            drawArtifactLabel(
                item.displayLabel,
                color: color,
                selected: selected,
                rect: labelPlacement.rect,
                in: context
            )
        }
        context.restoreGState()
    }

    private func drawArtifactMarker(
        _ item: ArtifactTrailItem,
        selected: Bool,
        imageHeight: CGFloat,
        labelPlacement: ArtifactMarkerLabelPlacement?,
        in context: CGContext
    ) {
        let color = artifactMarkerColor(item.kind)
        let markerPoints = artifactMarkerPoints(item, imageHeight: imageHeight)
        guard let firstPoint = markerPoints.first, let lastPoint = markerPoints.last else {
            return
        }
        let lineWidth = max(2.0, CGFloat(item.width))
        let alpha: CGFloat = selected ? 0.96 : 0.18
        let haloAlpha: CGFloat = selected ? 0.34 : 0.08

        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)

        context.setStrokeColor(color.copy(alpha: haloAlpha) ?? color)
        context.setLineWidth(lineWidth + (selected ? 12 : 5))
        context.addLines(between: markerPoints)
        context.strokePath()

        context.setStrokeColor(color.copy(alpha: alpha) ?? color)
        context.setLineWidth(selected ? 3.5 : 1.5)
        context.addLines(between: markerPoints)
        context.strokePath()

        context.setFillColor(color.copy(alpha: selected ? 0.90 : 0.25) ?? color)
        context.fillEllipse(in: CGRect(x: firstPoint.x - 4, y: firstPoint.y - 4, width: 8, height: 8))
        context.setStrokeColor(color.copy(alpha: alpha) ?? color)
        context.setLineWidth(selected ? 2.0 : 1.0)
        context.strokeEllipse(in: CGRect(x: lastPoint.x - 5, y: lastPoint.y - 5, width: 10, height: 10))
        if selected, let labelPlacement {
            if labelPlacement.drawsLeader {
                let destination = nearestPoint(on: labelPlacement.rect, to: labelPlacement.anchor)
                context.setStrokeColor(color.copy(alpha: 0.82) ?? color)
                context.setLineWidth(1.5)
                context.move(to: labelPlacement.anchor)
                context.addLine(to: destination)
                context.strokePath()
            }
            drawArtifactLabel(
                item.displayLabel,
                color: color,
                selected: true,
                rect: labelPlacement.rect,
                in: context
            )
        }
        context.restoreGState()
    }

    private func drawArtifactLabel(
        _ text: String,
        color: CGColor,
        selected: Bool,
        x: CGFloat,
        y: CGFloat,
        in context: CGContext
    ) {
        let labelSize = artifactLabelSize(text, selected: selected)
        let rect = CGRect(
            x: x + 8,
            y: y - labelSize.height - 8,
            width: labelSize.width,
            height: labelSize.height
        )
        drawArtifactLabel(text, color: color, selected: selected, rect: rect, in: context)
    }

    private func drawArtifactLabel(
        _ text: String,
        color: CGColor,
        selected: Bool,
        rect: CGRect,
        in context: CGContext
    ) {
        guard let labelImage = makeArtifactLabelImage(text, color: color, selected: selected) else {
            return
        }

        context.saveGState()
        context.setBlendMode(.normal)
        context.draw(labelImage, in: rect)
        context.restoreGState()
    }

    private func drawMarkerOverflowSummary(_ layout: MarkerLabelLayout, in context: CGContext) {
        guard let text = layout.overflowText,
              let placement = layout.overflowPlacement
        else {
            return
        }
        drawArtifactLabel(
            text,
            color: CGColor(gray: 0.92, alpha: 1.0),
            selected: true,
            rect: placement.rect,
            in: context
        )
    }

    func makeArtifactLabelImage(_ text: String, color: CGColor, selected: Bool) -> CGImage? {
        let labelSize = artifactLabelSize(text, selected: selected)
        let labelWidth = Int(labelSize.width)
        let labelHeight = Int(labelSize.height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let labelContext = CGContext(
                  data: nil,
                  width: labelWidth,
                  height: labelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }
        drawArtifactLabelContents(
            text,
            color: color,
            selected: selected,
            bounds: CGRect(origin: .zero, size: labelSize),
            in: labelContext
        )
        return labelContext.makeImage()
    }

    private func artifactLabelSize(_ text: String, selected: Bool) -> CGSize {
        let fontSize: CGFloat = selected ? 22 : 16
        let labelWidth = Int(ceil(max(42, CGFloat(text.count) * fontSize * 0.62 + 14)))
        let labelHeight = Int(ceil(fontSize + 10))
        return CGSize(width: labelWidth, height: labelHeight)
    }

    private func drawArtifactLabelContents(
        _ text: String,
        color: CGColor,
        selected: Bool,
        bounds: CGRect,
        in context: CGContext
    ) {
        let fontSize: CGFloat = selected ? 22 : 16
        let backgroundAlpha: CGFloat = selected ? 0.78 : 0.36
        let textAlpha: CGFloat = selected ? 1.0 : 0.55
        let lineWidth: CGFloat = selected ? 2.0 : 1.0
        let pathBounds = bounds.insetBy(dx: lineWidth * 0.5, dy: lineWidth * 0.5)
        let backgroundPath = CGPath(roundedRect: pathBounds, cornerWidth: 5, cornerHeight: 5, transform: nil)
        context.setFillColor(CGColor(gray: 0.0, alpha: backgroundAlpha))
        context.addPath(backgroundPath)
        context.fillPath()
        context.setStrokeColor(color.copy(alpha: selected ? 0.96 : 0.35) ?? color)
        context.setLineWidth(lineWidth)
        context.addPath(backgroundPath)
        context.strokePath()

        let textColor = selected ? CGColor(gray: 1.0, alpha: textAlpha) : (color.copy(alpha: textAlpha) ?? color)
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let characters = Array(text.utf16)
        var glyphs = Array(repeating: CGGlyph(), count: characters.count)
        var advances = Array(repeating: CGSize.zero, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count) else {
            return
        }
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let textY = max(3, (bounds.height - fontSize) * 0.5 + 2)
        var cursorX = bounds.minX + 7
        context.setFillColor(textColor)
        for index in glyphs.indices {
            if let glyphPath = CTFontCreatePathForGlyph(font, glyphs[index], nil) {
                var transform = CGAffineTransform(
                    translationX: cursorX,
                    y: bounds.minY + textY
                )
                if let positionedPath = glyphPath.copy(using: &transform) {
                    context.addPath(positionedPath)
                }
            }
            cursorX += advances[index].width
        }
        context.fillPath()
    }

    private func artifactMarkerColor(_ kind: String) -> CGColor {
        switch kind {
        case "airplane":
            return CGColor(red: 0.20, green: 0.62, blue: 1.0, alpha: 1.0)
        case "drone":
            return CGColor(red: 1.0, green: 0.62, blue: 0.05, alpha: 1.0)
        case "satellite":
            return CGColor(red: 0.15, green: 0.82, blue: 0.92, alpha: 1.0)
        case "meteor":
            return CGColor(red: 0.20, green: 0.90, blue: 0.35, alpha: 1.0)
        default:
            return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        }
    }

}
