#pragma once

#include "photonstack/ParallelRanges.hpp"
#include <algorithm>
#include <cstdint>
#include <limits>
#include <vector>

namespace photonstack::detail::denoise {

inline constexpr unsigned maxScales = 6;
constexpr unsigned maxWindow = (2U << maxScales) + 1;
static_assert(maxWindow <= std::numeric_limits<std::uint8_t>::max());
static_assert(maxWindow * maxWindow <= std::numeric_limits<std::uint16_t>::max());

// At most 6 levels with radius 2..64. Each horizontal window contains
// at most 129 hits, and each 2-D window at most 16,641. Count in integers
// so the order of the two passes cannot change the support weights.
template<class Consume>
void structureSupport(const std::vector<float>& current, const std::vector<float>& next,
                      unsigned w, unsigned h, double threshold, unsigned radius,
                      std::vector<std::uint8_t>& rows, Consume consume) {
    rows.resize(current.size());
    parallelRanges(h, std::max(1u, 32768 / w), [&](std::size_t first, std::size_t last) {
        std::vector<unsigned> prefix(std::size_t(w) + 1);
        for (auto y = first; y < last; ++y) {
            const auto offset = y * w;
            for (unsigned x = 0; x < w; ++x) {
                const float value = current[offset + x] - next[offset + x];
                prefix[x + 1] = prefix[x] + (std::abs(value) > threshold);
            }
            for (unsigned x = 0; x < w; ++x) {
                const auto left = x > radius ? x - radius : 0;
                const auto right = std::min<std::size_t>(w, std::size_t(x) + radius + 1);
                rows[offset + x] = std::uint8_t(prefix[right] - prefix[left]);
            }
        }
    });
    // Start a fresh sliding window at each strip so the output goes to
    // consecutive pixels. Seed it with the same clipped rows as a full pass.
    const auto strip = std::max(4 * radius, 65536u / w);
    parallelRanges(h, strip, [&](std::size_t first, std::size_t last) {
        std::vector<std::uint16_t> counts(w);
        auto top = first > radius ? first - radius : 0;
        auto bottom = top;
        for (auto y = first; y < last; ++y) {
            if (y > top + radius) {
                for (unsigned x = 0; x < w; ++x) counts[x] -= rows[top * w + x];
                ++top;
            }
            while (bottom < std::min<std::size_t>(h, y + radius + 1)) {
                for (unsigned x = 0; x < w; ++x) counts[x] += rows[bottom * w + x];
                ++bottom;
            }
            for (unsigned x = 0; x < w; ++x) {
                const auto left = x > radius ? x - radius : 0;
                const auto right = std::min<std::size_t>(w, std::size_t(x) + radius + 1);
                consume(y * w + x, counts[x], (right - left) * (bottom - top));
            }
        }
    });
}

} // namespace photonstack::detail::denoise
