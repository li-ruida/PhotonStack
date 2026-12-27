import Foundation

/// A workspace submits data, never shell text. Preserve argument order for the
/// installed worker and keep the original spelling of saved decimal values.
package enum ImageWorkerRequest: Sendable {
    case crop(input: URL, output: URL, aspect: String, margin: String?)
    case detectClouds(input: URL, references: [URL])
    case removeClouds(input: URL, output: URL, strength: Double, indices: [Int], references: [URL])
    case exchange(XisfExchangeOptions, output: URL)
    case inspect(Recipe, directory: URL)
    case replay(Replay, directory: URL, output: URL)
    case export(Export, directory: URL, output: URL)
    case compose(masters: [Master], expressions: [String], output: URL)
    case register(mode: String, reference: String, masters: [Master], output: URL)
    case match(reference: Master, input: Master, low: Double, high: Double, output: URL)
    case measurePSF(source: String, channel: String, sigma: Double, saturation: Double,
                    output: URL, expectedSHA: String?, excluded: Set<Int>)
    case restorePSF(measurement: URL, output: URL, iterations: Int, amount: Double, pedestal: Double,
                    noise: Double, protect: Double, spatialMode: String, noiseModel: String, gain: Double, readNoise: Double)
    case inspectFile(URL)
    case preview(input: URL, output: URL, disableDebayer: Bool)
    case timeSeries(recipe: URL, output: URL)

    package struct Master: Sendable {
        let name: String
        let path: String
        package init(name: String, path: String) {
            self.name = name
            self.path = path
        }
        var binding: String { name + "=" + path }
    }

    package enum Recipe: String, Sendable {
        case channels = "channel", registration = "channel-registration", match = "channel-match"
        case psf, restoration = "psf-restoration", narrowband, stretch = "ghs", spectral = "spcc"
        case annotation = "sky-annotation", solve = "plate-solve"
    }
    package enum Replay: Sendable { case registration, match, spectral(expectedSHA: String) }
    package enum Export: Sendable { case annotation, solve }

    package var arguments: [String] {
        func referenceFlags(_ references: [URL]) -> [String] {
            references.flatMap { ["--reference", $0.path] }
        }
        func recipe(_ kind: Recipe, _ action: String, _ directory: URL) -> [String] {
            [kind.rawValue + "-" + action, "--recipe", directory.appendingPathComponent("recipe.txt").path]
        }
        switch self {
        case let .crop(input, output, aspect, margin):
            return ["crop", "--input", input.path, "--output", output.path, "--aspect", aspect] +
                (margin.map { ["--margin", $0] } ?? [])
        case let .detectClouds(input, references):
            return ["clouds", "temporal-detect", "--input", input.path] + referenceFlags(references)
        case let .removeClouds(input, output, strength, indices, references):
            var args = ["clouds", "temporal-remove", "--input", input.path, "--output", output.path,
                        "--strength", String(strength)]
            if !indices.isEmpty { args += ["--selected-indices", indices.map(String.init).joined(separator: ",")] }
            return args + referenceFlags(references)
        case let .exchange(options, output):
            return options.arguments + ["--output-dir", output.path]
        case let .inspect(kind, directory):
            return recipe(kind, "inspect", directory)
        case let .replay(kind, directory, output):
            let args: [String]
            switch kind {
            case .registration: args = recipe(.registration, "replay", directory)
            case .match: args = recipe(.match, "replay", directory)
            case let .spectral(hash): args = recipe(.spectral, "replay", directory) + ["--expected-sha", hash]
            }
            return args + ["--output-dir", output.path]
        case let .export(kind, directory, output):
            return recipe(kind == .annotation ? .annotation : .solve, "export", directory) + ["--output-dir", output.path]
        case let .compose(masters, expressions, output):
            var args = ["channel-compose", "--aligned", "--output-dir", output.path]
            for master in masters { args += ["--input", master.binding] }
            for (flag, expression) in zip(["--red", "--green", "--blue"], expressions) { args += [flag, expression] }
            return args
        case let .register(mode, reference, masters, output):
            return ["channel-register", "--mode", mode, "--reference", reference, "--output-dir", output.path] +
                masters.flatMap { ["--input", $0.binding] }
        case let .match(reference, input, low, high, output):
            return ["channel-match", "--aligned", "--reference", reference.binding, "--input", input.binding,
                    "--low", String(low), "--high", String(high), "--output-dir", output.path]
        case let .measurePSF(source, channel, sigma, saturation, output, hash, excluded):
            var args = ["psf-measure", "--input", source, "--channel", channel, "--sigma", String(sigma),
                        "--saturation", String(saturation), "--output-dir", output.path]
            if let hash { args += ["--expected-sha", hash] }
            if !excluded.isEmpty { args += ["--exclude", excluded.sorted().map(String.init).joined(separator: ",")] }
            return args
        case let .restorePSF(measurement, output, iterations, amount, pedestal, noise, protect, spatialMode, noiseModel, gain, readNoise):
            return ["psf-restore", "--measurement", measurement.path, "--output-dir", output.path,
                    "--iterations", String(iterations), "--amount", String(amount), "--pedestal", String(pedestal),
                    "--noise-sigma", String(noise), "--protect-above", String(protect), "--spatial-mode", spatialMode,
                    "--noise-model", noiseModel, "--electrons-per-unit", String(gain), "--read-noise-electrons", String(readNoise)]
        case let .inspectFile(file):
            return ["inspect", file.path]
        case let .preview(input, output, disableDebayer):
            return ["review-preview", "--input", input.path, "--output", output.path] +
                (disableDebayer ? ["--fits-debayer", "off"] : [])
        case let .timeSeries(recipe, output):
            return ["time-series", "--recipe", recipe.path, "--output-dir", output.path]
        }
    }
}

package extension ProcessingService {
    func execute(_ request: ImageWorkerRequest) async throws -> ProcessingCommandResult {
        try await runCLI(arguments: request.arguments)
    }
}
