#pragma once

#include "photonstack/StageProfile.hpp"

#include "photonstack/ParallelRanges.hpp"
#include "photonstack/Runtime/ResourcePlan.hpp"

#include <algorithm>
#include <cstdint>
#include <deque>
#include <future>
#include <mutex>
#include <semaphore>

namespace photonstack::detail {

using runtime::analysisFrameCapacity;
using runtime::maximumAnalysisFrameWorkers;

// When a third band reader is admitted, at most two of the three tasks
// may decode or resample a full plane. Acquire only AFTER releasing all
// strip buffers. The ordered caller never waits while holding a slot.
class DenseRegistrationSlots {
    std::counting_semaphore<2> slots{2};
public:
    void lock() { slots.acquire(); }
    void unlock() noexcept { slots.release(); }
};

// In a drifting wide field the endpoint frames share less sky. Favor a
// sharp frame near the middle, but let a substantially better endpoint win.
// Keep measured scores above the coverage-only fallback (at most one).
inline double distortionReferenceScore(double score, std::size_t index, std::size_t count) {
    if (count < 3 || score <= 1) return score;
    const double offset = 2.0 * double(index) / double(count - 1) - 1.0;
    return 1.0 + (score - 1.0) * (1.0 - 0.25 * offset * offset);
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
            limit = std::clamp<std::size_t>(capacity(i), 1, rangeWorkerLimit);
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
        auto task = std::make_shared<std::packaged_task<Result()>>([&, i, innerLimit = rangeWorkerLimit / limit, ctx = currentStage] {
            const StageScope scope(ctx);
            const ScopedRangeWorkerLimit inner(innerLimit);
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
