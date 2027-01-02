#pragma once

#include "../ImageResizer.hpp"
#include "../StraightAlphaSampling.hpp"
#include "photonstack/ParallelRanges.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <span>
#include <vector>

namespace photonstack::preview {

// For a small, non-CFA display, keep only the samples under the output grid.
// Store the original Float32 values. Color and alpha ranges are not known
// until the last plane is read. All offsets are within one physical plane.
class PlanarThumbnail {
    struct Axis {
        std::vector<std::uint32_t> neighbors;
        std::vector<float> fraction;

        Axis(std::uint32_t source, std::uint32_t target) : neighbors(2 * target), fraction(target) {
            const float scale = float(source) / target;
            for (std::uint32_t i = 0; i < target; ++i) {
                const float position = std::clamp(detail::sourcePosition(i, scale), 0.F, float(source - 1));
                const auto base = static_cast<std::uint32_t>(position);
                neighbors[2 * i] = base;
                neighbors[2 * i + 1] = std::min(base + 1, source - 1);
                fraction[i] = position - float(base);
            }
        }
    };
    std::uint32_t stride;
    unsigned channels;
    Axis columns, rows;
    std::vector<float> planes;

    std::size_t planeSize() const { return rows.neighbors.size() * columns.neighbors.size(); }

public:
    PlanarThumbnail(std::uint32_t w, std::uint32_t h, std::uint32_t width, unsigned count)
        : stride(w), channels(count), columns(w, width),
          rows(h, std::max(1u, std::uint32_t(detail::scaledHeight(w, h, width)))),
          planes(planeSize() * channels) {}

    // Chunks can split a row, a pair of neighbors, or the last row of a plane.
    // A one-line input needs the same row twice, with zero vertical fraction.
    void capture(std::size_t plane, std::size_t start, std::span<const float> values) {
        const auto& ys = rows.neighbors;
        const auto& xs = columns.neighbors;
        const auto end = start + values.size();
        for (auto y = std::lower_bound(ys.begin(), ys.end(), start / stride); y != ys.end(); ++y) {
            const auto offset = std::size_t(*y) * stride;
            if (offset >= end) break;
            const auto first = start > offset ? std::lower_bound(xs.begin(), xs.end(), start - offset) : xs.begin();
            const auto last = end - offset < stride ? std::lower_bound(first, xs.end(), end - offset) : xs.end();
            auto* dst = planes.data() + plane * planeSize() + (y - ys.begin()) * xs.size() + (first - xs.begin());
            for (auto x = first; x != last; ++x) *dst++ = values[offset + *x - start];
        }
    }

    template<class Normalize>
    void render(ImageBuffer& image, Normalize normalize) const {
        image.width = static_cast<std::uint32_t>(columns.fraction.size());
        image.height = static_cast<std::uint32_t>(rows.fraction.size());
        image.pixels.resize(image.sampleCount());
        detail::parallelRanges(image.height, std::max(1u, 4096 / image.width), [&](std::size_t first, std::size_t last) {
            ImageBuffer tile;
            tile.width = tile.height = 2;
            tile.pixels.assign(16, 1.F);
            for (auto y = first; y < last; ++y) {
                for (unsigned x = 0; x < image.width; ++x) {
                    for (unsigned k = 0; k < 4; ++k) {
                        const auto offset = (2 * y + k / 2) * columns.neighbors.size() + 2 * x + k % 2;
                        float* pixel = tile.pixels.data() + 4 * k;
                        for (unsigned c = 0; c < channels; ++c)
                            pixel[c] = normalize(planes[c * planeSize() + offset], c);
                        if (channels == 1) pixel[1] = pixel[2] = pixel[0];
                    }
                    detail::sampleBilinearPixel(tile, columns.fraction[x], rows.fraction[y], true,
                                                image.pixels.data() + 4 * (y * image.width + x));
                }
            }
        });
    }
};
} // namespace photonstack::preview
