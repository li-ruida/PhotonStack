import Foundation
import PhotonStackAppCore

public struct FITSIntegerPreflight: Decodable, Equatable, Sendable {
    public struct Range: Decodable, Equatable, Sendable {
        public let total, covered, partial, clipped: Int
        public let visible, nearBlack, nearWhite: Int
        public let below, above: [Int]
        public let needsConfirmation: Bool

        var isValid: Bool {
            total > 0 && (0...total).contains(covered) && (0...covered).contains(partial)
                && (0...covered).contains(clipped) && (0...covered).contains(visible)
                && (0...visible).contains(nearWhite) && (0...(visible - nearWhite)).contains(nearBlack)
                && below.count == 3 && above.count == 3
                && (below + above).allSatisfy { (0...clipped).contains($0) }
                && needsConfirmation == (clipped > 0 || visible == 0 ||
                    Double(max(nearWhite, nearBlack)) >= 0.99 * Double(visible))
        }
    }

    public let sourceSHA: String
    public let range: Range
    private let preflight: Bool

    var isValid: Bool { preflight && validExportSHA(sourceSHA) && range.isValid }
}

private func validExportSHA(_ value: String) -> Bool {
    value.utf8.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
}

extension ExportOptions {
    var conversionArguments: [String] {
        ["--bit-depth", bitDepth.cliValue, "--color-space", colorSpace.cliValue,
         "--fits-values", fitsValueMode.cliValue, "--quality", String(jpegQuality)]
    }
}

public extension ProcessingService {
    // The extension chooses the encoder, without a destination or staged file.
    func preflightScientificFITS(input: URL, format: String, options: ExportOptions) async throws -> FITSIntegerPreflight {
        guard input.isFileURL, AssetKind.detect(from: input) == .fits,
              ["tiff", "tif", "png", "jpeg", "jpg", "heic", "heif", "hif"].contains(format),
              options.fitsValueMode == .scientific else {
            throw ProcessingServiceError.invalidSelection(command: "FITS preflight")
        }
        let command = ["convert", "--input", input.path, "--preflight", format] + options.conversionArguments
        let result = try await runCLI(arguments: command)
        guard let report = try? JSONDecoder().decode(FITSIntegerPreflight.self, from: Data(result.standardOutput.utf8)),
              report.isValid else { throw ProcessingServiceError.invalidReport(command: "FITS preflight") }
        return report
    }

    func copyOriginalFITS(input: URL, output: URL) async throws -> ProcessingCommandResult {
        guard input.isFileURL, output.isFileURL, AssetKind.detect(from: input) == .fits,
              AssetKind.detect(from: output) == .fits else {
            throw ProcessingServiceError.invalidSelection(command: "FITS copy")
        }
        return try await runCLI(arguments: ["convert", "--input", input.path, "--output", output.path, "--fits-original"])
    }

    func convertConfirmedFITS(input: URL, output: URL, options: ExportOptions, approvedSHA: String) async throws -> ProcessingCommandResult {
        guard input.isFileURL, output.isFileURL, AssetKind.detect(from: input) == .fits,
              [.png, .jpeg, .tiff, .heif].contains(AssetKind.detect(from: output)),
              options.fitsValueMode == .scientific, validExportSHA(approvedSHA) else {
            throw ProcessingServiceError.invalidSelection(command: "FITS export")
        }
        let command = ["convert", "--input", input.path, "--output", output.path]
            + options.conversionArguments + ["--allow-clipping", approvedSHA]
        return try await runCLI(arguments: command)
    }
}
