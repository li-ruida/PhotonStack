import Foundation
import PhotonStackAppCore

package struct FITSReviewDecode: Equatable, Sendable {
    package let debayer: String
    package let demosaic: String
    package let gains: String

    package init(debayer: String, demosaic: String, gains: String) {
        self.debayer = debayer
        self.demosaic = demosaic
        self.gains = gains
    }

    package var arguments: [String] {
        ["--fits-debayer", debayer, "--fits-demosaic", demosaic, "--fits-cfa-gains", gains]
    }
}

package enum ReviewRenderError: Error {
    case missingRecipe, calibratedStructure
}

/// Decode flags also participate in the preview cache identity.
package struct ReviewDecode: Sendable {
    package let arguments: [String]

    package init(input: URL, fits: @autoclosure () -> FITSReviewDecode, value: (String, String) -> String) {
        switch AssetKind.detect(from: input) {
        case .fits:
            arguments = fits().arguments
        case .raw:
            // The stack decodes linear sensor values before its display render.
            arguments = [
                "--raw-white-balance", value("raw.white-balance", "camera"),
                "--raw-temperature", value("raw.temperature", "6500"),
                "--raw-tint", value("raw.tint", "0"),
                "--raw-exposure-bias", value("raw.exposure", "0"),
                "--raw-black-level", value("raw.black-level", "camera"),
                "--raw-black-value", value("raw.manual-black", "0"),
                "--raw-demosaic", value("raw.demosaic", "high"),
                "--raw-linear", "on"
            ]
        default:
            arguments = []
        }
    }
}

package struct ReviewRenderRequest: Sendable {
    package let arguments: [String]

    package init(input: URL, output: URL, mode: ReviewTransferMode, recipe: URL?,
                 decode: ReviewDecode, fullPrecision: Bool, trimCoverage: Bool, structureVersion: Int?) throws {
        var arguments: [String]
        if mode.requiresSpectralRecipe && recipe == nil { throw ReviewRenderError.missingRecipe }
        if recipe != nil && mode == .structure { throw ReviewRenderError.calibratedStructure }
        if let recipe, mode != .spectral && mode != .spectralStructure {
            // Keep existing saved copies on the exact transfer they used.
            guard !trimCoverage else { throw CocoaError(.featureUnsupported) }
            arguments = ["spcc-preview", "--recipe", recipe.path, "--output", output.path, "--full-resolution", "1"]
        } else {
            arguments = ["review-preview", "--input", input.path, "--output", output.path]
                + decode.arguments
                + (AssetKind.detect(from: input) == .fits ? ["--fits-preview", mode.rawValue] : [])
                + (fullPrecision || mode == .spectral || mode.emphasizesStructure ? ["--preview-depth", "16"] : [])
                + (trimCoverage ? ["--trim-coverage", "full"] : [])
            // A new request lets the decoder preserve an already rendered
            // FITS. Only a recorded linear structure transfer pins a version.
            if let structureVersion, mode.emphasizesStructure {
                arguments += ["--render-version", String(structureVersion)]
            }
        }
        self.arguments = arguments
    }
}

package extension ProcessingService {
    func renderReview(_ request: ReviewRenderRequest) async throws -> ProcessingCommandResult {
        let result = try await runCLI(arguments: request.arguments)
        try Task.checkCancellation()
        return result
    }

    func exportSpectralMaster(recipe: URL, output: URL) async throws -> ProcessingCommandResult {
        try await runCLI(arguments: ["spcc-export", "--recipe", recipe.path, "--output", output.path])
    }
}
