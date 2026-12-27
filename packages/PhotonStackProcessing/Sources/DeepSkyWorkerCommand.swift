import Foundation
import PhotonStackAppCore

/// Keep the mutually exclusive worker contracts out of workspace and replay code.
enum DeepSkyWorkerCommand {
    case preflight(DeepSkyComputeBackend)
    case lights(DeepSkyRunPlan.Product, DeepSkyWorkers, candidate: URL?)
    case finish(master: URL)

    func arguments(recipe: URL, output: URL) throws -> [String] {
        var args = ["deep-sky", "--recipe", recipe.path, "--output-dir", output.path]
        switch self {
        case .preflight(let backend):
            args += ["--preflight", "--light-limit", String(DeepSkyLightLimit.current), "--compute-backend", backend.rawValue]
        case .lights(let product, let workers, let candidate):
            guard (0...8).contains(workers.analysis), (0...16).contains(workers.stack) else {
                throw ProcessingServiceError.invalidArguments(
                    "Deep-sky workers require analysis in 0...8 and stack combine in 0...16; zero selects automatic scheduling."
                )
            }
            args += ["--light-limit", String(DeepSkyLightLimit.current)]
            if let candidate { args += ["--analysis-cache", candidate.path] }
            if product == .assessment { args.append("--analyze-only") }
            if workers.analysis > 0 { args += ["--analysis-workers", String(workers.analysis)] }
            if workers.stack > 0 { args += ["--stack-workers", String(workers.stack)] }
            args += ["--gpu-acceleration", workers.backend == .cpu ? "off" : "on", "--compute-backend", workers.backend.rawValue]
        case .finish(let master):
            args += ["--from-master", master.path]
        }
        return args
    }
}
