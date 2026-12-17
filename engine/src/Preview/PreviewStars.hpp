#pragma once
#include "PreviewSky.hpp"
#include "photonstack/ParallelRanges.hpp"

namespace photonstack::preview {

// All measurements use the unmodified linear display copy. In particular
// a mosaic needs coverage only in the local aperture, not over its canvas.
struct StellarPreview {
    using RGB = Sky::Triple;
    struct Star {
        int x, y;
        RGB flux{}, dx{}, dy{};
        float peak = 0, extent = 5;
        RGB sky{}, slopeX{}, slopeY{};
        int ring = radius;
        bool reference = false;
    };
    std::vector<Star> stars;
    std::vector<uint8_t> starMask;
    // The nearest source owns each pixel in overlapping apertures. Store
    // its local offset so the map size is independent of the star count.
    std::vector<uint16_t> owner;
    static uint16_t offset(int x, int y) { return (y + 12) * 25 + x + 12; }
    bool owns(const ImageBuffer& im, const Star& s, int i, int j) const {
        return owner[size_t(s.y + j) * im.width + s.x + i] == offset(i, j);
    }
    RGB gain{1, 1, 1}, shiftX{}, shiftY{};
    size_t references = 0;
    float confidence = 0, supportConfidence = 0;
    static constexpr int radius = 7;
    static size_t index(const ImageBuffer& im, int x, int y) { return (size_t(y) * im.width + x) * im.channels; }
    static RGB annulus(const ImageBuffer& im, int x, int y, int outer = radius) {
        std::array<std::array<float, 128>, 3> values{};
        int n = 0;
        for (int j = -outer; j <= outer; ++j)
            for (int i = -outer; i <= outer; ++i) {
                const int r = i * i + j * j;
                if (r < (outer - 1) * (outer - 1) || r > outer * outer)
                    continue;
                auto k = index(im, x + i, y + j);
                for (int c = 0; c < 3; ++c)
                    values[c][n] = im.pixels[k + c];
                ++n;
            }
        RGB bg{};
        for (int c = 0; c < 3; ++c) {
            auto it = values[c].begin();
            std::nth_element(it, it + n / 2, it + n);
            bg[c] = it[n / 2];
        }
        return bg;
    }

    // Opposite ends of each chord have the same radius. Their difference
    // cancels the circular wings of the source. Use several chords so one
    // nearby star cannot tilt the fitted sky across the whole aperture.
    static void measureSlope(const ImageBuffer& im, Star& s, float noise) {
        std::array<std::array<float, 7>, 3> horizontal, vertical;
        for (int k = -3; k <= 3; ++k) {
            int a = k * (s.ring / 6);
            int b = int(std::sqrt(float(s.ring * s.ring - a * a)));
            const auto* left = im.pixels.data() + index(im, s.x - b, s.y + a);
            const auto* right = im.pixels.data() + index(im, s.x + b, s.y + a);
            const auto* top = im.pixels.data() + index(im, s.x + a, s.y - b);
            const auto* bottom = im.pixels.data() + index(im, s.x + a, s.y + b);
            for (int c = 0; c < 3; ++c) {
                horizontal[c][k + 3] = (right[c] - left[c]) / (2 * b);
                vertical[c][k + 3] = (bottom[c] - top[c]) / (2 * b);
            }
        }
        const auto supported = [&](auto& slopes) {
            std::nth_element(slopes.begin(), slopes.begin() + 3, slopes.end());
            const float value = slopes[3];
            return value * smoothStep(std::abs(value) * s.ring / noise - 1);
        };
        for (int c = 0; c < 3; ++c) {
            s.slopeX[c] = supported(horizontal[c]);
            s.slopeY[c] = supported(vertical[c]);
        }
    }

    static bool measure(const ImageBuffer& im, Star& s, float noise) {
        const auto* data = im.pixels.data();
        const auto k = index(im, s.x, s.y);
        const float g = data[k + 1];
        float outer = 0;
        for (int j = -radius; j <= radius; ++j)
            for (int i = -radius; i <= radius; ++i) {
                const float* p = data + index(im, s.x + i, s.y + j);
                if ((im.channels == 4 && !(p[3] > .98F)) || !std::isfinite(p[0] + p[1] + p[2]))
                    return false;
                const int r = i * i + j * j;
                if (r > 0 && r <= 16 && p[1] >= g)
                    return false;
                if (r > 16 && r <= 36)
                    outer = std::max(outer, p[1]);
            }
        auto bg = annulus(im, s.x, s.y);
        s.peak = g - bg[1];
        s.sky = bg;
        s.extent = std::clamp(3.F + std::log2(std::max(1.F, s.peak / noise)) * .55F, 4.5F, 7.F);
        if (s.peak <= 6 * noise || outer - bg[1] > .65F * s.peak)
            return false;
        // Bright stellar wings can contaminate the small sky ring.
        // Move it out only if the larger patch also has full support.
        if (s.peak > 100 * noise && s.x >= 12 && s.y >= 12 && s.x + 12 < int(im.width) && s.y + 12 < int(im.height)) {
            bool valid = true;
            for (int j = -12; j <= 12; ++j)
                for (int i = -12; i <= 12; ++i) {
                    auto p = data + index(im, s.x + i, s.y + j);
                    if ((im.channels == 4 && !(p[3] > .98F)) || !std::isfinite(p[0] + p[1] + p[2]))
                        valid = false;
                }
            if (valid) {
                s.ring = 12;
                s.sky = bg = annulus(im, s.x, s.y, s.ring);
                s.peak = g - bg[1];
                if (s.peak <= 6 * noise)
                    return false;
                s.extent = std::clamp(7.F + std::log2(s.peak / (100 * noise)), 7.F, 10.F);
            }
        }
        RGB mass{};
        for (int j = -3; j <= 3; ++j)
            for (int i = -3; i <= 3; ++i) {
                if (i * i + j * j >= 16)
                    continue;
                auto p = data + index(im, s.x + i, s.y + j);
                for (int c = 0; c < 3; ++c) {
                    float v = p[c] - bg[c], w = std::max(0.F, v);
                    s.flux[c] += v;
                    mass[c] += w;
                    s.dx[c] += i * w;
                    s.dy[c] += j * w;
                }
            }
        for (int c = 0; c < 3; ++c) {
            if (s.flux[c] <= 10 * noise)
                return false;
            s.dx[c] /= mass[c];
            s.dy[c] /= mass[c];
            if (std::hypot(s.dx[c], s.dy[c]) > 1.5F)
                return false;
        }
        // Exclude hot pixels, large diffuse knots, blends and clipped
        // stars from the reference set.
        float area = s.flux[1] / s.peak;
        if (area < 2 || area > 22)
            return false;
        measureSlope(im, s, noise);
        // A high percentile of the frame is not a sensor saturation
        // threshold. Only reject a clipped plateau, not an isolated peak.
        bool plateau = false;
        for (int c = 0; c < 3; ++c) {
            int nearPeak = 0;
            for (int j = -1; j <= 1; ++j)
                for (int i = -1; i <= 1; ++i)
                    if (data[index(im, s.x + i, s.y + j) + c] >= .99999F)
                        ++nearPeak;
            plateau |= nearPeak >= 2;
        }
        s.reference = !plateau && s.peak > 15 * noise && outer - bg[1] < .32F * s.peak &&
                      *std::min_element(s.flux.begin(), s.flux.end()) > 60 * noise;
        return true;
    }
    // A compact star can be wider in one channel than another. Scaling
    // every pixel by the same nonlinear tone curve exaggerates colour in
    // its wings. Integrate the already calibrated light before stretching.
    // Never borrow the colour of a neighbour or derive a global white here.
    static bool apertureColor(const ImageBuffer& im, Star& s, float noise) {
        const float radius = s.ring == 12 ? 8.F : 5.F;
        const int range = static_cast<int>(radius + 1);
        RGB flux{};
        for (int j = -range; j <= range; ++j)
            for (int i = -range; i <= range; ++i) {
                const float r = std::hypot(i - s.dx[1], j - s.dy[1]);
                if (r >= radius + .5F)
                    continue;
                const auto* p = im.pixels.data() + index(im, s.x + i, s.y + j);
                if (r > 4 && p[1] - s.sky[1] > .4F * s.peak)
                    return false;
                const float w = std::min(1.F, radius + .5F - r);
                for (int c = 0; c < 3; ++c)
                    flux[c] += (p[c] - (s.sky[c] + i * s.slopeX[c] + j * s.slopeY[c])) * w;
            }
        for (int c = 0; c < 3; ++c)
            if (flux[c] < 6 * radius * noise || flux[c] < .7F * s.flux[c] || flux[c] > 2 * s.flux[c])
                return false;
        s.flux = flux;
        s.extent = s.ring == 12 ? 10.F : 6.5F;
        return true;
    }

    void analyze(const ImageBuffer& im, const Sky& sky, const Field& field, bool preserveColor = false) {
        if (!sky.enabled || field.width < 48 || field.height < 48)
            return;
        const float noise = std::max(1e-8F, sky.noise);
        const auto* data = im.pixels.data();
        const size_t d = im.channels, row = d * im.width;
        auto quadrant = [&](int x, int y) {
            return (x >= int(field.x + field.width / 2)) + 2 * (y >= int(field.y + field.height / 2));
        };
        std::array<unsigned, 4> support{};
        // Collect independently, then concatenate in scan order. Equal-distance
        // blends must resolve to the same owner regardless of worker count.
        const size_t rows = std::max<size_t>(1, 65536 / field.width);
        std::vector<std::vector<Star>> bands(1 + (field.height - 1) / rows);
        detail::parallelRanges(bands.size(), 1, [&](size_t first, size_t last) {
            for (size_t b = first; b < last; ++b) {
                const int begin = int(field.y + std::max<size_t>(radius, b * rows));
                const int end = int(field.y + std::min(field.height - radius, (b + 1) * rows));
                for (int y = begin; y < end; ++y)
                    for (int x = int(field.x) + radius; x < int(field.x + field.width) - radius; ++x) {
                        const auto* p = data + index(im, x, y) + 1;
                        if (*p < sky.level + 3 * noise || *p <= p[d] || *p <= *(p - d) || *p <= p[row] ||
                            *p <= *(p - row))
                            continue;
                        Star star{x, y};
                        if (measure(im, star, noise) && (!preserveColor || apertureColor(im, star, noise)))
                            bands[b].push_back(star);
                    }
            }
        });
        size_t count = 0;
        for (const auto& band : bands)
            count += band.size();
        stars.reserve(count);
        for (const auto& band : bands)
            stars.insert(stars.end(), band.begin(), band.end());
        bands.clear();
        if (stars.empty())
            return;
        if (preserveColor) {
            supportConfidence = 1;
            assignOwners(im, field);
            return;
        }
        for (const auto& star : stars)
            if (star.reference) {
                ++references;
                ++support[quadrant(star.x, star.y)];
            }
        // A few extra stars or a slight crop must not toggle all corrections.
        // Require independent spatial support and fade in over 12..48 stars.
        std::sort(support.begin(), support.end());
        confidence = std::clamp((float(references) - 12) / 36.F, 0.F, 1.F) * std::min(1.F, support[1] / 6.F);
        if (confidence <= 0) {
            stars.clear();
            return;
        }
        RGB logGain{};
        float agreement = 1;
        for (int c : {0, 2}) {
            std::vector<float> xs, ys, colors, errors;
            std::array<std::vector<float>, 4> local;
            for (auto& s : stars)
                if (s.reference) {
                    xs.push_back(s.dx[c] - s.dx[1]);
                    ys.push_back(s.dy[c] - s.dy[1]);
                    const float ratio = std::log(s.flux[1] / s.flux[c]);
                    colors.push_back(ratio);
                    local[quadrant(s.x, s.y)].push_back(ratio);
                }
            const float dx = median(xs), dy = median(ys);
            for (auto& s : stars)
                if (s.reference)
                    errors.push_back(std::hypot(s.dx[c] - s.dx[1] - dx, s.dy[c] - s.dy[1] - dy));
            const float scatter = median(errors), shift = std::hypot(dx, dy);
            if (scatter < .18F && shift > std::max(.035F, 5 * scatter / std::sqrt(float(references))) && shift <= .9F) {
                shiftX[c] = confidence * dx;
                shiftY[c] = confidence * dy;
            }
            // Relative ensemble photometry for the entire linear field.
            const float center = median(colors);
            std::vector<float> regional;
            for (auto& zone : local)
                if (zone.size() >= 4)
                    regional.push_back(median(zone));
            float estimate = center;
            if (regional.size() >= 3) {
                std::sort(regional.begin(), regional.end());
                const float spread = regional.back() - regional.front();
                agreement = std::min(agreement, std::clamp((.35F - spread) / .23F, 0.F, 1.F));
                const float middle = .5F * (regional[1] + regional[regional.size() - 2]);
                estimate = .5F * (center + middle);
            }
            logGain[c] = std::clamp(estimate, std::log(.65F), std::log(1.55F));
        }
        // Both axes share the same confidence to avoid swinging the
        // hue in fields with conflicting stellar populations.
        for (int c : {0, 2})
            gain[c] = std::exp(logGain[c] * confidence * agreement);
        supportConfidence = confidence;
        confidence *= agreement;
        assignOwners(im, field);
    }

    void assignOwners(const ImageBuffer& im, const Field& field) {
        owner.assign(im.pixelCount(), 0);
        // Partition the destination, not the apertures. Neighbours may
        // compete across a band boundary but cannot race on its pixels.
        detail::parallelRanges(field.height, 48, [&](size_t begin, size_t end) {
            const int top = int(field.y + begin), bottom = int(field.y + end);
            auto it =
                std::lower_bound(stars.begin(), stars.end(), top - 12, [](const Star& s, int y) { return s.y < y; });
            for (; it != stars.end() && it->y < bottom + 12; ++it) {
                const auto& s = *it;
                for (int j = std::max(-s.ring, top - s.y); j < std::min(s.ring + 1, bottom - s.y); ++j)
                    for (int i = -s.ring; i <= s.ring; ++i) {
                        if (std::hypot(i - s.dx[1], j - s.dy[1]) >= s.extent)
                            continue;
                        auto& id = owner[size_t(s.y + j) * im.width + s.x + i];
                        int u = id % 25 - 12, v = id / 25 - 12;
                        if (!id || i * i + j * j < u * u + v * v)
                            id = offset(i, j);
                    }
            }
        });
    }

    // Translate compact sources with a separable Catmull-Rom kernel.
    // Keep masked borders, alpha and the background outside each star intact.
    void align(ImageBuffer& im) const {
        auto cubic = [](float a, float b, float c, float d, float t) {
            return b + .5F * t * ((c - a) + t * ((2 * a - 5 * b + 4 * c - d) + t * (3 * (b - c) + d - a)));
        };
        // Keep one owner for blended apertures. Read the unmodified
        // channel so a neighbour never samples an already shifted pixel.
        std::vector<float> plane;

        for (int c : {0, 2}) {
            float dx = shiftX[c], dy = shiftY[c];
            if (!dx && !dy)
                continue;
            plane.resize(im.pixelCount());

            detail::parallelRanges(plane.size(), 65536, [&](size_t first, size_t last) {
                for (size_t i = first; i < last; ++i)
                    plane[i] = im.pixels[i * im.channels + c];
            });
            int u = int(std::floor(dx)), v = int(std::floor(dy));
            detail::parallelRanges(stars.size(), 64, [&](size_t first, size_t last) {
                for (size_t n = first; n < last; ++n) {
                    const auto& s = stars[n];
                    float tmp[12][9];
                    for (int j = 0; j < 12; ++j)
                        for (int i = 0; i < 9; ++i) {
                            auto p = plane.data() + index(im, s.x + i - 4 + u - 1, s.y + j - 5 + v) / im.channels;
                            tmp[j][i] = cubic(p[0], p[1], p[2], p[3], dx - u);
                        }
                    for (int j = 0; j < 9; ++j)
                        for (int i = 0; i < 9; ++i) {
                            float r = std::hypot(float(i - 4), float(j - 4));
                            if (r >= 4.5F)
                                continue;
                            float value = cubic(tmp[j][i], tmp[j + 1][i], tmp[j + 2][i], tmp[j + 3][i], dy - v);
                            auto k = index(im, s.x + i - 4, s.y + j - 4);
                            if (!owns(im, s, i - 4, j - 4))
                                continue;

                            auto& out = im.pixels[k + c];
                            out += std::min(1.F, (4.5F - r) / 1.5F) * (value - out);
                        }
                }
            });
        }
    }

    // Suppress fringes using the aperture's measured linear RGB ratios.
    // Keep local sky and pixel luminance. No separate stellar white balance.
    void prepare(ImageBuffer& im, const Sky& sky, const Field& field, bool preserveColor = false,
                 bool makeToneMask = true) {
        const float noise = std::max(1e-8F, sky.noise);
        // Colour correction needs aperture ownership even when the tone
        // transfer treats stars and their surroundings identically.
        starMask.clear();
        if (makeToneMask && !stars.empty())
            starMask.resize(im.pixelCount());
        detail::parallelRanges(stars.size(), 64, [&](size_t first, size_t last) {
            for (size_t n = first; n < last; ++n) {
                const auto& s = stars[n];
                // The aperture sky includes galaxy and nebula light. A faint
                // star superimposed on a bright disk must not desaturate
                // the whole disk inside its footprint.
                const float local = .2126F * s.sky[0] + .7152F * s.sky[1] + .0722F * s.sky[2];
                const auto basis = Sky::basis((2.F * (s.x - field.x) + 1) / field.width - 1,
                                              (2.F * (s.y - field.y) + 1) / field.height - 1);
                const float diffuse = std::max(0.F, local - sky.evaluate(basis)[0] - 2 * noise);
                const float flux = .2126F * s.flux[0] + .7152F * s.flux[1] + .0722F * s.flux[2];
                // A narrow, well isolated stellar core can have a very faint
                // coloured skirt. Its luminance alone underestimates support.
                const float reliability = preserveColor
                    ? smoothStep((s.peak / noise - 12.F) / 24.F) * smoothStep(s.peak / (6 * diffuse + noise))
                    : 0.F;
                const float halo = preserveColor
                    ? std::clamp(4.F * std::sqrt(s.flux[1] / (6.2831853F * s.peak)), 3.F, s.extent - 1.F)
                    : 0.F;
                for (int j = -s.ring; j <= s.ring; ++j)
                    for (int i = -s.ring; i <= s.ring; ++i) {
                        float r = std::hypot(i - s.dx[1], j - s.dy[1]);
                        if (r >= s.extent || !owns(im, s, i, j))
                            continue;
                        auto p = im.pixels.data() + index(im, s.x + i, s.y + j);
                        RGB background;
                        for (int c = 0; c < 3; ++c)
                            background[c] = s.sky[c] + i * s.slopeX[c] + j * s.slopeY[c];
                        float l = .2126F * (p[0] - background[0]) + .7152F * (p[1] - background[1]) +
                                  .0722F * (p[2] - background[2]);
                        float w = supportConfidence * std::clamp((s.extent - r) / 1.5F, 0.F, 1.F) *
                                  std::clamp(l / (4 * noise), 0.F, 1.F);
                        const float fraction = std::max(0.F, l) / std::max(noise, l + diffuse);
                        if (makeToneMask)
                            starMask[index(im, s.x + i, s.y + j) / im.channels] =
                                static_cast<uint8_t>(255 * std::sqrt(w) * fraction);
                        // A locally sloping galaxy can contribute almost all
                        // the light. Retain its colour in the stellar wings.
                        w *= smoothStep(fraction / .5F);
                        if (preserveColor) {
                            // Retain the fitted local colour gradient even at a
                            // negative sky residual. Preserve luminance exactly.
                            const float radial = smoothStep((halo + 1.F - r) / 1.75F);
                            w = std::max(w, .92F * reliability * radial);
                        }
                        for (int c = 0; c < 3; ++c)
                            p[c] += w * (background[c] + l * (s.flux[c] / flux) - p[c]);
                    }
            }
        });
    }
};
} // namespace photonstack::preview
