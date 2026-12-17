#pragma once
#include "PreviewSky.hpp"
#include "photonstack/ParallelRanges.hpp"

namespace photonstack::preview {
// Work in luminance, red minus green and blue minus green until the final
// display mapping. No per-channel clipping in the low-signal regime.
struct ReviewNoise {
    using Sample = Sky::Triple;
    Sample sigma{};
    bool measured = false;
    static ReviewNoise estimate(const ImageBuffer& im, const Field& field) {
        // Measure local differences instead of the sky distribution: broad
        // extinction and the galaxy disk can dominate even a tile's MAD.
        constexpr size_t separation = 3;
        std::array<std::vector<float>, 3> differences;
        const size_t step = size_t(std::sqrt(field.width * field.height / 60000.0)) | 1;
        for (size_t y = field.y + step / 2; y + separation < field.y + field.height; y += step)
            for (size_t x = field.x + step / 2; x + separation < field.x + field.width; x += step) {
                const auto* a = im.pixels.data() + (y * im.width + x) * im.channels;
                // Alternate opposite slopes and both CFA parities. A single
                // (3,3) offset misses diagonal patterns and checkerboards.
                const auto* b = a + (3 * size_t(im.width) + 2) * im.channels;
                if ((x - field.x) % 2) {
                    a += 3 * im.channels;
                    b = a + (2 * size_t(im.width) - 3) * im.channels;
                }
                if (im.channels == 4 && !(a[3] > .85F && b[3] > .85F))
                    continue;
                for (int c = 0; c < 3; ++c)
                    differences[c].push_back(std::abs(a[c] - b[c]));
            }
        ReviewNoise result;
        if (differences[0].size() < 256)
            return result;
        for (int c = 0; c < 3; ++c)
            result.sigma[c] = median(differences[c]) * (1.4826F / std::sqrt(2.F));
        result.measured = *std::max_element(result.sigma.begin(), result.sigma.end()) > 1e-8F;
        return result;
    }

    // A stripe owns its rows or columns for the whole pass. Copy the
    // line before filtering so neither a second image nor tile seams are
    // needed. Always use the same range weight for both chroma axes.
    template <bool vertical>
    void filter(ImageBuffer& im, const Field& field, const std::vector<uint8_t>& stars, float strength,
                float chroma = 1, int spacing = 1) const {
        const auto lines = vertical ? field.width : field.height;
        const auto length = vertical ? field.height : field.width;
        const auto stride = vertical ? im.width : 1U;
        const auto origin = field.y * im.width + field.x;
        Sample scale{};
        for (int c = 0; c < 3; ++c)
            scale[c] = 1.F / ((spacing > 1 ? 3.F : vertical ? 4.5F : 6.F) * std::max(sigma[c], 1e-8F));
        struct Point {
            Sample value;
            float support;
        };
        constexpr int radius = 3;
        detail::parallelRanges(lines, std::max<size_t>(32, 65536 / length), [&](size_t first, size_t last) {
            std::vector<Point> line(length + 2 * radius * spacing);
            auto data = line.data() + radius * spacing;
            for (size_t j = first; j < last; ++j) {
                const size_t start = origin + j * (vertical ? 1U : im.width);
                for (size_t i = 0; i < length; ++i) {
                    const size_t index = start + i * stride;
                    const auto* p = im.pixels.data() + index * im.channels;
                    const float background = stars.empty() ? 1.F : 1.F - stars[index] / 255.F;
                    data[i] = {{p[0], p[1], p[2]}, im.channels == 4 && !(p[3] > 0) ? 0.F : background};
                }
                for (size_t i = 0; i < length; ++i) {
                    const auto* center = data + i;
                    if (!center->support)
                        continue;
                    Sample delta{};
                    for (int k = -radius; k <= radius; ++k) {
                        if (!k || !center[k * spacing].support)
                            continue;
                        const auto& v = center[k * spacing].value;
                        const auto& u = center->value;
                        const float d0 = v[0] - u[0], d1 = v[1] - u[1], d2 = v[2] - u[2];
                        const float z =
                            std::max({std::abs(d0) * scale[0], std::abs(d1) * scale[1], std::abs(d2) * scale[2]});
                        // Smooth, compact range gate. Excluded neighbours
                        // contribute their weight to the centre instead.
                        const float weight =
                            (4 - std::abs(k)) * center[k * spacing].support * std::max(0.F, 1.F - z * z * z * z);
                        delta[0] += weight * d0;
                        delta[1] += weight * d1;
                        delta[2] += weight * d2;
                    }
                    auto* p = im.pixels.data() + (start + i * stride) * im.channels;
                    p[0] += delta[0] * (strength / 16) * center->support;
                    p[1] += delta[1] * (chroma / 16) * center->support;
                    p[2] += delta[2] * (chroma / 16) * center->support;
                }
            }
        });
    }
    void apply(ImageBuffer& im, const Field& field, const std::vector<uint8_t>& stars, float span, float gamma, bool separate = false) const {
        if (!measured)
            return;
        const float strength = std::clamp(.46F + 1.6F * sigma[0] / span, .46F, .97F);
        filter<false>(im, field, stars, strength);
        filter<true>(im, field, stars, strength);
        // Expand support for chroma where the working transfer has a
        // steep slope. Keep most luminance detail at the second scale.
        const float amount = smoothStep((gamma - .55F) / .4F);
        if (amount > 0) {
            filter<false>(im, field, stars, (separate ? .30F : .14F) * amount, amount, 2);
            filter<true>(im, field, stars, (separate ? .30F : .14F) * amount, amount, 2);
        }
    }
};
} // namespace photonstack::preview
