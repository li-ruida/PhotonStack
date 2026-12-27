#pragma once

#include "photonstack/ParallelRanges.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <span>
#include <utility>
#include <vector>

namespace photonstack::detail {

// Nonempty, NaN-free samples. A histogram only narrows the search. Select
// original samples, including both middle ranks of even populations. The
// caller may reuse all samples after selection, in unspecified order.
template<class T>
class ExactSampleRanks {
    static constexpr std::size_t bins = 4096;
    static constexpr std::size_t block = 262144;
    std::span<T> values;
    const std::size_t blocks;
    double low, high, scale = 0;
    std::vector<std::size_t> counts;

    std::size_t bin(double value) const {
        return std::min(bins - 1, static_cast<std::size_t>((value - low) * scale));
    }

  public:
    static constexpr std::size_t histogramThreshold = 2 * block;

    explicit ExactSampleRanks(std::span<T> samples)
        : values(samples), blocks(1 + (samples.size() - 1) / block), low(samples.front()), high(low) {
        std::vector<std::pair<T, T>> ranges(blocks);
        parallelRanges(blocks, 1, [&](std::size_t first, std::size_t last) {
            for (auto i = first; i < last; ++i) {
                auto begin = values.begin() + i * block;
                auto end = values.begin() + std::min(values.size(), (i + 1) * block);
                // Only values are needed. Independent reductions avoid the
                // data-dependent pair ordering of minmax_element. Preserve
                // its first minimum and last maximum, including signed zero.
                T minimum = *begin, maximum = *begin;
                for (auto it = begin + 1; it != end; ++it) {
                    minimum = std::min(minimum, *it);
                    maximum = std::max(*it, maximum);
                }
                ranges[i] = {minimum, maximum};
            }
        });
        for (const auto& [minimum, maximum] : ranges) {
            low = std::min(low, double(minimum));
            high = std::max(high, double(maximum));
        }
        // Signed scientific samples can produce infinite float deviations.
        // Leave those, and small populations, on comparison selection.
        if (values.size() < histogramThreshold || high == low || !std::isfinite(high - low)) return;
        scale = bins / (high - low);
        if (!std::isfinite(scale)) return;
        std::vector<std::array<std::size_t, bins>> local(blocks);
        counts.resize(bins);
        parallelRanges(local.size(), 1, [&](std::size_t first, std::size_t last) {
            for (auto i = first; i < last; ++i) {
                const auto end = std::min(values.size(), (i + 1) * block);
                for (auto j = i * block; j < end; ++j) ++local[i][bin(values[j])];
            }
        });
        for (const auto& histogram : local)
            for (std::size_t i = 0; i < bins; ++i) counts[i] += histogram[i];
    }

    double minimum() const { return low; }
    double maximum() const { return high; }
    double median() { return select(values.size() / 2, values.size() % 2 == 0); }

    double select(std::size_t rank, bool averagePrevious = false) {
        if (high == low) return low;
        auto begin = values.begin(), end = values.end();
        if (!counts.empty()) {
            std::size_t target = 0, below = 0;
            while (below + counts[target] <= rank) below += counts[target++];
            // Keep the full range when a tie dominates, or when the two
            // middle ranks straddle a bin boundary.
            if (counts[target] < values.size() / 4 && (!averagePrevious || rank > below)) {
                std::vector<std::size_t> lengths(blocks);
                parallelRanges(lengths.size(), 1, [&](std::size_t first, std::size_t last) {
                    for (auto i = first; i < last; ++i) {
                        auto start = begin + i * block;
                        auto stop = begin + std::min(values.size(), (i + 1) * block);
                        lengths[i] = std::partition(start, stop, [&](double v) { return bin(v) == target; }) - start;
                    }
                });
                // Gather the matching prefixes without losing any samples:
                // subsequent ranks and MAD reuse the same buffer.
                end = begin;
                for (std::size_t i = 0; i < lengths.size(); ++i) {
                    auto start = begin + i * block;
                    const auto n = std::min(lengths[i], static_cast<std::size_t>(start - end));
                    std::swap_ranges(end, end + n, start + lengths[i] - n);
                    end += lengths[i];
                }
                rank -= below;
            }
        }
        auto selected = begin + rank;
        std::nth_element(begin, selected, end);
        return averagePrevious ? (double(*std::max_element(begin, selected)) + *selected) * 0.5 : *selected;
    }
};

} // namespace photonstack::detail
