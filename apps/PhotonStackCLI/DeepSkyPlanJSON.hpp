#pragma once

#include "photonstack/DeepSkyExecutionPlan.hpp"
#include <ostream>

namespace photonstack::cli {
// Both header-only preflight and the completed run use the same vocabulary.
// The preferred backend is not a claim that a kernel actually ran on it.
inline void writeExecutionPlan(std::ostream& out, const DeepSkyExecutionPlan& plan, std::uint64_t pixels) {
    using Task = DeepSkyExecutionPlan::Task;
    using Cache = DeepSkyExecutionPlan::Cache;
    const auto combine = plan.combineBackend(pixels);
    out << "{\"task\":\"" << (plan.analysisOnly() ? "analyze" : plan.task == Task::FinishMaster ? "finish-master" : "stack")
        << "\",\"requestedBackend\":\"" << (plan.requested == ComputeBackend::CPU ? "cpu" :
                                            plan.requested == ComputeBackend::Metal ? "metal" : "auto")
        << "\",\"deviceUnavailable\":" << (plan.deviceUnavailable ? "true" : "false")
        << ",\"registrationBackend\":" << (!plan.alignFrames ? "null" : plan.metalRegistration() ? "\"metal\"" : "\"cpu\"")
        << ",\"combinePreference\":" << (!combine ? "null" : *combine == ComputeBackend::Metal ? "\"metal\"" : "\"cpu\"")
        << ",\"analysisCache\":\"";
    switch (plan.cache) {
    case Cache::Eligible: out << "eligible"; break;
    case Cache::IncompatibleRecipe: out << "incompatible-recipe"; break;
    case Cache::MetalRegistration: out << "metal-registration"; break;
    case Cache::NotApplicable: out << "not-applicable"; break;
    }
    out << "\",\"validateCandidate\":" << (plan.validateCandidate ? "true" : "false") << '}';
}
} // namespace photonstack::cli
