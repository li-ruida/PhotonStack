#include "WideFieldFit.hpp"
#include "SpatialPointIndex.hpp"
#include "TransformGeometry.hpp"

#include <numeric>

namespace photonstack::registration {
namespace {

constexpr int columns = FieldConfidence::columns;
constexpr int rows = FieldConfidence::rows;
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

DistortionValidation validatePositions(std::span<const MatchedStarPair> stars,
                                       std::span<const std::pair<float, float>> predictions,
                                       std::uint32_t width, std::uint32_t height) {
    std::vector<float> all, edges;
    for (std::size_t i = 0; i < stars.size(); ++i) {
        const auto& pair = stars[i];
        const float error = std::hypot(predictions[i].first - pair.moving.x, predictions[i].second - pair.moving.y);
        if (!std::isfinite(error)) return {};
        all.push_back(error);
        if (isOuterField(pair.reference, width, height)) edges.push_back(error);
    }
    if (all.size() < 24 || edges.size() < 10) return {};
    return {.stars = all.size(), .edgeStars = edges.size(), .p90 = percentile90(all), .edgeP90 = percentile90(edges)};
}

DistortionValidation validate(const DistortionTransform& transform, std::span<const MatchedStarPair> stars,
                             std::uint32_t width, std::uint32_t height) {
    return validatePositions(stars, distortionSourcePositions(transform, width, height, stars), width, height);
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
        return {std::move(model), inliers.size(), local, std::move(heldOut)};

    model.controlPoints.clear();
    return {std::move(model), inliers.size(), smooth, std::move(heldOut)};
}

namespace {
constexpr int patchRadius = 5;
constexpr int shortSearch = 4;
constexpr int extendedSearch = 12;
constexpr int patchSide = 2 * patchRadius + 1;

float greenPixel(const ImageBuffer& image, int x, int y) {
    return image.pixels[(std::size_t(y) * image.width + x) * image.channels + (image.channels >= 3 ? 1 : 0)];
}

struct PatchMatch {
    float score = -1, dx = 0, dy = 0;
    bool good = false;
};

template <int shiftRadius = shortSearch>
PatchMatch matchPatch(const ImageBuffer& reference, const ImageBuffer& moving, int x, int y, float sx, float sy) {
    constexpr int searchSide = patchSide + 2 * shiftRadius;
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
    if (power <= 0) return {};
    float best = -1;
    constexpr int side = 2 * shiftRadius + 1;
    std::array<float, side * side> scores;
    scores.fill(-1);
    int peak = 0;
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
        const int k = (dy + shiftRadius) * side + dx + shiftRadius;
        scores[k] = correlation;
        if (correlation > best) { best = correlation; peak = k; }
    }
    const int dx = peak % side - shiftRadius, dy = peak / side - shiftRadius;
    if (best < .64F || std::abs(dx) == shiftRadius || std::abs(dy) == shiftRadius) return {};
    const auto offset = [&](int step) {
        const float l = scores[peak - step], r = scores[peak + step];
        return std::clamp(.5F * (r - l) / std::max(1.e-5F, 2 * best - l - r), -.5F, .5F);
    };
    return {best, dx + offset(1), dy + offset(side), dx * dx + dy * dy <= 4};
}

int tileIndex(const Star& star, const ImageBuffer& image) {
    return std::clamp(int(star.y / image.height * rows), 0, rows - 1) * columns +
           std::clamp(int(star.x / image.width * columns), 0, columns - 1);
}

bool inside(const ImageBuffer& image, float x, float y, int search = shortSearch) {
    const int margin = patchRadius + search + 1;
    return x >= margin && y >= margin && x < int(image.width) - margin && y < int(image.height) - margin;
}

// Large displacements can mean a different star. Require three other nearby
// patches with consistent motion before allowing one to bend the local warp.
bool supportedOffset(const LocalAlignmentControlPoint& p, std::span<const LocalAlignmentControlPoint> points,
                     float radius) {
    if (std::max(std::abs(p.dx), std::abs(p.dy)) < shortSearch - .5F) return true;
    const float tolerance = std::clamp(.5F * std::hypot(p.dx, p.dy), 1.5F, 4.F);
    int neighbors = 0;
    for (const auto& q : points) {
        const float dx = p.x - q.x, dy = p.y - q.y;
        const float distance2 = dx * dx + dy * dy;
        if (distance2 < patchSide * patchSide || distance2 > radius * radius) continue;
        if (std::hypot(p.dx - q.dx, p.dy - q.dy) < tolerance && ++neighbors >= 3) return true;
    }
    return false;
}

} // namespace

// Use independent image patches to avoid following biased centroids of trailed
// stars. Control points are relative to the polynomial, never a second resample.

void refinePatches(const ImageBuffer& reference, const ImageBuffer& moving, std::span<const Star> stars,
                   WideFieldFit& fit) {
    auto& model = fit.transform;
    auto& validation = fit.validation;
    if (!model.usePolynomial || !validation.stars) return;
    auto candidate = model;
    candidate.controlPoints.clear();
    std::array<int, columns * rows> counts{};
    std::vector<LocalAlignmentControlPoint> proposed;
    for (std::size_t i = 0; i < stars.size(); ++i) {
        if (i % 4 == 0) continue;
        Star s = stars[i];
        s.x = std::round(s.x);
        s.y = std::round(s.y);
        if (!inside(reference, s.x, s.y)) continue;
        auto& count = counts[tileIndex(s, reference)];
        if (count >= 12) continue;
        const auto [x, y] = smoothSource(candidate, s, reference.width, reference.height);
        if (!inside(moving, x, y)) continue;
        auto m = matchPatch(reference, moving, int(s.x), int(s.y), x, y);
        // Outer-field distortion can exceed the local search window. Retry
        // failed training patches only. Keep validation on the short window.
        if (m.score < 0 && inside(moving, x, y, extendedSearch))
            m = matchPatch<extendedSearch>(reference, moving, int(s.x), int(s.y), x, y);
        if (m.score < .78F) continue;
        proposed.push_back({s.x, s.y, m.dx, m.dy});
        ++count;
    }
    const float radius = std::max(48.F, std::max(reference.width, reference.height) / 16.F);
    counts.fill(0);
    for (const auto& p : proposed) {
        if (!supportedOffset(p, proposed, radius)) continue;
        candidate.controlPoints.push_back(p);
        ++counts[tileIndex({.x = p.x, .y = p.y}, reference)];
    }
    if (std::count_if(counts.begin(), counts.end(), [](int n) { return n >= 4; }) < 32) return;
    DistortionValidation trial;
    validateDistortionPatches(reference, moving, stars, candidate, trial, fit.heldOut);
    if (trial.stars && trial.p90 <= 2.5F && trial.edgeP90 <= 2.8F &&
        trial.patches >= 64 && trial.edgePatches >= 24 &&
        trial.patchAgreement >= validation.patchAgreement - .003F &&
        trial.edgePatchAgreement >= validation.edgePatchAgreement - .003F &&
        trial.patchError + .01F < validation.patchError && trial.edgePatchError <= validation.edgePatchError) {
        model = std::move(candidate);
        trial.refined = true;
        validation = trial;
    }
}

void validateDistortionPatches(const ImageBuffer& reference, const ImageBuffer& moving,
                               std::span<const Star> stars, const DistortionTransform& transform,
                               DistortionValidation& validation, std::span<const MatchedStarPair> heldOut) {
    if (stars.size() < 400 || reference.width != moving.width || reference.height != moving.height) return;
    std::array<int, columns * rows> sampled{};
    std::vector<MatchedStarPair> patches;
    for (std::size_t i = 0; i < stars.size(); i += 4) {
        Star star = stars[i];
        star.x = std::round(star.x);
        star.y = std::round(star.y);
        if (star.x < patchRadius || star.x >= reference.width - patchRadius ||
            star.y < patchRadius || star.y >= reference.height - patchRadius) continue;
        auto& count = sampled[tileIndex(star, reference)];
        if (count >= 4) continue;
        ++count;
        patches.push_back({.reference = star});
    }
    // Building the inverse grid is much more expensive than projecting stars.
    // Share a single grid between the patch and centroid checks.
    const auto patchCount = patches.size();
    patches.insert(patches.end(), heldOut.begin(), heldOut.end());
    const auto positions = distortionSourcePositions(transform, reference.width, reference.height, patches);
    if (!heldOut.empty())
        validation = validatePositions(heldOut, std::span(positions).subspan(patchCount), reference.width, reference.height);
    std::size_t good = 0, goodEdges = 0;
    std::array<float, columns * rows> quality{};
    sampled.fill(0);
    for (std::size_t i = 0; i < patchCount; ++i) {
        const auto star = patches[i].reference;
        const auto [x, y] = positions[i];
        if (!inside(moving, x, y)) continue;
        const auto match = matchPatch(reference, moving, int(star.x), int(star.y), x, y);
        const float error = match.score < .64F ? 3.F : std::min(3.F, std::hypot(match.dx, match.dy));
        const auto tile = tileIndex(star, reference);
        quality[tile] += 1.F / (1.F + 2.F * error * error);
        ++sampled[tile];
        validation.patchError += error;
        ++validation.patches;
        good += match.good;
        if (isOuterField(star, reference.width, reference.height)) {
            ++validation.edgePatches;
            validation.edgePatchError += error;
            goodEdges += match.good;
        }
    }
    if (validation.patches) validation.patchError /= validation.patches;
    if (validation.edgePatches) validation.edgePatchError /= validation.edgePatches;
    if (validation.patches >= 64)
        for (std::size_t i = 0; i < sampled.size(); ++i)
            validation.confidence.values[i] = (.4F + quality[i]) / (1.F + sampled[i]);
    if (validation.patches) validation.patchAgreement = float(good) / validation.patches;
    if (validation.edgePatches) validation.edgePatchAgreement = float(goodEdges) / validation.edgePatches;
}

} // namespace photonstack::registration
