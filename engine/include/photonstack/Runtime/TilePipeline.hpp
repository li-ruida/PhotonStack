#pragma once
#include "photonstack/Core/TileLayout.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/PixelStorage.hpp"
#include <algorithm>
#include <array>
#include <cstddef>
#include <new>
#include <utility>

namespace photonstack::runtime {

struct TilePlan {
    image::StripLayout strips;
    std::size_t readers = 1;
    bool prefetch = false;

    static TilePlan make(std::size_t width, std::size_t height, std::size_t channels, std::size_t frames,
                         std::size_t budget, std::size_t requestedWorkers, bool deviceReduction) {
        const auto workers = std::min(detail::rangeWorkerLimit,
            requestedWorkers ? requestedWorkers : detail::hardwareWorkerLimit());
        TilePlan plan{image::StripLayout::fit(width, height, channels, frames, budget)};
        if (!plan.strips.pixels) return plan;
        const auto half = image::StripLayout::fit(width, height, channels, frames, budget / 2);
        // Do not double dispatch overhead for tiny reductions, or shrink a
        // one-tile job. Both simultaneous framesets share the original cap.
        if (deviceReduction && workers > 1 && plan.strips.count() > 1 && half.pixels >= 8192) {
            plan.strips = half;
            plan.prefetch = true;
        }
        if (frames >= 16 && plan.strips.pixels * channels * sizeof(float) >= 16384)
            plan.readers = std::min<std::size_t>(8, workers - std::size_t(plan.prefetch));
        return plan;
    }
};

// The caller always owns reduction and UI/progress publication. Workers
// only prepare future strips and have joined before a callback can unwind.
// A failed speculative read never publishes a partial strip.
template<class Load, class Reduce, class Publish>
bool runTiles(const TilePlan& plan, Load load, Reduce reduce, Publish publish) {
    auto count = plan.strips.count();
    if (!count) return false;
    std::array<PixelStorage, 2> slots;
    if (!load(plan.strips[0], slots[0])) return false;
    bool prefetch = plan.prefetch;
    if (prefetch) {
        try { slots[1].reserve(slots[0].size()); }
        catch (const std::bad_alloc&) { prefetch = false; }
    }
    for (std::size_t i = 0; i < count; ++i) {
        const auto strip = plan.strips[i];
        bool success = true;
        if (prefetch && i + 1 < count) {
            detail::runWorkers(2, [&](std::size_t lane) {
                if (lane == 0) reduce(strip, std::as_const(slots[0]));
                else success = load(plan.strips[i + 1], slots[1]);
            });
        } else {
            reduce(strip, std::as_const(slots[0]));
        }
        publish(strip);
        if (!success) return false;
        if (i + 1 < count) {
            if (prefetch) slots[0].swap(slots[1]);
            else if (!load(plan.strips[i + 1], slots[0])) return false;
        }
    }
    return true;
}
} // namespace photonstack::runtime
