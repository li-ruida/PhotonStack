#pragma once

#include "../StraightAlphaSampling.hpp"
#include "photonstack/Registration.hpp"
#include <bit>
#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

namespace photonstack::registration {
#if defined(__aarch64__) && defined(__ARM_NEON)
// Accumulate independent colors together in the original row-major order.
// The whole plane or this individual 4x4 stencil must be opaque.
inline void reconstructOpaque(const float* origin, std::size_t row, const std::array<double, 4>& wx,
                              const std::array<double, 4>& wy, float* out) {
    float64x2_t rg = vdupq_n_f64(0), ba = rg;
    for (unsigned j = 0; j < 4; ++j) {
        const auto* line = origin + j * row;
        for (unsigned i = 0; i < 4; ++i) {
            const auto pixel = vld1q_f32(line + 4 * i);
            const double weight = wx[i] * wy[j];
            rg += weight * vcvt_f64_f32(vget_low_f32(pixel));
            ba += weight * vcvt_high_f64_f32(pixel);
        }
    }
    const auto* cell = origin + row + 4;
    auto lo = vld1q_f32(cell), hi = lo;
    for (const auto* p : {cell + 4, cell + row, cell + row + 4}) {
        const auto value = vld1q_f32(p);
        // Select the first equal value, including the sign of zero.
        lo = vbslq_f32(vcltq_f32(value, lo), value, lo);
        hi = vbslq_f32(vcgtq_f32(value, hi), value, hi);
    }
    auto result = vcombine_f32(vcvt_f32_f64(rg), vcvt_f32_f64(ba));
    result = vbslq_f32(vcltq_f32(result, lo), lo, result);
    vst1q_f32(out, vbslq_f32(vcgtq_f32(result, hi), hi, result));
}
#endif

// Catmull-Rom reconstruction with a central-cell range clamp. Use the
// existing straight-alpha bilinear sampler near boundaries or incomplete
// coverage; negative kernel weights must never extrapolate through masks.
template<bool opaqueRGBA = false, bool finiteSamples = false>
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
    // Specialize the RGB stencil so the compiler can vectorize across channels
    // without changing the order of the 16 double-precision additions.
    const auto stencil = [&]<unsigned stride, unsigned colors>() {
        const auto step = stride ? stride : image.channels;
        const auto row = std::size_t(image.width) * step;
        const auto* origin = image.pixels.data() + (iy - 1) * row + std::size_t(ix - 1) * step;
        if constexpr (stride == 4 && finiteSamples && !opaqueRGBA) {
            // Reduce all 16 comparisons before computing cubic weights. Only
            // the exact bits of 1.F qualify, even for near-opaque RAW pixels.
            constexpr auto solid = std::bit_cast<std::uint32_t>(1.F);
            std::uint32_t masked = 0;
            for (unsigned j = 0; j < 4; ++j)
                for (unsigned i = 0; i < 4; ++i)
                    masked |= std::bit_cast<std::uint32_t>(origin[j * row + 4 * i + 3]) ^ solid;
            if (masked) {
                detail::sampleBilinearPixel<true>(image, x, y, false, out);
                return;
            }
        }
        const auto wx = weights(x - ix), wy = weights(y - iy);
#if defined(__aarch64__) && defined(__ARM_NEON)
        if constexpr (stride == 4 && (opaqueRGBA || finiteSamples)) {
            reconstructOpaque(origin, row, wx, wy, out);
        } else
#endif
        for (unsigned base = 0; base < (stride ? colors : image.channels); base += colors) {
            std::array<double, colors> sums{};
            for (int j = 0; j < 4; ++j) {
                for (int i = 0; i < 4; ++i) {
                    const auto* source = origin + j * row + i * step + base;
                    if constexpr (stride == 4 && !finiteSamples) {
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
        stencil.template operator()<4, 3>();
    else if (image.channels == 3)
        stencil.template operator()<3, 3>();
    else
        stencil.template operator()<0, 1>();
}

} // namespace photonstack::registration
