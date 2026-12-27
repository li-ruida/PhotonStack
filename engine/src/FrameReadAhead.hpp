#pragma once

#include "photonstack/FitsCodec.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/WorkingMemory.hpp"
#include <future>

namespace photonstack::detail {

// Decode at most one future frame while the caller registers/combines the
// current one. User readers and destructive input-consumed callbacks stay serial.
class FrameReadAhead {
    std::future<ImageReadResult> pending;
    std::filesystem::path scheduled;
    std::uint32_t width, height;
    bool allowed;
  public:
    FrameReadAhead(std::uint32_t w, std::uint32_t h, bool enabled, std::uint64_t retainedBytes = 0)
        : width(w), height(h), allowed(false) {
        const auto pixels = std::uint64_t(w) * h;
        if (!enabled || rangeWorkerLimit == 1 || !pixels || pixels > (1ULL << 32)) return;
        const auto budget = optionalMemoryBudget();
        // Two full decode/registration workspaces plus catalog and caller storage.
        allowed = budget > retainedBytes && budget - retainedBytes >= (256ULL << 20) + pixels * 192;
    }
    ~FrameReadAhead() { if (pending.valid()) pending.wait(); }

    template <typename Reader>
    ImageReadResult read(const std::filesystem::path& path, const Reader& reader) {
        if (pending.valid()) {
            if (scheduled == path) return pending.get();
            // An out-of-order request must never receive a neighbor's pixels.
            pending.wait();
            pending = {};
        }
        return reader(path);
    }

    template <typename Reader>
    void schedule(const std::filesystem::path& path, Reader reader) {
        if (!allowed || !isFitsPath(path)) return;
        const auto size = FitsCodec().inspect(path);
        if (!size.ok || size.metadata.width != width || size.metadata.height != height) return;
        const auto workers = std::min<std::size_t>(4, rangeWorkerLimit / 2);
        auto task = std::make_shared<std::packaged_task<ImageReadResult()>>([reader, path, workers, stage = currentStage] {
            StageScope scope(stage);
            ScopedRangeWorkerLimit limit(workers);
            return reader(path);
        });
        auto future = task->get_future();
        scheduled = path;
        if (trySubmitWorker([task] { (*task)(); })) pending = std::move(future);
    }
};
} // namespace photonstack::detail
