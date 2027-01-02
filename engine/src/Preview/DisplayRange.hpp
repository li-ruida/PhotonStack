#pragma once

#include <algorithm>
#include <cmath>
#include <limits>
#include <span>

#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#elif defined(__SSE2__) || defined(_M_X64)
#include <xmmintrin.h>
#endif

namespace photonstack::preview {

// One range for all color planes and a separate one for coverage. Preserve
// the first occurrence of an equal extremum, including the sign of zero.
struct DisplayRange {
    float minimum = std::numeric_limits<float>::max();
    float maximum = std::numeric_limits<float>::lowest();
    bool hasFiniteValue = false;

    void include(float value) {
        if (!std::isfinite(value)) return;
        minimum = std::min(minimum, value);
        maximum = std::max(maximum, value);
        hasFiniteValue = true;
    }

    void include(std::span<const float> samples) {
        // No threads or allocation per chunk. Any non-finite extremum
        // requires the original ordered finite-only fold.
        std::size_t i = 0;
        const auto infinity = std::numeric_limits<float>::infinity();
#if defined(__aarch64__) && defined(__ARM_NEON)
        auto low = vdupq_n_f32(infinity), high = vdupq_n_f32(-infinity);
        for (; i + 4 <= samples.size(); i += 4) {
            const auto v = vld1q_f32(samples.data() + i);
            low = vminq_f32(low, v);
            high = vmaxq_f32(high, v);
        }
        auto lo = vminvq_f32(low), hi = vmaxvq_f32(high);
#elif defined(__SSE2__) || defined(_M_X64)
        auto low = _mm_set1_ps(infinity), high = _mm_set1_ps(-infinity);
        for (; i + 4 <= samples.size(); i += 4) {
            const auto v = _mm_loadu_ps(samples.data() + i);
            // MINPS/MAXPS select the second operand if v is a NaN.
            low = _mm_min_ps(v, low);
            high = _mm_max_ps(v, high);
        }
        float minima[4], maxima[4];
        _mm_storeu_ps(minima, low);
        _mm_storeu_ps(maxima, high);
        auto lo = *std::min_element(minima, minima + 4);
        auto hi = *std::max_element(maxima, maxima + 4);
#else
        auto lo = infinity, hi = -infinity;
#endif
        if (!std::isfinite(lo) || !std::isfinite(hi)) {
            for (auto v : samples) include(v);
            return;
        }
        if (lo == 0 || hi == 0) {
            // Zero is the only finite float with two equal representations.
            const auto firstZero = *std::find(samples.begin(), samples.begin() + i, 0.F);
            if (lo == 0) lo = firstZero;
            if (hi == 0) hi = firstZero;
        }
        include(lo);
        include(hi);
        for (auto v : samples.subspan(i)) include(v);
    }

    float normalize(float value) const {
        if (!std::isfinite(value) || !hasFiniteValue) return 0.F;
        if (minimum >= 0.F && maximum <= 1.F) return std::clamp(value, 0.F, 1.F);
        const float span = maximum - minimum;
        if (!(span > 0.F) || !std::isfinite(span)) return std::clamp(value, 0.F, 1.F);
        return std::clamp((value - minimum) / span, 0.F, 1.F);
    }
};
} // namespace photonstack::preview
