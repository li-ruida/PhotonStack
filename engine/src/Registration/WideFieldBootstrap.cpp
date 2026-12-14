#include "WideFieldFit.hpp"
#include "TransformGeometry.hpp"
#include "../vendor/pocketfft_hdronly.h"

#include <numeric>

namespace photonstack::registration {
namespace {
constexpr int side = 256, half = 28, step = 2, search = 96;
constexpr int center = side / 2;

using Complex = std::complex<float>;
const pocketfft::shape_t size{side, side}, axes{0, 1};
const pocketfft::stride_t realStride{side * sizeof(float), sizeof(float)};
const pocketfft::stride_t complexStride{(side / 2 + 1) * sizeof(Complex), sizeof(Complex)};

float green(const ImageBuffer& image, int x, int y) {
    return image.pixels[(std::size_t(y) * image.width + x) * image.channels + (image.channels >= 3 ? 1 : 0)];
}

float bilinearGreen(const ImageBuffer& image, float x, float y) {
    const int i = int(x), j = int(y);
    if (x < 0 || y < 0 || i >= int(image.width) - 1 || j >= int(image.height) - 1) return 0;
    return std::lerp(std::lerp(green(image, i, j), green(image, i + 1, j), x - i),
                     std::lerp(green(image, i, j + 1), green(image, i + 1, j + 1), x - i), y - j);
}

float starSignal(std::span<const float> image, int i, int stride) {
    // Remove the slowly varying sky without letting hot pixels dominate the correlation.
    return image[i] - .25F * (image[i - 2] + image[i + 2] + image[i - 2 * stride] + image[i + 2 * stride]);
}

struct BootstrapScratch {
    std::vector<float> pixels = std::vector<float>(side * side);
    std::vector<float> fixed = pixels, candidate = pixels, correlation = pixels;
    std::vector<Complex> a = std::vector<Complex>(side * (side / 2 + 1)), b = a;
    std::vector<double> energy = std::vector<double>((side + 1) * (side + 1));
    std::vector<int> coverage = std::vector<int>(energy.size());
};

template <class T>
T rectangleSum(const std::vector<T>& integral, int x, int y) {
    const int l = x - half, r = x + half + 1, t = y - half, b = y + half + 1;
    return integral[b * (side + 1) + r] - integral[b * (side + 1) + l] -
           integral[t * (side + 1) + r] + integral[t * (side + 1) + l];
}

std::optional<MatchedStarPair> matchPatch(const ImageBuffer& reference, const ImageBuffer& moving,
                                         int x, int y, SimilarityTransform seed, BootstrapScratch& work) {
    constexpr int templateSide = 2 * (half + 2) + 1;
    std::array<float, templateSide * templateSide> raw;
    for (int j = 0; j < templateSide; ++j) for (int i = 0; i < templateSide; ++i)
        raw[j * templateSide + i] = green(reference, x + step * (i - half - 2), y + step * (j - half - 2));
    std::fill(work.fixed.begin(), work.fixed.end(), 0.F);
    double power = 0;
    for (int j = -half; j <= half; ++j) for (int i = -half; i <= half; ++i) {
        const float v = starSignal(raw, (j + half + 2) * templateSide + i + half + 2, templateSide);
        const float window = (1.F - .7F * (i * i) / (half * half)) * (1.F - .7F * (j * j) / (half * half));
        work.fixed[(j + center) * side + i + center] = window * v;
        power += v * v;
    }
    if (power <= 0) return std::nullopt;
    const float limit = float(4 * std::sqrt(power / ((2 * half + 1) * (2 * half + 1))));
    power = 0;
    for (float& v : work.fixed) {
        v = std::clamp(v, -limit, limit);
        power += v * v;
    }

    const auto [sx, sy] = inverseSimilarityPoint(float(x), float(y), seed);
    const float cosine = step * std::cos(seed.rotationRadians) / seed.scale;
    const float sine = step * std::sin(seed.rotationRadians) / seed.scale;
    for (int j = 0; j < side; ++j) for (int i = 0; i < side; ++i) {
        const float mx = sx + cosine * (i - center) + sine * (j - center);
        const float my = sy - sine * (i - center) + cosine * (j - center);
        work.pixels[j * side + i] = bilinearGreen(moving, mx, my);
        work.coverage[(j + 1) * (side + 1) + i + 1] = mx >= 5 && my >= 5 &&
            mx < moving.width - 6 && my < moving.height - 6;
    }
    std::fill(work.candidate.begin(), work.candidate.end(), 0.F);
    for (int j = 0; j < side; ++j) {
        double rowEnergy = 0;
        int rowCoverage = 0;
        for (int i = 0; i < side; ++i) {
            const int index = j * side + i;
            const bool interior = i >= 2 && i < side - 2 && j >= 2 && j < side - 2;
            if (interior) work.candidate[index] = std::clamp(starSignal(work.pixels, index, side), -limit, limit);
            const float value = work.candidate[index];
            rowEnergy += value * value;
            const int k = (j + 1) * (side + 1) + i + 1;
            rowCoverage += work.coverage[k];
            work.coverage[k] = rowCoverage + work.coverage[k - side - 1];
            work.energy[k] = rowEnergy + work.energy[k - side - 1];
        }
    }
    pocketfft::r2c(size, realStride, complexStride, axes, true, work.fixed.data(), work.a.data(), 1.F, 1);
    pocketfft::r2c(size, realStride, complexStride, axes, true, work.candidate.data(), work.b.data(), 1.F, 1);
    for (std::size_t i = 0; i < work.a.size(); ++i) work.b[i] *= std::conj(work.a[i]);
    pocketfft::c2r(size, complexStride, realStride, axes, false, work.b.data(), work.correlation.data(), 1.F / (side * side), 1);

    const auto score = [&](int dx, int dy) {
        if (rectangleSum(work.coverage, center + dx, center + dy) != (2 * half + 1) * (2 * half + 1)) return 0.F;
        const double p = rectangleSum(work.energy, center + dx, center + dy);
        return p > 0 ? float(work.correlation[((dy + side) % side) * side + (dx + side) % side] /
                             std::sqrt(power * p)) : 0.F;
    };
    float peak = 0;
    int bestX = 0, bestY = 0;
    for (int dy = -search; dy <= search; ++dy) for (int dx = -search; dx <= search; ++dx) {
        const auto s = score(dx, dy);
        if (s > peak) { peak = s; bestX = dx; bestY = dy; }
    }
    if (peak < .34F || std::abs(bestX) == search || std::abs(bestY) == search) return std::nullopt;
    float alternate = 0;
    for (int dy = -search; dy <= search; ++dy) for (int dx = -search; dx <= search; ++dx)
        if (std::abs(dx - bestX) > 3 || std::abs(dy - bestY) > 3) alternate = std::max(alternate, score(dx, dy));
    if (alternate > .78F * peak) return std::nullopt;
    const auto subpixel = [peak](float l, float r) {
        return std::clamp((r - l) / std::max(.0001F, 2 * (2 * peak - l - r)), -.5F, .5F);
    };
    const float dx = bestX + subpixel(score(bestX - 1, bestY), score(bestX + 1, bestY));
    const float dy = bestY + subpixel(score(bestX, bestY - 1), score(bestX, bestY + 1));
    return MatchedStarPair{{.x = float(x), .y = float(y)}, {.x = sx + cosine * dx + sine * dy, .y = sy - sine * dx + cosine * dy}};
}
} // namespace

std::optional<DistortionTransform> bootstrapWideField(const ImageBuffer& reference, const ImageBuffer& moving,
                                                       SimilarityTransform seed) {
    if (reference.width < 512 || reference.height < 512 || !(seed.scale > 0)) return std::nullopt;
    BootstrapScratch work;
    std::vector<MatchedStarPair> patches;
    constexpr int margin = step * (half + 2);
    for (int j = 0; j < 8; ++j) for (int i = 0; i < 12; ++i) {
        const int x = margin + (2 * i + 1) * (int(reference.width) - 2 * margin - 1) / 24;
        const int y = margin + (2 * j + 1) * (int(reference.height) - 2 * margin - 1) / 16;
        if (auto p = matchPatch(reference, moving, x, y, seed, work)) patches.push_back(*p);
    }
    DistortionTransform model;
    model.global = seed;
    std::vector<std::size_t> inliers(patches.size());
    std::iota(inliers.begin(), inliers.end(), 0);
    for (const float limit : {22.F, 10.F, 7.F}) {
        if (inliers.size() < 20) return std::nullopt;
        const auto fit = fitPolynomialCorrection(patches, inliers, model, reference.width, reference.height,
                                                  DistortionTransform::polynomialTermCount);
        if (!fit.ok) return std::nullopt;
        model.usePolynomial = true;
        model.polynomialDx = fit.dx;
        model.polynomialDy = fit.dy;
        std::erase_if(inliers, [&](std::size_t i) {
            const auto& p = patches[i];
            const auto [x, y] = inverseSimilarityPoint(p.reference.x, p.reference.y, seed);
            const auto [dx, dy] = evaluatePolynomialCorrection(p.reference.x, p.reference.y, reference.width, reference.height,
                                                                 fit.dx, fit.dy);
            return std::hypot(x + dx - p.moving.x, y + dy - p.moving.y) > limit;
        });
    }
    if (inliers.size() < 18) return std::nullopt;
    const auto fit = fitPolynomialCorrection(patches, inliers, model, reference.width, reference.height,
                                              DistortionTransform::polynomialTermCount);
    if (!fit.ok) return std::nullopt;
    model.polynomialDx = fit.dx;
    model.polynomialDy = fit.dy;
    return model;
}

} // namespace photonstack::registration
