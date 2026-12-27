#pragma once
#include "photonstack/DeepSkyWorkflow.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/StageProfile.hpp"
#include <stdexcept>
#include <utility>

namespace photonstack::detail::workflow {
struct WorkflowFailure : std::runtime_error {
    std::string code;
    WorkflowFailure(std::string code, std::string message) : std::runtime_error(message), code(std::move(code)) {}
};
inline void ensure(bool ok, const std::string& code, const std::string& message) {
    if (!ok) throw WorkflowFailure(code, message);
}

inline void write(const ImageBuffer& image, const std::filesystem::path& output) {
    const detail::StageScope timer(detail::Stage::Write);
    ImageWriteOptions options;
    options.bitDepth = ImageWriteBitDepth::Sixteen;
    const auto r = ImageCodec().write(image, output, options);
    ensure(r.ok, r.errorCode, r.message);
}

void finishImage(ImageBuffer stacked, const std::filesystem::path& directory, const DeepSkyWorkflowOptions& o,
                 DeepSkyWorkflowResult& result, const std::function<void(const std::string&, double)>& emit,
                 ImageBuffer noise);
} // namespace photonstack::detail::workflow
