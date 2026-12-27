#pragma once
#include "photonstack/Memory/ResourceBudget.hpp"
#include "photonstack/Runtime/ResourcePlan.hpp"
#include <cstdint>
#include <vector>

namespace photonstack::runtime {

// Account for calibration masters and per-frame scratch before retaining
// anything. A decoded frame becomes transient as soon as a worker takes it.
// Its released reservation is then available to any registered frame.
class FrameResources {
    using Lease = memory::ResourceBudget::Lease;
    struct Slot { Lease decodedLimit, decodedBytes, registeredBytes; };
    memory::ResourceBudget decoded_, retained_;
    std::vector<Slot> slots_;
    std::uint64_t transient_, retainedLimit_;
    bool register_;
    FrameResources(std::size_t count, AnalysisMemoryPlan plan, bool registered)
        : decoded_(plan.decoded), retained_(plan.retained + plan.transient), slots_(count),
          transient_(plan.transient), retainedLimit_(plan.retained), register_(registered) {}
public:
    FrameResources(std::size_t count, std::uint64_t available, bool decode, bool registered)
        : FrameResources(count, AnalysisMemoryPlan::make(available, decode, registered), registered) {}

    std::uint64_t transientBytes() const { return transient_; }
    std::uint64_t retainedLimit() const { return retainedLimit_; }
    std::uint64_t retainedBytes() const { return retained_.used(); }
    std::uint64_t peakBytes() const { return retained_.peak(); }
    bool cachesDecoded() const { return decoded_.capacity() > 0; }

    // Called only after the ordered measurement queue has drained. If the
    // system no longer has room for the planned scratch alone, shrink both
    // budgets. Drop the last decoded inputs first, keeping early reads hot.
    // Registered outputs already committed to storage remain valid.
    template<class Discard>
    void beginRegistration(std::uint64_t available, Discard discard) {
        if (available >= transient_) return;
        const auto plan = AnalysisMemoryPlan::make(available, cachesDecoded(), register_);
        retainedLimit_ = plan.retained;
        for (auto i = slots_.size(); i && retainedBytes() > retainedLimit_; --i) {
            if (!slots_[i - 1].decodedBytes) continue;
            discard(i - 1);
            releaseDecoded(i - 1);
        }
        transient_ = remainingBytes(available, std::max(retainedLimit_, retainedBytes()));
    }

    static std::uint64_t partialSpillLimit(std::uint64_t total) {
        return std::min<std::uint64_t>(total / 8 * 3, 5ULL << 30);
    }

    // Native measurement has drained. Trade some of its scratch for
    // registered frames only for spill-heavy runs with ample live memory.
    // Every reservation still passes retainedLimit_ and worker admission
    // uses the smaller transient budget before launching the first warp.
    void rebalanceForSpill(std::uint64_t available, std::uint64_t frameBytes, std::size_t count,
                           bool allowPartial = false, std::uint64_t ceiling = UINT64_MAX) {
        const auto total = std::min(available, retained_.capacity());
        if (!register_ || total < (8ULL << 30) || total < retained_.capacity()) return;
        const auto limit = allowPartial ? std::min(partialSpillLimit(total), ceiling)
            : std::min<std::uint64_t>(total / 16 * 7, 6ULL << 30);
        // Only trade concurrency for a chance to avoid spilling altogether.
        // A partial fit needs an independent check of worker admission.
        const auto estimate = frameBytes / 8 * 5;
        if (limit <= retainedLimit_ || !estimate || (!allowPartial && count > limit / estimate)) return;
        transient_ -= limit - retainedLimit_;
        retainedLimit_ = limit;
    }

    // Each input slot has a single owner at a time. Different slots may be
    // acquired and released on concurrent analysis and alignment workers.
    enum class Use { overlapping, measurementBeforeRegistration };

    // Sample once after the measurement queue drains. When decoded inputs
    // have borrowed the registration share, avoid starting a full set of
    // simultaneous warps against the enlarged cache. Use the same 64-byte
    // scratch estimate as admission, and leave at least half the worker
    // pool available for frame parallelism. Inner pixel loops share the rest.
    std::size_t registrationWorkers(std::size_t workers, std::uint64_t referencePixels) const {
        if (!referencePixels || retainedBytes() <= decoded_.capacity()) return workers;
        const auto fitting = retainedLimit_ / referencePixels / analysisScratchBytesPerPixel;
        return std::min<std::uint64_t>(workers, std::max<std::uint64_t>(workers / 2 + workers % 2, fitting));
    }

    // During measurement the queue commits in input order and no decoded
    // leases are returned. Drop excess planes before they enter that queue.
    bool canRetainDecoded(std::uint64_t bytes, Use use) const {
        return bytes && cachesDecoded() && bytes <= remainingBytes(retainedLimit_, retainedBytes()) &&
            (use == Use::measurementBeforeRegistration || bytes <= remainingBytes(decoded_.capacity(), decoded_.used()));
    }

    [[nodiscard]] bool retainDecoded(std::size_t index, std::uint64_t bytes, Use use = Use::overlapping) {
        auto& slot = slots_.at(index);
        if (slot.decodedBytes || !cachesDecoded()) return false;
        // With separate passes no registered output exists during measurement.
        // Each input releases its share before acquiring the aligned plane.
        if (use == Use::measurementBeforeRegistration) {
            slot.decodedBytes = retained_.tryReserve(bytes, retainedLimit_);
            return bool(slot.decodedBytes);
        }
        auto limit = decoded_.tryReserve(bytes);
        if (!limit) return false;
        auto total = retained_.tryReserve(bytes, retainedLimit_);
        if (!total) return false;
        slot.decodedLimit = std::move(limit);
        slot.decodedBytes = std::move(total);
        return true;
    }
    [[nodiscard]] bool retainRegistered(std::size_t index, std::uint64_t bytes, std::uint64_t limit = UINT64_MAX) {
        auto& slot = slots_.at(index);
        if (!register_ || slot.registeredBytes) return false;
        slot.registeredBytes = retained_.tryReserve(bytes, std::min(limit, retainedLimit_));
        return bool(slot.registeredBytes);
    }
    void releaseDecoded(std::size_t index) {
        auto& slot = slots_.at(index);
        slot.decodedLimit.reset();
        slot.decodedBytes.reset();
    }
    void releaseRegistered(std::size_t index) { slots_.at(index).registeredBytes.reset(); }
    // The region itself owns the lease. It can be released while later
    // regions of this frame are still waiting for the reducer.
    [[nodiscard]] Lease retainRegion(std::size_t bytes, std::uint64_t limit) {
        if (!register_) return {};
        return retained_.tryReserve(bytes, std::min(limit, retainedLimit_));
    }
};
} // namespace photonstack::runtime
