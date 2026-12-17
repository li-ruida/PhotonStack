#pragma once

#include "photonstack/Core/TileLayout.hpp"
#include "photonstack/ImageBuffer.hpp"

#include <algorithm>
#include <cmath>
#include <vector>

namespace photonstack::detail {

// Largest all-valid rectangle. The histogram stack visits each column at
// most twice per row. Keep the first maximum on ties for stable recipe replay.
inline image::Region coverageRectangle(const ImageBuffer& input, double threshold) {
    if (threshold <= 0) return {0, 0, input.width, input.height};
    image::Region best{};
    std::vector<std::uint32_t> heights(std::size_t(input.width) + 1, 0), positions;
    positions.reserve(heights.size());
    for (std::uint32_t y = 0; y < input.height; ++y) {
        for (std::uint32_t x = 0; x < input.width; ++x) {
            const auto* p = input.pixels.data() + (std::size_t(y) * input.width + x) * input.channels;
            bool valid = input.channels != 4 || (std::isfinite(p[3]) && p[3] >= threshold);
            for (std::uint16_t c = 0; c < std::min<std::uint16_t>(input.channels, 3); ++c)
                valid = valid && std::isfinite(p[c]);
            heights[x] = valid ? heights[x] + 1 : 0;
        }
        positions.clear();
        for (std::uint32_t x = 0; x <= input.width; ++x) {
            while (!positions.empty() && heights[positions.back()] > heights[x]) {
                const auto height = heights[positions.back()];
                positions.pop_back();
                const auto left = positions.empty() ? 0 : positions.back() + 1;
                const auto width = x - left;
                if (std::uint64_t(width) * height > best.pixels())
                    best = {left, y + 1 - height, width, height};
            }
            positions.push_back(x);
        }
    }
    return best;
}

// Takes a validated region of an owned working image. A full-frame crop
// reuses the original storage. Otherwise free the outer rows after copying.
inline ImageBuffer crop(ImageBuffer input, const image::Region& region) {
    if (region.width == input.width && region.height == input.height) return input;
    const auto row = std::size_t(region.width) * input.channels;
    PixelStorage pixels(row * region.height);
    for (std::uint32_t y = 0; y < region.height; ++y) {
        const auto source = (std::size_t(y + region.y) * input.width + region.x) * input.channels;
        std::copy_n(input.pixels.data() + source, row, pixels.data() + std::size_t(y) * row);
    }
    input.pixels.swap(pixels);
    input.width = region.width;
    input.height = region.height;
    return input;
}

} // namespace photonstack::detail
