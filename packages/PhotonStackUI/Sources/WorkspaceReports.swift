import Foundation
import PhotonStackAppCore

public struct MosaicPlacementReport: Codable, Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public var index: Int
    public var x: Double
    public var y: Double
    public var a: Double
    public var b: Double
    public var c: Double
    public var d: Double
    public var dx: Double
    public var dy: Double
    public var model: String
    public var matches: Int
    public var references: Int
    public var autoAligned: Bool
    public var fallback: Bool
    public var reducedModel: Bool
    public var coarseAlignment: Bool
    public var alignmentStars: [CGPoint] = []
    public var locallyRefined = false

    public var scale: Double {
        (hypot(a, c) + hypot(b, d)) * 0.5
    }

    public var rotationDegrees: Double {
        atan2(c, a) * 180.0 / .pi
    }
}

public struct MosaicQualityReport: Codable, Equatable, Sendable {
    public var seams: MosaicSeamReport? = nil
    public var wcsMedianPixels: Double? = nil
    public var wcsP95Pixels: Double? = nil
    public var autoAligned: Bool
    public var matches: Int
    public var fallbackPanels: Int
    public var exposureMatched: Bool
    public var blend: String
    public var placements: [MosaicPlacementReport]
}

public struct RegistrationReport: Equatable, Sendable {
    public var referenceName: String
    public var movingName: String
    public var mode: AlignmentMethod
    public var dx: Double
    public var dy: Double
    public var scale: Double
    public var rotationDegrees: Double
    public var matches: Int
    public var outputURL: URL
}

public struct ArtifactTrailPathPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double
}

public struct ArtifactTrailItem: Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public var displayIndex: Int { index + 1 }
    public var displayLabel: String { "#\(displayIndex)" }
    public var index: Int
    public var kind: String
    public var confidence: Double
    public var x1: Double
    public var y1: Double
    public var x2: Double
    public var y2: Double
    public var length: Double
    public var width: Double
    public var meanBrightness: Double
    public var weight: Double
    public var peakPosition: Double
    public var taperScore: Double
    public var path: [ArtifactTrailPathPoint] = []
}

public struct ArtifactTrailReport: Equatable, Sendable {
    public var trails: Int
    public var removedTrails: Int
    public var protectedMeteors: Int
    public var items: [ArtifactTrailItem]
    public var sourceURL: URL? = nil
    public var imageWidth: Int? = nil
    public var imageHeight: Int? = nil

    public var topItems: [ArtifactTrailItem] {
        Array(items.sorted { left, right in
            let leftWeight = left.weight.isFinite ? left.weight : -.infinity
            let rightWeight = right.weight.isFinite ? right.weight : -.infinity
            if leftWeight != rightWeight {
                return leftWeight > rightWeight
            }
            let leftConfidence = left.confidence.isFinite ? left.confidence : -.infinity
            let rightConfidence = right.confidence.isFinite ? right.confidence : -.infinity
            if leftConfidence != rightConfidence {
                return leftConfidence > rightConfidence
            }
            return left.index < right.index
        }.prefix(20))
    }
}

public struct CloudMaskRectItem: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
}

public struct CloudRegionItem: Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public var displayIndex: Int { index + 1 }
    public var displayLabel: String { "#\(displayIndex)" }
    public var index: Int
    public var confidence: Double
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var coverage: Double
    public var meanLuminance: Double
    public var backgroundLuminance: Double
    public var temporalSupport: Int = 0
    public var maskRects: [CloudMaskRectItem]
}

public struct CloudRegionReport: Equatable, Sendable {
    public var clouds: Int
    public var removedClouds: Int
    public var items: [CloudRegionItem]
    public var sourceURL: URL? = nil
    public var imageWidth: Int? = nil
    public var imageHeight: Int? = nil
    public var temporalFramesUsed: Int = 0
    public var temporallyConfirmedClouds: Int = 0

    public var topItems: [CloudRegionItem] {
        Array(items.sorted { left, right in
            let leftConfidence = left.confidence.isFinite ? left.confidence : -.infinity
            let rightConfidence = right.confidence.isFinite ? right.confidence : -.infinity
            if leftConfidence != rightConfidence {
                return leftConfidence > rightConfidence
            }
            return left.index < right.index
        }.prefix(20))
    }
}

public enum RawDecodeBackend: String, Codable, Equatable, Sendable {
    case appleRaw = "apple-raw"
    case imageIO = "imageio"
}

public struct RawDecodeStatus: Codable, Equatable, Sendable {
    public var backend: RawDecodeBackend
    public var usedFallback: Bool
    public var fallbackErrorCode: String
    public var fallbackMessage: String
}
