import Dispatch
import Foundation

/// Validate the staged product before publication. The host supplies its image decoder.
/// FITS headers and the scientific bundle rules are independent of ImageIO.
struct StagedOutputValidator: Sendable {
    enum Result { case valid, missing, invalid }

    let command: String?
    let external: Bool
    let imageProbe: @Sendable (URL, Bool) -> Bool

    func validate(_ url: URL, directory: Bool) -> Result {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue == directory
        else {
            return .missing
        }
        if directory {
            switch command {
            case "time-series":
                let files = ["recipe.txt", "report.json", "report.sha256", "lightcurve.csv", "measurements.csv"]
                return validateFiles(files, in: url, limit: 64 * 1024 * 1024)
            case "plugin-run":
                for name in ["input.fits", "result.fits", "definition.psplugin", "plugin.json", "plugin.log"] {
                    let file = url.appendingPathComponent(name)
                    guard let size = regularFileSize(file), size >= (name == "plugin.log" ? 0 : 1) else { return .invalid }
                    if name.hasSuffix(".fits") && !Self.isReadableFITS(file) { return .invalid }
                }
                return .valid
            case "xisf-export":
                return validateExchange(url)
            case "spcc-narrowband-profile":
                return validateProfiles(url)
            default:
                return validateImages(url)
            }
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.int64Value > 0
        else {
            return .missing
        }

        guard Self.isRecognizedImage(url) else {
            return .valid
        }
        return isReadableImage(url) ? .valid : .invalid
    }

    private func regularFileSize(_ file: URL) -> Int? {
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return info.fileSize
    }

    private func validateFiles(_ names: [String], in directory: URL, limit: Int) -> Result {
        for name in names {
            guard let size = regularFileSize(directory.appendingPathComponent(name)),
                  size > 0, size <= limit else { return .invalid }
        }
        return .valid
    }

    // The exchange service additionally verifies all SHA records.
    private func validateExchange(_ directory: URL) -> Result {
        let image = directory.appendingPathComponent("image.xisf")
        guard let size = regularFileSize(image), size >= 16,
              let handle = try? FileHandle(forReadingFrom: image) else { return .invalid }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 16), bytes.count == 16,
              bytes.prefix(8) == Data("XISF0100".utf8), bytes.suffix(4) == Data(repeating: 0, count: 4)
        else { return .invalid }
        let length = (0..<4).reduce(0) { $0 | (Int(bytes[8 + $1]) << (8 * $1)) }
        guard length > 0, length <= 4 * 1024 * 1024, size > 16 + length else { return .invalid }
        return validateFiles(["exchange.json", "metadata.xml"], in: directory, limit: 4 * 1024 * 1024)
    }

    private func validateProfiles(_ directory: URL) -> Result {
        let limit = 16 * 1024 * 1024
        for (name, header) in [("profile.txt", "PhotonStack-SpectralProfile-2"),
                               ("base-profile.txt", "PhotonStack-SpectralProfile-1")] {
            let file = directory.appendingPathComponent(name)
            guard let size = regularFileSize(file), size > 0, size <= limit,
                  let bytes = try? Data(contentsOf: file), bytes.count <= limit,
                  let text = String(data: bytes, encoding: .utf8),
                  text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first == Substring(header)
            else { return .invalid }
        }
        return .valid
    }

    private func validateImages(_ url: URL) -> Result {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return .missing
        }
        var foundRegularFile = false
        var foundReadableImage = false
        var batch: [URL] = []
        func validateBatch(_ urls: [URL]) -> Bool {
            guard !urls.isEmpty else { return true }
            let valid = BatchStatus()
            let workers = min(4, urls.count)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for i in stride(from: worker, to: urls.count, by: workers) {
                    guard valid.isValid else { return }
                    if !isReadableImage(urls[i]) {
                        valid.invalidate()
                        return
                    }
                }
            }
            return valid.isValid
        }
        for case let childURL as URL in enumerator {
            guard let values = try? childURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
                return .invalid
            }
            guard values.isRegularFile == true else {
                continue
            }
            foundRegularFile = true
            guard (values.fileSize ?? 0) > 0 else {
                return .invalid
            }
            if Self.isRecognizedImage(childURL) {
                batch.append(childURL)
                if batch.count == 32 {
                    guard validateBatch(batch) else { return .invalid }
                    batch.removeAll(keepingCapacity: true)
                }
                foundReadableImage = true
            }
        }
        guard foundRegularFile else {
            return .missing
        }
        return foundReadableImage && validateBatch(batch) ? .valid : .invalid
    }

    private static func isRecognizedImage(_ url: URL) -> Bool {
        let imageExtensions: Set<String> = [
            "png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "hif",
            "fit", "fits", "fts",
        ]
        return imageExtensions.contains(url.pathExtension.lowercased())
    }

    private func isReadableImage(_ url: URL) -> Bool {
        if ["fit", "fits", "fts"].contains(url.pathExtension.lowercased()) {
            return Self.isReadableFITS(url)
        }
        return imageProbe(url, external)
    }

    private static func isReadableFITS(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        let header: Data
        let fileSize: UInt64
        do {
            guard let data = try handle.read(upToCount: 80) else {
                return false
            }
            header = data
            fileSize = try handle.seekToEnd()
        } catch {
            return false
        }
        guard header.count == 80, fileSize >= 2_880 else {
            return false
        }
        let keyword = String(decoding: header.prefix(10), as: UTF8.self)
        return keyword.hasPrefix("SIMPLE  =") || keyword.hasPrefix("XTENSION=")
    }
}

private final class BatchStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    var isValid: Bool { lock.withLock { valid } }
    func invalidate() { lock.withLock { valid = false } }
}
