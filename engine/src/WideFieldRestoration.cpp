#include "WideFieldRestoration.hpp"
#include "MaskedImageSampling.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/PsfMeasurement.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <optional>
#include <stdexcept>

namespace photonstack::detail {
namespace {
constexpr int radius = 8;
constexpr int side = 2 * radius + 1;
using RGB = std::array<float, 3>;

struct Trail {
    std::size_t center;
    RGB sky;
    float amplitude, mx, my, major, minor, cosine, sine, contraction;
    bool isolated;
};

bool directional(const PsfRegionMeasurement& node) {
    const double excess = std::hypot(node.xx - node.yy, 2 * node.xy);
    return node.count >= 6 && excess >= .7 && excess >= .32 * (node.xx + node.yy);
}

// Fit the shape of this star independently of the field PSF. Use the latter
// only to veto unsupported directions and to leave round regions alone.
std::optional<Trail> measureTrail(const ImageBuffer& image, const std::vector<float>& smooth, std::size_t p,
                                  const PsfRegionMeasurement& field, float noise, bool recoverWings) {
    const int w = int(image.width);
    const float peak = smooth[p];
    if (!std::isfinite(peak) || peak <= smooth[p - 1] || peak < smooth[p + 1] || peak <= smooth[p - w] ||
        peak < smooth[p + w] || peak <= smooth[p - w - 1] || peak <= smooth[p - w + 1] || peak < smooth[p + w - 1] ||
        peak < smooth[p + w + 1])
        return {};
    std::array<std::pair<float, std::size_t>, 32> ring;
    int count = 0;
    for (int j = -radius; j <= radius; j += 2)
        for (int i = -radius; i <= radius; i += 2) {
            if (std::max(std::abs(i), std::abs(j)) != radius)
                continue;
            const auto q = p + j * w + i;
            if (!std::isfinite(smooth[q]))
                return {};
            ring[count++] = {smooth[q], q};
        }
    std::sort(ring.begin(), ring.end());
    const float sky = ring[14].first, amplitude = peak - sky;
    const float snr = amplitude / std::max(noise, .75F * (ring[18].first - ring[7].first));
    if (!(snr >= 3) || !std::isfinite(amplitude))
        return {};

    // A second pass is safe only with no significant secondary maximum
    // in the footprint. Do not pull a close companion toward this core.
    bool isolated = recoverWings;
    const float threshold = sky + std::max(3.F * noise, .1F * amplitude);
    float sum = 0, mx = 0, my = 0, xx = 0, yy = 0, xy = 0;
    for (int j = -7; j <= 7; ++j)
        for (int i = -7; i <= 7; ++i) {
            const float light = smooth[p + j * w + i];
            if (!std::isfinite(light) || (i * i + j * j >= 25 && light > sky + .82F * amplitude))
                return {};
            if (isolated && i * i + j * j >= 9 && light > threshold) {
                const auto q = p + j * w + i;
                if (light >= smooth[q - 1] && light >= smooth[q + 1] && light >= smooth[q - w] &&
                    light >= smooth[q + w] && light >= smooth[q - w - 1] && light >= smooth[q - w + 1] &&
                    light >= smooth[q + w - 1] && light >= smooth[q + w + 1])
                    isolated = false;
            }
            if (i * i + j * j > 40)
                continue;
            const float v = std::max(0.F, light - sky - .18F * amplitude);
            sum += v;
            mx += v * i;
            my += v * j;
            xx += v * i * i;
            yy += v * j * j;
            xy += v * i * j;
        }
    if (!(sum > 0) || !std::isfinite(xx + yy + sum))
        return {};
    mx /= sum;
    my /= sum;
    xx = xx / sum - mx * mx;
    yy = yy / sum - my * my;
    xy = xy / sum - mx * my;
    const float spread = std::hypot(xx - yy, 2 * xy);
    const float major = .5F * (xx + yy + spread), minor = .5F * (xx + yy - spread);
    if (major < 1 || major > 11 || minor < .2F || minor > 3 || major < 1.55F * minor || std::hypot(mx, my) > 1.8F)
        return {};
    const float theta = .5F * std::atan2(2 * xy, xx - yy);
    const float along = float((field.xx - field.yy) * std::cos(2 * theta) + 2 * field.xy * std::sin(2 * theta));
    if (along < .3F * (field.xx + field.yy))
        return {};
    RGB background{};
    for (int i = 12; i < 18; ++i)
        for (int c = 0; c < 3; ++c)
            background[c] += image.pixels[ring[i].second * image.channels + c] / 6;
    // Remove part of the binomial filter variance from the thresholded
    // moments. Keep a finite minor axis even for undersampled stars.
    const float aspect = std::sqrt(std::max(.15F, minor - .25F) / (major - .25F));
    const float quality = std::clamp((snr - 3) * .18F, 0.F, 1.F);
    return Trail{p,
                 background,
                 amplitude,
                 mx,
                 my,
                 major,
                 minor,
                 std::cos(theta),
                 std::sin(theta),
                 quality * std::min(.7F, 1 - aspect),
                 isolated};
}

// Move only the excess above the local sky along the measured long axis.
// Bilinear deposition sums to the same RGB per source sample. Commit the
// complete patch or none of it, including when two stars compete for pixels.
void compact(ImageBuffer& image, const Trail& t, float strength, float noise, std::vector<bool>& touched,
             std::vector<const Trail*>* retry) {
    const int w = int(image.width), ch = image.channels;
    const float shrink = t.contraction * strength * (2.F - strength);
    if (shrink <= 0)
        return;
    std::array<RGB, side * side> delta{};
    for (int j = -7; j <= 7; ++j)
        for (int i = -7; i <= 7; ++i) {
            const float u = (i - t.mx) * t.cosine + (j - t.my) * t.sine;
            const float v = (j - t.my) * t.cosine - (i - t.mx) * t.sine;
            const float r2 = u * u / t.major + v * v / t.minor;
            if (r2 >= 32)
                continue;
            const auto q = t.center + j * w + i;
            if (touched[q]) {
                // Only the outer, low-weight part of the measured ellipse
                // may yield to an earlier patch. All deposition destinations
                // still have to pass the ownership and coverage checks below.
                if (t.isolated && r2 > 16.F) {
                    if (!retry) continue;
                    retry->push_back(&t);
                }
                return;
            }
            const auto* rgb = image.pixels.data() + q * ch;
            const float excess =
                .2126F * (rgb[0] - t.sky[0]) + .7152F * (rgb[1] - t.sky[1]) + .0722F * (rgb[2] - t.sky[2]);
            if (excess <= noise)
                continue;
            // Limit the contribution of neighboring structure in the wings.
            const float envelope = t.amplitude * 2 * std::exp(-.22F * r2);
            const float fraction = std::min(1 - noise / excess, envelope / excess);
            const float x = i - shrink * u * t.cosine, y = j - shrink * u * t.sine;
            const int left = int(std::floor(x)), top = int(std::floor(y));
            if (left < -radius || left >= radius || top < -radius || top >= radius)
                continue;
            for (int c = 0; c < 3; ++c) {
                const float move = fraction * std::max(0.F, rgb[c] - t.sky[c]);
                delta[(j + radius) * side + i + radius][c] -= move;
                for (int a = top; a <= top + 1; ++a)
                    for (int b = left; b <= left + 1; ++b)
                        delta[(a + radius) * side + b + radius][c] +=
                            move * (1 - std::abs(x - b)) * (1 - std::abs(y - a));
            }
        }
    for (int j = -radius; j <= radius; ++j)
        for (int i = -radius; i <= radius; ++i) {
            const auto q = t.center + j * w + i;
            const auto& change = delta[(j + radius) * side + i + radius];
            if (change == RGB{})
                continue;
            if (touched[q] || pixelCoverage(image, q) < .999F)
                return;
            for (int c = 0; c < 3; ++c)
                if (!std::isfinite(image.pixels[q * ch + c] + change[c]))
                    return;
        }
    for (int j = -radius; j <= radius; ++j)
        for (int i = -radius; i <= radius; ++i) {
            const auto q = t.center + j * w + i;
            const auto& change = delta[(j + radius) * side + i + radius];
            if (change == RGB{})
                continue;
            touched[q] = true;
            for (int c = 0; c < 3; ++c)
                image.pixels[q * ch + c] += change[c];
        }
}

} // namespace

unsigned restoreWideFieldStars(ImageBuffer& image, float strength, float noise, bool recoverWings) {
    if (!(strength > 0 && strength <= 1 && noise > 0 && std::isfinite(noise)) || image.width < 128 ||
        image.height < 128 || (image.channels != 3 && image.channels != 4))
        return 0;
    PsfMeasurement psf;
    try {
        psf = measurePsf(image);
    } catch (const std::runtime_error&) {
        return 0;
    }
    std::array<bool, 16> supported;
    std::transform(psf.regions.begin(), psf.regions.end(), supported.begin(), directional);
    const auto used = std::count(supported.begin(), supported.end(), true);
    if (!used)
        return 0;
    const int w = int(image.width), h = int(image.height);
    std::vector<Trail> stars;
    {
        std::vector<float> light(image.pixelCount()), smooth(image.pixelCount());
        parallelRows(w, h, [&](int y) noexcept {
            for (int x = 0; x < w; ++x) {
                const auto p = std::size_t(y) * w + x;
                const auto* c = image.pixels.data() + image.channels * p;
                light[p] = pixelCoverage(image, p) >= .999F && pixelHasValidColor(image, p)
                               ? .2126F * c[0] + .7152F * c[1] + .0722F * c[2]
                               : std::numeric_limits<float>::quiet_NaN();
            }
        });
        // Stabilize maxima along flat trails; NaN propagates invalid masks.
        parallelRows(w, h - 2, [&](int row) noexcept {
            for (int x = 1; x < w - 1; ++x) {
                const auto p = std::size_t(row + 1) * w + x;
                smooth[p] = (4 * light[p] + 2 * (light[p - 1] + light[p + 1] + light[p - w] + light[p + w]) +
                             light[p - w - 1] + light[p - w + 1] + light[p + w - 1] + light[p + w + 1]) /
                            16;
            }
        });
        for (int y = radius + 1; y < h - radius - 1; ++y)
            for (int x = radius + 1; x < w - radius - 1; ++x) {
                const auto p = std::size_t(y) * w + x;
                const auto k = 4 * (y * 4 / h) + x * 4 / w;
                if (!supported[k])
                    continue;
                if (auto t = measureTrail(image, smooth, p, psf.regions[k], noise, recoverWings))
                    stars.push_back(*t);
            }
    }
    std::sort(stars.begin(), stars.end(), [](const auto& a, const auto& b) {
        return a.amplitude != b.amplitude ? a.amplitude > b.amplitude : a.center < b.center;
    });
    std::vector<bool> touched(image.pixelCount());
    // Finish the original bright-to-faint pass first. Additional isolated
    // stars cannot displace, rewrite or compete with any previously accepted star.
    std::vector<const Trail*> blocked;
    for (const auto& star : stars)
        compact(image, star, strength, noise, touched, &blocked);
    for (const auto* star : blocked)
        compact(image, *star, strength, noise, touched, nullptr);
    return unsigned(used);
}
} // namespace photonstack::detail
