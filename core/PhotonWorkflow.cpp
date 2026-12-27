#include "PhotonWorkflow.h"
#include <iterator>
#include <string_view>

namespace {
struct Stage {
    const char* name;
    const char* inputs[2];
};

constexpr Stage stages[] = {
    {"sources", {}}, {"calibration", {"sources"}}, {"registration", {"calibration"}},
    {"analysis", {"registration"}}, {"selection", {"analysis"}},
    {"stack", {"registration", "selection"}}, {"crop", {"stack"}},
    {"channels", {"crop"}}, {"background", {"channels"}}, {"denoise", {"background"}},
    {"develop", {"denoise", "background"}}, {"output", {"develop", "denoise"}}
};
}

size_t ps_workflow_stage_count() { return std::size(stages); }

const char* ps_workflow_stage(size_t index) {
    return index < std::size(stages) ? stages[index].name : nullptr;
}

const char* ps_workflow_dependency(size_t stage, size_t input) {
    if (stage >= std::size(stages) || input >= std::size(stages[stage].inputs)) return nullptr;
    return stages[stage].inputs[input];
}

const char* ps_workflow_field_stage(const char* key, size_t length) {
    if (!key) return "sources";
    const std::string_view k(key, length);
    if (k == "selection.overrides") return "selection";
    if (k == "selection.measure-stars" || k == "selection.sample-side") return "registration";
    if (k == "develop.enabled" || k == "develop.align-channels") return "channels";
    if (k == "output.save-denoise-stages") return "output";
    if (k == "stack.method" || k == "stack.normalize-background" || k == "stack.median-mad"
        || k == "stack.sigma-low" || k == "stack.sigma-high" || k == "stack.iterations"
        || k == "stack.percentile-low" || k == "stack.percentile-high" || k == "stack.weights"
        || k == "stack.rejection-maps") return "stack";
    if (k.starts_with("registration.")) return "registration";
    if (k.starts_with("calibration.")) return "calibration";
    if (k.starts_with("selection.")) return "analysis";
    if (k.starts_with("crop.")) return "crop";
    if (k.starts_with("background.")) return "background";
    if (k.starts_with("denoise.")) return "denoise";
    if (k.starts_with("develop.")) return "develop";
    return "sources";
}

int ps_workflow_field_in_checkpoint(const char* key, size_t length) {
    const std::string_view stage = ps_workflow_field_stage(key, length);
    if (stage == "sources" || stage == "calibration" || stage == "registration") return true;
    if (stage != "analysis") return false;
    // Historically the graph places all other selection.* fields in analysis.
    // Only audited assessment controls can be ignored here. A future sampling
    // control must miss even before its graph classification is narrowed.
    const std::string_view k(key, length);
    return !(k == "selection.apply" || k == "selection.measure-trails" ||
             k == "selection.residual-sigma" || k == "selection.signal-tolerance" ||
             k == "selection.minimum-coverage" || k == "selection.minimum-peers" ||
             k == "selection.maximum-noise-ratio" || k == "selection.maximum-fwhm-ratio" ||
             k == "selection.maximum-eccentricity" || k == "selection.minimum-star-ratio" ||
             k == "selection.maximum-residual-fraction" || k == "selection.minimum-kept" ||
             k == "selection.minimum-kept-fraction");
}
