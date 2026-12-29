import Foundation

/// A run preference, never part of the recipe or a validity check for saved work.
public enum DeepSkyLightLimit {
    public static let key = "deepSky.lightLimit"
    public static let defaultValue = 5_000
    public static let maximum = 10_000
    public static let maximumSources = maximum + 3 * 2_000 // darks, flats and biases

    public static func normalized(_ value: Int) -> Int {
        (3...maximum).contains(value) ? value : defaultValue
    }

    public static var current: Int { normalized(UserDefaults.standard.integer(forKey: key)) }

    public static func message(count: Int, limit: Int, chinese: Bool) -> String {
        if count > maximum {
            return chinese ? "共 \(count) 张亮场，单次最多支持 \(maximum) 张。请分批处理。"
                           : "\(count) lights exceed the maximum of \(maximum). Split the inputs into batches."
        }
        return chinese ? "共 \(count) 张亮场，当前上限为 \(limit) 张。请在「设置 → 性能」中调高上限，或减少亮场。"
                       : "\(count) lights exceed the limit of \(limit). Raise it in Settings → Performance or use fewer lights."
    }
}

/// Defaults and limits are supplied by the bundled engine's versioned schema.
public struct DeepSkySchema: Codable, Equatable, Sendable {
    public var version: Int
    public var fields: [Field]
    public struct Field: Codable, Equatable, Sendable, Identifiable {
        public var id: String { key }
        public var key, label, chineseLabel, group, type, defaultValue: String
        public var minimum, maximum: Double
        public var choices: [String]
    }
}

public struct DeepSkySettings: Codable, Equatable, Sendable {
    public var version = 1
    public var values: [String: String] = [:]
    /// Path-keyed overrides remain attached to the correct exposure after reordering.
    public var overrides: [String: String] = [:]
    public var lastReport: DeepSkyReport?
    // Saved projects keep sparse overrides. Distinguish historical implicit
    // Sigma/MAD settings from a new project's current engine defaults.
    private var stackDefaultsVersion = 2
    // Old project files stored only changed values, so an absent color mode
    // referred to the original rendering. New sparse files record their default.
    private var colorTransferDefaultsVersion = 2
    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        values = try container.decode([String: String].self, forKey: .values)
        overrides = try container.decode([String: String].self, forKey: .overrides)
        lastReport = try container.decodeIfPresent(DeepSkyReport.self, forKey: .lastReport)
        if let saved = try container.decodeIfPresent(Int.self, forKey: .colorTransferDefaultsVersion) {
            colorTransferDefaultsVersion = saved
        } else if values["develop.color-transfer"] == nil {
            values["develop.color-transfer"] = "legacy-code"
        }
        let savedDefaults = try container.decodeIfPresent(Int.self, forKey: .stackDefaultsVersion) ?? 1
        if savedDefaults == 1 {
            let method = values["stack.method"] ?? "sigma"
            values["stack.method"] = method
            values["stack.median-mad"] = values["stack.median-mad"] ?? (method == "sigma" ? "on" : "off")
        } else {
            stackDefaultsVersion = savedDefaults
        }
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// For unspecified calibration lists, use project membership in import order.
    public func includingCalibrationAssets(_ assets: [PhotonStackAsset]) -> Self {
        var result = self
        let groups: [(String, CalibrationFrameRole)] = [
            ("calibration.darks", .dark), ("calibration.biases", .bias), ("calibration.flats", .flat)
        ]
        for (key, role) in groups where values[key] == nil {
            let paths = assets.compactMap { asset -> String? in
                guard asset.role == role else { return nil }
                return Self.quoted(PhotonStackProject.assetIdentityPath(for: asset.originalURL))
            }
            if !paths.isEmpty { result.values[key] = paths.joined(separator: " ") }
        }
        return result
    }

    public static func replacingPath(inRecipe recipe: String, oldPath: String, newPath: String) -> String {
        guard recipe.hasPrefix("PHOTONSTACK_DEEP_SKY_RECIPE 1\n") else { return recipe }
        return recipe.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            if line == "input " + quoted(oldPath) { return "input " + quoted(newPath) }
            if ["calibration.darks ", "calibration.biases ", "calibration.flats "].contains(where: { line.hasPrefix($0) }) {
                let old = String(quoted(quoted(oldPath)).dropFirst().dropLast())
                let new = String(quoted(quoted(newPath)).dropFirst().dropLast())
                return String(line).replacingOccurrences(of: old, with: new)
            }
            return String(line)
        }.joined(separator: "\n")
    }

    public mutating func relink(oldURL: URL, newURL: URL) {
        let new = PhotonStackProject.assetIdentityPath(for: newURL)
        var paths = Set([ProjectResourcePath.storedPath(oldURL), PhotonStackProject.assetIdentityPath(for: oldURL)])
        if ProjectResourcePath.isForeign(oldURL) {
            paths.formUnion(paths.map { $0.replacingOccurrences(of: "/", with: "\\") })
        }
        for old in paths {
            if let selection = overrides.removeValue(forKey: old) { overrides[new] = selection }
            for key in ["calibration.darks", "calibration.biases", "calibration.flats"] {
                if let list = values[key] { values[key] = list.replacingOccurrences(of: Self.quoted(old), with: Self.quoted(new)) }
            }
        }
        lastReport = nil
    }

    /// Keep explicitly selected external masters while removing a changed asset's references.
    public mutating func updateAssetRole(url: URL, newRole: CalibrationFrameRole?) {
        updateAssetRoles(urls: [url], newRole: newRole)
    }

    mutating func updateAssetRoles(urls: [URL], newRole: CalibrationFrameRole?) {
        guard !urls.isEmpty else { return }
        var identities = Set<String>()
        let ordered = urls.map(PhotonStackProject.assetIdentityPath(for:)).filter { identities.insert($0).inserted }
        overrides = overrides.filter { !identities.contains(PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: $0.key))) }
        let destination: String? = switch newRole {
        case .dark: "calibration.darks"
        case .flat: "calibration.flats"
        case .bias: "calibration.biases"
        default: nil
        }
        for key in ["calibration.darks", "calibration.biases", "calibration.flats"] {
            // An absent value is filled from project membership by the workspace.
            guard let list = values[key], let paths = Self.calibrationPaths(list) else { continue }
            var remaining = paths.filter { !identities.contains(PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: $0))) }
            if key == destination { remaining.append(contentsOf: ordered) }
            values[key] = remaining.map(Self.quoted).joined(separator: " ")
        }
        lastReport = nil
    }

    /// Positional recipe controls must follow the same assets as membership changes.
    mutating func updateLightSequence(from previous: [UUID], to current: [UUID]) {
        guard previous != current else { return }
        lastReport = nil
        if let text = values["registration.reference"], let reference = Int(text),
           previous.indices.contains(reference) {
            values["registration.reference"] = String(current.firstIndex(of: previous[reference]) ?? -1)
        }
        guard let text = values["stack.weights"], !text.isEmpty else { return }
        let weights = text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        // Do not guess associations for an already malformed list; keep it for validation.
        guard weights.count == previous.count else { return }
        let byAsset = Dictionary(uniqueKeysWithValues: zip(previous, weights))
        values["stack.weights"] = current.map { byAsset[$0] ?? "1" }.joined(separator: ",")
    }

    package static func sourcePaths(inRecipe recipe: String) -> [String] {
        guard recipe.hasPrefix("PHOTONSTACK_DEEP_SKY_RECIPE 1\n") else { return [] }
        var paths = [String]()
        for line in recipe.split(separator: "\n") {
            guard let i = line.firstIndex(of: " ") else { continue }
            let field = line[..<i]
            guard ["input", "calibration.darks", "calibration.flats", "calibration.biases"].contains(String(field)),
                  let fields = calibrationPaths(String(line[i...])), let value = fields.first else { continue }
            paths += field == "input" ? [value] : calibrationPaths(value) ?? []
        }
        return paths.filter { $0.hasPrefix("/") }
    }

    package static func calibrationPaths(_ text: String) -> [String]? {
        var paths: [String] = [], path = "", inQuote = false, escaped = false
        for character in text {
            if escaped { path.append(character); escaped = false }
            else if inQuote {
                if character == "\\" { escaped = true }
                else if character == "\"" { paths.append(path); path = ""; inQuote = false }
                else { path.append(character) }
            } else if character == "\"" { inQuote = true }
            else if !character.isWhitespace { return nil }
        }
        return inQuote || escaped ? nil : paths
    }

    public func recipe(schema: DeepSkySchema, inputs: [URL]) throws -> String {
        guard schema.version == version, version == 1 else { throw DeepSkyRecipeError.unsupportedVersion }
        guard Set(values.keys).isSubset(of: Set(schema.fields.map(\.key))) else { throw DeepSkyRecipeError.unknownSetting }
        func quote(_ text: String) throws -> String {
            guard !text.contains("\n"), !text.contains("\r"), !text.contains("\0") else { throw DeepSkyRecipeError.invalidText }
            return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let paths = inputs.map(PhotonStackProject.assetIdentityPath(for:))
        var lines = ["PHOTONSTACK_DEEP_SKY_RECIPE \(version)"]
        for field in schema.fields {
            let value: String
            if field.key == "selection.overrides" {
                value = paths.map { overrides[$0] ?? "auto" }.joined(separator: ",")
            } else {
                value = values[field.key] ?? field.defaultValue
            }
            lines.append("\(field.key) \(try quote(value))")
        }
        for path in paths { lines.append("input \(try quote(path))") }
        return lines.joined(separator: "\n") + "\n"
    }
}

public enum DeepSkyRecipeError: Error, LocalizedError {
    case unsupportedVersion, unknownSetting, invalidText, invalidReport, inputsChanged, masterChanged
    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion: "不支持此深空配方版本。 / Unsupported deep-sky recipe version."
        case .unknownSetting: "此配方包含当前引擎不支持的设置。 / The recipe contains a setting this engine does not support."
        case .invalidText: "配方参数不能包含换行符或空字符。 / Recipe values cannot contain newlines or NUL characters."
        case .invalidReport: "深空处理报告不完整。 / The engine returned an incomplete deep-sky report."
        case .inputsChanged: "原片已变化，请重新分析并堆栈。 / Source files changed; analyze and stack again."
        case .masterChanged: "线性母片已变化，不能继续复用；请重新堆栈。 / Linear master changed; rebuild the stack before reprocessing."
        }
    }
}

public struct DeepSkyInspectedRecipe: Decodable, Sendable {
    public var version: Int
    public var values: [String: String]
    public var inputs: [String]
    public var recipe: String
}

public struct DeepSkyRunPerformance: Codable, Equatable, Sendable {
    public var requestedAnalysisWorkers, requestedStackWorkers, peakAnalysisFrames: Int
    public var admissionReason: String
    public var stages: [Stage]
    public struct Stage: Codable, Equatable, Sendable {
        public var name, backend, fallback: String
        public var executed: Bool
        public var peakWorkers: Int
        public var wallSeconds: Double
        public var gpuSeconds: Double?
        public var metalOperations: [String: Int]?
    }
}

public struct DeepSkyReport: Codable, Equatable, Sendable {
    public var version: Int
    public var success, analysisOnly: Bool
    /// Optional on historical runs. The engine verifies sources and parameters
    /// before reusing measurements; this path alone never authorizes a hit.
    public var analysisCache: String? = nil
    public var analysisReused: Bool? = nil
    public var analysisCacheStatus: String? = nil
    public var analysisCacheMessage: String? = nil
    public var analysisCachePaths: [String] {
        guard let analysisCache, !analysisCache.isEmpty else { return [] }
        return [analysisCache, analysisCache + ".sha256"]
    }
    public var performance: DeepSkyRunPerformance? = nil
    public var masterReused: Bool? = nil
    public var inputCount, selectedCount, referenceIndex: Int
    public var recipe, errorCode, message: String
    public var master, backgroundMaster, developed, rejectionLow, rejectionHigh: String
    public var monoMaster: String? = nil
    public var monoCoverage: String? = nil
    public var monoPaths: [String] {
        [monoMaster, monoCoverage].compactMap { $0 }.filter { !$0.isEmpty }
    }
    public var drizzleWeights: String? = nil
    public var drizzleProvenance: String? = nil
    public var drizzleCoverage: [Double]? = nil
    public var drizzleCompleteCoverage: Double? = nil
    public var drizzlePaths: [String] {
        [drizzleWeights, drizzleProvenance].compactMap { $0 }.filter { !$0.isEmpty }
    }
    public var sensorPatternReport: String? = nil
    public var noiseReference: String? = nil
    public var noiseReferenceManifest: String? = nil
    public var noiseReferenceInputs: String? = nil
    public var independentLuminanceNoise: Bool? = nil
    /// Uses this run's background-corrected image for global tone statistics.
    /// Missing in historical reports means unknown, not a verified lock.
    public var denoiseStretchLocked: Bool? = nil
    public var noiseReferencePaths: [String] {
        [noiseReference, noiseReferenceManifest, noiseReferenceInputs].compactMap { $0 }.filter { !$0.isEmpty }
    }
    /// Optional for older projects. Coordinates are in the linear master's canvas.
    public var crop: Crop? = nil
    public var coverageDiagnostics: CoverageDiagnostics? = nil
    public var masterSHA256: String? = nil
    public var developedSHA256: String? = nil
    /// Display-domain measurements, not a quality pass or acquisition clipping.
    /// Missing on historical reports means unavailable, never zero defects.
    public var displayReview: DisplayReview? = nil
    public struct DisplayReview: Codable, Equatable, Sendable {
        public var version: Int
        public var pixels, nearBlackPixels, nearWhitePixels: UInt64
        public var nearBlackFraction: Double { pixels > 0 ? Double(nearBlackPixels) / Double(pixels) : 0 }
        public var nearWhiteFraction: Double { pixels > 0 ? Double(nearWhitePixels) / Double(pixels) : 0 }
    }
    public struct Crop: Codable, Equatable, Sendable {
        public var x, y, width, height: Int
    }
    public struct CoverageDiagnostics: Codable, Equatable, Sendable {
        public var width, height, candidateWidth, candidateHeight: UInt32
        public var incompletePixels, roundedToFullPixels, belowThresholdPixels: UInt64
        public var threshold: Double
        public var minimumCoverage: Double?
    }
    public var frames: [Frame]
    public struct Frame: Codable, Equatable, Sendable, Identifiable {
        public var id: Int { index }
        public var index: Int
        public var input: String
        public var sha256: String? = nil
        public var sensorPatternModel: Int? = nil
        public var bytes: UInt64
        public var modifiedTicks: Int64
        public var reference, usable, selected, recommendedKeep, temporalAvailable: Bool
        public var sky, noise, noiseRatio, coverage, fwhm, eccentricity: Double
        public var starCount: Int
        public var starsMeasured: Bool
        public var starCountEstimator: String? = nil
        public var starShapeCount: Int? = nil
        public var fwhmEstimator: String? = nil
        public var matches: Int
        public var distortionValidation: DistortionValidation? = nil
        public var integrationWeight: Double? = nil
        public var positiveFraction, negativeFraction, residualRms: Double
        public var rejectedLowSamples, rejectedHighSamples, stackComparedSamples: UInt64
        public var errorCode, message: String
        public var reasons, warnings: [String]
        public var trails: [Trail]?
        public struct DistortionValidation: Codable, Equatable, Sendable {
            public var stars, edgeStars, patches, edgePatches: Int
            public var p90, edgeP90, patchAgreement, edgePatchAgreement: Double
        }
        public struct Trail: Codable, Equatable, Sendable {
            public var sign, samples: Int
            public var x1, y1, x2, y2: Double
        }
    }
    public func validate() throws {
        if let c = coverageDiagnostics {
            guard c.width > 0, c.height > 0, c.candidateWidth <= c.width, c.candidateHeight <= c.height,
                  c.incompletePixels <= UInt64(c.width) * UInt64(c.height),
                  c.roundedToFullPixels <= c.incompletePixels,
                  c.belowThresholdPixels <= c.incompletePixels - c.roundedToFullPixels,
                  c.threshold.isFinite, (0...1).contains(c.threshold), c.minimumCoverage?.isFinite != false
            else { throw DeepSkyRecipeError.invalidReport }
        }
        if denoiseStretchLocked == true && (!success || analysisOnly) {
            throw DeepSkyRecipeError.invalidReport
        }
        if let review = displayReview {
            guard success, !analysisOnly, review.version == 1, review.pixels > 0,
                  review.nearBlackPixels <= review.pixels,
                  review.nearWhitePixels <= review.pixels - review.nearBlackPixels else {
                throw DeepSkyRecipeError.invalidReport
            }
        }
        guard version == 1, inputCount >= 0, inputCount <= DeepSkyLightLimit.maximum, inputCount == frames.count,
              Set(frames.map(\.index)) == Set(0..<inputCount),
              Set(frames.map(\.input)).count == inputCount,
              selectedCount == frames.filter(\.selected).count,
              frames.allSatisfy({ !$0.selected || $0.usable }) else { throw DeepSkyRecipeError.invalidReport }
        for frame in frames {
            if let weight = frame.integrationWeight, !weight.isFinite || weight <= 0 {
                throw DeepSkyRecipeError.invalidReport
            }
            if let v = frame.distortionValidation {
                guard v.edgeStars >= 0, v.stars >= v.edgeStars, v.edgePatches >= 0, v.patches >= v.edgePatches,
                      v.p90.isFinite, v.p90 >= 0, v.edgeP90.isFinite, v.edgeP90 >= 0,
                      (0...1).contains(v.patchAgreement), (0...1).contains(v.edgePatchAgreement) else {
                    throw DeepSkyRecipeError.invalidReport
                }
            }
        }
        if !noiseReferencePaths.isEmpty || independentLuminanceNoise == true {
            guard !analysisOnly, noiseReferencePaths.count == 3,
                  frames.allSatisfy({ !$0.selected || $0.sha256?.count == 64 }) else {
                throw DeepSkyRecipeError.invalidReport
            }
        }
        if !monoPaths.isEmpty {
            guard !analysisOnly, monoPaths.count == 2, drizzlePaths.isEmpty,
                  monoPaths.allSatisfy({ $0.hasPrefix("/") }), monoMaster != monoCoverage else {
                throw DeepSkyRecipeError.invalidReport
            }
        }
        if !drizzlePaths.isEmpty {
            guard !analysisOnly, drizzlePaths.count == 2,
                  let coverage = drizzleCoverage, coverage.count == 3,
                  coverage.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  let complete = drizzleCompleteCoverage, complete.isFinite, (0...1).contains(complete),
                  coverage.allSatisfy({ complete <= $0 + 1e-9 }),
                  frames.allSatisfy({ !$0.selected || $0.sha256?.count == 64 }) else {
                throw DeepSkyRecipeError.invalidReport
            }
        }
        if let sensorPatternReport, !sensorPatternReport.isEmpty {
            guard !analysisOnly, frames.allSatisfy({ frame in
                !frame.selected || ((0...2).contains(frame.sensorPatternModel ?? -1) && frame.sha256?.count == 64)
            }) else { throw DeepSkyRecipeError.invalidReport }
        }
    }
}

package extension DeepSkySettings {
    /// Manual selection is limited to current lights. A rejected measurement
    /// cannot be promoted to a usable frame by a stale keep override.
    mutating func applyOverrides(_ changes: [String: String], lightAssets: [PhotonStackAsset]) {
        let paths = Set(lightAssets.map { PhotonStackProject.assetIdentityPath(for: $0.originalURL) })
        let unusable = Set((lastReport?.frames ?? []).filter { !$0.usable }.map {
            ProjectResourcePath.identity($0.input) ?? $0.input
        })
        for (requestedPath, value) in changes where ["auto", "keep", "reject"].contains(value) {
            guard let path = ProjectResourcePath.identity(requestedPath) else { continue }
            guard paths.contains(path) else { continue }
            guard value != "keep" || !unusable.contains(path) else { continue }
            if requestedPath != path { overrides.removeValue(forKey: requestedPath) }
            if value == "auto" { overrides.removeValue(forKey: path) }
            else { overrides[path] = value }
        }
    }
}
