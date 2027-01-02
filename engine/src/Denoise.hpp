#pragma once

#include "photonstack/ParallelRanges.hpp"
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <span>
#include <vector>

namespace photonstack::detail::denoise {

// The high 12 bits group finite binary32 values into ordered intervals.
// Negative magnitudes run backwards. Restrict selection to one interval,
// then use the original samples, including every mantissa bit, for the rank.
inline double median(std::vector<float>& values) {
    const auto rank = values.size() / 2;
    const auto select = [&](std::size_t i, auto end) {
        auto middle = values.begin() + i;
        std::nth_element(values.begin(), middle, end);
        return *middle;
    };
    // Denoisers sample at most 399,999 values. For small samples and
    // concentrated distributions the extra partition costs more than it saves.
    if (values.size() < 32768) return select(rank, values.end());
    const auto bin = [](float v) {
        const auto prefix = std::bit_cast<std::uint32_t>(v) >> 20;
        return prefix ^ (prefix < 2048 ? 2048 : 4095);
    };
    std::array<unsigned, 4096> counts{};
    for (float v : values) {
        if (!std::isfinite(v)) return select(rank, values.end());
        ++counts[bin(v)];
    }
    auto remaining = rank;
    for (unsigned bucket = 0; bucket < counts.size(); ++bucket) {
        if (remaining < counts[bucket]) {
            // Keep the original tie handling for the intervals containing +/-0.
            if (bucket == 2047 || bucket == 2048 || counts[bucket] >= values.size() / 8) break;
            auto end = std::partition(values.begin(), values.end(), [&](float v) { return bin(v) == bucket; });
            return select(remaining, end);
        }
        remaining -= counts[bucket];
    }
    return select(rank, values.end());
}

inline double medianDeviation(std::vector<float>& samples, double center) {
    for (auto& v : samples) v = float(std::abs(v - center));
    return median(samples);
}

inline std::size_t reflect(std::ptrdiff_t x, std::ptrdiff_t size) {
    if (size == 1) return 0;
    const auto period = 2 * (size - 1);
    x %= period;
    if (x < 0) x += period;
    return x < size ? x : period - x;
}

// Both algorithms accumulate in double. Multiscale rounds each product
// to float first, whereas background smoothing uses double throughout.
template<class Product>
inline float spline(float a, float b, float c, float d, float e) {
    double sum = 0;
    sum += Product(1./16) * a;
    sum += Product(4./16) * b;
    sum += Product(6./16) * c;
    sum += Product(4./16) * d;
    sum += Product(1./16) * e;
    return float(sum);
}

// The horizontal pass must finish before the vertical pass. The input
// and output may be the same plane, but scratch must be separate.
template<class Product>
void smooth(std::span<const float> input, unsigned w, unsigned h, int step,
            std::span<float> scratch, std::span<float> output) {
    const int left = std::min(int(w), 2 * step);
    const int right = std::max(left, int(w) - 2 * step);
    parallelRows(w, h, [&](int y) noexcept {
        const auto offset = std::size_t(y) * w;
        const auto* row = input.data() + offset;
        auto* target = scratch.data() + offset;
        const auto border = [&](std::ptrdiff_t x) {
            target[x] = spline<Product>(row[reflect(x - 2 * step, w)], row[reflect(x - step, w)], row[x],
                                        row[reflect(x + step, w)], row[reflect(x + 2 * step, w)]);
        };
        for (int x = 0; x < left; ++x) border(x);
        for (int x = left; x < right; ++x)
            target[x] = spline<Product>(row[x - 2 * step], row[x - step], row[x], row[x + step], row[x + 2 * step]);
        for (int x = right; x < int(w); ++x) border(x);
    });
    parallelRows(w, h, [&](int y) noexcept {
        const float* rows[5];
        for (int k = 0; k < 5; ++k)
            rows[k] = scratch.data() + reflect(std::ptrdiff_t(y) + (k - 2) * step, h) * w;
        auto* target = output.data() + std::size_t(y) * w;
        for (unsigned x = 0; x < w; ++x)
            target[x] = spline<Product>(rows[0][x], rows[1][x], rows[2][x], rows[3][x], rows[4][x]);
    });
}

} // namespace photonstack::detail::denoise
