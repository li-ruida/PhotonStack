#pragma once

#include <algorithm>
#include <cmath>

namespace photonstack::detail::transfer {
inline float finiteUnitValue(float value) {
    return std::isfinite(value) ? std::clamp(value, 0.0F, 1.0F) : 0.0F;
}

inline float srgbToLinear(float value) {
    const float clamped = finiteUnitValue(value);
    if (clamped <= 0.04045F) {
        return clamped / 12.92F;
    }
    return std::pow((clamped + 0.055F) / 1.055F, 2.4F);
}

inline float linearToSRGB(float value) {
    const float clamped = finiteUnitValue(value);
    if (clamped <= 0.0031308F) {
        return clamped * 12.92F;
    }
    return std::fma(1.055F, std::pow(clamped, 1.0F / 2.4F), -0.055F);
}
} // namespace photonstack::detail::transfer
