#include "Registration/TransformFit.hpp"
#include "Registration/ReferenceCatalogCache.hpp"
#include "Registration/MovingStarCatalog.hpp"
#include "Registration/WideFieldFit.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/Registration.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "Registration/TransformGeometry.hpp"
#include "photonstack/StarCentroid.hpp"

namespace photonstack {

namespace {
using namespace registration;


RegistrationResult registrationError(std::string code, std::string message) {
    RegistrationResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

bool validRegistrationOptions(const RegistrationOptions& options) {
    return std::isfinite(options.matchTolerance) && options.matchTolerance > 0.0F &&
           options.minimumMatches > 0;
}

float distanceSquared(const Star& left, const Star& right) {
    const float dx = left.x - right.x;
    const float dy = left.y - right.y;
    return dx * dx + dy * dy;
}

struct OffsetBin {
    std::vector<Translation> offsets;
};

struct StarDescriptor {
    std::size_t index = 0;
    std::vector<float> distances;
};

// Matching hypotheses share detections from the same pixels and detection options.
// A coarse fit can borrow a brightness-ranked prefix of the dense distortion catalogs.
struct RegistrationCatalogs {
    const ImageBuffer& reference;
    const ImageBuffer* movingPixels;
    std::uint32_t movingWidth, movingHeight;
    std::vector<Star> ownedReferenceStars;
    std::span<const Star> referenceStars;
    std::vector<Star> ownedMovingStars;
    std::span<const Star> movingStars;
    RegistrationResult status;
    detail::ReferenceCatalogCache* cacheState = nullptr;

    std::shared_ptr<const SpatialPointIndex> referenceGrid(float tolerance) const {
        if (cacheState) return cacheState->index(reference, referenceStars, tolerance);
        return detail::ReferenceCatalogCache::build(reference, referenceStars, tolerance);
    }

    RegistrationCatalogs(const RegistrationCatalogs& dense, std::size_t limit)
        : reference(dense.reference), movingPixels(dense.movingPixels),
          movingWidth(dense.movingWidth), movingHeight(dense.movingHeight),
          referenceStars(dense.referenceStars.first(std::min(limit, dense.referenceStars.size()))),
          movingStars(dense.movingStars.first(std::min(limit, dense.movingStars.size()))), status(dense.status),
          cacheState(dense.cacheState) {}

    RegistrationCatalogs(const ImageBuffer& ref, std::span<const Star> first, std::span<const Star> second,
                         std::uint32_t width, std::uint32_t height, detail::ReferenceCatalogCache* cache)
        : reference(ref), movingPixels(nullptr), movingWidth(width), movingHeight(height),
          referenceStars(first), movingStars(second), cacheState(cache) { status.ok = true; }

    RegistrationCatalogs(const ImageBuffer& ref, const ImageBuffer& moving, const RegistrationOptions& options,
                         const StarDetectionResult* prepared = nullptr, detail::ReferenceCatalogCache* cache = nullptr)
        : reference(ref), movingPixels(&moving), movingWidth(moving.width), movingHeight(moving.height), cacheState(cache) {
        const bool referenceValid = prepared && prepared->ok ? validImageStructure(reference) : validImageBuffer(reference);
        if (!referenceValid || !validImageBuffer(moving) || reference.channels != moving.channels) {
            status = registrationError("ImageBufferInvalid", "Reference and moving images must be finite matching buffers");
            return;
        }
        if (!validRegistrationOptions(options)) {
            status = registrationError("ArgumentInvalid", "Registration options are outside valid ranges");
            return;
        }
        if (prepared) {
            if (!prepared->ok) {
                status = registrationError(prepared->errorCode, prepared->message);
                return;
            }
            // The separated catalogue is brightness-ranked before truncation.
            // A dense distortion reference supplies the identical coarse prefix.
            referenceStars = std::span(prepared->stars).first(std::min(prepared->stars.size(), options.starDetection.maxStars));
        } else {
            auto first = StarDetector().detect(reference, options.starDetection);
            if (!first.ok) {
                status = registrationError(first.errorCode, first.message);
                return;
            }
            ownedReferenceStars = std::move(first.stars);
            referenceStars = ownedReferenceStars;
        }
        auto second = StarDetector().detect(moving, options.starDetection);
        if (!second.ok) {
            status = registrationError(second.errorCode, second.message);
            return;
        }
        ownedMovingStars = std::move(second.stars);
        movingStars = ownedMovingStars;
        status.ok = true;
    }
};

std::vector<StarDescriptor> buildStarDescriptors(std::span<const Star> stars, std::size_t neighborCount) {
    std::vector<StarDescriptor> descriptors;
    if (neighborCount == 0 || stars.size() <= neighborCount) return descriptors;
    descriptors.reserve(stars.size());
    std::vector<float> distances;
    distances.reserve(stars.size() - 1);
    for (std::size_t index = 0; index < stars.size(); ++index) {
        distances.clear();
        for (std::size_t other = 0; other < stars.size(); ++other) {
            if (other == index) {
                continue;
            }
            distances.push_back(distanceSquared(stars[index], stars[other]));
        }
        const auto end = distances.begin() + static_cast<std::ptrdiff_t>(neighborCount);
        std::partial_sort(distances.begin(), end, distances.end());
        std::vector<float> neighbors(distances.begin(), end);
        for (auto& distance : neighbors) distance = std::sqrt(distance);
        const float normalizer = std::max(1.0e-6F, neighbors.back());
        for (auto& distance : neighbors) {
            distance /= normalizer;
        }
        descriptors.push_back({.index = index, .distances = std::move(neighbors)});
    }
    return descriptors;
}

float descriptorScore(const StarDescriptor& left, const StarDescriptor& right) {
    if (left.distances.size() != right.distances.size() || left.distances.empty()) {
        return std::numeric_limits<float>::max();
    }
    float score = 0.0F;
    for (std::size_t index = 0; index < left.distances.size(); ++index) {
        score += std::fabs(left.distances[index] - right.distances[index]);
    }
    return score / static_cast<float>(left.distances.size());
}

RegistrationResult detectDescriptorMatchedPairs(const RegistrationCatalogs& catalogs,
                                               std::vector<MatchedStarPair>& pairs) {
    const detail::StageScope timer(detail::Stage::Matching);
    const auto& referenceStars = catalogs.referenceStars;
    const auto& movingStars = catalogs.movingStars;
    if (referenceStars.size() < 6 || movingStars.size() < 6) {
        return registrationError("RegistrationInsufficientStars", "Descriptor matching needs at least six stars");
    }

    const std::size_t starLimit = std::min<std::size_t>(180, std::min(referenceStars.size(), movingStars.size()));

    const std::size_t neighborCount = std::min<std::size_t>(6, starLimit - 1);
    const auto referenceDescriptors = buildStarDescriptors(std::span(referenceStars).first(starLimit), neighborCount);
    const auto movingDescriptors = buildStarDescriptors(std::span(movingStars).first(starLimit), neighborCount);
    if (referenceDescriptors.empty() || movingDescriptors.empty()) {
        return registrationError("RegistrationInsufficientStars", "Descriptor matching could not build star neighborhoods");
    }

    std::vector<int> movingBestReference(movingDescriptors.size(), -1);
    std::vector<float> movingBestScore(movingDescriptors.size(), std::numeric_limits<float>::max());
    std::vector<int> referenceBestMoving(referenceDescriptors.size(), -1);
    std::vector<float> referenceBestScore(referenceDescriptors.size(), std::numeric_limits<float>::max());

    for (std::size_t movingIndex = 0; movingIndex < movingDescriptors.size(); ++movingIndex) {
        for (std::size_t referenceIndex = 0; referenceIndex < referenceDescriptors.size(); ++referenceIndex) {
            const float score = descriptorScore(movingDescriptors[movingIndex], referenceDescriptors[referenceIndex]);
            if (score < movingBestScore[movingIndex]) {
                movingBestScore[movingIndex] = score;
                movingBestReference[movingIndex] = static_cast<int>(referenceIndex);
            }
            if (score < referenceBestScore[referenceIndex]) {
                referenceBestScore[referenceIndex] = score;
                referenceBestMoving[referenceIndex] = static_cast<int>(movingIndex);
            }
        }
    }

    pairs.clear();
    for (std::size_t movingIndex = 0; movingIndex < movingDescriptors.size(); ++movingIndex) {
        const int referenceIndex = movingBestReference[movingIndex];
        if (referenceIndex < 0 || referenceBestMoving[static_cast<std::size_t>(referenceIndex)] != static_cast<int>(movingIndex)) {
            continue;
        }
        if (movingBestScore[movingIndex] > 0.055F) {
            continue;
        }
        const auto& referenceDescriptor = referenceDescriptors[static_cast<std::size_t>(referenceIndex)];
        const auto& movingDescriptor = movingDescriptors[movingIndex];
        pairs.push_back({
            .reference = referenceStars[referenceDescriptor.index],
            .moving = movingStars[movingDescriptor.index],
        });
    }

    if (pairs.empty()) {
        return registrationError("RegistrationNoMatches", "No descriptor-matched stars were found");
    }

    RegistrationResult result;
    result.ok = true;
    result.matches = pairs.size();
    result.detectedReferenceStars = starLimit;
    result.detectedMovingStars = starLimit;
    const auto denominator = starLimit;
    result.inlierRatio = static_cast<float>(pairs.size()) / static_cast<float>(denominator);
    return result;
}

RegistrationResult detectSimilarityProjectedPairs(const RegistrationCatalogs& catalogs,
                                                  const RegistrationOptions& options, SimilarityTransform transform,
                                                  std::vector<MatchedStarPair>& pairs, bool firstIndexOnTie = false) {
    const detail::StageScope timer(detail::Stage::Matching);
    const auto& referenceStars = catalogs.referenceStars;
    const auto& movingStars = catalogs.movingStars;
    if (referenceStars.empty() || movingStars.empty()) {
        return registrationError("RegistrationInsufficientStars", "Both images need at least one detected star");
    }

    const float toleranceSquared = options.matchTolerance * options.matchTolerance;
    const auto referencePointIndex = catalogs.referenceGrid(options.matchTolerance);
    std::vector<IndexedPoint> projectedMovingPoints;
    projectedMovingPoints.reserve(movingStars.size());
    for (std::size_t movingIndex = 0; movingIndex < movingStars.size(); ++movingIndex) {
        const auto projected = applySimilarityToStar(movingStars[movingIndex], transform);
        projectedMovingPoints.push_back({.index = movingIndex, .x = projected.x, .y = projected.y});
    }

    const SpatialPointIndex movingPointIndex(
        static_cast<float>(catalogs.reference.width), static_cast<float>(catalogs.reference.height), options.matchTolerance, std::move(projectedMovingPoints));

    pairs.clear();
    std::vector<int> referenceAssignments(referenceStars.size(), -1);
    for (std::size_t movingIndex = 0; movingIndex < movingStars.size(); ++movingIndex) {
        const auto& movingStar = movingStars[movingIndex];
        const auto projectedMoving = applySimilarityToStar(movingStar, transform);
        const auto bestReference = referencePointIndex->nearest(projectedMoving.x, projectedMoving.y, options.matchTolerance, firstIndexOnTie);
        const std::size_t bestReferenceIndex = bestReference.index;
        const float bestDistance = bestReference.distanceSquared;
        if (!bestReference.found || bestDistance > toleranceSquared) {
            continue;
        }

        const auto reciprocalMoving = movingPointIndex.nearest(
            referenceStars[bestReferenceIndex].x, referenceStars[bestReferenceIndex].y, options.matchTolerance, firstIndexOnTie);
        if (!reciprocalMoving.found || reciprocalMoving.index != movingIndex) {
            continue;
        }

        const int currentAssignment = referenceAssignments[bestReferenceIndex];
        if (currentAssignment < 0) {
            referenceAssignments[bestReferenceIndex] = static_cast<int>(pairs.size());
            pairs.push_back({.reference = referenceStars[bestReferenceIndex], .moving = movingStar, .referenceIndex = bestReferenceIndex});
            continue;
        }

        const auto assignedProjection = applySimilarityToStar(pairs[static_cast<std::size_t>(currentAssignment)].moving, transform);
        const float assignedDistance = distanceSquared(pairs[static_cast<std::size_t>(currentAssignment)].reference, assignedProjection);
        if (bestDistance < assignedDistance) {
            pairs[static_cast<std::size_t>(currentAssignment)] = {
                .reference = referenceStars[bestReferenceIndex],
                .moving = movingStar,
                .referenceIndex = bestReferenceIndex,
            };
        }
    }

    if (pairs.empty()) {
        return registrationError("RegistrationNoMatches", "No locally matched stars were found");
    }

    RegistrationResult result;
    result.ok = true;
    result.matches = pairs.size();
    result.detectedReferenceStars = referenceStars.size();
    result.detectedMovingStars = movingStars.size();
    const auto denominator = std::max<std::size_t>(1, std::min(referenceStars.size(), movingStars.size()));
    result.inlierRatio = static_cast<float>(pairs.size()) / static_cast<float>(denominator);
    return result;
}

RegistrationResult detectMatchedPairs(const RegistrationCatalogs& catalogs, const RegistrationOptions& options,
                                      Translation prealign, std::vector<MatchedStarPair>& pairs) {
    return detectSimilarityProjectedPairs(catalogs, options,
        {.scale = 1, .rotationRadians = 0, .dx = prealign.dx, .dy = prealign.dy}, pairs, true);
}

bool refineSimilarityCentroids(const RegistrationCatalogs& catalogs,
                               const RegistrationOptions& options, SimilarityFit& fit,
                               std::size_t& matchCount, std::vector<std::array<float, 4>>& acceptedPairs) {
    const auto& reference = catalogs.reference;
    const auto& moving = *catalogs.movingPixels;
    RegistrationOptions local = options;
    local.matchTolerance = std::max(4.0F, options.matchTolerance * 2);
    std::vector<MatchedStarPair> candidates;
    if (!detectSimilarityProjectedPairs(catalogs, local, fit.transform, candidates).ok) return false;
    // Bound the cost and avoid letting a dense region dominate the transform.
    constexpr int grid = 8, perCell = 6;
    std::array<int, grid * grid> cellCounts{};
    std::vector<MatchedStarPair> pairs;
    for (auto pair : candidates) {
        const int cellX = std::clamp(static_cast<int>(pair.reference.x / reference.width * grid), 0, grid - 1);
        const int cellY = std::clamp(static_cast<int>(pair.reference.y / reference.height * grid), 0, grid - 1);
        auto& count = cellCounts[cellY * grid + cellX];
        if (count >= perCell) continue;
        const auto a = catalogs.cacheState && !catalogs.cacheState->entries.empty()
            ? catalogs.cacheState->get(reference, pair.reference, pair.referenceIndex)
            : fitStarCentroid(reference, pair.reference.x, pair.reference.y);
        if (!a.ok) continue;
        const auto b = fitStarCentroid(moving, pair.moving.x, pair.moving.y);
        if (!b.ok) continue;
        pair.reference.x = a.x; pair.reference.y = a.y;
        pair.moving.x = b.x; pair.moving.y = b.y;
        if (similarityResidual(pair, fit.transform) > local.matchTolerance) continue;
        pairs.push_back(pair); ++count;
    }
    const auto required = std::max<std::size_t>(12, options.minimumMatches);
    if (pairs.size() < required) return false;
    std::vector<std::size_t> inliers(pairs.size());
    for (std::size_t j = 0; j < pairs.size(); ++j) inliers[j] = j;
    const auto median = [](std::vector<float> values) {
        const auto middle = values.begin() + values.size() / 2;
        std::nth_element(values.begin(), middle, values.end());
        return *middle;
    };
    SimilarityFit refined;
    for (int iteration = 0; iteration < 8; ++iteration) {
        refined = fitSimilarityTransform(pairs, inliers);
        if (!refined.ok) return false;
        std::vector<float> residuals;
        for (const auto j : inliers) residuals.push_back(similarityResidual(pairs[j], refined.transform));
        const float center = median(residuals);
        for (auto& r : residuals) r = std::abs(r - center);
        const float limit = std::min(options.matchTolerance, std::max(.20F, center + 4 * 1.4826F * median(residuals)));
        std::vector<std::size_t> next;
        for (const auto j : inliers)
            if (similarityResidual(pairs[j], refined.transform) <= limit) next.push_back(j);
        if (next.size() < required) return false;
        if (next == inliers) break;
        inliers = std::move(next);
    }
    refined = fitSimilarityTransform(pairs, inliers);
    if (!refined.ok || refined.rms > .75F) return false;
    // Reject poorly distributed solutions, even when their fit residual is small.
    double sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0, oldError = 0;
    for (const auto j : inliers) {
        const double x = pairs[j].reference.x / reference.width;
        const double y = pairs[j].reference.y / reference.height;
        sx += x; sy += y; sxx += x*x; syy += y*y; sxy += x*y;
        const double residual = similarityResidual(pairs[j], fit.transform);
        oldError += residual * residual;
    }
    const double n = inliers.size(), xx = sxx/n - sx*sx/(n*n), yy = syy/n - sy*sy/(n*n);
    const double xy = sxy/n - sx*sy/(n*n);
    if ((xx + yy)/2 - std::hypot((xx - yy)/2, xy) < .0025 ||
        refined.rms * refined.rms > oldError/n + 1e-6) return false;
    fit = refined; matchCount = inliers.size();
    for (const auto& pair : pairs) acceptedPairs.push_back({pair.reference.x, pair.reference.y,
                                                          pair.moving.x, pair.moving.y});
    return true;
}

float centroidMedian(std::vector<float> values) {
    const auto middle = values.begin() + values.size() / 2;
    std::nth_element(values.begin(), middle, values.end());
    if (values.size() % 2) return *middle;
    return (*middle + *std::max_element(values.begin(), middle)) * .5F;
}

bool centroidSpatialSupport(const std::vector<MatchedStarPair>& pairs, const std::vector<std::size_t>& indices,
                            const ImageBuffer& reference) {
    double sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0;
    for (const auto j : indices) {
        const double x = pairs[j].reference.x / reference.width;
        const double y = pairs[j].reference.y / reference.height;
        sx += x; sy += y; sxx += x*x; syy += y*y; sxy += x*y;
    }
    const double n = indices.size(), xx = sxx/n - sx*sx/(n*n), yy = syy/n - sy*sy/(n*n);
    const double xy = sxy/n - sx*sy/(n*n);
    return (xx + yy)/2 - std::hypot((xx - yy)/2, xy) >= .0025;
}

AffineFit fitCentroidModel(const std::vector<MatchedStarPair>& pairs, std::vector<std::size_t>& inliers,
                          bool affine, std::size_t required, float tolerance, const ImageBuffer& reference) {
    const auto solve = [&]() {
        if (affine) return fitAffineTransform(pairs, inliers);
        const auto fit = fitSimilarityTransform(pairs, inliers);
        return AffineFit{.ok = fit.ok, .transform = fit.affine, .rms = fit.rms};
    };
    for (int iteration = 0; iteration < 8; ++iteration) {
        if (inliers.size() < required || !centroidSpatialSupport(pairs, inliers, reference)) return {};
        const auto fit = solve();
        if (!fit.ok || !std::isfinite(fit.rms)) return {};
        std::vector<float> residuals;
        for (const auto j : inliers) residuals.push_back(affineResidual(pairs[j], fit.transform));
        const float center = centroidMedian(residuals);
        for (auto& r : residuals) r = std::abs(r - center);
        const float limit = std::min(tolerance, std::max(.20F, center + 4 * 1.4826F * centroidMedian(residuals)));
        std::vector<std::size_t> next;
        for (const auto j : inliers)
            if (affineResidual(pairs[j], fit.transform) <= limit) next.push_back(j);
        if (next == inliers) break;
        inliers = std::move(next);
    }
    if (inliers.size() < required || !centroidSpatialSupport(pairs, inliers, reference)) return {};
    auto fit = solve();
    if (!fit.ok || !std::isfinite(fit.rms) || fit.rms > .75F || !plausibleAffineTransform(fit.transform)) return {};
    return fit;
}

void selectCentroidAffine(const ImageBuffer& reference, const ImageBuffer& moving,
                          const RegistrationOptions& options, RegistrationResult& result) {
    // Keep the refined similarity unless independent folds support extra degrees
    // of freedom. Neither model sees its validation stars during its fit.
    const auto required = std::max<std::size_t>(24, options.minimumMatches);
    if (!result.usedCentroidRefinement || result.centroidRefinementPairs.size() < required) return;
    std::vector<MatchedStarPair> pairs;
    for (const auto& p : result.centroidRefinementPairs)
        pairs.push_back({.reference = {.x = p[0], .y = p[1]}, .moving = {.x = p[2], .y = p[3]}});
    std::vector<float> similarityErrors(pairs.size()), affineErrors(pairs.size());
    for (std::size_t fold = 0; fold < 2; ++fold) {
        std::vector<std::size_t> training;
        for (std::size_t j = fold; j < pairs.size(); j += 2) training.push_back(j);
        auto affineTraining = training;
        const auto minimumTraining = std::max<std::size_t>(12, (options.minimumMatches + 1) / 2);
        const auto similarity = fitCentroidModel(pairs, training, false, minimumTraining,
                                                options.matchTolerance, reference);
        const auto affine = fitCentroidModel(pairs, affineTraining, true, minimumTraining,
                                            options.matchTolerance, reference);
        if (!similarity.ok || !affine.ok) return;
        for (std::size_t j = 1 - fold; j < pairs.size(); j += 2) {
            similarityErrors[j] = affineResidual(pairs[j], similarity.transform);
            affineErrors[j] = affineResidual(pairs[j], affine.transform);
        }
    }
    const float center = centroidMedian(similarityErrors);
    auto deviations = similarityErrors;
    for (auto& r : deviations) r = std::abs(r - center);
    const double cap = std::max(.20F, center + 3 * 1.4826F * centroidMedian(deviations));
    std::array<double, 2> similarityScore{}, affineScore{};
    for (std::size_t j = 0; j < pairs.size(); ++j) {
        const double s = std::min<double>(similarityErrors[j], cap);
        const double a = std::min<double>(affineErrors[j], cap);
        similarityScore[j % 2] += s*s; affineScore[j % 2] += a*a;
    }
    const double s = similarityScore[0] + similarityScore[1], a = affineScore[0] + affineScore[1];
    if (s <= 1e-12) return;
    result.centroidAffineValidationRatio = static_cast<float>(a / s);
    // Require both folds to improve, a meaningful relative improvement, and
    // more than numerical/sub-millipixel changes in otherwise exact fits.
    if (a >= .95 * s || (s - a) / pairs.size() < 1e-5 ||
        affineScore[0] >= similarityScore[0] || affineScore[1] >= similarityScore[1]) return;
    std::vector<std::size_t> inliers(pairs.size());
    for (std::size_t j = 0; j < pairs.size(); ++j) inliers[j] = j;
    const auto fit = fitCentroidModel(pairs, inliers, true, required, options.matchTolerance, reference);
    if (!fit.ok) return;
    // This is a fine correction, not a second coarse registration. Bound its
    // extrapolation at all corners, not only where bright stars were fitted.
    const auto& b = result.affine;
    const auto& t = fit.transform;
    for (const float x : {0.F, static_cast<float>(moving.width - 1)})
        for (const float y : {0.F, static_cast<float>(moving.height - 1)}) {
            const double correction = std::hypot((t.a-b.a)*x + (t.b-b.b)*y + t.dx-b.dx,
                                                  (t.c-b.c)*x + (t.d-b.d)*y + t.dy-b.dy);
            if (!std::isfinite(correction) || correction > std::max(4.F, 2 * options.matchTolerance)) return;
        }
    result.affine = fit.transform;
    populateSimilaritySummary(result, result.affine);
    result.matches = inliers.size();
    result.inlierRatio = static_cast<float>(result.matches) /
        std::max<std::size_t>(1, std::min(result.detectedReferenceStars, result.detectedMovingStars));
    result.centroidRefinementRms = fit.rms;
    result.usedCentroidAffine = true;
}

RegistrationResult detectProjectiveProjectedPairs(const RegistrationCatalogs& catalogs,
                                                  const RegistrationOptions& options, ProjectiveTransform transform,
                                                  std::vector<MatchedStarPair>& pairs) {
    const detail::StageScope timer(detail::Stage::Matching);
    const auto& referenceStars = catalogs.referenceStars;
    const auto& movingStars = catalogs.movingStars;
    if (referenceStars.empty() || movingStars.empty()) {
        return registrationError("RegistrationInsufficientStars", "Both images need at least one detected star");
    }

    const float toleranceSquared = options.matchTolerance * options.matchTolerance;
    const auto referencePointIndex = catalogs.referenceGrid(options.matchTolerance);
    std::vector<IndexedPoint> projectedMovingPoints;
    projectedMovingPoints.reserve(movingStars.size());
    for (std::size_t movingIndex = 0; movingIndex < movingStars.size(); ++movingIndex) {
        const auto projected = applyProjectiveToStar(movingStars[movingIndex], transform);
        if (!std::isfinite(projected.x) || !std::isfinite(projected.y)) {
            continue;
        }
        projectedMovingPoints.push_back({.index = movingIndex, .x = projected.x, .y = projected.y});
    }

    const SpatialPointIndex movingPointIndex(
        static_cast<float>(catalogs.reference.width), static_cast<float>(catalogs.reference.height), options.matchTolerance, std::move(projectedMovingPoints));

    pairs.clear();
    std::vector<int> referenceAssignments(referenceStars.size(), -1);
    for (std::size_t movingIndex = 0; movingIndex < movingStars.size(); ++movingIndex) {
        const auto& movingStar = movingStars[movingIndex];
        const auto projectedMoving = applyProjectiveToStar(movingStar, transform);
        if (!std::isfinite(projectedMoving.x) || !std::isfinite(projectedMoving.y)) {
            continue;
        }
        const auto bestReference = referencePointIndex->nearest(projectedMoving.x, projectedMoving.y, options.matchTolerance);
        const std::size_t bestReferenceIndex = bestReference.index;
        const float bestDistance = bestReference.distanceSquared;
        if (!bestReference.found || bestDistance > toleranceSquared) {
            continue;
        }

        const auto reciprocalMoving = movingPointIndex.nearest(
            referenceStars[bestReferenceIndex].x, referenceStars[bestReferenceIndex].y, options.matchTolerance);
        if (!reciprocalMoving.found || reciprocalMoving.index != movingIndex) {
            continue;
        }

        const int currentAssignment = referenceAssignments[bestReferenceIndex];
        if (currentAssignment < 0) {
            referenceAssignments[bestReferenceIndex] = static_cast<int>(pairs.size());
            pairs.push_back({.reference = referenceStars[bestReferenceIndex], .moving = movingStar});
            continue;
        }

        const auto assignedProjection = applyProjectiveToStar(pairs[static_cast<std::size_t>(currentAssignment)].moving, transform);
        const float assignedDistance =
            distanceSquared(pairs[static_cast<std::size_t>(currentAssignment)].reference, assignedProjection);
        if (bestDistance < assignedDistance) {
            pairs[static_cast<std::size_t>(currentAssignment)] = {
                .reference = referenceStars[bestReferenceIndex],
                .moving = movingStar,
            };
        }
    }

    if (pairs.empty()) {
        return registrationError("RegistrationNoMatches", "No projective-matched stars were found");
    }

    RegistrationResult result;
    result.ok = true;
    result.matches = pairs.size();
    result.detectedReferenceStars = referenceStars.size();
    result.detectedMovingStars = movingStars.size();
    const auto denominator = std::max<std::size_t>(1, std::min(referenceStars.size(), movingStars.size()));
    result.inlierRatio = static_cast<float>(pairs.size()) / static_cast<float>(denominator);
    return result;
}

// Preserve the old unordered string-key iteration order when equally strong
// offset peaks make the answer depend on the container's tie break.
std::vector<Translation> legacyPeakOffsets(const RegistrationCatalogs& catalogs, float tolerance) {
    std::unordered_map<std::string, OffsetBin> bins;
    bins.reserve(catalogs.referenceStars.size() * catalogs.movingStars.size());
    for (const auto& moving : catalogs.movingStars) {
        for (const auto& reference : catalogs.referenceStars) {
            const float dx = reference.x - moving.x, dy = reference.y - moving.y;
            const int bx = static_cast<int>(std::lround(dx / tolerance));
            const int by = static_cast<int>(std::lround(dy / tolerance));
            bins[std::to_string(bx) + ":" + std::to_string(by)].offsets.push_back({.dx = dx, .dy = dy});
        }
    }
    const OffsetBin* best = nullptr;
    for (const auto& entry : bins)
        if (!best || entry.second.offsets.size() > best->offsets.size()) best = &entry.second;
    return best ? best->offsets : std::vector<Translation>{};
}

// Count packed integer bins without allocating an offset vector/string for
// every candidate pair. Only a true tied maximum needs the legacy tie break.
std::vector<Translation> sparsePeakOffsets(const RegistrationCatalogs& catalogs, float tolerance) {
    const auto key = [&](float dx, float dy) {
        const auto x = static_cast<std::uint32_t>(static_cast<int>(std::lround(dx / tolerance)));
        const auto y = static_cast<std::uint32_t>(static_cast<int>(std::lround(dy / tolerance)));
        return (std::uint64_t(x) << 32) | y;
    };
    std::uint64_t best = 0;
    std::size_t maximum = 0;
    bool tied = false;
    {
        std::unordered_map<std::uint64_t, std::size_t> votes;
        votes.reserve(catalogs.referenceStars.size() * catalogs.movingStars.size());
        for (const auto& m : catalogs.movingStars) for (const auto& r : catalogs.referenceStars) {
            const auto bin = key(r.x - m.x, r.y - m.y);
            const auto count = ++votes[bin];
            if (count > maximum) { best = bin; maximum = count; tied = false; }
            else if (count == maximum) tied = true;
        }
    }
    if (tied) return legacyPeakOffsets(catalogs, tolerance);
    std::vector<Translation> offsets;
    offsets.reserve(maximum);
    for (const auto& m : catalogs.movingStars) for (const auto& r : catalogs.referenceStars) {
        const float dx = r.x - m.x, dy = r.y - m.y;
        if (key(dx, dy) == best) offsets.push_back({dx, dy});
    }
    return offsets;
}

std::vector<Translation> peakTranslationOffsets(const RegistrationCatalogs& catalogs, float tolerance) {
    const auto& reference = catalogs.referenceStars;
    const auto& moving = catalogs.movingStars;
    const auto pairs = reference.size() * moving.size();
    // Use a bounded rectangular accumulator for sensor-sized offset ranges.
    // For sparse or very wide coordinate ranges, use packed integer bins.
    constexpr std::size_t maximumCells = 4 * 1024 * 1024;
    const auto extent = [&](std::uint32_t size) { return std::llround(float(size) / tolerance); };
    const auto xOrigin = extent(catalogs.movingWidth), yOrigin = extent(catalogs.movingHeight);
    const auto width = std::uint64_t(xOrigin + extent(catalogs.reference.width)) + 1;
    const auto height = std::uint64_t(yOrigin + extent(catalogs.reference.height)) + 1;
    if (pairs < 1024 || pairs > std::numeric_limits<std::uint32_t>::max() ||
        width > maximumCells / height || width * height / 8 > pairs) {
        return sparsePeakOffsets(catalogs, tolerance);
    }
    const auto cell = [&](float dx, float dy) {
        const auto x = std::lround(dx / tolerance) + xOrigin;
        const auto y = std::lround(dy / tolerance) + yOrigin;
        return std::size_t(y) * width + std::size_t(x);
    };
    std::size_t best = 0;
    std::uint32_t maximum = 0;
    bool tied = false;
    {
        std::vector<std::uint32_t> votes(width * height);
        for (const auto& m : moving) for (const auto& r : reference) {
            const auto bin = cell(r.x - m.x, r.y - m.y);
            const auto count = ++votes[bin];
            if (count > maximum) {
                maximum = count;
                best = bin;
                tied = false;
            } else if (count == maximum) {
                tied = true;
            }
        }
    }
    if (tied) return legacyPeakOffsets(catalogs, tolerance);
    std::vector<Translation> offsets;
    offsets.reserve(maximum);
    for (const auto& m : moving) for (const auto& r : reference) {
        const float dx = r.x - m.x, dy = r.y - m.y;
        if (cell(dx, dy) == best) offsets.push_back({dx, dy});
    }
    return offsets;
}

RegistrationResult matchTranslation(const RegistrationCatalogs& catalogs, const RegistrationOptions& options) {
    const detail::StageScope timer(detail::Stage::Solve);
    const auto& referenceStars = catalogs.referenceStars;
    const auto& movingStars = catalogs.movingStars;
    if (referenceStars.empty() || movingStars.empty()) {
        return registrationError("RegistrationInsufficientStars", "Both images need at least one detected star");
    }

    const float tolerance = std::max(0.25F, options.matchTolerance);
    const auto offsets = peakTranslationOffsets(catalogs, tolerance);
    if (offsets.empty()) {
        return registrationError("RegistrationNoMatches", "No matching star offset was found");
    }

    std::vector<float> dxs;
    std::vector<float> dys;
    dxs.reserve(offsets.size());
    dys.reserve(offsets.size());
    for (const auto& offset : offsets) {
        dxs.push_back(offset.dx);
        dys.push_back(offset.dy);
    }
    std::sort(dxs.begin(), dxs.end());
    std::sort(dys.begin(), dys.end());
    const Translation medianOffset = {.dx = dxs[dxs.size() / 2], .dy = dys[dys.size() / 2]};

    std::vector<IndexedPoint> referencePoints;
    referencePoints.reserve(referenceStars.size());
    float width = 1, height = 1;
    for (std::size_t i = 0; i < referenceStars.size(); ++i) {
        const auto& star = referenceStars[i];
        referencePoints.push_back({.index = i, .x = star.x, .y = star.y});
        width = std::max(width, star.x); height = std::max(height, star.y);
    }
    SpatialPointIndex index(width, height, tolerance, std::move(referencePoints));
    std::size_t inliers = 0;
    std::vector<std::array<float, 2>> alignedStars;
    std::vector<Translation> inlierOffsets;
    for (const auto& movingStar : movingStars) {
        const Star projected{.x = movingStar.x + medianOffset.dx, .y = movingStar.y + medianOffset.dy};
        bool matched = false;
        // Collect both historical predicates. Reassociating the Float32
        // subtraction can change inclusion at the boundary by one ULP.
        const float roundoff = 4 * std::numeric_limits<float>::epsilon() * std::max(width, height);
        index.visit(projected.x, projected.y, tolerance + roundoff, [&](const IndexedPoint& p) {
            const auto& referenceStar = referenceStars[p.index];
            matched |= distanceSquared(referenceStar, projected) <= tolerance * tolerance;
            const Translation offset{referenceStar.x - movingStar.x, referenceStar.y - movingStar.y};
            const float dx = offset.dx - medianOffset.dx, dy = offset.dy - medianOffset.dy;
            if (dx * dx + dy * dy <= tolerance * tolerance) {
                inlierOffsets.push_back(offset);
                if (options.collectAlignmentStars) alignedStars.push_back({movingStar.x, movingStar.y});
            }
        });
        inliers += matched;
    }
    if (!inliers || inlierOffsets.empty())
        return registrationError("RegistrationNoMatches", "No RANSAC inliers were found");
    std::sort(inlierOffsets.begin(), inlierOffsets.end(), [](const Translation& left, const Translation& right) {
        return left.dx == right.dx ? left.dy < right.dy : left.dx < right.dx;
    });
    const auto refinedOffset = inlierOffsets[inlierOffsets.size() / 2];

    RegistrationResult result;
    result.ok = true;
    result.translation = refinedOffset;
    result.transform = {.scale = 1.0F, .rotationRadians = 0.0F, .dx = refinedOffset.dx, .dy = refinedOffset.dy};
    result.affine = {.a = 1.0F, .b = 0.0F, .c = 0.0F, .d = 1.0F, .dx = refinedOffset.dx, .dy = refinedOffset.dy};
    result.matches = inliers;
    result.alignedMovingStars = std::move(alignedStars);
    result.detectedReferenceStars = referenceStars.size();
    result.detectedMovingStars = movingStars.size();
    const auto denominator = std::max<std::size_t>(1, std::min(referenceStars.size(), movingStars.size()));
    result.inlierRatio = static_cast<float>(inliers) / static_cast<float>(denominator);
    return result;
}

// Fit consensus before least squares: a rotated dense field can contain more
// accidental proximity pairs than true pairs. Raw pair count is not evidence.
SimilarityFit similarityConsensus(const std::vector<MatchedStarPair>& pairs,
                                 std::size_t required, float limit,
                                 std::vector<std::size_t>& inliers) {
    inliers.clear();
    if (pairs.size() < required) return {};
    float bestRms = std::numeric_limits<float>::max();
    const auto consider = [&](const SimilarityFit& candidate) {
        if (!candidate.ok || !finiteSimilarityTransform(candidate.transform) ||
            candidate.transform.scale < .25F || candidate.transform.scale > 4.F) return;
        std::vector<std::size_t> accepted;
        double sum = 0;
        for (std::size_t j=0; j<pairs.size(); ++j) {
            const float r = similarityResidual(pairs[j], candidate.transform);
            if (r <= limit) { accepted.push_back(j); sum += r*r; }
        }
        if (accepted.size() < required) return;
        const float rms = std::sqrt(sum / accepted.size());
        if (accepted.size() > inliers.size() || (accepted.size() == inliers.size() && rms < bestRms)) {
            inliers = std::move(accepted); bestRms = rms;
        }
    };
    std::vector<std::size_t> all(pairs.size());
    for (std::size_t j=0; j<all.size(); ++j) all[j]=j;
    consider(fitSimilarityTransform(pairs, all));
    std::uint32_t state = 0x9e3779b9U ^ static_cast<std::uint32_t>(pairs.size());
    const auto nextIndex = [&]() {
        state = state * 1664525U + 1013904223U;
        return static_cast<std::size_t>(state % pairs.size());
    };
    for (int iteration=0; iteration<1200; ++iteration) {
        const auto a=nextIndex(), b=nextIndex();
        if (a == b || distanceSquared(pairs[a].moving, pairs[b].moving) < 100) continue;
        consider(fitSimilarityTransform(pairs, {a,b}));
    }
    if (inliers.size() < required) return {};
    for (int iteration=0; iteration<5; ++iteration) {
        const auto fit = fitSimilarityTransform(pairs, inliers);
        if (!fit.ok) return {};
        std::vector<std::size_t> next;
        for (std::size_t j=0; j<pairs.size(); ++j)
            if (similarityResidual(pairs[j], fit.transform) <= limit) next.push_back(j);
        if (next.size() < required) { inliers.clear(); return {}; }
        if (next == inliers) return fit;
        inliers = std::move(next);
    }
    const auto fit = fitSimilarityTransform(pairs, inliers);
    if (!fit.ok || !std::all_of(inliers.begin(), inliers.end(), [&](std::size_t j) {
        return similarityResidual(pairs[j], fit.transform) <= limit;
    })) { inliers.clear(); return {}; }
    return fit;
}
RegistrationResult matchSimilarity(const RegistrationCatalogs& catalogs, const RegistrationOptions& options) {
    const detail::StageScope timer(detail::Stage::Solve);
    const auto translationResult = matchTranslation(catalogs, options);
    const Translation prealign = translationResult.ok ? translationResult.translation : Translation{};
    // Preserve the explicitly labelled legacy fallback for genuinely sparse
    // images, not sparse accidental matches in a richly populated star field.
    const bool translationSupported = translationResult.ok &&
        (translationResult.matches >= options.minimumMatches ||
         (std::max(translationResult.detectedReferenceStars, translationResult.detectedMovingStars) < options.minimumMatches &&
          translationResult.matches == std::min(translationResult.detectedReferenceStars, translationResult.detectedMovingStars)));
    RegistrationOptions similarityOptions = options;
    similarityOptions.matchTolerance = std::max(options.matchTolerance * 10.0F, 30.0F);

    std::vector<MatchedStarPair> pairs;
    auto matchResult = detectMatchedPairs(catalogs, similarityOptions, prealign, pairs);
    std::vector<MatchedStarPair> descriptorPairs;
    const auto descriptorMatchResult = detectDescriptorMatchedPairs(catalogs, descriptorPairs);
    const auto consensusRequired = std::max<std::size_t>(2, options.minimumMatches);
    const float consensusLimit = std::max(options.matchTolerance, 1.0F);
    SimilarityFit consensus;
    std::vector<std::size_t> consensusInliers;
    RegistrationResult consensusMatch;
    std::vector<MatchedStarPair> consensusPairs;
    // Assess both hypotheses on full-field projected correspondences. A sparse
    // descriptor solution can correctly seed hundreds of stars after rotation.
    for (const auto* candidatePairs : {&pairs, &descriptorPairs}) {
        std::vector<std::size_t> candidateInliers;
        auto candidate = similarityConsensus(*candidatePairs, consensusRequired, consensusLimit, candidateInliers);
        if (!candidate.ok) continue;
        std::vector<MatchedStarPair> projected;
        auto projectedResult = detectSimilarityProjectedPairs(catalogs, options, candidate.transform, projected);
        if (!projectedResult.ok) continue;
        candidate = similarityConsensus(projected, consensusRequired, consensusLimit, candidateInliers);
        if (!candidate.ok) continue;
        if (!consensus.ok || candidateInliers.size() > consensusInliers.size() ||
            (candidateInliers.size() == consensusInliers.size() && candidate.rms < consensus.rms)) {
            consensus = candidate; consensusInliers = std::move(candidateInliers);
            consensusPairs = std::move(projected); consensusMatch = projectedResult;
        }
    }
    if (consensus.ok) {
        pairs = std::move(consensusPairs);
        matchResult = consensusMatch;
    } else if (descriptorMatchResult.ok && !matchResult.ok) {
        pairs = std::move(descriptorPairs); matchResult = descriptorMatchResult;
    }
    if (!matchResult.ok) {
        if (translationSupported && options.similarityFallbackToTranslation) {
            auto fallback = translationResult;
            fallback.usedFallback = true;
            fallback.message = "Similarity matching failed; using translation fallback";
            return fallback;
        }
        return matchResult;
    }

    const auto requiredMatches = std::max<std::size_t>(2, options.minimumMatches);
    if (pairs.size() < requiredMatches) {
        if (translationSupported && options.similarityFallbackToTranslation) {
            auto fallback = translationResult;
            fallback.usedFallback = true;
            fallback.message = "Similarity matching had too few matches; using translation fallback";
            return fallback;
        }
        return registrationError("RegistrationInsufficientMatches",
                                 "Similarity registration needs more matched stars");
    }

    std::vector<std::size_t> indices(pairs.size());
    for (std::size_t index = 0; index < indices.size(); ++index) {
        indices[index] = index;
    }

    SimilarityFit fit;
    std::vector<std::size_t> inliers = consensus.ok ? consensusInliers : indices;
    // Matching searches a deliberately broad neighbourhood. Acceptance must
    // remain bounded by the requested geometric tolerance: a poor fit cannot
    // justify its own large residuals by increasing that tolerance from RMS.
    const float residualLimit = std::max(options.matchTolerance * 2.0F, 2.5F);
    for (int iteration = 0; iteration < 5; ++iteration) {
        fit = fitSimilarityTransform(pairs, inliers);
        if (!fit.ok) {
            break;
        }

        std::vector<std::size_t> nextInliers;
        nextInliers.reserve(indices.size());
        for (const auto index : indices) {
            if (similarityResidual(pairs[index], fit.transform) <= residualLimit) {
                nextInliers.push_back(index);
            }
        }
        if (nextInliers.size() < requiredMatches) {
            inliers.clear();
            break;
        }
        if (nextInliers == inliers) {
            break;
        }
        inliers = std::move(nextInliers);
    }

    fit = fitSimilarityTransform(pairs, inliers);
    const bool residualsAccepted = fit.ok && std::isfinite(fit.rms) && fit.rms <= residualLimit &&
        std::all_of(inliers.begin(), inliers.end(), [&](std::size_t index) {
            return similarityResidual(pairs[index], fit.transform) <= residualLimit;
        });
    if (!residualsAccepted || inliers.size() < requiredMatches) {
        if (translationResult.ok && translationResult.matches >= requiredMatches && options.similarityFallbackToTranslation) {
            auto fallback = translationResult;
            fallback.usedFallback = true;
            fallback.message = "Similarity fit failed; using translation fallback";
            return fallback;
        }
        return registrationError("RegistrationResidualTooLarge",
                                 "Similarity registration lacks enough star matches within the residual tolerance");
    }

    std::size_t finalMatches = inliers.size();
    std::vector<std::array<float, 4>> refinedPairs;
    const bool centroidRefined = options.refineSimilarityCentroids &&
        refineSimilarityCentroids(catalogs, options, fit, finalMatches, refinedPairs);
    RegistrationResult result;
    result.ok = true;
    result.usedCentroidRefinement = centroidRefined;
    result.centroidRefinementRms = centroidRefined ? fit.rms : 0;
    result.centroidRefinementPairs = std::move(refinedPairs);
    result.translation = {.dx = fit.transform.dx, .dy = fit.transform.dy};
    result.transform = fit.transform;
    result.affine = fit.affine;
    if (options.collectAlignmentStars) {
        for (const auto index : inliers) {
            const auto& star = pairs[index].moving;
            result.alignedMovingStars.push_back({star.x, star.y});
        }
    }
    result.matches = finalMatches;
    result.detectedReferenceStars = matchResult.detectedReferenceStars;
    result.detectedMovingStars = matchResult.detectedMovingStars;
    const auto denominator = std::max<std::size_t>(1, std::min(matchResult.detectedReferenceStars, matchResult.detectedMovingStars));
    result.inlierRatio = static_cast<float>(finalMatches) / static_cast<float>(denominator);
    return result;
}

RegistrationResult matchAffine(const RegistrationCatalogs& catalogs, const RegistrationOptions& options) {
    const detail::StageScope timer(detail::Stage::Solve);
    const auto& reference = catalogs.reference;
    if (options.refineSimilarityCentroids) {
        auto result = matchSimilarity(catalogs, options);
        if (result.ok) selectCentroidAffine(reference, *catalogs.movingPixels, options, result);
        return result;
    }
    const auto translationResult = matchTranslation(catalogs, options);
    const Translation prealign = translationResult.ok ? translationResult.translation : Translation{};
    RegistrationOptions affineOptions = options;
    affineOptions.matchTolerance = std::max(options.matchTolerance * 3.0F, 8.0F);

    std::vector<MatchedStarPair> pairs;
    auto matchResult = detectMatchedPairs(catalogs, affineOptions, prealign, pairs);
    std::vector<MatchedStarPair> descriptorPairs;
    const auto descriptorMatchResult = detectDescriptorMatchedPairs(catalogs, descriptorPairs);
    const auto requiredMatches = std::max<std::size_t>(3, options.minimumMatches);
    std::vector<std::size_t> descriptorInliers;
    const auto descriptorRequiredMatches = std::max<std::size_t>(6, requiredMatches);
    const auto descriptorFit = descriptorMatchResult.ok
        ? fitAffineTransformRansac(
              descriptorPairs, descriptorRequiredMatches, options.matchTolerance, descriptorInliers)
        : AffineFit{};
    if (descriptorFit.ok) {
        RegistrationResult result;
        result.ok = true;
        result.affine = descriptorFit.transform;
        populateSimilaritySummary(result, result.affine);
        if (options.collectAlignmentStars) {
            for (const auto index : descriptorInliers) {
                const auto& star = descriptorPairs[index].moving;
                result.alignedMovingStars.push_back({star.x, star.y});
            }
        }
        result.matches = descriptorInliers.size();
        result.detectedReferenceStars = descriptorMatchResult.detectedReferenceStars;
        result.detectedMovingStars = descriptorMatchResult.detectedMovingStars;
        const auto denominator = std::max<std::size_t>(
            1, std::min(result.detectedReferenceStars, result.detectedMovingStars));
        result.inlierRatio = static_cast<float>(result.matches) / static_cast<float>(denominator);
        return result;
    }
    if (!matchResult.ok || pairs.size() < 3) {
        const auto similarityResult = matchSimilarity(catalogs, options);
        if (similarityResult.ok && options.similarityFallbackToTranslation) {
            auto fallback = similarityResult;
            const float cosTheta = std::cos(fallback.transform.rotationRadians);
            const float sinTheta = std::sin(fallback.transform.rotationRadians);
            fallback.affine = {
                .a = fallback.transform.scale * cosTheta,
                .b = -fallback.transform.scale * sinTheta,
                .c = fallback.transform.scale * sinTheta,
                .d = fallback.transform.scale * cosTheta,
                .dx = fallback.transform.dx,
                .dy = fallback.transform.dy,
            };
            fallback.usedFallback = true;
            fallback.message = "Affine matching failed; using similarity fallback";
            return fallback;
        }
        return matchResult.ok ? registrationError("RegistrationInsufficientMatches",
                                                  "Affine registration needs at least three matched stars")
                              : matchResult;
    }

    std::vector<std::size_t> indices(pairs.size());
    for (std::size_t index = 0; index < indices.size(); ++index) {
        indices[index] = index;
    }

    AffineFit fit;
    std::vector<std::size_t> inliers = indices;
    for (int iteration = 0; iteration < 4; ++iteration) {
        fit = fitAffineTransform(pairs, inliers);
        if (!fit.ok) {
            break;
        }

        const float residualLimit = std::max({options.matchTolerance * 2.0F, fit.rms * 2.2F, 2.5F});
        std::vector<std::size_t> nextInliers;
        nextInliers.reserve(indices.size());
        for (const auto index : indices) {
            if (affineResidual(pairs[index], fit.transform) <= residualLimit) {
                nextInliers.push_back(index);
            }
        }
        if (nextInliers.size() < 3 || nextInliers.size() == inliers.size()) {
            break;
        }
        inliers = std::move(nextInliers);
    }

    fit = fitAffineTransform(pairs, inliers);
    if (!fit.ok || inliers.size() < 3) {
        const auto similarityResult = matchSimilarity(catalogs, options);
        if (similarityResult.ok && options.similarityFallbackToTranslation) {
            auto fallback = similarityResult;
            const float cosTheta = std::cos(fallback.transform.rotationRadians);
            const float sinTheta = std::sin(fallback.transform.rotationRadians);
            fallback.affine = {
                .a = fallback.transform.scale * cosTheta,
                .b = -fallback.transform.scale * sinTheta,
                .c = fallback.transform.scale * sinTheta,
                .d = fallback.transform.scale * cosTheta,
                .dx = fallback.transform.dx,
                .dy = fallback.transform.dy,
            };
            fallback.usedFallback = true;
            fallback.message = "Affine fit failed; using similarity fallback";
            return fallback;
        }
        return registrationError("RegistrationInsufficientMatches", "Affine registration could not solve a stable transform");
    }

    RegistrationResult result;
    result.ok = true;
    result.affine = fit.transform;
    populateSimilaritySummary(result, result.affine);
    if (options.collectAlignmentStars) {
        for (const auto index : inliers) {
            const auto& star = pairs[index].moving;
            result.alignedMovingStars.push_back({star.x, star.y});
        }
    }
    result.matches = inliers.size();
    result.detectedReferenceStars = matchResult.detectedReferenceStars;
    result.detectedMovingStars = matchResult.detectedMovingStars;
    const auto denominator = std::max<std::size_t>(1, std::min(matchResult.detectedReferenceStars, matchResult.detectedMovingStars));
    result.inlierRatio = static_cast<float>(inliers.size()) / static_cast<float>(denominator);
    return result;
}

constexpr std::size_t distortionStarLimit = 6000;

RegistrationResult matchDistortion(const ImageBuffer& reference, const ImageBuffer& moving,
                                   DistortionTransform& transform, const RegistrationOptions& options,
                                   const StarDetectionResult* prepared = nullptr, std::size_t preparedLimit = 0,
                                   detail::ReferenceCatalogCache* cacheState = nullptr) {
    const detail::StageScope timer(detail::Stage::Solve);
    if (!validRegistrationOptions(options)) {
        return registrationError("ArgumentInvalid", "Registration options are outside valid ranges");
    }
    RegistrationOptions localOptions = options;
    localOptions.matchTolerance = std::max(options.matchTolerance * 12.0F, 36.0F);
    localOptions.starDetection.maxStars = std::max(localOptions.starDetection.maxStars, distortionStarLimit);
    const bool reuse = prepared && preparedLimit >= localOptions.starDetection.maxStars;
    const RegistrationCatalogs catalogs(reference, moving, localOptions, reuse ? prepared : nullptr,
                                        reuse ? cacheState : nullptr);
    if (!catalogs.status.ok) return catalogs.status;
    const RegistrationCatalogs coarse(catalogs, options.starDetection.maxStars);
    const auto globalResult = matchSimilarity(coarse, options);
    auto seed = globalResult;
    if (!seed.ok && options.minimumMatches > 12 && std::min(catalogs.referenceStars.size(), catalogs.movingStars.size()) >= 400) {
        RegistrationOptions seedOptions = options;
        seedOptions.minimumMatches = 12;
        seed = matchSimilarity(coarse, seedOptions);
    }
    if (seed.ok && reference.width == moving.width && reference.height == moving.height) {
        const auto verifiedFit = [&](const DistortionTransform& initial) -> std::optional<WideFieldFit> {
            auto wide = fitWideField(catalogs.referenceStars, catalogs.movingStars, reference.width, reference.height, initial);
            if (wide.matches < options.minimumMatches || wide.validation.p90 > 2.5F || wide.validation.edgeP90 > 2.8F)
                return std::nullopt;
            validateDistortionPatches(reference, moving, catalogs.referenceStars, wide.transform, wide.validation);
            refinePatches(reference, moving, catalogs.referenceStars, wide);
            if (wide.validation.patchAgreement < .72F || wide.validation.edgePatchAgreement < .65F) return std::nullopt;
            return wide;
        };
        auto wide = verifiedFit(DistortionTransform{.global = seed.transform});
        // A central cluster of good matches can hide an inaccurate edge warp.
        // Try a field-wide seed for unresolved edges, then compare both fits
        // on the same reserved patches before replacing an accepted solution.
        if ((!wide || wide->validation.edgePatchError > .55F) &&
            std::min(catalogs.referenceStars.size(), catalogs.movingStars.size()) >= 600) {
            if (auto initial = bootstrapWideField(reference, moving, seed.transform)) {
                auto trial = verifiedFit(*initial);
                if (trial && (!wide || (trial->validation.patchError + .02F < wide->validation.patchError &&
                    trial->validation.edgePatchError < wide->validation.edgePatchError &&
                    trial->validation.patchAgreement >= wide->validation.patchAgreement - .003F &&
                    trial->validation.edgePatchAgreement >= wide->validation.edgePatchAgreement - .003F)))
                    wide = std::move(trial);
            }
        }
        if (wide) {
            transform = std::move(wide->transform);
            seed.matches = wide->matches;
            seed.detectedReferenceStars = catalogs.referenceStars.size();
            seed.detectedMovingStars = catalogs.movingStars.size();
            seed.inlierRatio = std::min(1.F, static_cast<float>(seed.matches) /
                std::min(seed.detectedReferenceStars, seed.detectedMovingStars));
            seed.usedFallback = false;
            seed.distortionValidation = wide->validation;
            seed.message = transform.controlPoints.empty() ? "Wide-field cubic distortion validated on reserved stars"
                                                          : "Wide-field cubic and local distortion validated on reserved stars";
            return seed;
        }
    }
    if (!globalResult.ok) {
        return globalResult;
    }

    transform.global = globalResult.transform;
    const float cosTheta = std::cos(transform.global.rotationRadians);
    const float sinTheta = std::sin(transform.global.rotationRadians);
    transform.projective = {
        .h00 = transform.global.scale * cosTheta,
        .h01 = -transform.global.scale * sinTheta,
        .h02 = transform.global.dx,
        .h10 = transform.global.scale * sinTheta,
        .h11 = transform.global.scale * cosTheta,
        .h12 = transform.global.dy,
        .h20 = 0.0F,
        .h21 = 0.0F,
        .h22 = 1.0F,
    };
    transform.useProjective = false;
    transform.polynomialDx = {};
    transform.polynomialDy = {};
    transform.usePolynomial = false;
    transform.controlPoints.clear();
    transform.influenceRadius =
        std::clamp(static_cast<float>(std::max(reference.width, reference.height)) * 0.026F, 72.0F, 168.0F);

    std::vector<MatchedStarPair> pairs;
    auto matchResult = detectSimilarityProjectedPairs(catalogs, localOptions, transform.global, pairs);
    if (!matchResult.ok || pairs.size() < std::max<std::size_t>(options.minimumMatches, 8)) {
        std::vector<MatchedStarPair> descriptorPairs;
        const auto descriptorResult = detectDescriptorMatchedPairs(catalogs, descriptorPairs);
        if (descriptorResult.ok && descriptorPairs.size() > pairs.size()) {
            pairs = std::move(descriptorPairs);
            matchResult = descriptorResult;
        }
    }

    if (!matchResult.ok || pairs.size() < 2) {
        auto fallback = globalResult;
        fallback.usedFallback = true;
        fallback.message = "Distortion matching failed; using global similarity";
        return fallback;
    }

    double similarityResidualSum = 0.0;
    for (const auto& pair : pairs) {
        const float residual = similarityResidual(pair, transform.global);
        similarityResidualSum += static_cast<double>(residual) * residual;
    }
    const float similarityRms =
        static_cast<float>(std::sqrt(similarityResidualSum / static_cast<double>(std::max<std::size_t>(1, pairs.size()))));
    const std::size_t requiredProjectiveMatches = std::max<std::size_t>(options.minimumMatches, 12);
    std::vector<std::size_t> projectiveInliers;
    auto projectiveFit =
        fitProjectiveTransformRobust(pairs, requiredProjectiveMatches, options.matchTolerance, projectiveInliers);
    if (projectiveFit.ok &&
        (projectiveFit.rms <= similarityRms * 1.08F || projectiveFit.rms <= std::max(options.matchTolerance * 3.0F, 6.0F))) {
        transform.projective = projectiveFit.transform;
        transform.useProjective = true;

        RegistrationOptions projectiveOptions = localOptions;
        projectiveOptions.matchTolerance = std::max(options.matchTolerance * 4.0F, 12.0F);
        std::vector<MatchedStarPair> projectivePairs;
        const auto projectiveMatchResult =
            detectProjectiveProjectedPairs(catalogs, projectiveOptions, transform.projective, projectivePairs);
        if (projectiveMatchResult.ok && projectivePairs.size() >= requiredProjectiveMatches) {
            std::vector<std::size_t> refinedInliers;
            const auto refinedProjectiveFit =
                fitProjectiveTransformRobust(projectivePairs, requiredProjectiveMatches, options.matchTolerance, refinedInliers);
            if (refinedProjectiveFit.ok && refinedProjectiveFit.rms <= std::max(projectiveFit.rms * 1.15F, options.matchTolerance * 2.5F)) {
                transform.projective = refinedProjectiveFit.transform;
                pairs = std::move(projectivePairs);
                matchResult = projectiveMatchResult;
                projectiveFit = refinedProjectiveFit;
                projectiveInliers = std::move(refinedInliers);
            }
        }
    }

    double sourceResidualSum = 0.0;
    std::size_t sourceResidualCount = 0;
    for (const auto& pair : pairs) {
        const auto [baseSourceX, baseSourceY] =
            transform.useProjective ? inverseProjectivePoint(pair.reference.x, pair.reference.y, transform.projective)
                                    : inverseSimilarityPoint(pair.reference.x, pair.reference.y, transform.global);
        if (!std::isfinite(baseSourceX) || !std::isfinite(baseSourceY) ||
            !std::isfinite(pair.moving.x) || !std::isfinite(pair.moving.y)) continue;
        const double residualX = static_cast<double>(baseSourceX) - pair.moving.x;
        const double residualY = static_cast<double>(baseSourceY) - pair.moving.y;
        sourceResidualSum += residualX * residualX + residualY * residualY;
        ++sourceResidualCount;
    }
    const float sourceRms =
        static_cast<float>(std::sqrt(sourceResidualSum / static_cast<double>(std::max<std::size_t>(1, sourceResidualCount))));
    const std::size_t requiredPolynomialMatches =
        std::max<std::size_t>({options.minimumMatches, kPolynomialFitTermCount * 3, 30});
    std::vector<std::size_t> polynomialInliers;
    const auto polynomialFit = fitPolynomialCorrectionRobust(
        pairs, transform, reference.width, reference.height, requiredPolynomialMatches, options.matchTolerance, polynomialInliers);
    if (polynomialFit.ok && polynomialFit.rms <= sourceRms * 0.88F) {
        transform.polynomialDx = polynomialFit.dx;
        transform.polynomialDy = polynomialFit.dy;
        transform.usePolynomial = true;
    }

    const float residualLimit = transform.usePolynomial ? std::max(options.matchTolerance * 2.0F, 6.0F)
                                : transform.useProjective ? std::max(options.matchTolerance * 4.0F, 12.0F)
                                                          : std::max(options.matchTolerance * 16.0F, 48.0F);
    for (const auto& pair : pairs) {
        const auto [baseSourceX, baseSourceY] =
            transform.useProjective ? inverseProjectivePoint(pair.reference.x, pair.reference.y, transform.projective)
                                    : inverseSimilarityPoint(pair.reference.x, pair.reference.y, transform.global);
        const auto [polynomialDx, polynomialDy] =
            transform.usePolynomial
                ? evaluatePolynomialCorrection(pair.reference.x, pair.reference.y, reference.width, reference.height,
                                               transform.polynomialDx, transform.polynomialDy)
                : std::pair<float, float>{0.0F, 0.0F};
        if (!std::isfinite(baseSourceX) || !std::isfinite(baseSourceY) || !std::isfinite(polynomialDx) ||
            !std::isfinite(polynomialDy)) {
            continue;
        }
        const float residualX = pair.moving.x - (baseSourceX + polynomialDx);
        const float residualY = pair.moving.y - (baseSourceY + polynomialDy);
        if (residualX * residualX + residualY * residualY <= residualLimit * residualLimit) {
            transform.controlPoints.push_back({
                .x = pair.reference.x,
                .y = pair.reference.y,
                .dx = residualX,
                .dy = residualY,
            });
        }
    }

    RegistrationResult result = globalResult;
    result.matches = transform.controlPoints.size();
    result.detectedReferenceStars = matchResult.detectedReferenceStars;
    result.detectedMovingStars = matchResult.detectedMovingStars;
    const auto denominator = std::max<std::size_t>(1, std::min(matchResult.detectedReferenceStars, matchResult.detectedMovingStars));
    result.inlierRatio = static_cast<float>(transform.controlPoints.size()) / static_cast<float>(denominator);
    if (transform.controlPoints.size() < std::max<std::size_t>(options.minimumMatches, 8)) {
        result.usedFallback = true;
        result.message = transform.useProjective ? "Distortion had too few local control points; using projective transform"
                                                 : "Distortion had too few local control points; using global similarity";
    } else if (transform.useProjective) {
        result.message = transform.usePolynomial
                             ? "Distortion used projective and polynomial baselines with local residual control points"
                             : "Distortion used projective baseline with local residual control points";
    }
    if (!result.usedFallback) {
        validateDistortionPatches(reference, moving, catalogs.referenceStars, transform, result.distortionValidation);
    }
    return result;
}

} // namespace

std::vector<std::array<float, 4>>
Registration::overlapCentroids(const ImageBuffer& reference, const ImageBuffer& moving, const AffineTransform& seed) {
    std::vector<std::array<float, 4>> pairs;
    // At thumbnail scale a 32-pixel cell can leave too few independent stars in a narrow overlap.
    const unsigned minimumCell = std::clamp(std::max(moving.width, moving.height) / 16, 16U, 32U);
    const unsigned step = std::max(minimumCell, std::max(moving.width, moving.height) / 64);
    const unsigned channel = moving.channels >= 3 ? 1 : 0;
    // One peak per cell prevents bright clusters from dominating a narrow overlap.
    for (unsigned y = 8; y + step + 8 < moving.height; y += step) {
        for (unsigned x = 8; x + step + 8 < moving.width; x += step) {
            const float rx = seed.a * x + seed.b * y + seed.dx, ry = seed.c * x + seed.d * y + seed.dy;
            if (rx < -2.f * step || ry < -2.f * step || rx > reference.width + 2.f * step ||
                ry > reference.height + 2.f * step)
                continue;
            float peak = -std::numeric_limits<float>::infinity();
            unsigned px = x, py = y;
            for (unsigned j = y; j < y + step; ++j)
                for (unsigned k = x; k < x + step; ++k) {
                    const float value = moving.pixels[(std::size_t(j) * moving.width + k) * moving.channels + channel];
                    if (value > peak) {
                        peak = value;
                        px = k;
                        py = j;
                    }
                }
            const auto m = fitStarCentroid(moving, px, py);
            if (!m.ok)
                continue;
            const float ex = seed.a * m.x + seed.b * m.y + seed.dx, ey = seed.c * m.x + seed.d * m.y + seed.dy;
            const auto r = fitStarCentroid(reference, ex, ey);
            if (r.ok && std::hypot(r.x - ex, r.y - ey) <= 2.5F)
                pairs.push_back({r.x, r.y, m.x, m.y});
        }
    }
    return pairs;
}

RegistrationResult Registration::refineOverlapAffine(const ImageBuffer& reference, const ImageBuffer& moving,
    const AffineTransform& seed, const std::vector<std::array<float, 4>>& centroids, std::size_t minimumMatches) {
    // Reserve one cell in four to evaluate the proposed correction independently.
    std::vector<MatchedStarPair> pairs;
    std::vector<std::size_t> training, validation;
    for (const auto& p : centroids) {
        (pairs.size() % 4 == 0 ? validation : training).push_back(pairs.size());
        pairs.push_back({.reference = {.x = p[0], .y = p[1]}, .moving = {.x = p[2], .y = p[3]}});
    }
    if (validation.size() < 5) return {};
    const auto fit = fitCentroidModel(pairs, training, true, std::max<std::size_t>(12, minimumMatches), 2.5F, reference);
    if (!fit.ok) return {};
    const auto& t = fit.transform;
    for (const float x : {0.F, static_cast<float>(moving.width - 1)})
        for (const float y : {0.F, static_cast<float>(moving.height - 1)})
            if (std::hypot((t.a-seed.a)*x + (t.b-seed.b)*y + t.dx-seed.dx,
                           (t.c-seed.c)*x + (t.d-seed.d)*y + t.dy-seed.dy) > 3.F) return {};

    std::vector<float> before, after;
    for (const auto i : validation) {
        before.push_back(affineResidual(pairs[i], seed));
        after.push_back(affineResidual(pairs[i], t));
    }
    if (centroidMedian(after) + .01F >= .85F * centroidMedian(before)) return {};
    RegistrationResult result;
    result.ok = true;
    result.affine = t;
    result.matches = training.size();
    for (auto i : training) result.alignedMovingStars.push_back({pairs[i].moving.x, pairs[i].moving.y});
    return result;
}

std::optional<detail::MovingStarCatalog> detail::MovingStarCatalog::capture(
        const ImageBuffer& image, const RegistrationOptions& options) {
    if (options.refineSimilarityCentroids || !validRegistrationOptions(options) ||
        !registration::validImageBuffer(image)) return std::nullopt;
    auto detection = StarDetector().detect(image, options.starDetection);
    if (!detection.ok) return std::nullopt;
    MovingStarCatalog catalog;
    catalog.options_ = options.starDetection;
    catalog.width_ = image.width;
    catalog.height_ = image.height;
    catalog.channels_ = image.channels;
    catalog.stars_ = std::move(detection.stars);
    return catalog;
}

std::optional<RegistrationResult> detail::MovingStarCatalog::match(
        const PreparedRegistrationReference& reference, Model model) const {
    const auto& options = reference.options_;
    const auto& d = options.starDetection;
    if (!reference.detection_.ok || options.refineSimilarityCentroids || channels_ != reference.image_.channels ||
        reference.detectionLimit_ != d.maxStars || d.minPeak != options_.minPeak || d.border != options_.border ||
        d.sigmaThreshold != options_.sigmaThreshold || d.maxStars != options_.maxStars ||
        d.robustStatistics != options_.robustStatistics || d.countAllDetections != options_.countAllDetections)
        return std::nullopt;
    const RegistrationCatalogs catalogs(reference.image_, reference.detection_.stars, stars_, width_, height_,
                                         reference.catalogCache_.get());
    if (model == Model::Affine) return matchAffine(catalogs, options);
    if (model == Model::Similarity) return matchSimilarity(catalogs, options);
    return matchTranslation(catalogs, options);
}

PreparedRegistrationReference Registration::prepareReference(ImageBuffer&& image, const RegistrationOptions& options,
                                                            bool forDistortion) const {
    PreparedRegistrationReference reference;
    reference.image_ = std::move(image);
    reference.options_ = options;
    auto detection = options.starDetection;
    if (forDistortion && detection.maxStars > 0) detection.maxStars = std::max(detection.maxStars, distortionStarLimit);
    reference.detectionLimit_ = detection.maxStars;
    if (!validImageBuffer(reference.image_)) {
        reference.detection_.errorCode = "ImageBufferInvalid";
        reference.detection_.message = "Reference and moving images must be finite matching buffers";
    } else if (validRegistrationOptions(options)) {
        reference.detection_ = StarDetector().detect(reference.image_, detection);
        if (reference.detection_.ok)
            reference.catalogCache_ = std::make_shared<detail::ReferenceCatalogCache>(
                options.refineSimilarityCentroids ? reference.detection_.stars.size() : 0);
    }
    return reference;
}

RegistrationResult Registration::estimateTranslation(const ImageBuffer& reference, const ImageBuffer& moving,
                                                     const RegistrationOptions& options) const {
    const RegistrationCatalogs catalogs(reference, moving, options);
    return catalogs.status.ok ? matchTranslation(catalogs, options) : catalogs.status;
}

RegistrationResult Registration::estimateSimilarity(const ImageBuffer& reference, const ImageBuffer& moving,
                                                    const RegistrationOptions& options) const {
    if (!validRegistrationOptions(options)) {
        return registrationError("ArgumentInvalid", "Registration options are outside valid ranges");
    }
    const RegistrationCatalogs catalogs(reference, moving, options);
    return catalogs.status.ok ? matchSimilarity(catalogs, options) : catalogs.status;
}

RegistrationResult Registration::estimateAffine(const ImageBuffer& reference, const ImageBuffer& moving,
                                                const RegistrationOptions& options) const {
    if (!validRegistrationOptions(options)) {
        return registrationError("ArgumentInvalid", "Registration options are outside valid ranges");
    }
    const RegistrationCatalogs catalogs(reference, moving, options);
    return catalogs.status.ok ? matchAffine(catalogs, options) : catalogs.status;
}

RegistrationResult Registration::estimateDistortion(const ImageBuffer& reference, const ImageBuffer& moving,
                                                   DistortionTransform& transform, const RegistrationOptions& options) const {
    return matchDistortion(reference, moving, transform, options);
}

RegistrationResult Registration::estimateTranslation(const PreparedRegistrationReference& reference, const ImageBuffer& moving) const {
    const RegistrationCatalogs catalogs(reference.image_, moving, reference.options_, &reference.detection_);
    return catalogs.status.ok ? matchTranslation(catalogs, reference.options_) : catalogs.status;
}

RegistrationResult Registration::estimateSimilarity(const PreparedRegistrationReference& reference, const ImageBuffer& moving) const {
    if (!validRegistrationOptions(reference.options_))
        return registrationError("ArgumentInvalid", "Registration options are outside valid ranges");
    const RegistrationCatalogs catalogs(reference.image_, moving, reference.options_, &reference.detection_,
                                        reference.catalogCache_.get());
    return catalogs.status.ok ? matchSimilarity(catalogs, reference.options_) : catalogs.status;
}

RegistrationResult Registration::estimateAffine(const PreparedRegistrationReference& reference, const ImageBuffer& moving) const {
    if (!validRegistrationOptions(reference.options_))
        return registrationError("ArgumentInvalid", "Registration options are outside valid ranges");
    const RegistrationCatalogs catalogs(reference.image_, moving, reference.options_, &reference.detection_,
                                        reference.catalogCache_.get());
    return catalogs.status.ok ? matchAffine(catalogs, reference.options_) : catalogs.status;
}

RegistrationResult Registration::estimateDistortion(const PreparedRegistrationReference& reference, const ImageBuffer& moving,
                                                   DistortionTransform& transform) const {
    return matchDistortion(reference.image_, moving, transform, reference.options_, &reference.detection_,
                           reference.detectionLimit_, reference.catalogCache_.get());
}

} // namespace photonstack
