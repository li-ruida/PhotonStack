#include "photonstack/DeepSkyWorkflow.hpp"
#include <iostream>
#include <stdexcept>

using namespace photonstack;
using Plan = DeepSkyExecutionPlan;
using Backend = ComputeBackend;

namespace {
void require(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

Plan plan(std::size_t count, const DeepSkyWorkflowOptions& o, bool metal = true) {
    return Plan::forLights(std::vector<std::filesystem::path>(count, "light.fits"), o, metal);
}

void thresholds() {
    DeepSkyWorkflowOptions o;
    o.analysisCache = "checkpoint";
    for (auto n : {63, 64, 240, 241}) {
        const bool promoted = n == 64 || n == 240;
        const auto automatic = plan(n, o);
        require(automatic.metalRegistration() == promoted, "registration boundary");
        require(automatic.validateCandidate != promoted, "Metal warp must invalidate sparse measurements");
        require(automatic.combineBackend(16384) == Backend::Metal, "combine promotion independent of warp");
        require(automatic.cache == (promoted ? Plan::Cache::MetalRegistration : Plan::Cache::Eligible), "reason");
        for (auto request : {Backend::Automatic, Backend::CPU, Backend::Metal}) {
            auto configured = o;
            configured.computeBackend = request;
            const auto cpu = plan(n, configured, false);
            require(cpu.backend == Backend::CPU && cpu.combineBackend(100000) == Backend::CPU, "CPU-only host");
            require(cpu.validateCandidate && cpu.deviceUnavailable == (request != Backend::CPU), "CPU cache admission");
            require(cpu.requested == request, "retain original request");
        }
    }
    require(plan(15, o).combineBackend(16384) == Backend::CPU && !plan(15, o).needsMetalDevice(), "small batch");
    const auto automatic = plan(16, o);
    require(!automatic.combineBackend(0) && automatic.needsMetalDevice(), "unknown geometry");
    require(automatic.combineBackend(16383) == Backend::CPU && automatic.combineBackend(16384) == Backend::Metal,
            "pixel threshold");
    o.stack.method = StackMethod::SigmaClip;
    o.stack.sigma.medianMad = false;
    require(plan(64, o).combineBackend(16384) == Backend::CPU, "sigma");
    o.stack.sigma.medianMad = true;
    require(plan(64, o).combineBackend(16384) == Backend::Metal && plan(64, o).validateCandidate, "MAD combine only");
}

void eligibility() {
    DeepSkyWorkflowOptions o;
    require(plan(64, o).registeredCache && !plan(64, o).streamSelected, "registered storage");
    require(plan(7, o).cacheSupported() && !plan(7, o).validateCandidate, "write without a candidate");
    o.analysisCache = "cache";
    std::vector<std::filesystem::path> mixed(64, "light.fits");
    mixed.back() = "light.dng";
    require(!Plan::forLights(mixed, o, true).metalRegistration(), "mixed codecs");
    auto change = [&](auto modify) {
        auto v = o;
        modify(v);
        require(!plan(64, v).metalRegistration(), "unvalidated auto family");
    };
    change([](auto& v) { v.biases.emplace_back("bias"); });
    change([](auto& v) { v.flats.emplace_back("flat"); });
    change([](auto& v) { v.darks.emplace_back("dark"); });
    change([](auto& v) { v.stack.alignSimilarity = false; });
    change([](auto& v) { v.stack.debayerFits = false; });
    change([](auto& v) { v.stack.frameWeights.assign(64, 1); });
    change([](auto& v) { v.stack.interpolation = RegistrationInterpolation::Bilinear; });
    change([](auto& v) { v.stack.fitsDemosaic = FitsDemosaic::Malvar; });
    for (int i = 0; i < 4; ++i) {
        auto v = o;
        v.sensorPattern = i == 0;
        v.cfaDrizzle = i == 1;
        v.stack.alignDistortion = i == 2;
        if (i == 3) v.noiseModel = DeepSkyNoiseModel::IndependentLuminance;
        const auto p = plan(7, v);
        require(p.cache == Plan::Cache::IncompatibleRecipe && !p.validateCandidate, "unsupported modes");
    }

    o.analysisOnly = true;
    const auto analysis = plan(64, o);
    require(analysis.analysisOnly() && analysis.validateCandidate && !analysis.combineBackend(20000) &&
            !analysis.needsMetalDevice(), "sparse analysis");
    o.computeBackend = Backend::Metal;
    require(!plan(7, o).cacheSupported(), "explicit Metal remains conservative");
    o.gpuAcceleration = false;
    require(plan(64, o).backend == Backend::CPU && plan(64, o).validateCandidate, "legacy GPU veto");
    const auto finish = Plan::forMaster(o);
    require(finish.task == Plan::Task::FinishMaster && !finish.cacheSupported() && !finish.validateCandidate &&
            !finish.alignFrames && !finish.combineBackend(20000), "master-only task");
}
} // namespace

int main() {
    thresholds();
    eligibility();
#if defined(PHOTONSTACK_CPU_ONLY) || !defined(__APPLE__)
    require(!Plan::metalCompiled(), "unexpected Metal support");
    DeepSkyWorkflowOptions o;
    o.analysisCache = "cache";
    const auto cpu = Plan::forLights(std::vector<std::filesystem::path>(64, "light.fits"), o);
    require(cpu.backend == Backend::CPU && cpu.deviceUnavailable && cpu.validateCandidate, "native CPU policy");
#endif
    std::cout << "Deep sky planning passed\n";
}
