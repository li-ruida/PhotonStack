#include "photonstack/ProcessingTask.h"
#include "photonstack/WorkingMemory.hpp"
#include <algorithm>
#include <string_view>

namespace {
using Name = std::string_view;
PhotonStackWorkClass workClass(Name name, PhotonStackTaskOptions options) {
    if (name == "review-preview" || name == "spcc-preview") return PHOTONSTACK_REVIEW;
    if (name == "deep-sky") return options.outputDirectory ? PHOTONSTACK_SEQUENCE : PHOTONSTACK_INTERACTIVE;
    if (name == "artifacts" && options.cleanSequence) return PHOTONSTACK_SEQUENCE;
    constexpr Name interactive[] = {"preview", "inspect", "ser-inspect", "histogram", "version", "--version", "capabilities"};
    for (auto command : interactive)
        if (command == name) return PHOTONSTACK_INTERACTIVE;
    constexpr Name sequences[] = {"stack", "drizzle", "register-batch", "mosaic", "master", "calibration-run",
        "calibration-resume", "sensor-master-build", "sensor-master-replay", "time-series",
        "frequency-stack", "run", "ser-extract", "narrowband-stack"};
    for (auto command : sequences)
        if (command == name) return PHOTONSTACK_SEQUENCE;
    return PHOTONSTACK_IMAGE;
}

PhotonStackOutputPolicy outputPolicy(Name name, PhotonStackTaskOptions options) {
    // Staging these directories elsewhere breaks path receipts and resumable journals.
    if (name == "deep-sky" || name == "calibration-run") return PHOTONSTACK_WORKFLOW_OWNED;
    if ((name == "convert" && options.fitsOriginal) || (name == "develop" && options.statisticsReference))
        return PHOTONSTACK_CREATE_ONLY;
    constexpr Name exclusive[] = {"spcc", "star-layers", "background-review", "frequency-stack", "suppress-grid",
        "review-preview", "denoise-nonlocal", "calibration-declare", "sensor-quality",
        "ser-extract", "plugin-run", "time-series"};
    for (auto command : exclusive)
        if (command == name) return PHOTONSTACK_CREATE_ONLY;
    constexpr Name families[] = {"spcc-", "sky-annotat", "plate-solve", "ghs-", "psf-", "channel-",
        "narrowband-", "sensor-master-", "xisf-"};
    for (auto prefix : families)
        if (name.starts_with(prefix)) return PHOTONSTACK_CREATE_ONLY;
    return PHOTONSTACK_STAGED;
}
} // namespace

uint64_t photonstack_optional_memory_bytes_v1(void) {
    return photonstack::detail::optionalMemoryBudget();
}

PhotonStackImageAdmission photonstack_image_admission_v1(uint64_t budget, uint64_t reserved,
                                                         uint32_t capacity, uint32_t active) {
    // One job can always make progress, including when the OS cannot
    // estimate free memory. Require 1 GiB per concurrent image worker.
    constexpr uint64_t perWorker = 1ULL << 30;
    const auto slots = std::min<uint64_t>(capacity, std::max<uint64_t>(1, budget / perWorker));
    const auto free = budget - std::min(budget, reserved);
    if (active >= slots || (active && free < perWorker)) return {};
    const auto remaining = std::min(slots - active, std::max<uint64_t>(1, free / perWorker));
    return {free / remaining, 1};
}

PhotonStackProcessingTask photonstack_describe_task_v1(const char* command, PhotonStackTaskOptions options) {
    const Name name = command ? command : "";
    return {workClass(name, options), outputPolicy(name, options),
            name == "deep-sky" && options.recipe && options.outputDirectory};
}
