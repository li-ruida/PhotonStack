#pragma once

#include "photonstack/Registration.hpp"
#include <filesystem>
#include <optional>
#include <vector>

namespace photonstack {
struct DeepSkyWorkflowOptions;

// A decision about work, never proof that a cache entry or master is valid.
// Resolve once per job, before source hashing and cache lookup. Kernels may
// still fall back to CPU and report the actual backend through StageProfile.
struct DeepSkyExecutionPlan {
    enum class Task { Analyze, Stack, FinishMaster };
    enum class Cache { Eligible, IncompatibleRecipe, MetalRegistration, NotApplicable };
    enum class Combine { CPU, Metal, ByGeometry, None };

    Task task = Task::Stack;
    ComputeBackend requested = ComputeBackend::Automatic;
    // Automatic retains CPU registration with the existing automatic RAW and
    // cache identity. Only Metal opts into full-image accelerated registration.
    ComputeBackend backend = ComputeBackend::CPU;
    bool deviceUnavailable = false;
    bool alignFrames = false;
    bool registeredCache = false;
    bool streamSelected = false;
    Cache cache = Cache::NotApplicable;
    Combine combine = Combine::None;
    bool validateCandidate = false;

    bool analysisOnly() const { return task == Task::Analyze; }
    bool metalRegistration() const { return backend == ComputeBackend::Metal; }
    bool needsMetalDevice() const { return metalRegistration() || combine == Combine::ByGeometry; }
    bool cacheSupported() const { return cache == Cache::Eligible; }
    const char* cacheMessage() const;
    std::optional<ComputeBackend> combineBackend(std::uint64_t pixels) const;

    static bool metalCompiled();
    static DeepSkyExecutionPlan forLights(const std::vector<std::filesystem::path>& inputs,
                                          const DeepSkyWorkflowOptions& options);
    // Pure policy with an explicit capability snapshot for platform tests.
    static DeepSkyExecutionPlan forLights(const std::vector<std::filesystem::path>& inputs,
                                          const DeepSkyWorkflowOptions& options, bool metalAvailable);
    static DeepSkyExecutionPlan forMaster(const DeepSkyWorkflowOptions& options);
};
} // namespace photonstack
