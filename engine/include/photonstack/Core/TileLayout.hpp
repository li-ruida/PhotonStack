#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <stdexcept>

namespace photonstack::image {

struct Region {
    std::uint32_t x, y, width, height;
    std::uint64_t pixels() const { return std::uint64_t(width) * height; }
};

struct Window {
    Region output;
    Region input;  // includes the neighborhood required by the filter
};

class TileLayout {
    std::uint32_t width_, height_, tileWidth_, tileHeight_, halo_;
    std::uint64_t columns_, count_;
public:
    TileLayout(std::uint32_t width, std::uint32_t height, std::uint32_t tileWidth,
               std::uint32_t tileHeight, std::uint32_t halo = 0)
        : width_(width), height_(height), tileWidth_(tileWidth), tileHeight_(tileHeight), halo_(halo) {
        if (!width || !height || !tileWidth || !tileHeight) throw std::invalid_argument("Empty tile geometry");
        columns_ = 1 + (width - 1) / tileWidth;
        count_ = columns_ * (1 + (height - 1) / tileHeight);
    }
    std::uint64_t count() const { return count_; }
    Window operator[](std::uint64_t index) const {
        if (index >= count_) throw std::out_of_range("Tile index");
        const auto x = std::uint32_t(index % columns_) * tileWidth_;
        const auto y = std::uint32_t(index / columns_) * tileHeight_;
        const auto w = std::min(width_ - x, tileWidth_), h = std::min(height_ - y, tileHeight_);
        const auto left = std::min(x, halo_), top = std::min(y, halo_);
        return {{x, y, w, h}, {x - left, y - top, w + left + std::min(width_ - x - w, halo_),
                              h + top + std::min(height_ - y - h, halo_)}};
    }
};

// Linear tiles pack whole scanlines when possible. The last tile may be
// short. A row larger than the budget is split at a pixel boundary.
struct Strip {
    std::size_t first, pixels;
};
struct StripLayout {
    std::size_t total, pixels;
    std::size_t count() const { return pixels && total ? 1 + (total - 1) / pixels : 0; }
    Strip operator[](std::size_t index) const {
        if (index >= count()) throw std::out_of_range("Strip index");
        const auto first = index * pixels;
        return {first, std::min(pixels, total - first)};
    }
    static StripLayout fit(std::size_t width, std::size_t height, std::size_t channels,
                           std::size_t frames, std::size_t budget) {
        constexpr auto max = std::numeric_limits<std::size_t>::max();
        if (!width || !height || !channels || !frames || height > max / width ||
            channels > max / sizeof(float) / frames) return {};
        const auto total = width * height;
        if (total > max / sizeof(float) / channels) return {};
        const auto capacity = std::min(total, budget / (channels * sizeof(float) * frames));
        return {total, capacity >= width ? capacity / width * width : capacity};
    }
};
} // namespace photonstack::image
