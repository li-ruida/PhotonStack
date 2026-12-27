#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>

namespace photonstack::runtime {

// Dispatch policy has no dependency on a graphics SDK. Scientific eligibility
// (masks, transform validity, calibration and precision) stays with the caller.
struct ComputePolicy {
    static constexpr bool image(std::uint64_t pixels, std::uint64_t minimum = 65536) {
        return pixels >= minimum && pixels <= UINT32_MAX;
    }
    static constexpr bool rgba(std::uint64_t pixels, unsigned channels) {
        return channels == 4 && image(pixels);
    }
    static constexpr bool automaticRegistration(std::size_t frames) {
        return frames >= 64 && frames <= 240;
    }
    static constexpr std::size_t automaticCombineFrames = 16;
    static constexpr std::uint64_t automaticCombinePixels = 16384;
    static constexpr bool reduction(std::size_t frames, unsigned channels, bool diagnostics) {
        return channels == 4 && frames >= 8 && !diagnostics;
    }
    static constexpr bool robustTile(std::size_t pixels, std::size_t frames, unsigned channels) {
        return pixels >= 256 && reduction(frames, channels, false);
    }
    static constexpr bool indexableTile(std::size_t pixels, std::size_t frames) {
        return frames && pixels && frames < (1u << 21) && pixels <= UINT32_MAX / frames;
    }
};

// Limits are device properties, not a second host memory allowance. Commands
// may borrow existing pages or stage a copy. Never round up an unpadded span.
struct DeviceLimits {
    std::uint64_t maximumBuffer, workingSet;
    bool unified;

    constexpr bool admits(std::uint64_t input, std::uint64_t output,
                          std::uint64_t auxiliary, std::uint64_t scratch) const {
        const auto limit = std::min(maximumBuffer, workingSet / 8);
        return input && output && std::max({input, output, auxiliary, scratch}) <= limit;
    }
    constexpr std::size_t sharedLength(std::uintptr_t address, std::size_t bytes,
                                       std::size_t page, bool padded) const {
        if (!unified || !address || !page || bytes < page || address % page) return 0;
        const auto tail = bytes % page;
        const auto padding = tail ? page - tail : 0;
        if ((padding && !padded) || bytes > maximumBuffer || padding > maximumBuffer - bytes ||
            padding > SIZE_MAX - bytes) return 0;
        return bytes + padding;
    }
    static constexpr bool reuse(std::uint64_t allocated, std::uint64_t required) {
        return required && allocated >= required && (allocated <= (16U << 20) || allocated / 4 <= required);
    }
};
} // namespace photonstack::runtime
