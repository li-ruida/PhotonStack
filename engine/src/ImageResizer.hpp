#pragma once

#include "photonstack/ImageResizer.hpp"

#include <cmath>
#include <cstdint>
#include <optional>
#include <vector>

namespace photonstack::detail {

// Validate output geometry before allocating either pixels or coordinates.
std::optional<ResizeResult> resizeStorageError(const ImageBuffer& output);

// Match the original Apple Silicon pixel center with one rounding, even
// where the compiler would otherwise split the product and subtraction.
inline float sourcePosition(std::uint32_t index, float scale) {
    return std::fma(static_cast<float>(index) + .5F, scale, -.5F);
}

// Computing each column once also bounds the cost of software fma on x64.
inline std::vector<float> sourceColumns(std::uint32_t source, std::uint32_t target) {
    std::vector<float> positions(target);
    const auto scale = static_cast<float>(source) / target;
    for (std::uint32_t i = 0; i < target; ++i) positions[i] = sourcePosition(i, scale);
    return positions;
}

inline double scaledHeight(std::uint32_t w, std::uint32_t h, std::uint32_t targetWidth) {
    return std::round(static_cast<double>(h) * targetWidth / w);
}
} // namespace photonstack::detail
