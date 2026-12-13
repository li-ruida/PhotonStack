#pragma once
#include "photonstack/Core/TileLayout.hpp"
#include "photonstack/ParallelRanges.hpp"
#include <atomic>

namespace photonstack::runtime {

// Per-lane scratch lasts for this pass only. The scheduler never holds
// allocations on idle pool threads. Each output is owned by one worker.
template<class Scratch, class Filter>
void runWindows(const image::TileLayout& layout, std::size_t bytesPerLane, std::size_t budget, Filter filter) {
    const auto capacity = std::max<std::size_t>(1, budget / std::max<std::size_t>(1, bytesPerLane));
    const auto lanes = std::min<std::size_t>({capacity, detail::rangeWorkerLimit, layout.count()});
    std::atomic<std::size_t> cursor{0};
    detail::runWorkers(lanes, [&](std::size_t) {
        const detail::ScopedRangeWorkerLimit nested(detail::rangeWorkerLimit / lanes);
        Scratch scratch;
        while (true) {
            const auto index = cursor.fetch_add(1, std::memory_order_relaxed);
            if (index >= layout.count()) return;
            filter(layout[index], scratch);
        }
    });
}
} // namespace photonstack::runtime
