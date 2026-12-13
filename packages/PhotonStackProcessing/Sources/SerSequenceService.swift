import CryptoKit
import Foundation

package struct SerSequenceInfo: Decodable, Sendable {
    package let type, command, source, byteOrder, bayer: String
    package let width, height, frames, channels, colorID, depth, endianFlag, frameBytes: Int
    package let littleEndian, timestamps: Bool
    package let observer, instrument, telescope, localStartTicks, utcStartTicks: String

    package var isValid: Bool {
        type == "complete" && command == "ser-inspect" && source.hasPrefix("/") &&
        (1...32768).contains(width) && (1...32768).contains(height) && width * height <= 32 * 1024 * 1024 &&
        (1...10_000_000).contains(frames) && [1, 3].contains(channels) && (1...16).contains(depth) &&
        [0, 8, 9, 10, 11, 100, 101].contains(colorID) && [0, 1].contains(endianFlag) &&
        SerImportOptions.byteOrders.contains(byteOrder) && frameBytes == width * height * channels * (depth <= 8 ? 1 : 2)
    }
}

package struct SerImportOptions: Sendable {
    static let byteOrders = ["compatibility", "specification", "little", "big"]
    let input: URL
    let first, count, step: Int
    let byteOrder: String

    package init(input: URL, first: Int = 0, count: Int = 200, step: Int = 1, byteOrder: String = "compatibility") {
        self.input = input
        self.first = first
        self.count = count
        self.step = step
        self.byteOrder = byteOrder
    }

    package func isValid(total: Int) -> Bool {
        (1...10_000_000).contains(total) && first >= 0 && first < total &&
        (1...10_000).contains(count) && (1...10_000_000).contains(step) &&
        first + (count - 1) * step < total && Self.byteOrders.contains(byteOrder)
    }

    package var arguments: [String] {
        ["--input", input.path, "--first", String(first), "--count", String(count),
         "--step", String(step), "--byte-order", byteOrder]
    }
}

package struct SerImportProducts: Decodable, Sendable {
    struct Frame: Decodable, Sendable {
        let index: Int
        let file, sha256: String
    }
    let version: Int
    let source, sourceSHA256, byteOrder: String
    let selected: [Frame]

    package static func verify(at directory: URL, options: SerImportOptions) async throws -> Int {
        try Task.checkCancellation()
        let invalid = ProcessingServiceError.invalidReport(command: "ser-extract")
        let manifest = directory.appendingPathComponent("sequence.json")
        let attributes = try manifest.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              (attributes.fileSize ?? Int.max) <= 8 * 1024 * 1024 else { throw invalid }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: manifest))
        guard options.isValid(total: 10_000_000), value.version == 1, value.selected.count == options.count,
              value.byteOrder == options.byteOrder,
              URL(fileURLWithPath: value.source).resolvingSymlinksInPath() == options.input.resolvingSymlinksInPath(),
              value.sourceSHA256.count == 64, value.sourceSHA256.allSatisfy(\.isHexDigit) else { throw invalid }
        for (position, frame) in value.selected.enumerated() {
            try Task.checkCancellation()
            let index = options.first + position * options.step
            guard frame.index == index, frame.file == String(format: "frame-%08d.fits", index) else { throw invalid }
            let url = directory.appendingPathComponent(frame.file)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw invalid }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == frame.sha256 else {
                throw ProcessingServiceError.invalidArguments("Extracted SER frame changed: \(frame.file)")
            }
        }
        return value.selected.count
    }
}

package extension ProcessingService {
    func inspectSER(_ input: URL, byteOrder: String) async throws -> SerSequenceInfo {
        let result = try await runCLI(arguments: ["ser-inspect", "--input", input.path, "--byte-order", byteOrder])
        let info = try JSONDecoder().decode(SerSequenceInfo.self, from: Data(result.standardOutput.utf8))
        guard info.isValid, info.byteOrder == byteOrder,
              URL(fileURLWithPath: info.source).resolvingSymlinksInPath() == input.resolvingSymlinksInPath() else {
            throw ProcessingServiceError.invalidReport(command: "ser-inspect")
        }
        return info
    }

    func extractSER(_ options: SerImportOptions, into output: URL) async throws -> Int {
        let info = try await inspectSER(options.input, byteOrder: options.byteOrder)
        guard options.isValid(total: info.frames) else {
            throw ProcessingServiceError.invalidArguments("Choose a valid SER frame range.")
        }
        try Task.checkCancellation()
        _ = try await runCLI(arguments: ["ser-extract"] + options.arguments + ["--output-dir", output.path])
        return try await SerImportProducts.verify(at: output, options: options)
    }
}
