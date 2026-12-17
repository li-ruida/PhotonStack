#pragma once

#include "../StraightAlphaSampling.hpp"
#include "photonstack/Registration.hpp"

namespace photonstack::registration {
// Catmull-Rom reconstruction with a central-cell range clamp. Use the
// existing straight-alpha bilinear sampler near boundaries or incomplete
// coverage; negative kernel weights must never extrapolate through masks.
inline void sampleRegisteredPixel(const ImageBuffer& image, float x, float y, RegistrationInterpolation interpolation,
                                  float* out) {
    if (interpolation == RegistrationInterpolation::Bilinear || !std::isfinite(x) || !std::isfinite(y) || x < 1 ||
        y < 1 || x >= static_cast<float>(image.width) - 2 || y >= static_cast<float>(image.height) - 2) {
        detail::sampleBilinearPixel(image, x, y, false, out);
        return;
    }
    const int ix = static_cast<int>(std::floor(x)), iy = static_cast<int>(std::floor(y));
    const auto weights = [](float t) {
        return std::array<double, 4>{-.5 * t + t * t - .5 * t * t * t, 1 - 2.5 * t * t + 1.5 * t * t * t,
                                     .5 * t + 2 * t * t - 1.5 * t * t * t, -.5 * t * t + .5 * t * t * t};
    };
    const auto wx = weights(x - ix), wy = weights(y - iy);
    // The caller has already validated every source sample. Specialize
    // the contiguous RGB stencil so the compiler can vectorize across channels
    // without changing the order of the 16 double-precision additions.
    const auto stencil = [&]<unsigned stride, unsigned colors>() {
        const auto step = stride ? stride : image.channels;
        const auto row = std::size_t(image.width) * step;
        const auto* origin = image.pixels.data() + (iy - 1) * row + std::size_t(ix - 1) * step;
        for (unsigned base = 0; base < (stride ? colors : image.channels); base += colors) {
            std::array<double, colors> sums{};
            for (int j = 0; j < 4; ++j) {
                for (int i = 0; i < 4; ++i) {
                    const auto* source = origin + j * row + i * step + base;
                    if constexpr (stride == 4) {
                        if (source[3] != 1.F) {
                            detail::sampleBilinearPixel(image, x, y, false, out);
                            return;
                        }
                    }
                    const double weight = wx[i] * wy[j];
                    for (unsigned c = 0; c < colors; ++c)
                        sums[c] += weight * source[c];
                }
            }
            for (unsigned c = 0; c < colors; ++c) {
                const auto* cell = origin + row + step + base + c;
                const auto lo = std::min({cell[0], cell[step], cell[row], cell[row + step]});
                const auto hi = std::max({cell[0], cell[step], cell[row], cell[row + step]});
                out[base + c] = std::clamp(float(sums[c]), lo, hi);
            }
        }
        if constexpr (stride == 4) {
            // The four float bilinear weights can sum to slightly less than
            // unity even on a completely opaque stencil.
            const float tx = x - ix, ty = y - iy;
            out[3] = float(double((1.F - tx) * (1.F - ty)) + double(tx * (1.F - ty)) + double((1.F - tx) * ty) +
                           double(tx * ty));
        }
    };
    if (image.channels == 4)
        stencil.operator()<4, 3>();
    else if (image.channels == 3)
        stencil.operator()<3, 3>();
    else
        stencil.operator()<0, 1>();
}

} // namespace photonstack::registration
