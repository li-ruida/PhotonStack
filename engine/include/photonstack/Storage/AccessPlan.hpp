#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>

namespace photonstack::storage {

// Local preserves the existing SSD path. Source and work directories may
// reside on different volumes, so their policies are selected independently.
enum class Medium { Local, Network, Rotating };

struct AccessPlan {
    const char* name;
    std::size_t sourceWorkers, tileReaders, readAhead;

    static constexpr AccessPlan forMedium(Medium medium) {
        switch (medium) {
        case Medium::Rotating: return {"hdd", 2, 1, 4U << 20};
        case Medium::Network: return {"network", 4, 4, 2U << 20};
        default: return {"local", 32, 8, 0};
        }
    }

    // A local forward scan starts with at least one complete lossless
    // block. Returning registered prefixes funds the larger later reads.
    static constexpr std::size_t initialRegionWindow(std::size_t blockBytes) {
        return std::max<std::size_t>(512U << 10, blockBytes);
    }

    // Estimate only the small part of the old 2 MiB local windows which
    // can be deferred. Frame admission and the live budget remain binding.
    constexpr std::uint64_t registrationCredit(std::uint64_t frameBytes, std::size_t count,
                                                std::uint64_t limit, std::size_t blockBytes) const {
        const auto initial = initialRegionWindow(blockBytes);
        const auto estimate = frameBytes / 8 * 3;
        if (readAhead || !estimate || count <= limit / estimate) return 0;
        const auto files = count - limit / estimate;
        const auto old = std::min<std::uint64_t>(2U << 20, (256U << 20) / files);
        if (initial >= old || old / 2 < blockBytes) return 0;
        return std::min<std::uint64_t>({files * (old - initial), frameBytes / 4, 64U << 20});
    }

    // Count only additional windows for encoded disk data. The decoded
    // windows have already been charged. Never reserve a partial block.
    std::size_t encodedWindow(std::size_t files, std::size_t free, std::size_t blockBytes) const {
        if (!files || !readAhead || !blockBytes) return 0;
        const auto bytes = std::min(readAhead, std::min<std::size_t>(free, 256U << 20) / files);
        return bytes / 2 >= blockBytes ? bytes : 0;
    }
};

} // namespace photonstack::storage
