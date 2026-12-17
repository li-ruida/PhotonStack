#pragma once
#include "PreviewStars.hpp"
#include "../DisplayGamut.hpp"

namespace photonstack::preview {

// After a nonlinear stretch the sky and the star have different transfer
// slopes. Restore the measured colour of the stellar excess in *linear*
// display light. Leave local luminance, the background and coverage intact.
inline void protectStellarColor(ImageBuffer& display, const StellarPreview& photometry) {
    using RGB = StellarPreview::RGB;
    const auto& stars = photometry.stars;
    if (stars.empty()) return;
    std::vector<RGB> floors(stars.size());
    // Measure all backgrounds first. An annulus can intersect a neighbour's
    // aperture, but no worker will sample a partially corrected star.
    detail::parallelRanges(stars.size(), 64, [&](size_t first, size_t last) {
        for (auto n = first; n < last; ++n) {
            const auto& s = stars[n];
            if (!s.reference) continue;
            auto sky = StellarPreview::annulus(display, s.x, s.y, s.ring);
            for (auto& channel : sky) channel = float(detail::decodeSRGB(channel));
            floors[n] = sky;
        }
    });
    const auto luminance = [](const auto& p) { return .2126F*p[0] + .7152F*p[1] + .0722F*p[2]; };
    detail::parallelRanges(stars.size(), 64, [&](size_t first, size_t last) {
        for (auto n = first; n < last; ++n) {
            const auto& s = stars[n];
            if (!s.reference) continue;
            const auto& sky = floors[n];
            const float floor = luminance(sky), flux = luminance(s.flux);
            const float sigma = std::sqrt(s.flux[1] / (6.2831853F * s.peak));
            const float extent = std::clamp(5.5F * sigma + .5F, 4.F, s.extent);
            const int half = int(std::ceil(extent));
            for (int j = -half; j <= half; ++j)
                for (int i = -half; i <= half; ++i) {
                    const float r = std::hypot(i - s.dx[1], j - s.dy[1]);
                    if (r >= extent || !photometry.owns(display, s, i, j)) continue;
                    auto* p = display.pixels.data() + StellarPreview::index(display, s.x + i, s.y + j);
                    RGB linear{};
                    for (int c = 0; c < 3; ++c) linear[c] = float(detail::decodeSRGB(p[c]));
                    const float l = luminance(linear);
                    const float excess = l - floor;
                    if (!(excess > 0)) continue;
                    const float support = smoothStep(excess / (.006F + .45F * floor));
                    float w = .85F * support * smoothStep((extent - r) / 1.8F);
                    RGB delta{};
                    for (int c = 0; c < 3; ++c) {
                        delta[c] = sky[c] + excess * (s.flux[c] / flux) - linear[c];
                        // One shared gamut constraint avoids a channel clip.
                        if (delta[c] > 0) w = std::min(w, .91F * std::max(0.F, .991F - linear[c]) / delta[c]);
                        if (delta[c] < 0) w = std::min(w, -.95F * linear[c] / delta[c]);
                    }
                    if (w > 0)
                        for (int c = 0; c < 3; ++c)
                            p[c] = float(detail::encodeSRGB(linear[c] + w * delta[c]));
                }
        }
    });
}
} // namespace photonstack::preview
