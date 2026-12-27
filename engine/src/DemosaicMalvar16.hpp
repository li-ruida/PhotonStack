#pragma once

#include <cstddef>
#if defined(__ARM_NEON) && defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace photonstack::detail {

// Reconstruct complete pairs (red or blue, then green) in a five-row
// neighbourhood. Only for unscaled, fully valid 16-bit CFA and unity gains.
// Every numerator is a multiple of 1/2 with magnitude below 2^21, so the
// stencil and division by eight are exact even in binary32. Borders and
// incomplete blocks stay with the general scientific interpolation.
inline int malvar16Interior(const float* row, float* rgba, int width, int first, bool redRow) noexcept {
#if defined(__ARM_NEON) && defined(__aarch64__)
    constexpr int block = 8;
    using Lane = float32x4_t;
    const auto load = [](const float* p) { return vld2q_f32(p); };
#else
    constexpr int block = 2;
    using Lane = float;
    struct Pair { float val[2]; };
    const auto load = [](const float* p) { return Pair{{p[0], p[1]}}; };
#endif
    const std::ptrdiff_t stride = width;
    int x = first;
    for (; x <= width - 2 - block; x += block) {
        const auto* p = row + x;
        const auto center = load(p);
        const auto left = load(p - 1), right = load(p + 1);
        const auto up = load(p - stride), down = load(p + stride);
        const auto left2 = load(p - 2), right2 = load(p + 2);
        const auto up2 = load(p - 2 * stride), down2 = load(p + 2 * stride);
        const auto ul = load(p - stride - 1), ur = load(p - stride + 1);
        const auto dl = load(p + stride - 1), dr = load(p + stride + 1);
        const auto diagonal = [&](int i) {
            return ul.val[i] + ur.val[i] + dl.val[i] + dr.val[i];
        };

        const Lane native = center.val[0], green = center.val[1];
        const Lane cross2 = left2.val[0] + right2.val[0] + up2.val[0] + down2.val[0];
        const Lane cross1 = left.val[0] + right.val[0] + up.val[0] + down.val[0];
        const Lane interpolatedGreen = (4.f * native + 2.f * cross1 - cross2) * .125f;
        const Lane opposite = (6.f * native + 2.f * diagonal(0) - 1.5f * cross2) * .125f;
        const Lane h = left2.val[1] + right2.val[1], v = up2.val[1] + down2.val[1];
        const Lane base = 5.f * green - diagonal(1);
        const Lane horizontal = (base + 4.f * (left.val[1] + right.val[1]) - h + .5f * v) * .125f;
        const Lane vertical = (base + 4.f * (up.val[1] + down.val[1]) - v + .5f * h) * .125f;

        const Lane r0 = redRow ? native : opposite, r1 = redRow ? horizontal : vertical;
        const Lane b0 = redRow ? opposite : native, b1 = redRow ? vertical : horizontal;
        auto* out = rgba + 4 * std::size_t(x);
#if defined(__ARM_NEON) && defined(__aarch64__)
        const auto alpha = vdupq_n_f32(1);
        const float32x4x4_t lo{{vzip1q_f32(r0, r1), vzip1q_f32(interpolatedGreen, green), vzip1q_f32(b0, b1), alpha}};
        const float32x4x4_t hi{{vzip2q_f32(r0, r1), vzip2q_f32(interpolatedGreen, green), vzip2q_f32(b0, b1), alpha}};
        vst4q_f32(out, lo);
        vst4q_f32(out + 16, hi);
#else
        out[0] = r0; out[1] = interpolatedGreen; out[2] = b0; out[3] = 1;
        out[4] = r1; out[5] = green; out[6] = b1; out[7] = 1;
#endif
    }
    return x;
}
} // namespace photonstack::detail
