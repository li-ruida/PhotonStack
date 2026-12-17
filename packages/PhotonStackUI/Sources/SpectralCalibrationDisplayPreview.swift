import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

/// Only associates the named science product with its adjacent SPCC recipe.
/// The CLI then verifies all digests before supplying the display-only TIFF.
/// This proxy never enters the edit graph or replaces the linear input.
enum SpectralCalibrationDisplayPreview {
    static func recipe(for input: URL) -> URL? {
        let source = input.resolvingSymlinksInPath()
        guard source.lastPathComponent == "calibrated.fits" else { return nil }
        let recipe = source.deletingLastPathComponent().appendingPathComponent("recipe.txt")
        guard let file = try? FileHandle(forReadingFrom: recipe) else { return nil }
        defer { try? file.close() }
        let magic = Data("PhotonStack-SPCC-1\n".utf8)
        guard (try? file.read(upToCount: magic.count)) == magic else { return nil }
        return recipe
    }
    static func legacyCacheKey(for input: URL) -> String {
        guard let recipe = recipe(for: input) else { return "" }
        let folder = recipe.deletingLastPathComponent()
        return "|spcc-display-2|" + ["recipe.txt", "report.json", "profile.txt", "catalog.txt", "response-source-license.txt", "before.tiff", "after.tiff"].map {
            let a = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent($0).path)
            let modified = (a?[.modificationDate] as? Date ?? .distantPast).timeIntervalSince1970
            return "\($0):\(a?[.size] ?? 0):\(modified):\(a?[.systemFileNumber] ?? 0)"
        }.joined(separator: "|")
    }
}

extension SpectralCalibrationDisplayPreview {
    // The recipe's first field is a C++ std::quoted UTF-8 pathname. Only
    // inspect a bounded prefix here; SHA verification stays in the CLI.
    static func dependencies(for recipe: URL) -> [URL] {
        let folder = recipe.deletingLastPathComponent()
        var names = ["recipe.txt", "report.json", "profile.txt", "catalog.txt", "before.tiff", "after.tiff"]
        let license = "response-source-license.txt"
        let portable = folder.appendingPathComponent("source-master.fits")
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(license).path) {
            names.append(license)
        }
        var files = names.map { folder.appendingPathComponent($0) }
        guard let file = try? FileHandle(forReadingFrom: recipe) else { return files }
        defer { try? file.close() }
        let prefix = Data("PhotonStack-SPCC-1\n\"".utf8)
        guard let data = try? file.read(upToCount: 4096), data.starts(with: prefix) else { return files }
        if !names.contains(license), data.range(of: Data("dependency response-source-license.txt ".utf8)) != nil {
            files.append(folder.appendingPathComponent(license))
        }
        if FileVersionStamp(portable.path, followSymlinks: false) != nil { return files + [portable] }
        var bytes: [UInt8] = []
        var escaped = false
        for byte in data.dropFirst(prefix.count) {
            if !escaped && byte == 34 {
                if let path = String(bytes: bytes, encoding: .utf8), path.hasPrefix("/") {
                    files.append(URL(fileURLWithPath: path))
                }
                break
            }
            if !escaped && byte == 92 { escaped = true; continue }
            bytes.append(byte)
            escaped = false
        }
        return files
    }

    static func cacheKey(for input: URL) -> String {
        guard let recipe = recipe(for: input) else { return "" }
        return "|spcc-display-3|" + dependencies(for: recipe).map {
            PreviewFileVersion($0.path)?.reviewSignature ?? "-"
        }.joined(separator: "|")
    }
}

/// Snapshot the validation that belongs to this particular linear master.
/// Only the choice of transfer is portable between independently calibrated fields.
struct SpectralDisplayEvidence: Decodable, Equatable {
    let profileName, quality, mode, whiteName: String
    let sourceSHA, calibratedSHA, profileSHA, catalogSHA: String
    let training, validation: Int
    let gains: [Double]

    static func read(_ report: [String: Any], mode: FITSPreviewMode) throws -> Self {
        let invalid = ProcessingServiceError.invalidReport(command: "SPCC")
        guard let payload = report["spcc"] as? [String: Any],
              FITSReviewAppearance(report: report, requested: mode).identifier == mode.rawValue,
              let evidence = try? JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: payload)),
              ["measured", "approximate", "synthetic"].contains(evidence.quality),
              !evidence.profileName.isEmpty, !evidence.whiteName.isEmpty,
              evidence.training > 0, evidence.validation > 0, evidence.gains.count == 3,
              evidence.gains.allSatisfy({ $0.isFinite && $0 > 0 }), evidence.gains[1] == 1,
              [evidence.sourceSHA, evidence.calibratedSHA, evidence.profileSHA, evidence.catalogSHA].allSatisfy({
                  $0.count == 64 && $0.allSatisfy(\.isHexDigit)
              }) else { throw invalid }
        return evidence
    }

    var historyParameters: [String: String] {
        ["spccProfile": profileName, "spccQuality": quality, "spccMode": mode, "spccWhite": whiteName,
         "spccSourceSHA": sourceSHA, "spccCalibratedSHA": calibratedSHA,
         "spccProfileSHA": profileSHA, "spccCatalogSHA": catalogSHA,
         "spccTraining": String(training), "spccValidation": String(validation),
         "spccGains": gains.map { String($0) }.joined(separator: ",")]
    }

    func label(chinese: Bool) -> String {
        let scope = mode == "broadband" ? "" : (chinese ? " · 通带内星色" : " · In-band colors")
        return SpectralResponseDescription.quality(quality, chinese: chinese) + " · " + whiteName + scope
    }
}
