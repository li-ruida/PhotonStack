#include "PhotonWorkflow.h"
#include <set>
#include <string_view>

int main() {
    using namespace std::literals;
    std::set<std::string_view> stages;
    for (size_t i = 0; i < ps_workflow_stage_count(); ++i) {
        auto stage = ps_workflow_stage(i);
        if (!stage || stages.contains(stage)) return 1;
        for (size_t j = 0; auto input = ps_workflow_dependency(i, j); ++j)
            if (!stages.contains(input)) return 2;
        stages.insert(stage);
    }
    if (stages.size() != 12 || ps_workflow_stage(12) || ps_workflow_dependency(12, 0)) return 3;
    constexpr std::pair<std::string_view, std::string_view> fields[] = {
        std::pair{"selection.measure-stars"sv, "registration"sv}, {"selection.overrides", "selection"},
        {"selection.minimum-kept","analysis"}, {"stack.method","stack"}, {"stack.unknown","sources"},
        {"output.save-denoise-stages","output"}, {"develop.enabled","channels"}, {"develop.sky","develop"},
        {"stack.method\0invalid"sv, "sources"}, {"unknown","sources"}
    };
    for (const auto& [key, expected] : fields)
        if (ps_workflow_field_stage(key.data(), key.size()) != expected) return 4;
    for (auto key : {"decode.debayer"sv, "raw.exposure"sv, "calibration.biases"sv, "registration.reference"sv,
                     "selection.measure-stars"sv, "selection.sample-side"sv, "selection.future"sv,
                     "future"sv, "stack.future"sv, "selection.apply\0extra"sv})
        if (!ps_workflow_field_in_checkpoint(key.data(), key.size())) return 5;
    for (auto key : {"selection.apply"sv, "selection.overrides"sv, "selection.measure-trails"sv,
                     "selection.minimum-peers"sv, "selection.minimum-kept"sv, "selection.minimum-kept-fraction"sv,
                     "stack.method"sv, "crop.coverage"sv,
                     "background.model"sv, "denoise.h"sv, "develop.enabled"sv, "output.save-denoise-stages"sv})
        if (ps_workflow_field_in_checkpoint(key.data(), key.size())) return 6;
    return 0;
}
