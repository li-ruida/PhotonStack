#pragma once
#include "photonstack/Memory/ResourceBudget.hpp"
#include <algorithm>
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
    std::uint64_t transient_;
    bool register_;
    static std::uint64_t allowance(std::uint64_t available) {
        return std::min<std::uint64_t>(available / 8, 2ULL << 30);
    }
public:
    FrameResources(std::size_t count, std::uint64_t available, bool decode, bool registered)
        : decoded_(decode ? allowance(available) : 0),
          retained_(decoded_.capacity() + (registered ? allowance(available) : 0)),
          slots_(count), transient_(available - retained_.capacity()), register_(registered) {}

    std::uint64_t transientBytes() const { return transient_; }
    std::uint64_t retainedBytes() const { return retained_.used(); }
    std::uint64_t peakBytes() const { return retained_.peak(); }
    bool cachesDecoded() const { return decoded_.capacity() > 0; }

    // Each input slot has a single owner at a time. Different slots may be
    // acquired and released on concurrent analysis and alignment workers.
    [[nodiscard]] bool retainDecoded(std::size_t index, std::uint64_t bytes) {
        auto& slot = slots_.at(index);
        if (slot.decodedBytes) return false;
        auto limit = decoded_.tryReserve(bytes);
        if (!limit) return false;
        auto total = retained_.tryReserve(bytes);
        if (!total) return false;
        slot.decodedLimit = std::move(limit);
        slot.decodedBytes = std::move(total);
        return true;
    }
    [[nodiscard]] bool retainRegistered(std::size_t index, std::uint64_t bytes) {
        auto& slot = slots_.at(index);
        if (!register_ || slot.registeredBytes) return false;
        slot.registeredBytes = retained_.tryReserve(bytes);
        return bool(slot.registeredBytes);
    }
    void releaseDecoded(std::size_t index) {
        auto& slot = slots_.at(index);
        slot.decodedLimit.reset();
        slot.decodedBytes.reset();
    }
    void releaseRegistered(std::size_t index) { slots_.at(index).registeredBytes.reset(); }
};
} // namespace photonstack::runtime
