#pragma once
#include "photonstack/ImageBuffer.hpp"
#include <array>
#include <bit>
#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <new>
#include <vector>

namespace photonstack::storage {

// Request-local cache for native, opaque Malvar lights. With integer CFA
// samples most colors are exact multiples of 1/16. A 4096 ADU window per
// channel can represent those values with 16 bits. Every candidate must
// reproduce the original *bits*. Store unusual pixels (including repairs,
// masks and signed zeros) verbatim, or decline the entire optimization.
class CompactLight {
    struct Exception {
        std::uint32_t index;
        std::array<float, 4> pixel;
    };
    std::array<std::uint32_t, 3> base_{};
    std::unique_ptr<std::uint16_t[]> codes_;
    std::vector<Exception> exceptions_;
    std::size_t count_ = 0;

    // At 2^19 adjacent Float32 values are 1/16 apart. Encoding is just
    // indexing a consecutive range of representable floats at this offset.
    static constexpr float bias = 524288.F;
    static_assert(std::numeric_limits<float>::is_iec559 && sizeof(float) == 4);
    static std::uint32_t key(float value) { return std::bit_cast<std::uint32_t>(value + bias); }
    static float restore(std::uint32_t base, std::uint16_t code) {
        return std::bit_cast<float>(base + code) - bias;
    }
public:
    static constexpr std::size_t minimumBytes(std::size_t pixels) { return pixels * 3 * sizeof(std::uint16_t); }
    std::size_t bytes() const {
        return codes_ ? minimumBytes(count_) + exceptions_.capacity() * sizeof(Exception) : 0;
    }

    static CompactLight encode(const ImageBuffer& image) {
        const auto count = image.pixelCount();
        if (!count || count > UINT32_MAX || image.channels != 4 || image.pixels.size() != image.sampleCount()) return {};
        CompactLight result;
        const auto* src = image.pixels.data();
        for (unsigned c = 0; c < 3; ++c) result.base_[c] = key(src[4 * (count / 2) + c]) - 32768u;
        try {
            result.codes_ = std::make_unique_for_overwrite<std::uint16_t[]>(3 * count);
            result.count_ = count;
            for (std::size_t i = 0; i < count; ++i, src += 4) {
                unsigned different = src[3] != 1.F;
                for (unsigned c = 0; c < 3; ++c) {
                    const auto base = result.base_[c];
                    const auto code = static_cast<std::uint16_t>(key(src[c]) - base);
                    result.codes_[3 * i + c] = code;
                    different |= std::bit_cast<std::uint32_t>(restore(base, code)) != std::bit_cast<std::uint32_t>(src[c]);
                }
                if (different) {
                    if (result.exceptions_.size() >= count / 40) return {};
                    auto& entry = result.exceptions_.emplace_back();
                    entry.index = static_cast<std::uint32_t>(i);
                    std::memcpy(entry.pixel.data(), src, 4 * sizeof(float));
                }
            }
        } catch (const std::bad_alloc&) { return {}; }
        return result;
    }

    bool decode(PixelStorage& output) const {
        if (!codes_) return false;
        try { output.resize(4 * count_); } catch (const std::bad_alloc&) { return false; }
        for (std::size_t i = 0; i < count_; ++i) {
            for (unsigned c = 0; c < 3; ++c)
                output[4 * i + c] = restore(base_[c], codes_[3 * i + c]);
            output[4 * i + 3] = 1.F;
        }
        for (const auto& entry : exceptions_)
            std::memcpy(output.data() + 4ULL * entry.index, entry.pixel.data(), 4 * sizeof(float));
        return true;
    }
};

} // namespace photonstack::storage
