#pragma once
#include "photonstack/DeepSkyWorkflow.hpp"

namespace photonstack::detail {
// A disposable measurement checkpoint. No selected flags are persisted: assessment
// is always rerun against the current selection policy and original input order.
struct DeepSkyAnalysisData {
    std::vector<DeepSkyFrameReport> frames;
    std::vector<SequenceFrameSample> samples;
    std::size_t reference = 0;
};
std::string analysisFingerprint(const DeepSkyWorkflowOptions&, const DeepSkyExecutionPlan&, const RawDecodeOptions& effectiveRaw,
    const std::vector<DeepSkyFrameReport>& lights, const std::vector<DeepSkyFrameReport>& calibration);
DeepSkyAnalysisData readAnalysisCache(const std::filesystem::path&, const std::string& fingerprint,
    std::size_t frameCount);
void writeAnalysisCache(const std::filesystem::path&, const std::string& fingerprint,
    const std::vector<DeepSkyFrameReport>&, const std::vector<SequenceFrameSample>&, std::size_t reference);
} // namespace photonstack::detail
