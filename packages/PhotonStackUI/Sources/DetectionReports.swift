import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

private struct RecordedArtifactTrailSelection: Codable, Equatable {
    static let pathSampleCount = 9

    var kind: String
    var x1: Double
    var y1: Double
    var x2: Double
    var y2: Double
    var length: Double
    var width: Double
    var path: [RecordedArtifactTrailPoint]? = nil

    var isValid: Bool {
        let coordinates = [x1, y1, x2, y2]
        let pathIsValid = path.map {
            $0.count == Self.pathSampleCount && $0.allSatisfy(\.isValid)
        } ?? true
        return kind.isEmpty == false &&
            coordinates.allSatisfy { $0.isFinite && (-0.5...1.5).contains($0) } &&
            length.isFinite && length > 0 && length <= 2 &&
            width.isFinite && width > 0 && width <= 1 &&
            pathIsValid
    }

    func matchScore(to candidate: RecordedArtifactTrailSelection) -> Double {
        let direct = (
            hypot(x1 - candidate.x1, y1 - candidate.y1) +
                hypot(x2 - candidate.x2, y2 - candidate.y2)
        ) * 0.5
        let reversed = (
            hypot(x1 - candidate.x2, y1 - candidate.y2) +
            hypot(x2 - candidate.x1, y2 - candidate.y1)
        ) * 0.5
        return min(direct, reversed) +
            abs(length - candidate.length) * 0.30 +
            abs(width - candidate.width) * 0.05 +
            pathDistance(to: candidate) * 0.35
    }

    private func pathDistance(to candidate: RecordedArtifactTrailSelection) -> Double {
        guard let path,
              let candidatePath = candidate.path,
              path.count == candidatePath.count,
              path.isEmpty == false
        else {
            return 0
        }
        let targetResiduals = pathResiduals(path)
        let directResiduals = pathResiduals(candidatePath)
        let reversedResiduals = pathResiduals(Array(candidatePath.reversed()))
        let direct = zip(targetResiduals, directResiduals).reduce(0.0) { partial, pair in
            partial + hypot(pair.0.x - pair.1.x, pair.0.y - pair.1.y)
        } / Double(path.count)
        let reversed = zip(targetResiduals, reversedResiduals).reduce(0.0) { partial, pair in
            partial + hypot(pair.0.x - pair.1.x, pair.0.y - pair.1.y)
        } / Double(path.count)
        return min(direct, reversed)
    }

    private func pathResiduals(
        _ points: [RecordedArtifactTrailPoint]
    ) -> [RecordedArtifactTrailPoint] {
        guard let first = points.first, let last = points.last, points.count >= 2 else {
            return points
        }
        return points.enumerated().map { index, point in
            let fraction = Double(index) / Double(points.count - 1)
            let baselineX = first.x + (last.x - first.x) * fraction
            let baselineY = first.y + (last.y - first.y) * fraction
            return RecordedArtifactTrailPoint(
                x: point.x - baselineX,
                y: point.y - baselineY
            )
        }
    }
}

private struct RecordedArtifactTrailPoint: Codable, Equatable {
    var x: Double
    var y: Double

    var isValid: Bool {
        x.isFinite && (-0.5...1.5).contains(x) &&
            y.isFinite && (-0.5...1.5).contains(y)
    }
}

private struct RecordedCloudRegionSelection: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var coverage: Double

    var isValid: Bool {
        x.isFinite && (-0.25...1.25).contains(x) &&
            y.isFinite && (-0.25...1.25).contains(y) &&
            width.isFinite && (0...1.5).contains(width) &&
            height.isFinite && (0...1.5).contains(height) &&
            coverage.isFinite && (0...1).contains(coverage)
    }

    func matchScore(to candidate: RecordedCloudRegionSelection) -> Double {
        let centerX = x + width * 0.5
        let centerY = y + height * 0.5
        let candidateCenterX = candidate.x + candidate.width * 0.5
        let candidateCenterY = candidate.y + candidate.height * 0.5
        let centerDistance = hypot(centerX - candidateCenterX, centerY - candidateCenterY)
        let sizeDistance = abs(width - candidate.width) + abs(height - candidate.height)
        return centerDistance + sizeDistance * 0.25 + abs(coverage - candidate.coverage) * 0.05
    }
}

extension WorkspaceReportDecoder {
    static func parseArtifactTrailReport(_ result: ProcessingCommandResult) throws -> ArtifactTrailReport {
        guard let object = try parseJSONObject(from: result.standardOutput),
              object["type"] as? String == "complete",
              object["command"] as? String == "artifacts detect",
              let trailCount = jsonInteger(object["trails"]),
              let removedTrailCount = jsonInteger(object["removedTrails"]),
              let protectedMeteorCount = jsonInteger(object["protectedMeteors"]),
              let rawItems = object["items"] as? [[String: Any]],
              trailCount >= 0,
              removedTrailCount >= 0,
              protectedMeteorCount >= 0,
              trailCount == rawItems.count,
              removedTrailCount <= trailCount
        else {
            throw ProcessingServiceError.invalidReport(command: "artifacts detect")
        }

        // The engine counts protected meteor candidates before excluding them
        // from `items` (includeMeteors defaults to false). This count is not
        // bounded by the number of returned, removable artificial trails.

        let imageWidth: Int?
        if object["width"] != nil {
            guard let value = jsonInteger(object["width"]), value > 0 else {
                throw ProcessingServiceError.invalidReport(command: "artifacts detect")
            }
            imageWidth = value
        } else {
            imageWidth = nil
        }
        let imageHeight: Int?
        if object["height"] != nil {
            guard let value = jsonInteger(object["height"]), value > 0 else {
                throw ProcessingServiceError.invalidReport(command: "artifacts detect")
            }
            imageHeight = value
        } else {
            imageHeight = nil
        }
        guard (imageWidth == nil) == (imageHeight == nil) else {
            throw ProcessingServiceError.invalidReport(command: "artifacts detect")
        }

        let items = try rawItems.enumerated().map { index, item in
            guard let kind = item["kind"] as? String,
                  ["airplane", "drone", "satellite", "meteor"].contains(kind),
                  let confidence = jsonFiniteDouble(item["confidence"]),
                  let x1 = jsonFiniteDouble(item["x1"]),
                  let y1 = jsonFiniteDouble(item["y1"]),
                  let x2 = jsonFiniteDouble(item["x2"]),
                  let y2 = jsonFiniteDouble(item["y2"]),
                  let length = jsonFiniteDouble(item["length"]),
                  let width = jsonFiniteDouble(item["width"]),
                  let meanBrightness = jsonFiniteDouble(item["meanBrightness"]),
                  (0...1).contains(confidence),
                  length > 0,
                  width > 0,
                  meanBrightness >= 0
            else {
                throw ProcessingServiceError.invalidReport(command: "artifacts detect")
            }

            let weight = try optionalUnitMetric("weight", in: item)
                ?? artifactTrailWeightFallback(item)
            let peakPosition = try optionalUnitMetric("peakPosition", in: item) ?? 0.5
            let taperScore = try optionalUnitMetric("taperScore", in: item) ?? 0

            let rawPath: [[String: Any]]
            if let pathValue = item["path"] {
                guard let decodedPath = pathValue as? [[String: Any]],
                      (2...4096).contains(decodedPath.count)
                else {
                    throw ProcessingServiceError.invalidReport(command: "artifacts detect")
                }
                rawPath = decodedPath
            } else {
                rawPath = []
            }
            let path = try rawPath.map { point -> ArtifactTrailPathPoint in
                guard let x = jsonFiniteDouble(point["x"]),
                      let y = jsonFiniteDouble(point["y"])
                else {
                    throw ProcessingServiceError.invalidReport(command: "artifacts detect")
                }
                return ArtifactTrailPathPoint(x: x, y: y)
            }
            return ArtifactTrailItem(
                index: index,
                kind: kind,
                confidence: confidence,
                x1: x1,
                y1: y1,
                x2: x2,
                y2: y2,
                length: length,
                width: width,
                meanBrightness: meanBrightness,
                weight: weight,
                peakPosition: peakPosition,
                taperScore: taperScore,
                path: path
            )
        }

        return ArtifactTrailReport(
            trails: trailCount,
            removedTrails: removedTrailCount,
            protectedMeteors: protectedMeteorCount,
            items: items,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
    }

    static func encodedArtifactTrailRemovalHints(_ report: ArtifactTrailReport) -> String? {
        let orderedItems = report.items.sorted { $0.index < $1.index }
        guard orderedItems.indices.allSatisfy({ orderedItems[$0].index == $0 }) else {
            return nil
        }
        let supportedKinds: Set<String> = ["airplane", "drone", "satellite", "meteor"]
        var encodedTrails: [String] = []
        encodedTrails.reserveCapacity(orderedItems.count)
        for item in orderedItems {
            let values = [
                item.confidence,
                item.x1,
                item.y1,
                item.x2,
                item.y2,
                item.length,
                item.width,
                item.meanBrightness,
                item.weight,
                item.peakPosition,
                item.taperScore,
            ]
            guard supportedKinds.contains(item.kind),
                  values.allSatisfy(\.isFinite),
                  item.confidence >= 0,
                  item.confidence <= 1,
                  item.length >= 0,
                  item.width > 0,
                  item.peakPosition >= 0,
                  item.peakPosition <= 1,
                  item.path.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
            else {
                return nil
            }
            let encodedPath = item.path
                .map { "\($0.x):\($0.y)" }
                .joined(separator: ",")
            encodedTrails.append([
                item.kind,
                String(item.confidence),
                String(item.x1),
                String(item.y1),
                String(item.x2),
                String(item.y2),
                String(item.length),
                String(item.width),
                String(item.meanBrightness),
                String(item.weight),
                String(item.peakPosition),
                String(item.taperScore),
                encodedPath,
            ].joined(separator: "|"))
        }
        return encodedTrails.joined(separator: ";")
    }

    static func encodedArtifactTrailSelection(
        _ selectedIndices: [Int],
        report: ArtifactTrailReport
    ) -> String? {
        guard selectedIndices.isEmpty == false,
              selectedIndices.allSatisfy({ $0 >= 0 }),
              Set(selectedIndices).count == selectedIndices.count
        else {
            return nil
        }
        guard let width = report.imageWidth,
              let height = report.imageHeight,
              width > 0,
              height > 0
        else {
            return nil
        }
        let widthValue = Double(width)
        let heightValue = Double(height)
        let diagonal = hypot(widthValue, heightValue)
        let minimumDimension = Double(min(width, height))
        var itemsByIndex: [Int: ArtifactTrailItem] = [:]
        for item in report.items {
            guard itemsByIndex[item.index] == nil else {
                return nil
            }
            itemsByIndex[item.index] = item
        }
        let selections = selectedIndices.compactMap { index -> RecordedArtifactTrailSelection? in
            guard let item = itemsByIndex[index] else {
                return nil
            }
            return recordedArtifactTrailSelection(
                item,
                imageWidth: widthValue,
                imageHeight: heightValue,
                diagonal: diagonal,
                minimumDimension: minimumDimension
            )
        }
        guard selections.count == selectedIndices.count,
              selections.allSatisfy(\.isValid)
        else {
            return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(selections) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func matchedArtifactTrailIndices(
        _ encodedSelection: String,
        in report: ArtifactTrailReport,
        operationKind: ProcessingOperationKind
    ) throws -> [Int] {
        guard let data = encodedSelection.data(using: .utf8),
              let recorded = try? JSONDecoder().decode([RecordedArtifactTrailSelection].self, from: data),
              recorded.isEmpty == false,
              recorded.allSatisfy(\.isValid),
              let width = report.imageWidth,
              let height = report.imageHeight,
              width > 0,
              height > 0
        else {
            throw ProcessingServiceError.invalidSelection(command: operationKind.rawValue)
        }

        let widthValue = Double(width)
        let heightValue = Double(height)
        let diagonal = hypot(widthValue, heightValue)
        let minimumDimension = Double(min(width, height))
        let candidates = report.items.map { item in
            (
                index: item.index,
                selection: recordedArtifactTrailSelection(
                    item,
                    imageWidth: widthValue,
                    imageHeight: heightValue,
                    diagonal: diagonal,
                    minimumDimension: minimumDimension
                )
            )
        }
        guard candidates.count >= recorded.count,
              candidates.allSatisfy(\.selection.isValid)
        else {
            throw ProcessingServiceError.invalidSelection(command: operationKind.rawValue)
        }
        let costs = recorded.map { target in
            candidates.map { candidate in
                guard candidate.selection.kind == target.kind else {
                    return Double.infinity
                }
                let score = target.matchScore(to: candidate.selection)
                return score <= 0.035 ? score : Double.infinity
            }
        }
        let assignment = try unambiguousCandidateAssignment(
            costs,
            ambiguityGap: 0.0015,
            command: operationKind.rawValue
        )
        return assignment.map { candidates[$0].index }.sorted()
    }

    private static func recordedArtifactTrailSelection(
        _ item: ArtifactTrailItem,
        imageWidth: Double,
        imageHeight: Double,
        diagonal: Double,
        minimumDimension: Double
    ) -> RecordedArtifactTrailSelection {
        RecordedArtifactTrailSelection(
            kind: item.kind,
            x1: item.x1 / imageWidth,
            y1: item.y1 / imageHeight,
            x2: item.x2 / imageWidth,
            y2: item.y2 / imageHeight,
            length: item.length / diagonal,
            width: item.width / minimumDimension,
            path: normalizedArtifactTrailPath(
                item,
                imageWidth: imageWidth,
                imageHeight: imageHeight
            )
        )
    }

    private static func normalizedArtifactTrailPath(
        _ item: ArtifactTrailItem,
        imageWidth: Double,
        imageHeight: Double
    ) -> [RecordedArtifactTrailPoint]? {
        let sourcePoints = item.path.count >= 2
            ? item.path
            : [
                ArtifactTrailPathPoint(x: item.x1, y: item.y1),
                ArtifactTrailPathPoint(x: item.x2, y: item.y2),
            ]
        let points = sourcePoints.map {
            RecordedArtifactTrailPoint(
                x: $0.x / imageWidth,
                y: $0.y / imageHeight
            )
        }
        guard points.allSatisfy(\.isValid) else {
            return nil
        }
        return resampledArtifactTrailPath(points, sampleCount: RecordedArtifactTrailSelection.pathSampleCount)
    }

    private static func resampledArtifactTrailPath(
        _ points: [RecordedArtifactTrailPoint],
        sampleCount: Int
    ) -> [RecordedArtifactTrailPoint]? {
        guard points.count >= 2, sampleCount >= 2 else {
            return nil
        }
        var cumulative = Array(repeating: 0.0, count: points.count)
        for index in 1..<points.count {
            cumulative[index] = cumulative[index - 1] + hypot(
                points[index].x - points[index - 1].x,
                points[index].y - points[index - 1].y
            )
        }
        guard let totalLength = cumulative.last,
              totalLength.isFinite,
              totalLength > 0
        else {
            return nil
        }

        var result: [RecordedArtifactTrailPoint] = []
        result.reserveCapacity(sampleCount)
        var segment = 1
        for sample in 0..<sampleCount {
            let targetDistance = totalLength * Double(sample) / Double(sampleCount - 1)
            while segment + 1 < cumulative.count, cumulative[segment] < targetDistance {
                segment += 1
            }
            let startIndex = max(segment - 1, 0)
            let segmentLength = cumulative[segment] - cumulative[startIndex]
            let fraction = segmentLength > 0
                ? (targetDistance - cumulative[startIndex]) / segmentLength
                : 0
            result.append(
                RecordedArtifactTrailPoint(
                    x: points[startIndex].x + (points[segment].x - points[startIndex].x) * fraction,
                    y: points[startIndex].y + (points[segment].y - points[startIndex].y) * fraction
                )
            )
        }
        return result
    }

    private static func artifactTrailWeightFallback(_ item: [String: Any]) -> Double {
        let confidence = jsonFiniteDouble(item["confidence"]) ?? 0
        let length = jsonFiniteDouble(item["length"]) ?? 0
        let width = jsonFiniteDouble(item["width"]) ?? 0
        let brightness = jsonFiniteDouble(item["meanBrightness"]) ?? 0
        let lengthScore = min(max(length / 320.0, 0), 1)
        let widthScore = min(max((width - 1.0) / 7.0, 0), 1)
        let sizeScore = min(max(lengthScore * 0.82 + widthScore * 0.18, 0), 1)
        let brightnessScore = min(max(brightness / 0.18, 0), 1)
        return min(max(confidence * 0.50 + sizeScore * 0.25 + brightnessScore * 0.25, 0), 1)
    }

    private static func optionalUnitMetric(_ key: String, in object: [String: Any]) throws -> Double? {
        guard object[key] != nil else {
            return nil
        }
        guard let value = jsonFiniteDouble(object[key]), (0...1).contains(value) else {
            throw ProcessingServiceError.invalidReport(command: "artifacts detect")
        }
        return value
    }

    static func parseCloudRegionReport(_ result: ProcessingCommandResult) throws -> CloudRegionReport {
        guard let object = try parseJSONObject(from: result.standardOutput),
              object["type"] as? String == "complete",
              let command = object["command"] as? String,
              (command == "clouds detect" || command == "clouds temporal-detect"),
              let cloudCount = jsonInteger(object["clouds"]),
              let removedCloudCount = jsonInteger(object["removedClouds"]),
              let rawItems = object["items"] as? [[String: Any]],
              cloudCount >= 0,
              removedCloudCount >= 0,
              cloudCount == rawItems.count,
              removedCloudCount <= cloudCount
        else {
            throw ProcessingServiceError.invalidReport(command: "clouds detect")
        }

        let imageWidth: Int?
        if object["width"] != nil {
            guard let value = jsonInteger(object["width"]), value > 0 else {
                throw ProcessingServiceError.invalidReport(command: "clouds detect")
            }
            imageWidth = value
        } else {
            imageWidth = nil
        }
        let imageHeight: Int?
        if object["height"] != nil {
            guard let value = jsonInteger(object["height"]), value > 0 else {
                throw ProcessingServiceError.invalidReport(command: "clouds detect")
            }
            imageHeight = value
        } else {
            imageHeight = nil
        }
        guard (imageWidth == nil) == (imageHeight == nil) else {
            throw ProcessingServiceError.invalidReport(command: "clouds detect")
        }
        let temporalFramesUsed = jsonInteger(object["temporalFramesUsed"]) ?? 0
        let temporallyConfirmedClouds = jsonInteger(object["temporallyConfirmedClouds"]) ?? 0
        guard temporalFramesUsed >= 0, temporallyConfirmedClouds >= 0, temporallyConfirmedClouds <= cloudCount else {
            throw ProcessingServiceError.invalidReport(command: "clouds detect")
        }

        let items = try rawItems.enumerated().map { index, item in
            guard let confidence = jsonFiniteDouble(item["confidence"]),
                  let x = jsonFiniteDouble(item["x"]),
                  let y = jsonFiniteDouble(item["y"]),
                  let width = jsonFiniteDouble(item["width"]),
                  let height = jsonFiniteDouble(item["height"]),
                  let coverage = jsonFiniteDouble(item["coverage"]),
                  let meanLuminance = jsonFiniteDouble(item["meanLuminance"]),
                  let backgroundLuminance = jsonFiniteDouble(item["backgroundLuminance"]),
                  let rawMask = item["mask"] as? [[String: Any]],
                  rawMask.count <= 10_000,
                  (0...1).contains(confidence),
                  (0...1).contains(coverage),
                  width > 0,
                  height > 0,
                  meanLuminance >= 0,
                  backgroundLuminance >= 0
            else {
                throw ProcessingServiceError.invalidReport(command: "clouds detect")
            }
            let temporalSupport = jsonInteger(item["temporalSupport"]) ?? 0
            guard temporalSupport >= 0, temporalSupport <= temporalFramesUsed else {
                throw ProcessingServiceError.invalidReport(command: "clouds detect")
            }
            let decodedMask = try rawMask.map { rect -> CloudMaskRectItem in
                guard let maskX = jsonFiniteDouble(rect["x"]),
                      let maskY = jsonFiniteDouble(rect["y"]),
                      let maskWidth = jsonFiniteDouble(rect["width"]),
                      let maskHeight = jsonFiniteDouble(rect["height"]),
                      maskWidth > 0,
                      maskHeight > 0
                else {
                    throw ProcessingServiceError.invalidReport(command: "clouds detect")
                }
                return CloudMaskRectItem(
                    x: maskX,
                    y: maskY,
                    width: maskWidth,
                    height: maskHeight
                )
            }
            return CloudRegionItem(
                index: index,
                confidence: confidence,
                x: x,
                y: y,
                width: width,
                height: height,
                coverage: coverage,
                meanLuminance: meanLuminance,
                backgroundLuminance: backgroundLuminance,
                temporalSupport: temporalSupport,
                maskRects: decodedMask.isEmpty
                    ? [CloudMaskRectItem(x: x, y: y, width: width, height: height)]
                    : decodedMask
            )
        }

        return CloudRegionReport(
            clouds: cloudCount,
            removedClouds: removedCloudCount,
            items: items,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            temporalFramesUsed: temporalFramesUsed,
            temporallyConfirmedClouds: temporallyConfirmedClouds
        )
    }

    static func encodedCloudRegionSelection(
        _ selectedIndices: [Int],
        report: CloudRegionReport
    ) -> String? {
        guard selectedIndices.isEmpty == false,
              selectedIndices.allSatisfy({ $0 >= 0 }),
              Set(selectedIndices).count == selectedIndices.count
        else {
            return nil
        }
        guard let width = report.imageWidth,
              let height = report.imageHeight,
              width > 0,
              height > 0
        else {
            return nil
        }
        let widthValue = Double(width)
        let heightValue = Double(height)
        var itemsByIndex: [Int: CloudRegionItem] = [:]
        for item in report.items {
            guard itemsByIndex[item.index] == nil else {
                return nil
            }
            itemsByIndex[item.index] = item
        }
        let selections = selectedIndices.compactMap { index -> RecordedCloudRegionSelection? in
            guard let item = itemsByIndex[index] else {
                return nil
            }
            return RecordedCloudRegionSelection(
                x: item.x / widthValue,
                y: item.y / heightValue,
                width: item.width / widthValue,
                height: item.height / heightValue,
                coverage: item.coverage
            )
        }
        guard selections.count == selectedIndices.count else {
            return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(selections) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func matchedCloudRegionIndices(
        _ encodedSelection: String,
        in report: CloudRegionReport,
        operationKind: ProcessingOperationKind
    ) throws -> [Int] {
        guard let data = encodedSelection.data(using: .utf8),
              let recorded = try? JSONDecoder().decode([RecordedCloudRegionSelection].self, from: data),
              recorded.isEmpty == false,
              recorded.allSatisfy(\.isValid),
              let width = report.imageWidth,
              let height = report.imageHeight,
              width > 0,
              height > 0
        else {
            throw ProcessingServiceError.invalidSelection(command: operationKind.rawValue)
        }

        let widthValue = Double(width)
        let heightValue = Double(height)
        let candidates = report.items.map { item in
            (
                index: item.index,
                selection: RecordedCloudRegionSelection(
                    x: item.x / widthValue,
                    y: item.y / heightValue,
                    width: item.width / widthValue,
                    height: item.height / heightValue,
                    coverage: item.coverage
                )
            )
        }
        guard candidates.count >= recorded.count,
              candidates.allSatisfy(\.selection.isValid)
        else {
            throw ProcessingServiceError.invalidSelection(command: operationKind.rawValue)
        }
        let costs = recorded.map { target in
            candidates.map { candidate in
                let score = target.matchScore(to: candidate.selection)
                return score <= 0.06 ? score : Double.infinity
            }
        }
        let assignment = try unambiguousCandidateAssignment(
            costs,
            ambiguityGap: 0.002,
            command: operationKind.rawValue
        )
        return assignment.map { candidates[$0].index }.sorted()
    }

    private static func unambiguousCandidateAssignment(
        _ costs: [[Double]],
        ambiguityGap: Double,
        command: String
    ) throws -> [Int] {
        guard let best = minimumCostCandidateAssignment(costs) else {
            throw ProcessingServiceError.invalidSelection(command: command)
        }

        var secondBestCost = Double.infinity
        for row in best.columns.indices {
            if let alternative = minimumCostCandidateAssignment(
                costs,
                excluding: (row: row, column: best.columns[row])
            ) {
                secondBestCost = min(secondBestCost, alternative.cost)
            }
        }
        guard secondBestCost - best.cost >= ambiguityGap else {
            throw ProcessingServiceError.invalidSelection(command: command)
        }
        return best.columns
    }

    private static func minimumCostCandidateAssignment(
        _ costs: [[Double]],
        excluding excludedEdge: (row: Int, column: Int)? = nil
    ) -> (columns: [Int], cost: Double)? {
        guard costs.isEmpty == false,
              let columnCount = costs.first?.count,
              columnCount >= costs.count,
              columnCount > 0,
              costs.allSatisfy({ $0.count == columnCount })
        else {
            return nil
        }

        let rowCount = costs.count
        let impossibleCost = 1_000_000.0
        let normalizedCosts = costs.enumerated().map { row, values in
            values.enumerated().map { column, value in
                if excludedEdge?.row == row, excludedEdge?.column == column {
                    return impossibleCost
                }
                return value.isFinite && value >= 0 ? value : impossibleCost
            }
        }
        var rowPotential = Array(repeating: 0.0, count: rowCount + 1)
        var columnPotential = Array(repeating: 0.0, count: columnCount + 1)
        var matchedRow = Array(repeating: 0, count: columnCount + 1)
        var previousColumn = Array(repeating: 0, count: columnCount + 1)

        for row in 1...rowCount {
            matchedRow[0] = row
            var minimum = Array(repeating: impossibleCost, count: columnCount + 1)
            var used = Array(repeating: false, count: columnCount + 1)
            var column = 0

            repeat {
                used[column] = true
                let currentRow = matchedRow[column]
                var delta = impossibleCost
                var nextColumn = 0
                for candidateColumn in 1...columnCount where used[candidateColumn] == false {
                    let reducedCost = normalizedCosts[currentRow - 1][candidateColumn - 1]
                        - rowPotential[currentRow]
                        - columnPotential[candidateColumn]
                    if reducedCost < minimum[candidateColumn] {
                        minimum[candidateColumn] = reducedCost
                        previousColumn[candidateColumn] = column
                    }
                    if minimum[candidateColumn] < delta {
                        delta = minimum[candidateColumn]
                        nextColumn = candidateColumn
                    }
                }
                guard nextColumn != 0, delta < impossibleCost * 0.5 else {
                    return nil
                }
                for candidateColumn in 0...columnCount {
                    if used[candidateColumn] {
                        rowPotential[matchedRow[candidateColumn]] += delta
                        columnPotential[candidateColumn] -= delta
                    } else {
                        minimum[candidateColumn] -= delta
                    }
                }
                column = nextColumn
            } while matchedRow[column] != 0

            repeat {
                let predecessor = previousColumn[column]
                matchedRow[column] = matchedRow[predecessor]
                column = predecessor
            } while column != 0
        }

        var columns = Array(repeating: -1, count: rowCount)
        for column in 1...columnCount where matchedRow[column] > 0 {
            columns[matchedRow[column] - 1] = column - 1
        }
        guard columns.allSatisfy({ $0 >= 0 }) else {
            return nil
        }
        let selectedCosts = columns.enumerated().map { row, column in
            normalizedCosts[row][column]
        }
        guard selectedCosts.allSatisfy({ $0 < impossibleCost * 0.5 }) else {
            return nil
        }
        return (columns, selectedCosts.reduce(0, +))
    }

    static func parseStarCount(_ result: ProcessingCommandResult, expectedCommand: String) throws -> Int {
        guard let object = try parseJSONObject(from: result.standardOutput),
              object["type"] as? String == "complete",
              object["command"] as? String == expectedCommand
        else {
            throw ProcessingServiceError.invalidReport(command: expectedCommand)
        }
        if object["count"] != nil, let count = jsonInteger(object["count"]) {
            guard count >= 0 else {
                throw ProcessingServiceError.invalidReport(command: expectedCommand)
            }
            return count
        }
        if object["stars"] != nil, let count = jsonInteger(object["stars"]) {
            guard count >= 0 else {
                throw ProcessingServiceError.invalidReport(command: expectedCommand)
            }
            return count
        }
        if let stars = object["stars"] as? [[String: Any]] {
            return stars.count
        }
        throw ProcessingServiceError.invalidReport(command: expectedCommand)
    }

    static func parseStarMaskMetrics(_ result: ProcessingCommandResult) throws -> [String: String] {
        guard let object = try parseJSONObject(from: result.standardOutput),
              object["type"] as? String == "complete",
              object["command"] as? String == "stars mask",
              let stars = jsonInteger(object["stars"]),
              let largeStars = jsonInteger(object["largeStars"]),
              stars >= 0,
              largeStars >= 0,
              largeStars <= stars
        else {
            throw ProcessingServiceError.invalidReport(command: "stars mask")
        }
        return [
            "stars": metricString(stars),
            "largeStars": metricString(largeStars),
        ]
    }

    static func validatedStoredStarMaskMetrics(_ metrics: [String: String]) -> [String: String]? {
        guard let starsText = metrics["stars"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let largeStarsText = metrics["largeStars"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let stars = Int(starsText),
              let largeStars = Int(largeStarsText),
              stars >= 0,
              largeStars >= 0,
              largeStars <= stars
        else {
            return nil
        }
        return [
            "stars": metricString(stars),
            "largeStars": metricString(largeStars),
        ]
    }

    static func registeredSequenceArtifact(
        from object: [String: Any],
        items: [[String: Any]],
        reference: PhotonStackAsset,
        movingFrames: [PhotonStackAsset],
        outputDirectory: URL,
        mode: AlignmentMethod,
        sourceArtifactIDs: [UUID]
    ) -> ProcessingArtifact {
        let frames = items.compactMap { item -> ProcessingArtifactFrame? in
            guard (item["ok"] as? Bool) == true else {
                return nil
            }
            let sourceURL = (item["input"] as? String).map { URL(fileURLWithPath: $0) }
            let outputURL = (item["output"] as? String).map { URL(fileURLWithPath: $0) }
            var metrics: [String: String] = [:]
            for key in ["matches", "detectedReferenceStars", "detectedMovingStars", "inlierRatio", "usedFallback", "message"] {
                if let value = item[key] {
                    metrics[key] = metricString(value)
                }
            }
            return ProcessingArtifactFrame(
                sourceURL: sourceURL,
                outputURL: outputURL,
                isReference: item["reference"] as? Bool ?? false,
                metrics: metrics
            )
        }
        let outputURLs = frames.compactMap(\.outputURL)
        return ProcessingArtifact(
            kind: .registeredSequence,
            name: "Registered \(reference.displayName)",
            operationKind: .register,
            sourceArtifactIDs: sourceArtifactIDs,
            outputDirectory: outputDirectory,
            outputURLs: outputURLs,
            frames: frames,
            parameters: [
                "reference": reference.displayName,
                "referenceID": reference.id.uuidString,
                "alignment": mode.rawValue,
                "movingFrames": movingFrames.map(\.displayName).joined(separator: ", "),
                "movingFrameIDs": movingFrames.map(\.id.uuidString).joined(separator: ","),
                "sourceFrameIDs": ([reference] + movingFrames).map(\.id.uuidString).joined(separator: ","),
            ],
            metrics: [
                "frames": metricString(object["frames"] ?? frames.count),
                "alignedFrames": metricString(object["alignedFrames"] ?? outputURLs.count),
                "failedFrames": metricString(object["failedFrames"] ?? 0),
            ]
        )
    }

    static func cleanedTimelapseSequenceArtifact(
        name: String,
        from object: [String: Any],
        items: [[String: Any]],
        sourceFrames: [PhotonStackAsset],
        outputDirectory: URL,
        sourceArtifactIDs: [UUID]
    ) -> ProcessingArtifact {
        let frames = items.compactMap { item -> ProcessingArtifactFrame? in
            guard (item["ok"] as? Bool) == true else {
                return nil
            }
            let sourceURL = (item["input"] as? String).map { URL(fileURLWithPath: $0) }
            let outputURL = (item["output"] as? String).map { URL(fileURLWithPath: $0) }
            var metrics: [String: String] = [:]
            for key in ["trails", "removedTrails", "protectedMeteors", "recurrentTrails", "selectedIndices", "message"] {
                if let value = item[key] {
                    metrics[key] = metricString(value)
                }
            }
            return ProcessingArtifactFrame(
                sourceURL: sourceURL,
                outputURL: outputURL,
                isReference: false,
                metrics: metrics
            )
        }
        let outputURLs = frames.compactMap(\.outputURL)
        return ProcessingArtifact(
            kind: .cleanedTimelapseSequence,
            name: name,
            operationKind: .artifactRemove,
            sourceArtifactIDs: sourceArtifactIDs,
            outputDirectory: outputDirectory,
            outputURLs: outputURLs,
            frames: frames,
            parameters: [
                "sourceFrames": sourceFrames.map(\.displayName).joined(separator: ", "),
                "sourceFrameIDs": sourceFrames.map(\.id.uuidString).joined(separator: ","),
                "outputFormat": object["outputFormat"] as? String ?? "",
            ],
            metrics: [
                "frames": metricString(object["frames"] ?? frames.count),
                "cleanedFrames": metricString(object["cleanedFrames"] ?? 0),
                "failedFrames": metricString(object["failedFrames"] ?? 0),
                "trails": metricString(object["trails"] ?? 0),
                "selectedTrails": metricString(object["selectedTrails"] ?? 0),
                "removedTrails": metricString(object["removedTrails"] ?? 0),
                "recurrentTrails": metricString(object["recurrentTrails"] ?? 0),
            ]
        )
    }

    private static func metricString(_ value: Any) -> String {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if let bool = value as? Bool {
            return String(bool)
        }
        return String(describing: value)
    }

    static func parseRegistrationReport(
        _ result: ProcessingCommandResult,
        reference: PhotonStackAsset,
        moving: PhotonStackAsset,
        mode: AlignmentMethod,
        output: URL
    ) throws -> RegistrationReport {
        let metrics = try parseRegistrationMetrics(result, mode: mode, output: output)

        return RegistrationReport(
            referenceName: reference.displayName,
            movingName: moving.displayName,
            mode: metrics.mode,
            dx: metrics.dx,
            dy: metrics.dy,
            scale: metrics.scale,
            rotationDegrees: metrics.rotationRadians * 180.0 / .pi,
            matches: metrics.matches,
            outputURL: output
        )
    }
}
