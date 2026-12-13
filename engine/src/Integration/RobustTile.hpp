#pragma once
#include "photonstack/Stacker.hpp"
#include <algorithm>
#include <cmath>

namespace photonstack::integration {

inline bool hasAlpha(const ImageBuffer& image) {
    return image.channels >= 4;
}

inline float rowPixelCoverage(const float* samples, std::uint16_t channels, std::size_t offset) {
    const auto colorChannels = std::min<std::uint16_t>(3, channels);
    for (std::uint16_t channel = 0; channel < colorChannels; ++channel) {
        if (!std::isfinite(samples[offset + channel])) {
            return 0.0F;
        }
    }
    if (channels < 4) {
        return 1.0F;
    }
    const float alpha = samples[offset + 3];
    return std::isfinite(alpha) ? std::clamp(alpha, 0.0F, 1.0F) : 0.0F;
}

inline void setCoverageAlpha(ImageBuffer& output, std::size_t pixel, float coverage) {
    if (!hasAlpha(output)) {
        return;
    }
    output.pixels[pixel * output.channels + 3] = std::clamp(coverage, 0.0F, 1.0F);
}

void processRobustTile(const PixelStorage& tileData, std::size_t frameCount, std::size_t tilePixels,
                       std::uint16_t channels, std::size_t outputPixelOffset, const StackOptions& options,
                       const std::vector<std::size_t>& inputOrder, ImageBuffer& output,
                       StackResult* report, ImageBuffer* noise, StackResult* groups, ImageBuffer* acceptedWeights);

} // namespace photonstack::integration
