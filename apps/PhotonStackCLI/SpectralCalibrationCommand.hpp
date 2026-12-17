#pragma once
#include "photonstack/ImageBuffer.hpp"
#include <filesystem>
#include <string>
#include <vector>
int runSpectralCalibration(const std::vector<std::string>& args);

namespace photonstack::cli {
struct SpectralReviewInput {
    ImageBuffer image;
    std::string calibrationJSON;
};
bool isSavedSpectralProduct(const std::filesystem::path& input);
SpectralReviewInput readSpectralReviewInput(const std::filesystem::path& input);
} // namespace photonstack::cli
