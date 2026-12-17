#pragma once
#include "PreviewSky.hpp"
#include "photonstack/ParallelRanges.hpp"

namespace photonstack::preview {
// Estimate broad structure from nonstellar cell medians. The grid is
// anchored to covered bounds, including for padded or rotated mosaics.
// Smoothing normalizes by valid support so a hole never becomes a dark rim.
class DiffuseStructure {
    static constexpr int pitch = 8;
    int width = 0, height = 0;
    std::vector<float> adjustment, surroundings;

    struct Cell {
        float sum = 0, weight = 0;
    };
    std::vector<Cell> blur(const std::vector<Cell>& source, int radius) const {
        std::vector<Cell> pass(source.size()), result(source.size());
        const auto convolve = [&](const auto& input, auto& output, int stride, int count) {
            detail::parallelRanges(height, 8, [&](size_t first, size_t last) {
                for (size_t y = first; y < last; ++y)
                    for (int x = 0; x < width; ++x) {
                        const size_t i = y * width + x;
                        const int pos = stride == 1 ? x : int(y);
                        Cell total;
                        for (int j = std::max(-radius, -pos); j <= std::min(radius, count - 1 - pos); ++j) {
                            const auto& cell = input[i + j * stride];
                            const float w = float(radius + 1 - std::abs(j));
                            total.sum += w * cell.sum;
                            total.weight += w * cell.weight;
                        }
                        output[i] = total;
                    }
            });
        };
        convolve(source, pass, 1, width);
        convolve(pass, result, width, height);
        return result;
    }

  public:
    template <class Transfer>
    void measure(const ImageBuffer& image, const Field& field, const std::vector<uint8_t>& stars,
                 const Transfer& tone, bool separate = false) {
        if (std::min(field.width, field.height) < 128)
            return;
        width = int((field.width + pitch - 1) / pitch);
        height = int((field.height + pitch - 1) / pitch);
        std::vector<Cell> grid(size_t(width) * height);
        detail::parallelRanges(height, 8, [&](size_t first, size_t last) {
            for (size_t y = first; y < last; ++y)
                for (int x = 0; x < width; ++x) {
                    std::array<float, pitch * pitch> values;
                    int count = 0;
                    for (size_t j = y * pitch; j < std::min(field.height, (y + 1) * pitch); ++j)
                        for (size_t k = x * pitch; k < std::min(field.width, size_t(x + 1) * pitch); ++k) {
                            const size_t i = (j + field.y) * image.width + k + field.x;
                            const auto* p = image.pixels.data() + i * image.channels;
                            if ((image.channels == 4 && !(p[3] > .85F)) || (!stars.empty() && stars[i] > 32))
                                continue;
                            values[count++] = p[0];
                        }
                    if (count < 12)
                        continue;
                    std::nth_element(values.begin(), values.begin() + count / 2, values.begin() + count);
                    grid[y * width + x] = {tone.map(1 + (values[count / 2] - tone.center) / tone.span), 1};
                }
        });
        const auto near = blur(grid, 1), far = blur(grid, 8);
        adjustment.resize(grid.size());
        if (separate)
            surroundings.resize(grid.size(), .12F);
        // Keep the outer sky and bright centres on the global curve.
        // Bound the correction and fade it out at large discontinuities.
        for (size_t i = 0; i < grid.size(); ++i) {
            if (near[i].weight < 4 || !far[i].weight)
                continue;
            const float light = near[i].sum / near[i].weight;
            if (separate)
                surroundings[i] = light;
            const float delta = light - far[i].sum / far[i].weight;
            const float support = smoothStep((light - .12F) / .09F) * smoothStep((.82F - light) / .22F);
            adjustment[i] =
                (.72F - .52F * smoothStep((tone.gamma - .5F) / .45F)) * support * delta / (1 + 95 * delta * delta);
        }
    }

    float at(size_t x, size_t y, float* local = nullptr) const {
        if (adjustment.empty())
            return 0;
        const float u = std::clamp((float(x) + .5F) / pitch - .5F, 0.F, float(width - 1));
        const float v = std::clamp((float(y) + .5F) / pitch - .5F, 0.F, float(height - 1));
        const int i = std::min(width - 2, int(u)), j = std::min(height - 2, int(v));
        const float fx = u - i, fy = v - j;
        const auto interpolate = [&](const std::vector<float>& values) {
            const auto* p = values.data() + size_t(j) * width + i;
            return (1 - fy) * ((1 - fx) * p[0] + fx * p[1]) + fy * ((1 - fx) * p[width] + fx * p[width + 1]);
        };
        if (local && !surroundings.empty())
            *local = interpolate(surroundings);
        return interpolate(adjustment);
    }
};
} // namespace photonstack::preview
