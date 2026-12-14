#pragma once

#include "photonstack/StageProfile.hpp"

#include "photonstack/ParallelRanges.hpp"

#include <algorithm>
#include <cstdint>
#include <deque>
#include <future>

namespace photonstack::detail {

inline constexpr std::size_t maximumAnalysisFrameWorkers = 32;

// In a drifting wide field the endpoint frames share less sky. Favor a
// sharp frame near the middle, but let a substantially better endpoint win.
// Keep measured scores above the coverage-only fallback (at most one).
inline double distortionReferenceScore(double score, std::size_t index, std::size_t count) {
    if (count < 3 || score <= 1) return score;
    const double offset = 2.0 * double(index) / double(count - 1) - 1.0;
    return 1.0 + (score - 1.0) * (1.0 - 0.25 * offset * offset);
}

inline std::size_t analysisFrameCapacity(std::uint64_t pixels, std::uint64_t referencePixels,
                                         std::size_t frames, std::uint32_t sampleSide,
                                         std::uint64_t memoryBudget, std::size_t cpuLimit,
                                         std::uint64_t pixelBytes = 64, std::uint64_t matchingBytes = 128ULL << 20) {
    constexpr std::uint64_t mib = 1024 * 1024;
    if (!pixels || pixels > (1ULL << 32) || referencePixels > (1ULL << 32) ||
        !frames || sampleSide > 512 || !pixelBytes) return 1;
    // Keep room for all retained temporal grids and the shared float RGBA reference.
    // Per worker allow decoded pixels, Bayer/stellar scratch and matching bins.
    const auto gridBytes = std::uint64_t(sampleSide) * sampleSide * 8;
    const auto referenceBytes = 64 * mib + referencePixels * 16;
    if (referenceBytes >= memoryBudget ||
        (gridBytes && frames > (memoryBudget - referenceBytes) / gridBytes)) return 1;
    const auto shared = referenceBytes + frames * gridBytes;
    // Projected star matching builds indexes on the reference canvas, even
    // when an individual light has different dimensions.
    const auto perFrame = matchingBytes + std::max(pixels, referencePixels) * pixelBytes;
    const auto byMemory = memoryBudget > shared ? (memoryBudget - shared) / perFrame : 0;
    return std::max<std::size_t>(1, std::min<std::size_t>({maximumAnalysisFrameWorkers, cpuLimit, byMemory}));
}

// Preparation and commit run on the caller in input order. Workers return compact
// results by value. The pending guard waits on unwind, before any
// captured image, calibration buffer or run-owned directory can be destroyed.
template <typename Prepare, typename Capacity, typename Work, typename Commit>
void orderedAnalysisFrames(std::size_t count, Prepare prepare, Capacity capacity, Work work, Commit commit) {
    using Result = std::invoke_result_t<Work, std::size_t>;
    struct Job { std::size_t index, limit; std::future<Result> result; };
    std::deque<Job> pending;
    struct WaitOnExit {
        std::deque<Job>& pending;
        ~WaitOnExit() { for (auto& job : pending) if (job.result.valid()) job.result.wait(); }
    } waitOnExit{pending};
    const auto finishFirst = [&] {
        auto job = std::move(pending.front());
        pending.pop_front();
        commit(job.index, job.result.get());
    };
    const auto drain = [&] { while (!pending.empty()) finishFirst(); };
    for (std::size_t i = 0; i < count; ++i) {
        if (pending.size() == maximumAnalysisFrameWorkers) finishFirst();
        std::size_t limit = 1;
        try {
            if (!prepare(i)) continue;
            limit = capacity(i);
        } catch (...) {
            // A prior input's error takes precedence over later validation.
            drain();
            throw;
        }
        while (!pending.empty() && (pending.size() >= limit ||
               std::any_of(pending.begin(), pending.end(), [&](const Job& old) { return pending.size() >= old.limit; })))
            finishFirst();
        if (limit == 1) {
            commit(i, work(i));
            continue;
        }
        auto task = std::make_shared<std::packaged_task<Result()>>([&, i, limit, ctx = currentStage] {
            const StageScope scope(ctx);
            const ScopedRangeWorkerLimit inner(std::max<std::size_t>(1, std::thread::hardware_concurrency() / limit));
            return work(i);
        });
        pending.push_back({i, limit, task->get_future()});
        try {
            if (!trySubmitWorker([task] { (*task)(); })) (*task)();
        } catch (...) {
            pending.pop_back();  // This job was never queued.
            throw;
        }
    }
    drain();
}

} // namespace photonstack::detail
