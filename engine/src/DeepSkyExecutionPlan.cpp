#include "photonstack/DeepSkyExecutionPlan.hpp"
#include "photonstack/DeepSkyWorkflow.hpp"
#include "photonstack/FitsCodec.hpp"
#include "Platform/Accelerator.hpp"
#include <algorithm>

namespace photonstack {
namespace {
bool promoteRegistration(const std::vector<std::filesystem::path>& inputs, const DeepSkyWorkflowOptions& o) {
    // Promote only the validated family. Sparse analysis remains on the CPU.
    return !o.analysisOnly && !o.sensorPattern && runtime::ComputePolicy::automaticRegistration(inputs.size()) &&
           o.darks.empty() && o.biases.empty() && o.flats.empty() &&
           o.stack.alignSimilarity && o.stack.interpolation == RegistrationInterpolation::Bicubic &&
           o.stack.fitsDemosaic == FitsDemosaic::MalvarGuarded && o.stack.debayerFits &&
           o.stack.method == StackMethod::WinsorizedSigmaClip && o.stack.frameWeights.empty() &&
           std::all_of(inputs.begin(), inputs.end(), isFitsPath);
}
} // namespace

bool DeepSkyExecutionPlan::metalCompiled() {
    return detail::accelerator.available.invoke != nullptr;
}

DeepSkyExecutionPlan DeepSkyExecutionPlan::forLights(const std::vector<std::filesystem::path>& inputs,
                                                     const DeepSkyWorkflowOptions& o) {
    // Derive eligibility first. Opening the system device adds observable
    // startup latency to small FITS jobs that have no Metal work at all.
    const auto plan = forLights(inputs, o, metalCompiled());
    if (plan.needsMetalDevice() && !detail::accelerator.available())
        return forLights(inputs, o, false);
    return plan;
}

DeepSkyExecutionPlan DeepSkyExecutionPlan::forLights(const std::vector<std::filesystem::path>& inputs,
                                                     const DeepSkyWorkflowOptions& o, bool metalAvailable) {
    DeepSkyExecutionPlan plan;
    plan.task = o.analysisOnly ? Task::Analyze : Task::Stack;
    plan.requested = o.computeBackend;
    plan.alignFrames = o.stack.alignTranslation || o.stack.alignSimilarity || o.stack.alignAffine || o.stack.alignDistortion;
    plan.registeredCache = o.usesRegisteredCache();
    plan.streamSelected = o.streamsSelectedFrames();
    if (o.gpuAcceleration && o.computeBackend != ComputeBackend::CPU) {
        plan.deviceUnavailable = !metalAvailable;
        if (metalAvailable) {
            plan.backend = o.computeBackend == ComputeBackend::Automatic && promoteRegistration(inputs, o)
                ? ComputeBackend::Metal : o.computeBackend;
        }
    }

    // Sparse CPU measurements can differ from a full Metal warp at thresholds.
    // A runtime kernel fallback cannot retroactively make a cache safe.
    if (o.sensorPattern || o.cfaDrizzle || o.stack.alignDistortion || o.noiseModel != DeepSkyNoiseModel::Scene)
        plan.cache = Cache::IncompatibleRecipe;
    else if (plan.metalRegistration())
        plan.cache = Cache::MetalRegistration;
    else
        plan.cache = Cache::Eligible;
    plan.validateCandidate = plan.cacheSupported() && !o.analysisCache.empty();

    // Reduction operates on registered samples, independent of the original
    // codec. The actual reference geometry is known only after assessment.
    if (!plan.analysisOnly() && !o.cfaDrizzle) {
        plan.combine = Combine::CPU;
        if (plan.backend == ComputeBackend::Metal)
            plan.combine = Combine::Metal;
        else if (plan.backend == ComputeBackend::Automatic && inputs.size() >= runtime::ComputePolicy::automaticCombineFrames &&
                 (o.stack.method == StackMethod::WinsorizedSigmaClip ||
                  (o.stack.method == StackMethod::SigmaClip && o.stack.sigma.medianMad)))
            plan.combine = Combine::ByGeometry;
    }
    return plan;
}

DeepSkyExecutionPlan DeepSkyExecutionPlan::forMaster(const DeepSkyWorkflowOptions& options) {
    DeepSkyExecutionPlan plan;
    plan.task = Task::FinishMaster;
    plan.requested = options.computeBackend;
    return plan;
}

std::optional<ComputeBackend> DeepSkyExecutionPlan::combineBackend(std::uint64_t pixels) const {
    if (combine == Combine::None || (combine == Combine::ByGeometry && !pixels)) return std::nullopt;
    return combine == Combine::Metal || (combine == Combine::ByGeometry && pixels >= runtime::ComputePolicy::automaticCombinePixels)
        ? ComputeBackend::Metal : ComputeBackend::CPU;
}

const char* DeepSkyExecutionPlan::cacheMessage() const {
    if (cache == Cache::IncompatibleRecipe)
        return "Analysis reuse is not supported for sensor-pattern, CFA drizzle, distortion or independent-noise modes; recomputing";
    if (cache == Cache::MetalRegistration)
        return "Analysis reuse is not supported for Metal full-image registration; recomputing";
    return "";
}

DeepSkyWorkflowOptions::DeepSkyWorkflowOptions() {
    stack.method = StackMethod::WinsorizedSigmaClip;
    stack.winsorizedSigma = {.sigmaLow = 3, .sigmaHigh = 3};
    stack.sigma = {.sigmaLow = 3, .sigmaHigh = 3, .medianMad = false, .iterations = 3};
    stack.alignSimilarity = true;
    stack.fitsDemosaic = FitsDemosaic::MalvarGuarded;
    stack.interpolation = RegistrationInterpolation::Bicubic;
    stack.normalizeBackground = true;
    stack.registration.minimumMatches = 30;
    stack.registration.similarityFallbackToTranslation = false;
    stack.collectRejectionMaps = true;
    quality.applySelection = true;
    polynomial.extraction.preserveBrightness = false;
    polynomial.extraction.clampOutput = false;
    grid.extraction.preserveBrightness = false;
    grid.extraction.clampOutput = false;
    grid.columns = 6; grid.rows = 8;
    grid.extrapolateEdges = true;
    multiscale.luminance = .6; multiscale.chroma = .8;
    develop.toneCurve = AstroToneCurve::Asinh;
    develop.shadowNeutralization = .8F;
    develop.starColorCleanup = .8F;
    develop.background = .018F; develop.brightness = 1; develop.saturation = .8F;
}
} // namespace photonstack
