#include "WideFieldFit.hpp"
#include "SpatialPointIndex.hpp"
#include "TransformGeometry.hpp"

#include <numeric>

namespace photonstack::registration {
namespace {

constexpr int columns = 12;
constexpr int rows = 8;
constexpr float binSide = 4.0F;
constexpr int bins = 65;
constexpr float searchRadius = binSide * (bins / 2 - 1);

struct ProjectedStar {
    std::size_t index;
    float x, y;
};

struct LocalOffset {
    bool reliable = false;
    float x = 0;
    float y = 0;
};

LocalOffset findOffset(std::span<const ProjectedStar> stars, const SpatialPointIndex& moving) {
    std::array<float, bins * bins> votes{};
    for (const auto& star : stars) {
        // Reserve every fourth reference star before proposing any local matches.
        if (star.index % 4 == 0) continue;
        moving.visit(star.x, star.y, searchRadius, [&](const IndexedPoint& candidate) {
            const float dx = candidate.x - star.x, dy = candidate.y - star.y;
            if (std::abs(dx) > searchRadius || std::abs(dy) > searchRadius) return;
            const float x = dx / binSide + bins / 2, y = dy / binSide + bins / 2;
            const auto ix = static_cast<int>(x), iy = static_cast<int>(y);
            const float tx = x - ix, ty = y - iy;
            votes[iy * bins + ix] += (1 - tx) * (1 - ty);
            votes[iy * bins + ix + 1] += tx * (1 - ty);
            votes[(iy + 1) * bins + ix] += (1 - tx) * ty;
            votes[(iy + 1) * bins + ix + 1] += tx * ty;
        });
    }
    const auto peak = std::max_element(votes.begin(), votes.end());
    const int best = static_cast<int>(peak - votes.begin());
    const int bx = best % bins, by = best / bins;
    float alternative = 0;
    for (int k = 0; k < static_cast<int>(votes.size()); ++k)
        if (std::abs(k % bins - bx) > 2 || std::abs(k / bins - by) > 2)
            alternative = std::max(alternative, votes[k]);
    if (*peak < 2.5F || *peak < 1.6F * alternative) return {};
    return {true, binSide * (bx - bins / 2), binSide * (by - bins / 2)};
}

std::pair<float, float> smoothSource(const DistortionTransform& transform, const Star& star,
                                    std::uint32_t width, std::uint32_t height) {
    const auto [x, y] = inverseSimilarityPoint(star.x, star.y, transform.global);
    const auto [dx, dy] = evaluatePolynomialCorrection(star.x, star.y, width, height,
                                                        transform.polynomialDx, transform.polynomialDy);
    return {x + dx, y + dy};
}

bool isOuterField(const Star& star, std::uint32_t width, std::uint32_t height) {
    const auto x = star.x / width, y = star.y / height;
    return x < .22F || x > .78F || y < .22F || y > .78F;
}

float percentile90(std::vector<float> residuals) {
    const auto at = residuals.begin() + (residuals.size() - 1) * 9 / 10;
    std::nth_element(residuals.begin(), at, residuals.end());
    return *at;
}

DistortionValidation validate(const DistortionTransform& transform, const std::vector<MatchedStarPair>& stars,
                             std::uint32_t width, std::uint32_t height) {
    std::vector<float> all, edges;
    const auto predictions = distortionSourcePositions(transform, width, height, stars);
    for (std::size_t i = 0; i < stars.size(); ++i) {
        const auto& pair = stars[i];
        const float error = std::hypot(predictions[i].first - pair.moving.x, predictions[i].second - pair.moving.y);
        if (!std::isfinite(error)) return {};
        all.push_back(error);
        if (isOuterField(pair.reference, width, height)) edges.push_back(error);
    }
    if (all.size() < 24 || edges.size() < 10) return {};
    return {all.size(), edges.size(), percentile90(all), percentile90(edges)};
}

bool hasWideSupport(const std::array<std::vector<MatchedStarPair>, columns * rows>& tiles) {
    std::array<int, 4> quadrantTiles{};
    for (std::size_t i = 0; i < tiles.size(); ++i)
        if (tiles[i].size() >= 4)
            ++quadrantTiles[2 * (i / columns >= rows / 2) + (i % columns >= columns / 2)];
    return *std::min_element(quadrantTiles.begin(), quadrantTiles.end()) >= 3;
}

} // namespace

WideFieldFit fitWideField(std::span<const Star> reference, std::span<const Star> moving,
                         std::uint32_t width, std::uint32_t height, const DistortionTransform& seed) {
    if (std::min(reference.size(), moving.size()) < 400) return {};
    std::vector<IndexedPoint> points;
    points.reserve(moving.size());
    for (std::size_t i = 0; i < moving.size(); ++i) points.push_back({i, moving[i].x, moving[i].y});
    const SpatialPointIndex index(float(width), float(height), 32, std::move(points));
    std::array<std::vector<ProjectedStar>, columns * rows> tiles;
    for (std::size_t i = 0; i < reference.size(); ++i) {
        const auto& star = reference[i];
        const int col = std::clamp(int(star.x / width * columns), 0, columns - 1);
        const int row = std::clamp(int(star.y / height * rows), 0, rows - 1);
        const auto [x, y] = smoothSource(seed, star, width, height);
        if (x >= -searchRadius && x <= width + searchRadius && y >= -searchRadius && y <= height + searchRadius)
            tiles[row * columns + col].push_back({i, x, y});
    }
    std::array<std::vector<MatchedStarPair>, columns * rows> trainingTiles;
    std::vector<MatchedStarPair> heldOut;
    for (std::size_t cell = 0; cell < tiles.size(); ++cell) {
        const auto offset = findOffset(tiles[cell], index);
        if (!offset.reliable) continue;
        for (const auto& star : tiles[cell]) {
            const auto nearest = index.nearest(star.x + offset.x, star.y + offset.y, 5.0F);
            if (!nearest.found) continue;
            auto& pairs = star.index % 4 == 0 ? heldOut : trainingTiles[cell];
            pairs.push_back({reference[star.index], moving[nearest.index], star.index});
        }
    }
    if (!hasWideSupport(trainingTiles)) return {};

    // Bound the influence of dense galaxy regions and of crowded, blended stars.
    std::vector<MatchedStarPair> training;
    for (auto& tile : trainingTiles) {
        const auto count = std::min<std::size_t>(24, tile.size());
        training.insert(training.end(), tile.begin(), tile.begin() + count);
    }
    DistortionTransform model;
    model.global = seed.global;
    model.influenceRadius = std::clamp(std::max(width, height) / 24.0F, 56.0F, 260.0F);
    std::vector<std::size_t> inliers(training.size());
    std::iota(inliers.begin(), inliers.end(), 0);
    for (const float limit : {5.0F, 3.0F, 2.0F, 1.7F}) {
        const auto fit = fitPolynomialCorrection(training, inliers, model, width, height,
                                                  DistortionTransform::polynomialTermCount);
        if (!fit.ok) return {};
        model.usePolynomial = true;
        model.polynomialDx = fit.dx;
        model.polynomialDy = fit.dy;
        std::erase_if(inliers, [&](std::size_t i) {
            const auto& pair = training[i];
            const auto [x, y] = smoothSource(model, pair.reference, width, height);
            return std::hypot(x - pair.moving.x, y - pair.moving.y) > limit;
        });
        if (inliers.size() < 50) return {};
    }

    // Measure the actual rendered inverse warp on unused stars, including edges.
    const auto smooth = validate(model, heldOut, width, height);
    if (!smooth.stars) return {};
    for (std::size_t i : inliers) {
        const auto& pair = training[i];
        const auto [x, y] = smoothSource(model, pair.reference, width, height);
        model.controlPoints.push_back({pair.reference.x, pair.reference.y, pair.moving.x - x, pair.moving.y - y});
    }
    const auto local = validate(model, heldOut, width, height);
    if (local.stars && local.p90 + .015F < smooth.p90 && local.edgeP90 <= smooth.edgeP90)
        return {std::move(model), inliers.size(), local};

    model.controlPoints.clear();
    return {std::move(model), inliers.size(), smooth};
}

namespace {
constexpr int patchRadius = 5;
constexpr int shiftRadius = 2;
constexpr int patchSide = 2 * patchRadius + 1;
constexpr int searchSide = patchSide + 2 * shiftRadius;

float greenPixel(const ImageBuffer& image, int x, int y) {
    return image.pixels[(std::size_t(y) * image.width + x) * image.channels + (image.channels >= 3 ? 1 : 0)];
}

bool patchAgrees(const ImageBuffer& reference, const ImageBuffer& moving, int x, int y, float sx, float sy) {
    std::array<float, searchSide * searchSide> search;
    const int baseX = static_cast<int>(sx), baseY = static_cast<int>(sy);
    const float fx = sx - baseX, fy = sy - baseY;
    for (int j = 0; j < searchSide; ++j) for (int i = 0; i < searchSide; ++i) {
        const int mx = baseX + i - searchSide / 2, my = baseY + j - searchSide / 2;
        const float top = std::lerp(greenPixel(moving, mx, my), greenPixel(moving, mx + 1, my), fx);
        const float bottom = std::lerp(greenPixel(moving, mx, my + 1), greenPixel(moving, mx + 1, my + 1), fx);
        search[j * searchSide + i] = std::lerp(top, bottom, fy);
    }
    std::array<float, patchSide * patchSide> fixed;
    double mean = 0;
    for (int j = 0; j < patchSide; ++j) for (int i = 0; i < patchSide; ++i) {
        auto& v = fixed[j * patchSide + i];
        v = greenPixel(reference, x + i - patchRadius, y + j - patchRadius);
        mean += v;
    }
    mean /= fixed.size();
    double power = 0;
    for (auto& v : fixed) {
        v -= float(mean);
        power += v * v;
    }
    if (power <= 0) return false;
    float best = -1;
    int displacementSquared = 0;
    for (int dy = -shiftRadius; dy <= shiftRadius; ++dy) for (int dx = -shiftRadius; dx <= shiftRadius; ++dx) {
        double dot = 0, sum = 0, squareSum = 0;
        for (int j = 0; j < patchSide; ++j) for (int i = 0; i < patchSide; ++i) {
            const auto v = search[(j + shiftRadius + dy) * searchSide + i + shiftRadius + dx];
            dot += fixed[j * patchSide + i] * v;
            sum += v;
            squareSum += v * v;
        }
        const double variance = squareSum - sum * sum / fixed.size();
        if (variance <= 0) continue;
        const float correlation = float(dot / std::sqrt(power * variance));
        if (correlation > best) {
            best = correlation;
            displacementSquared = dx * dx + dy * dy;
        }
    }
    return best >= .64F && displacementSquared <= 4;
}
} // namespace

void validateDistortionPatches(const ImageBuffer& reference, const ImageBuffer& moving,
                               std::span<const Star> stars, const DistortionTransform& transform,
                               DistortionValidation& validation) {
    if (stars.size() < 400 || reference.width != moving.width || reference.height != moving.height) return;
    std::array<int, columns * rows> sampled{};
    std::vector<MatchedStarPair> patches;
    for (std::size_t i = 0; i < stars.size(); i += 4) {
        Star star = stars[i];
        star.x = std::round(star.x);
        star.y = std::round(star.y);
        if (star.x < patchRadius || star.x >= reference.width - patchRadius ||
            star.y < patchRadius || star.y >= reference.height - patchRadius) continue;
        auto& count = sampled[std::min(rows - 1, int(star.y / reference.height * rows)) * columns +
                              std::min(columns - 1, int(star.x / reference.width * columns))];
        if (count >= 4) continue;
        ++count;
        patches.push_back({.reference = star});
    }
    const auto positions = distortionSourcePositions(transform, reference.width, reference.height, patches);
    std::size_t good = 0, goodEdges = 0;
    for (std::size_t i = 0; i < patches.size(); ++i) {
        const auto star = patches[i].reference;
        const auto [x, y] = positions[i];
        constexpr int margin = searchSide / 2 + 1;
        if (!std::isfinite(x) || !std::isfinite(y) || x < margin || y < margin ||
            x >= moving.width - margin || y >= moving.height - margin) continue;
        const bool goodPatch = patchAgrees(reference, moving, int(star.x), int(star.y), x, y);
        ++validation.patches;
        good += goodPatch;
        if (isOuterField(star, reference.width, reference.height)) {
            ++validation.edgePatches;
            goodEdges += goodPatch;
        }
    }
    if (validation.patches) validation.patchAgreement = float(good) / validation.patches;
    if (validation.edgePatches) validation.edgePatchAgreement = float(goodEdges) / validation.edgePatches;
}

} // namespace photonstack::registration
