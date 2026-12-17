#pragma once
#include "photonstack/ImageBuffer.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

namespace photonstack::preview {
inline float smoothStep(float x) {
    const float t = std::clamp(x, 0.F, 1.F);
    return t * t * (3 - 2 * t);
}

struct Field {
    size_t x = 0, y = 0, width = 0, height = 0;
};

// Estimate only broad additive structure on the display copy. Fit light
// and two colour differences together so all planes use the same sky mask.
struct Sky {
    using Triple = std::array<float, 3>;
    static constexpr int terms = 15;
    using Basis = std::array<float, terms>;
    std::array<Triple, terms> coefficients{};
    float level = 0, noise = 0, limit = 0;
    bool enabled = false, spatial = false;
    size_t cellsUsed = 0;

    static Basis basis(float x, float y) {
        const float xx = x * x, yy = y * y;
        return {1,      x,      y,       xx,         x * y,   yy,         xx * x, xx * y,
                x * yy, yy * y, xx * xx, xx * x * y, xx * yy, x * y * yy, yy * yy};
    }
    Triple evaluate(const Basis& b) const {
        Triple v{};
        for (int i = 0; i < terms; ++i)
            for (int c = 0; c < 3; ++c)
                v[c] += coefficients[i][c] * b[i];
        return v;
    }
    void correct(float* p, float x, float y, const Triple& gain) const {
        const auto [light, rg, bg] = evaluate(basis(x, y));
        // Separate additive sky from the source before applying the
        // same multiplicative response to every object in the field.
        const float greenSky = light - .2126F * rg - .0722F * bg;
        const float red = (p[0] - greenSky - rg) * gain[0];
        const float green = p[1] - greenSky;
        const float blue = (p[2] - greenSky - bg) * gain[2];
        const float l = .2126F * red + .7152F * green + .0722F * blue;
        // The display path works directly on luminance and two signed
        // colour differences. Delay any saturation taper until after filtering.
        p[0] = l + light - std::clamp(light - level, -limit, limit);
        p[1] = red - green;
        p[2] = blue - green;
    }

    struct Cell {
        Basis location;
        Triple value;
        float weight = 1;
    };
    bool fit(const std::vector<Cell>& cells) {
        // One pivoted solve, three right-hand sides.
        std::array<std::array<double, terms + 3>, terms> m{};
        // Penalize cubic and quartic terms to limit overshoot near the
        // boundaries of irregular mosaic coverage.
        for (int i = 6; i < terms; ++i)
            m[i][i] = cells.size() * .0005;
        for (const auto& s : cells) {
            for (int i = 0; i < terms; ++i) {
                const double w = s.weight * s.location[i];
                for (int j = 0; j < terms; ++j)
                    m[i][j] += w * s.location[j];
                for (int c = 0; c < 3; ++c)
                    m[i][terms + c] += w * s.value[c];
            }
        }
        for (int i = 0; i < terms; ++i) {
            for (int j = i + 1; j < terms; ++j)
                if (std::abs(m[j][i]) > std::abs(m[i][i]))
                    std::swap(m[i], m[j]);
            const double pivot = m[i][i];
            if (std::abs(pivot) < 1e-6)
                return false;
            for (double& v : m[i])
                v /= pivot;
            for (int j = 0; j < terms; ++j)
                if (j != i) {
                    const double scale = m[j][i];
                    for (int k = i; k < terms + 3; ++k)
                        m[j][k] -= scale * m[i][k];
                }
        }
        for (int i = 0; i < terms; ++i)
            for (int c = 0; c < 3; ++c)
                coefficients[i][c] = static_cast<float>(m[i][terms + c]);
        return true;
    }
};

inline float median(std::vector<float>& v) {
    auto mid = v.begin() + v.size() / 2;
    std::nth_element(v.begin(), mid, v.end());
    return *mid;
}

inline Sky estimateSky(const ImageBuffer& image, const Field& field, bool spectral = false) {
    if (image.channels < 3)
        return {};
    const unsigned n = std::clamp(unsigned(std::min(field.width, field.height) / 12U), 1U, 24U);
    const auto step = static_cast<unsigned>(std::sqrt(field.width * field.height / 180000.0)) | 1U;
    bool chromatic = false;
    std::vector<Sky::Cell> cells;
    std::vector<float> deviations, samples[3];
    for (unsigned j = 0; j < n; ++j)
        for (unsigned i = 0; i < n; ++i) {
            for (auto& v : samples)
                v.clear();
            unsigned count = 0;
            for (std::size_t y = field.y + j * field.height / n + step / 2; y < field.y + (j + 1) * field.height / n;
                 y += step)
                for (std::size_t x = field.x + i * field.width / n + step / 2; x < field.x + (i + 1) * field.width / n;
                     x += step) {
                    ++count;
                    const float* p = image.pixels.data() + (y * image.width + x) * image.channels;
                    if (image.channels == 4 && !(p[3] > .85F))
                        continue;
                    // Scientific RGB has already been checked for finite
                    // samples. Its minimum can be the true zero sky in a
                    // perfectly flat channel after spectral calibration.
                    if (!spectral && !(p[0] > 0 && p[1] > 0 && p[2] > 0 && p[0] < 1 && p[1] < 1 && p[2] < 1))
                        continue;
                    chromatic |= p[0] != p[1] || p[1] != p[2];
                    samples[0].push_back(.2126F * p[0] + .7152F * p[1] + .0722F * p[2]);
                    samples[1].push_back(p[0] - p[1]);
                    samples[2].push_back(p[2] - p[1]);
                }
            if (samples[0].size() < std::max(32U, count / 2))
                continue;
            const float l = median(samples[0]);
            cells.push_back({Sky::basis((2.F * i + 1) / n - 1, (2.F * j + 1) / n - 1),
                             {l, median(samples[1]), median(samples[2])}});
            for (float& v : samples[0])
                v = std::abs(v - l);
            deviations.push_back(median(samples[0]));
        }
    if ((!spectral && !chromatic) || cells.empty())
        return {};
    Sky flat;
    flat.enabled = true;
    for (int c = 0; c < 3; ++c) {
        auto& v = samples[c];
        v.clear();
        for (auto& cell : cells)
            v.push_back(cell.value[c]);
        flat.coefficients[0][c] = median(v);
    }
    flat.level = flat.coefficients[0][0];
    flat.cellsUsed = cells.size();
    flat.noise = 1.4826F * median(deviations);
    if (cells.size() < std::max(36U, n * n / 2))
        return flat;
    Sky sky = flat;
    sky.spatial = true;
    // Limit luminance correction on fields with large diffuse targets.
    sky.limit = std::min(16 * sky.noise, .78F * sky.level);
    // Redescending weights keep the galaxy core and nebulae out of the
    // sky model. Fall back to a constant when spatial support is weak.
    for (int pass = 0; pass < 7; ++pass) {
        Sky::Triple scale{};
        for (auto& v : samples)
            v.clear();
        for (const auto& s : cells) {
            auto predicted = sky.evaluate(s.location);
            for (int c = 0; c < 3; ++c)
                samples[c].push_back(std::abs(s.value[c] - predicted[c]));
        }
        for (int c = 0; c < 3; ++c)
            scale[c] = std::max({1e-8F, sky.noise * .2F, 1.4826F * median(samples[c])});
        unsigned quadrants[4]{};
        for (auto& s : cells) {
            auto predicted = sky.evaluate(s.location);
            float z = 0;
            for (int c = 0; c < 3; ++c)
                z = std::max(z, std::abs(s.value[c] - predicted[c]) / scale[c]);
            s.weight = 1 / (1 + std::pow(z / 2.5F, 4.F));
            if (s.weight > .25F)
                ++quadrants[(s.location[1] > 0) + 2 * (s.location[2] > 0)];
        }
        for (auto q : quadrants)
            if (q < cells.size() / 16)
                return flat;
        if (!sky.fit(cells))
            return flat;
    }
    return sky;
}
} // namespace photonstack::preview
