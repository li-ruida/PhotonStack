#include "ArtifactTrailEvidence.hpp"
#include "ArtifactTrailGeometry.hpp"
#include "ArtifactTrailRepair.hpp"
#include "photonstack/ParallelRanges.hpp"

#include <array>
#include <memory>
#include <numeric>
#include <utility>

namespace photonstack::detail::artifacts {

namespace {
bool isBottomEdgeAirplane(const ArtifactTrail& trail, float centerRatio) {
    return trail.kind == ArtifactTrailKind::Airplane && trail.path.size() < 2 && centerRatio >= 0.955F &&
           centerRatio <= 0.995F && trail.length >= 120.0F && trail.length <= 4000.0F;
}

bool shouldMaskTrailPixel(const ImageBuffer& image, const std::vector<float>& luminance, const ArtifactTrail& trail,
                          std::int32_t x, std::int32_t y, float standardDeviation) {
    const auto pixel =
        static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width + static_cast<std::uint32_t>(x);
    const float unitX = std::cos(trail.angleRadians);
    const float unitY = std::sin(trail.angleRadians);
    const float normalX = -unitY;
    const float normalY = unitX;
    const float support =
        artifactLineSupportScore(luminance, image, static_cast<float>(x), static_cast<float>(y), normalX, normalY);
    const float warm = warmExcessAt(image, pixel);
    const float colorVariance = colorVarianceAt(image, pixel);
    const float supportThreshold = std::max(0.008F, standardDeviation * 0.075F);
    return support > supportThreshold || warm > 0.012F || colorVariance > 0.004F;
}

float pathPixelRemovalConfidence(const ImageBuffer& image, const std::vector<float>& luminance,
                                 const TrailDistance& distance, std::int32_t x, std::int32_t y, float radius,
                                 float standardDeviation, bool dottedDrone) {
    const auto pixel =
        static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width + static_cast<std::uint32_t>(x);
    const float normalX = -distance.unitY;
    const float normalY = distance.unitX;
    const float support =
        artifactLineSupportScore(luminance, image, static_cast<float>(x), static_cast<float>(y), normalX, normalY);
    const float warm = warmExcessAt(image, pixel);
    const float colorVariance = colorVarianceAt(image, pixel);
    const float navigation = navigationLightScoreAt(image, pixel);
    const float supportThreshold = std::max(0.004F, standardDeviation * 0.045F);
    const float tightCore = std::clamp(radius * 0.16F, 1.15F, 2.25F);
    if (dottedDrone) {
        float localBackground = 0.0F;
        std::size_t localBackgroundCount = 0;
        for (const float offset : {5.0F, 8.0F, 12.0F}) {
            localBackground +=
                luminanceNearest(luminance, image.width, image.height, static_cast<float>(x) + normalX * offset,
                                 static_cast<float>(y) + normalY * offset);
            localBackground +=
                luminanceNearest(luminance, image.width, image.height, static_cast<float>(x) - normalX * offset,
                                 static_cast<float>(y) - normalY * offset);
            localBackground +=
                luminanceNearest(luminance, image.width, image.height, static_cast<float>(x) + distance.unitX * offset,
                                 static_cast<float>(y) + distance.unitY * offset);
            localBackground +=
                luminanceNearest(luminance, image.width, image.height, static_cast<float>(x) - distance.unitX * offset,
                                 static_cast<float>(y) - distance.unitY * offset);
            localBackgroundCount += 4;
        }
        localBackground /= static_cast<float>(std::max<std::size_t>(1, localBackgroundCount));
        float localColorDifference = 0.0F;
        if (image.channels >= 3) {
            for (std::uint16_t channel = 0; channel < 3; ++channel) {
                std::array<float, 3> pairedSideSamples{};
                std::size_t sampleIndex = 0;
                for (const float offset : {5.0F, 8.0F, 12.0F}) {
                    const auto positive = nearestPixelIndex(image, static_cast<float>(x) + normalX * offset,
                                                            static_cast<float>(y) + normalY * offset);
                    const auto negative = nearestPixelIndex(image, static_cast<float>(x) - normalX * offset,
                                                            static_cast<float>(y) - normalY * offset);
                    pairedSideSamples[sampleIndex++] = (image.pixels[positive * image.channels + channel] +
                                                        image.pixels[negative * image.channels + channel]) *
                                                       0.5F;
                }
                std::sort(pairedSideSamples.begin(), pairedSideSamples.end());
                const float current = image.pixels[pixel * image.channels + channel];
                localColorDifference = std::max(localColorDifference, std::fabs(current - pairedSideSamples[1]));
            }
        }
        const float pointContrast = std::max(0.0F, luminance[pixel] - localBackground);
        const float pointEvidence = pointContrast / std::max(0.0022F, standardDeviation * 0.021F);
        const float relativeColorEvidence = std::clamp((localColorDifference - 0.008F) / 0.030F, 0.0F, 2.0F);
        const float chromaEvidence =
            std::max({warm / 0.0075F, colorVariance / 0.0048F, navigation / 0.010F, relativeColorEvidence});
        const float faintLineColorEvidence =
            std::max({warm / 0.0042F, std::sqrt(std::max(0.0F, colorVariance)) / 0.040F, navigation / 0.0065F,
                      relativeColorEvidence * 0.72F});
        const float supportScale = distance.distance <= tightCore ? 1.18F : 1.92F;
        const float supportEvidence = support / std::max(0.0001F, supportThreshold * supportScale);
        const bool pointBacked = pointEvidence >= 0.54F || chromaEvidence >= 0.40F;
        const bool shoulderBacked = distance.distance <= tightCore * 1.45F &&
                                    (pointEvidence >= 0.30F || chromaEvidence >= 0.24F) && supportEvidence >= 0.78F;
        const bool faintTrailBacked =
            distance.distance <= tightCore * 0.92F && supportEvidence >= 0.34F &&
            (pointEvidence >= 0.10F || faintLineColorEvidence >= 0.34F || supportEvidence >= 0.58F);
        if (!pointBacked && !shoulderBacked && faintTrailBacked) {
            const float evidence =
                std::max({supportEvidence * 0.48F, faintLineColorEvidence * 0.56F, pointEvidence * 0.36F});
            if (evidence < 0.22F) {
                return 0.0F;
            }
            const float distanceFade =
                1.0F - std::clamp(distance.distance / std::max(0.1F, tightCore * 0.92F), 0.0F, 1.0F) * 0.42F;
            return std::clamp((evidence - 0.22F) / 0.74F, 0.10F, 0.46F) * distanceFade;
        }
        if (!pointBacked && !shoulderBacked) {
            return 0.0F;
        }
        const float supportWeight = pointBacked ? 0.82F : 0.42F;
        const float evidence =
            std::max({supportEvidence * supportWeight, chromaEvidence * 0.98F, pointEvidence * 1.24F});
        const float minimumEvidence = distance.distance <= tightCore ? (pointBacked ? 0.50F : 0.62F) : 0.82F;
        if (evidence < minimumEvidence) {
            return 0.0F;
        }
        float confidence = std::clamp((evidence - minimumEvidence) / 0.54F, 0.0F, 1.0F);
        if (distance.distance <= tightCore * 1.70F && pointEvidence >= 0.82F) {
            confidence = std::max(confidence, std::clamp((pointEvidence - 0.46F) / 0.72F, 0.80F, 1.0F));
        }
        const float distanceFade =
            distance.distance <= tightCore
                ? 1.0F
                : 1.0F - std::clamp((distance.distance - tightCore) / std::max(1.0F, radius - tightCore), 0.0F, 1.0F) *
                             0.66F;
        return confidence * distanceFade;
    }
    if (distance.distance <= tightCore) {
        const float evidence =
            std::max({support / std::max(0.0001F, supportThreshold * 1.05F), warm / 0.0065F, colorVariance / 0.0038F});
        return std::clamp((evidence - 0.72F) / 0.72F, 0.0F, 1.0F);
    }
    const float evidence =
        std::max({support / std::max(0.0001F, supportThreshold * 1.55F), warm / 0.0105F, colorVariance / 0.0062F});
    const float distanceFade =
        1.0F - std::clamp((distance.distance - tightCore) / std::max(1.0F, radius - tightCore), 0.0F, 1.0F) * 0.55F;
    return std::clamp((evidence - 0.88F) / 0.82F, 0.0F, 1.0F) * distanceFade;
}

float deterministicNoise(std::uint32_t x, std::uint32_t y, std::uint16_t channel) {
    std::uint32_t value = x * 374761393U + y * 668265263U + static_cast<std::uint32_t>(channel) * 2246822519U;
    value = (value ^ (value >> 13U)) * 1274126177U;
    value ^= value >> 16U;
    return static_cast<float>(value & 0xFFFFU) / 32767.5F - 1.0F;
}

bool likelyNeutralBrightStarSample(const ImageBuffer& image, std::size_t pixel) {
    if (image.channels < 3) {
        return false;
    }
    const auto offset = pixel * image.channels;
    const float red = image.pixels[offset];
    const float green = image.pixels[offset + 1];
    const float blue = image.pixels[offset + 2];
    const float maximum = std::max({red, green, blue});
    const float minimum = std::min({red, green, blue});
    const float luminance = red * 0.2126F + green * 0.7152F + blue * 0.0722F;
    return maximum > 0.82F || (luminance > 0.58F && maximum - minimum < 0.20F);
}

bool likelyArtificialColorSample(const ImageBuffer& image, std::size_t pixel) {
    return warmExcessAt(image, pixel) > 0.026F || colorVarianceAt(image, pixel) > 0.055F ||
           navigationLightScoreAt(image, pixel) > 0.050F || likelyNeutralBrightStarSample(image, pixel);
}

bool sampleChannelBilinear(const ImageBuffer& image, const std::vector<std::uint8_t>& mask, float x, float y,
                           std::uint16_t channel, float& value) {
    if (x < 0.0F || y < 0.0F || x >= static_cast<float>(image.width - 1) || y >= static_cast<float>(image.height - 1)) {
        return false;
    }
    const auto x0 = static_cast<std::uint32_t>(std::floor(x));
    const auto y0 = static_cast<std::uint32_t>(std::floor(y));
    const auto x1 = x0 + 1;
    const auto y1 = y0 + 1;
    const auto p00 = static_cast<std::size_t>(y0) * image.width + x0;
    const auto p10 = static_cast<std::size_t>(y0) * image.width + x1;
    const auto p01 = static_cast<std::size_t>(y1) * image.width + x0;
    const auto p11 = static_cast<std::size_t>(y1) * image.width + x1;
    if (mask[p00] || mask[p10] || mask[p01] || mask[p11]) {
        return false;
    }
    if (likelyNeutralBrightStarSample(image, p00) || likelyNeutralBrightStarSample(image, p10) ||
        likelyNeutralBrightStarSample(image, p01) || likelyNeutralBrightStarSample(image, p11)) {
        return false;
    }
    const float tx = x - static_cast<float>(x0);
    const float ty = y - static_cast<float>(y0);
    const float v00 = image.pixels[p00 * image.channels + channel];
    const float v10 = image.pixels[p10 * image.channels + channel];
    const float v01 = image.pixels[p01 * image.channels + channel];
    const float v11 = image.pixels[p11 * image.channels + channel];
    const float top = v00 * (1.0F - tx) + v10 * tx;
    const float bottom = v01 * (1.0F - tx) + v11 * tx;
    value = top * (1.0F - ty) + bottom * ty;
    return true;
}

float median(std::vector<float>& values) {
    if (values.empty()) {
        return 0.0F;
    }
    const auto middle = values.begin() + static_cast<std::ptrdiff_t>(values.size() / 2);
    std::nth_element(values.begin(), middle, values.end());
    return *middle;
}

float percentileValue(std::vector<float>& values, float percentile) {
    if (values.empty()) {
        return 0.0F;
    }
    const auto clamped = std::clamp(percentile, 0.0F, 1.0F);
    const auto index = static_cast<std::ptrdiff_t>(std::lround(clamped * static_cast<float>(values.size() - 1)));
    const auto target = values.begin() + index;
    std::nth_element(values.begin(), target, values.end());
    return *target;
}

// Each cleanup pass reads a stable input and accumulates edits separately.
struct TrailPatch {
    explicit TrailPatch(ImageBuffer& image)
        : target(image), blocks((image.pixels.size() + blockSize - 1) / blockSize) {}
    float& operator[](std::size_t sample) {
        const auto index = sample / blockSize;
        auto& block = blocks[index];
        if (!block) {
            const auto begin = index * blockSize;
            const auto count = std::min(blockSize, target.pixels.size() - begin);
            block = std::make_unique_for_overwrite<float[]>(count);
            std::copy_n(target.pixels.data() + begin, count, block.get());
        }
        return block[sample % blockSize];
    }
    void apply() {
        for (std::size_t i = 0; i < blocks.size(); ++i) {
            if (!blocks[i])
                continue;
            const auto begin = i * blockSize;
            const auto count = std::min(blockSize, target.pixels.size() - begin);
            std::copy_n(blocks[i].get(), count, target.pixels.data() + begin);
            blocks[i].reset();
        }
    }

  private:
    static constexpr std::size_t blockSize = 256;
    ImageBuffer& target;
    std::vector<std::unique_ptr<float[]>> blocks;
};

} // namespace

void TrailRepair::addTrail(ArtifactTrail trail, float standardDeviation, std::uint32_t maskRadius) {
    const bool artificialTrail = trail.kind != ArtifactTrailKind::Meteor;
    const bool usesPath = trail.path.size() >= 2;
    const bool dottedDroneTrail = usesPath && trail.kind == ArtifactTrailKind::Drone;
    const float removalCenterRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
    const bool denseEvidencePath = dottedDroneTrail && trail.path.size() >= 12 && removalCenterRatio >= 0.90F;
    const float evidencePointRadius = std::clamp(trail.width * 1.65F + 4.25F, 6.0F, 8.5F);
    const bool bottomEdgeHorizonAirplaneForMask = isBottomEdgeAirplane(trail, removalCenterRatio);
    const bool faintWideLowHorizonAirplane =
        !usesPath && trail.kind == ArtifactTrailKind::Airplane && removalCenterRatio >= 0.880F &&
        removalCenterRatio <= 0.980F && trail.length <= 500.0F && trail.width >= 6.0F && trail.meanBrightness < 0.030F;
    const float trailRadiusBonus =
        usesPath ? (dottedDroneTrail ? 4.25F : 6.75F)
                 : (bottomEdgeHorizonAirplaneForMask
                        ? 1.15F
                        : (faintWideLowHorizonAirplane ? 10.5F : (artificialTrail ? 3.25F : 0.0F)));
    const float radius = std::max(1.0F, trail.width * 0.5F + static_cast<float>(maskRadius) + trailRadiusBonus);
    visitMaskCandidates(trail, image, radius, [&](int x, int y, const TrailDistance& pathDistance) {
        float evidencePointDistance = std::numeric_limits<float>::max();
        if (denseEvidencePath) {
            for (const auto& point : trail.path) {
                const float dx = float(x) - point.x, dy = float(y) - point.y;
                if (std::abs(dx) <= evidencePointRadius && std::abs(dy) <= evidencePointRadius)
                    evidencePointDistance = std::min(evidencePointDistance, std::hypot(dx, dy));
            }
        }
        const bool denseEvidenceCore = evidencePointDistance <= evidencePointRadius;
        const float pathConfidence = usesPath && !denseEvidenceCore
                                         ? pathPixelRemovalConfidence(image, luminance, pathDistance, x, y, radius,
                                                                      standardDeviation, dottedDroneTrail)
                                         : 1.0F;
        const bool dottedCore = dottedDroneTrail && pathConfidence > 0.08F &&
                                pathDistance.distance <= std::clamp(trail.width * 1.50F + 4.00F, 5.50F, 8.00F);
        const bool shouldMask = usesPath ? (denseEvidenceCore || pathConfidence > (dottedDroneTrail ? 0.08F : 0.0F))
                                         : (pathDistance.distance <= std::max(2.25F, radius * 0.52F) ||
                                            shouldMaskTrailPixel(image, luminance, trail, x, y, standardDeviation));
        if (shouldMask) {
            const auto pixel =
                static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width + static_cast<std::uint32_t>(x);
            const float coreRadius =
                usesPath ? (dottedDroneTrail ? std::max(1.85F, radius * 0.40F) : std::max(3.25F, radius * 0.58F))
                         : std::max(2.25F, radius * 0.45F);
            const float featherDenominator = std::max(1.0F, radius - coreRadius);
            float alpha = pathDistance.distance <= coreRadius
                              ? 1.0F
                              : std::clamp((radius - pathDistance.distance) / featherDenominator, 0.0F, 1.0F);
            if (usesPath) {
                if (denseEvidenceCore) {
                    const float evidenceCoreRadius = std::max(2.75F, evidencePointRadius * 0.56F);
                    const float evidenceAlpha =
                        evidencePointDistance <= evidenceCoreRadius
                            ? 1.0F
                            : std::clamp((evidencePointRadius - evidencePointDistance) /
                                             std::max(1.0F, evidencePointRadius - evidenceCoreRadius),
                                         0.0F, 1.0F);
                    alpha = std::max(alpha, evidenceAlpha);
                } else if (dottedCore) {
                    const float evidenceAlpha = std::clamp(pathConfidence * 2.50F, 0.0F, 1.0F);
                    alpha = std::max(alpha, evidenceAlpha);
                    if (pathConfidence >= 0.72F) {
                        alpha = std::max(alpha, std::clamp((pathConfidence - 0.55F) / 0.30F, 0.0F, 1.0F));
                    }
                } else {
                    alpha *= std::clamp(pathConfidence, 0.0F, 1.0F);
                    if (dottedDroneTrail && pathConfidence >= 0.72F) {
                        alpha = std::max(alpha, std::clamp((pathConfidence - 0.55F) / 0.30F, 0.0F, 1.0F));
                    }
                }
            }
            mask[pixel] |= dottedDroneTrail ? dottedMask : ordinaryMask;
            auto& metadata = maskMetadata[pixel];
            if (alpha >= metadata.alpha) {
                metadata.alpha = alpha;
                metadata.unitX = pathDistance.unitX;
                metadata.unitY = pathDistance.unitY;
                metadata.signedDistance = pathDistance.signedDistance;
            }
        }
    });

    // Dotted paths use a narrow mask. Broad horizon reconstruction would
    // replace untouched sky far beyond the actual light centers.
    if (artificialTrail && !dottedDroneTrail)
        horizonTrails.push_back(std::move(trail));
}

void TrailRepair::apply(const ArtifactTrailOptions& options, ArtifactTrailProgressReporter& progress) const {
    inpaint(options, progress);
    progress.report(ArtifactTrailProgressStage::Cleaning, 0.78);
    if (output.channels >= 3)
        harmonize();
    // Preserve the public cleanup milestones for CLI and UI observers.
    for (double fraction : {0.79, 0.81, 0.83, 0.85, 0.87, 0.89, 0.91, 0.93})
        progress.report(ArtifactTrailProgressStage::Cleaning, fraction);
    const bool horizon = output.channels >= 3 && !horizonTrails.empty();
    if (horizon) {
        textureEndpoints();
        matchShortCores();
    }
    progress.report(ArtifactTrailProgressStage::Cleaning, 0.95);
    if (horizon)
        matchBottomEdge();
    progress.report(ArtifactTrailProgressStage::Cleaning, 0.97);
    if (horizon) {
        restoreShoulders();
        matchCrossSections();
    }
    progress.report(ArtifactTrailProgressStage::Cleaning, 0.985);
    if (horizon) {
        diffuseCores();
        rebalanceTexture();
    }
}

void TrailRepair::inpaint(const ArtifactTrailOptions& options, ArtifactTrailProgressReporter& progress) const {
    const auto radius = static_cast<std::int32_t>(
        std::max<std::uint32_t>(std::max<std::uint32_t>(1, options.inpaintRadius), options.maskRadius + 5));
    // A horizontal trail can occupy one row. Schedule by masked pixel so a
    // narrow strip shares its work across cores while progress stays row-based.
    const detail::ScopedRangeWorkerLimit limit(8);
    std::vector<std::size_t> active;
    for (std::size_t first = 0; first < image.height; first += 128) {
        const auto rows = std::min<std::size_t>(128, image.height - first);
        active.clear();
        for (auto p = first * image.width; p < (first + rows) * image.width; ++p) {
            if (mask[p])
                active.push_back(p);
        }
        detail::parallelRanges(active.size(), 16, [&](std::size_t begin, std::size_t end) {
            std::vector<float> samples, absoluteDeviations, negativeSideSamples, positiveSideSamples;
            negativeSideSamples.reserve(7);
            positiveSideSamples.reserve(7);
            for (auto i = begin; i < end; ++i) {
                const auto pixel = active[i];
                const auto x = static_cast<std::uint32_t>(pixel % image.width);
                const auto y = static_cast<std::uint32_t>(pixel / image.width);
                const auto& metadata = maskMetadata.at(pixel);
                std::array<float, 3> backgroundReference{};
                std::array<bool, 3> hasBackgroundReference{};

                for (std::uint16_t channel = 0; channel < std::min<std::uint16_t>(3, image.channels); ++channel) {
                    samples.clear();
                    float negativeSideSample = 0.0F;
                    float positiveSideSample = 0.0F;
                    float negativeSideTextureSample = 0.0F;
                    float positiveSideTextureSample = 0.0F;
                    negativeSideSamples.clear();
                    positiveSideSamples.clear();
                    bool hasNegativeSideSample = false;
                    bool hasPositiveSideSample = false;
                    const bool dottedPixel = (mask[pixel] & dottedMask) != 0;
                    const float normalX = -metadata.unitY;
                    const float normalY = metadata.unitX;
                    const float signedDistance = metadata.signedDistance;
                    const float sampleBand = static_cast<float>(radius + 4);
                    for (int side : {-1, 1}) {
                        const float targetOffset = sampleBand * static_cast<float>(side);
                        // Translate the source patch instead of projecting every masked pixel
                        // onto one parallel line. Projection collapses normal-axis texture into
                        // visible columns along long dotted trails.
                        const float firstStep = targetOffset;
                        for (std::int32_t extra = 0; extra <= 18; extra += 3) {
                            float sample = 0.0F;
                            const float step = firstStep + static_cast<float>(extra * side);
                            const float sx = static_cast<float>(x) + normalX * step;
                            const float sy = static_cast<float>(y) + normalY * step;
                            if (sampleChannelBilinear(image, mask, sx, sy, channel, sample)) {
                                if (side < 0) {
                                    negativeSideSamples.push_back(sample);
                                } else {
                                    positiveSideSamples.push_back(sample);
                                }
                            }
                        }
                    }
                    if (!negativeSideSamples.empty()) {
                        negativeSideTextureSample = negativeSideSamples.front();
                        negativeSideSample = median(negativeSideSamples);
                        hasNegativeSideSample = true;
                    }
                    if (!positiveSideSamples.empty()) {
                        positiveSideTextureSample = positiveSideSamples.front();
                        positiveSideSample = median(positiveSideSamples);
                        hasPositiveSideSample = true;
                    }

                    const std::int32_t maxSearchRadius = radius * 2 + 2;
                    for (std::int32_t searchRadius = radius; samples.size() < 6 && searchRadius <= maxSearchRadius;
                         searchRadius = searchRadius * 2 + 1) {
                        samples.clear();
                        samples.reserve(static_cast<std::size_t>((searchRadius * 2 + 1) * (searchRadius * 2 + 1)));
                        for (std::int32_t dy = -searchRadius; dy <= searchRadius; ++dy) {
                            for (std::int32_t dx = -searchRadius; dx <= searchRadius; ++dx) {
                                const std::int32_t sx = static_cast<std::int32_t>(x) + dx;
                                const std::int32_t sy = static_cast<std::int32_t>(y) + dy;
                                if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                    sy >= static_cast<std::int32_t>(image.height)) {
                                    continue;
                                }
                                const auto samplePixel =
                                    static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                    static_cast<std::uint32_t>(sx);
                                if (mask[samplePixel]) {
                                    continue;
                                }
                                if (likelyNeutralBrightStarSample(image, samplePixel)) {
                                    continue;
                                }
                                samples.push_back(image.pixels[samplePixel * image.channels + channel]);
                            }
                        }
                    }
                    if (!samples.empty()) {
                        const auto [sampleMinIterator, sampleMaxIterator] =
                            std::minmax_element(samples.begin(), samples.end());
                        const float sampleMin = *sampleMinIterator;
                        const float sampleMax = *sampleMaxIterator;
                        const float medianSample = median(samples);
                        absoluteDeviations.clear();
                        absoluteDeviations.reserve(samples.size());
                        for (const auto sample : samples) {
                            absoluteDeviations.push_back(std::fabs(sample - medianSample));
                        }
                        const float medianAbsoluteDeviation = median(absoluteDeviations);
                        const float robustRadius = std::max(0.003F, medianAbsoluteDeviation * 3.5F);
                        float robustSum = 0.0F;
                        std::size_t robustCount = 0;
                        for (const auto sample : samples) {
                            if (std::fabs(sample - medianSample) <= robustRadius) {
                                robustSum += sample;
                                robustCount += 1;
                            }
                        }
                        const float meanSample =
                            robustCount > 0 ? robustSum / static_cast<float>(robustCount) : medianSample;
                        float varianceSample = 0.0F;
                        for (const auto sample : samples) {
                            if (std::fabs(sample - medianSample) <= robustRadius) {
                                const float delta = sample - meanSample;
                                varianceSample += delta * delta;
                            }
                        }
                        varianceSample /= static_cast<float>(std::max<std::size_t>(1, robustCount));
                        float cloneSample = medianSample;
                        float clonedTextureResidual = 0.0F;
                        bool hasCloneSample = false;
                        if (hasNegativeSideSample && hasPositiveSideSample) {
                            const float alongCoordinate =
                                static_cast<float>(x) * metadata.unitX + static_cast<float>(y) * metadata.unitY;
                            const auto alongBlock =
                                static_cast<std::uint32_t>(std::max(0.0F, std::floor(alongCoordinate / 18.0F)));
                            const float coherentSideBias = deterministicNoise(alongBlock, 0U, 19U) * 0.14F;
                            const float sideMix =
                                dottedPixel
                                    ? std::clamp(0.50F + signedDistance / std::max(1.0F, sampleBand * 3.0F) +
                                                     coherentSideBias,
                                                 0.14F, 0.86F)
                                    : std::clamp((signedDistance + sampleBand) / std::max(1.0F, sampleBand * 2.0F),
                                                 0.0F, 1.0F);
                            cloneSample = negativeSideSample * (1.0F - sideMix) + positiveSideSample * sideMix;
                            const bool useNegativeTexture =
                                signedDistance < -0.75F ||
                                (std::fabs(signedDistance) <= 0.75F && deterministicNoise(alongBlock, 0U, 47U) < 0.0F);
                            const float textureClone =
                                useNegativeTexture ? negativeSideTextureSample : positiveSideTextureSample;
                            const float textureBackground =
                                useNegativeTexture ? negativeSideSample : positiveSideSample;
                            clonedTextureResidual = std::clamp(textureClone - textureBackground, -0.040F, 0.040F);
                            hasCloneSample = true;
                        } else if (hasNegativeSideSample || hasPositiveSideSample) {
                            cloneSample = hasNegativeSideSample ? negativeSideSample : positiveSideSample;
                            hasCloneSample = true;
                        }
                        const float contextualSample = dottedPixel ? medianSample * 0.54F + meanSample * 0.46F
                                                                   : medianSample * 0.72F + meanSample * 0.28F;
                        const float directionalWeight = hasCloneSample ? (dottedPixel ? 0.96F : 0.50F) : 0.0F;
                        const float base =
                            contextualSample * (1.0F - directionalWeight) + cloneSample * directionalWeight;
                        backgroundReference[channel] = hasCloneSample ? cloneSample : contextualSample;
                        hasBackgroundReference[channel] = true;
                        const float textureNoise =
                            deterministicNoise(x, y, 97) * 0.85F + deterministicNoise(x, y, channel) * 0.15F;
                        const float texture = dottedPixel
                                                  ? clonedTextureResidual +
                                                        textureNoise * std::sqrt(std::max(0.0F, varianceSample)) * 0.18F
                                                  : textureNoise * std::sqrt(std::max(0.0F, varianceSample)) * 0.20F;
                        const float repaired = std::clamp(base + texture, sampleMin, sampleMax);
                        const float alpha = std::clamp(metadata.alpha, 0.0F, 1.0F);
                        const float original = image.pixels[pixel * image.channels + channel];
                        output.pixels[pixel * output.channels + channel] = original * (1.0F - alpha) + repaired * alpha;
                    }
                }

                if (output.channels >= 3) {
                    auto& red = output.pixels[pixel * output.channels];
                    auto& green = output.pixels[pixel * output.channels + 1];
                    auto& blue = output.pixels[pixel * output.channels + 2];
                    const float redExcess = red - std::max(green, blue);
                    const float magentaExcess = std::min(red, blue) - green;
                    const float alpha = std::clamp(metadata.alpha, 0.0F, 1.0F);
                    if (redExcess > 0.006F) {
                        const float target = std::max(green, blue) + 0.004F;
                        const float strength = std::clamp((redExcess - 0.006F) / 0.070F, 0.0F, 0.74F) * alpha;
                        red = red * (1.0F - strength) + target * strength;
                    }
                    if (magentaExcess > 0.006F) {
                        const float target = std::max(green, std::min(red, blue) - 0.004F);
                        const float strength = std::clamp((magentaExcess - 0.006F) / 0.070F, 0.0F, 0.62F) * alpha;
                        green = green * (1.0F - strength) + target * strength;
                    } else {
                        const float chroma = std::max({red, green, blue}) - std::min({red, green, blue});
                        const bool hasReference =
                            hasBackgroundReference[0] && hasBackgroundReference[1] && hasBackgroundReference[2];
                        const float referenceChroma =
                            hasReference
                                ? std::max({backgroundReference[0], backgroundReference[1], backgroundReference[2]}) -
                                      std::min({backgroundReference[0], backgroundReference[1], backgroundReference[2]})
                                : 0.0F;
                        const float allowedChroma = std::max(0.070F, referenceChroma + 0.018F);
                        if (chroma > allowedChroma) {
                            const float average = (red + green + blue) / 3.0F;
                            const float strength = std::clamp((chroma - allowedChroma) / 0.120F, 0.0F, 0.30F) * alpha;
                            const float targetRed = hasReference ? backgroundReference[0] : average;
                            const float targetGreen = hasReference ? backgroundReference[1] : average;
                            const float targetBlue = hasReference ? backgroundReference[2] : average;
                            red = red * (1.0F - strength) + targetRed * strength;
                            green = green * (1.0F - strength) + targetGreen * strength;
                            blue = blue * (1.0F - strength) + targetBlue * strength;
                        }
                    }
                }
            }
        });
        progress.reportRow(ArtifactTrailProgressStage::Inpainting, first + rows - 1, image.height, 0.65, 0.78);
    }
}

void TrailRepair::harmonize() const {
    TrailPatch harmonized(output);
    std::vector<float> haloLuminance;
    for (const auto& [pixel, metadata] : maskMetadata) {
        if (mask[pixel] != ordinaryMask)
            continue;
        const auto x = static_cast<std::uint32_t>(pixel % image.width);
        const auto y = static_cast<std::uint32_t>(pixel / image.width);
        const float alpha = std::clamp(metadata.alpha, 0.0F, 1.0F);
        if (alpha <= 0.0F) {
            continue;
        }

        haloLuminance.clear();
        const float normalX = -metadata.unitY;
        const float normalY = metadata.unitX;
        for (const int side : {-1, 1}) {
            for (const float distance : {12.0F, 16.0F, 20.0F, 24.0F, 30.0F}) {
                const float sx = static_cast<float>(x) + normalX * distance * static_cast<float>(side);
                const float sy = static_cast<float>(y) + normalY * distance * static_cast<float>(side);
                float red = 0.0F;
                float green = 0.0F;
                float blue = 0.0F;
                if (sampleChannelBilinear(image, mask, sx, sy, 0, red) &&
                    sampleChannelBilinear(image, mask, sx, sy, 1, green) &&
                    sampleChannelBilinear(image, mask, sx, sy, 2, blue)) {
                    haloLuminance.push_back(red * 0.2126F + green * 0.7152F + blue * 0.0722F);
                }
            }
        }
        if (haloLuminance.size() < 4) {
            for (std::int32_t dy = -12; dy <= 12; ++dy) {
                for (std::int32_t dx = -12; dx <= 12; ++dx) {
                    if (dx == 0 && dy == 0) {
                        continue;
                    }
                    const std::int32_t sx = static_cast<std::int32_t>(x) + dx;
                    const std::int32_t sy = static_cast<std::int32_t>(y) + dy;
                    if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                        sy >= static_cast<std::int32_t>(image.height)) {
                        continue;
                    }
                    const auto samplePixel = static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                             static_cast<std::uint32_t>(sx);
                    if (mask[samplePixel] || likelyArtificialColorSample(image, samplePixel)) {
                        continue;
                    }
                    const float red = output.pixels[samplePixel * output.channels];
                    const float green = output.pixels[samplePixel * output.channels + 1];
                    const float blue = output.pixels[samplePixel * output.channels + 2];
                    haloLuminance.push_back(red * 0.2126F + green * 0.7152F + blue * 0.0722F);
                }
            }
        }

        const auto base = pixel * output.channels;
        const float currentLuma =
            output.pixels[base] * 0.2126F + output.pixels[base + 1] * 0.7152F + output.pixels[base + 2] * 0.0722F;
        if (haloLuminance.size() >= 8) {
            const float targetLuma = median(haloLuminance);
            const float delta = std::clamp(targetLuma - currentLuma, -0.018F, 0.018F);
            const float strength = 0.28F * alpha;
            for (std::uint16_t channel = 0; channel < 3; ++channel) {
                harmonized[base + channel] = std::clamp(harmonized[base + channel] + delta * strength, 0.0F, 1.0F);
            }
        }

        float neighborSum[3] = {0.0F, 0.0F, 0.0F};
        float neighborWeight = 0.0F;
        for (std::int32_t dy = -1; dy <= 1; ++dy) {
            for (std::int32_t dx = -1; dx <= 1; ++dx) {
                const std::int32_t sx = static_cast<std::int32_t>(x) + dx;
                const std::int32_t sy = static_cast<std::int32_t>(y) + dy;
                if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                    sy >= static_cast<std::int32_t>(image.height)) {
                    continue;
                }
                const auto samplePixel = static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                         static_cast<std::uint32_t>(sx);
                const float weight = (dx == 0 && dy == 0) ? 2.0F : 1.0F;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    neighborSum[channel] += output.pixels[samplePixel * output.channels + channel] * weight;
                }
                neighborWeight += weight;
            }
        }
        if (neighborWeight > 0.0F) {
            const float strength = 0.08F * alpha;
            for (std::uint16_t channel = 0; channel < 3; ++channel) {
                const float smoothed = neighborSum[channel] / neighborWeight;
                harmonized[base + channel] = harmonized[base + channel] * (1.0F - strength) + smoothed * strength;
            }
        }
    }
    harmonized.apply();
}

void TrailRepair::textureEndpoints() const {
    TrailPatch endpointBandTextured(output);
    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool midLowTrail =
            centerRatio >= 0.60F && centerRatio < 0.90F && trail.length >= 160.0F && trail.length <= 760.0F;
        const bool lowHorizonTrail =
            centerRatio >= 0.93F && centerRatio <= 0.985F && trail.length >= 150.0F && trail.length <= 720.0F;
        const bool bottomEdgeHorizonTrail = isBottomEdgeAirplane(trail, centerRatio);
        const bool lowHorizonEndpointDrone = trail.kind == ArtifactTrailKind::Drone && trail.path.size() < 2 &&
                                             centerRatio >= 0.90F && centerRatio <= 0.955F && trail.length >= 180.0F &&
                                             trail.length <= 1300.0F;
        const bool midShortEndpointDrone = trail.kind == ArtifactTrailKind::Drone && trail.path.size() < 2 &&
                                           centerRatio >= 0.60F && centerRatio < 0.74F && trail.length >= 150.0F &&
                                           trail.length <= 420.0F;
        if (!midLowTrail && !lowHorizonTrail && !lowHorizonEndpointDrone && !bottomEdgeHorizonTrail) {
            continue;
        }

        const float bandRadius = (lowHorizonTrail || lowHorizonEndpointDrone)
                                     ? std::clamp(trail.width * 1.80F + 5.50F, 7.0F, 11.0F)
                                     : (midShortEndpointDrone ? std::clamp(trail.width * 1.05F + 4.10F, 6.20F, 8.20F)
                                                              : std::clamp(trail.width * 2.20F + 9.50F, 12.5F, 17.5F));
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, bandRadius, 3.0F, TrailExtent::Endpoints);
        for (std::int32_t y = minY; y <= maxY; ++y) {
            for (std::int32_t x = minX; x <= maxX; ++x) {
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance > bandRadius) {
                    continue;
                }

                const auto pixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                   static_cast<std::uint32_t>(x);
                if (likelyNeutralBrightStarSample(image, pixel)) {
                    continue;
                }

                const float normalX = -distance.unitY;
                const float normalY = distance.unitX;
                std::vector<float> targetSamples[3];
                std::vector<float> targetLumaSamples;
                for (auto& samples : targetSamples) {
                    samples.reserve(30);
                }
                targetLumaSamples.reserve(30);
                const std::array<float, 5> sampleOffsets =
                    (lowHorizonTrail || lowHorizonEndpointDrone)
                        ? std::array<float, 5>{14.0F, 22.0F, 34.0F, 50.0F, 70.0F}
                        : std::array<float, 5>{26.0F, 36.0F, 50.0F, 68.0F, 88.0F};
                const bool sampleSameSideOnly = bottomEdgeHorizonTrail && std::fabs(distance.signedDistance) > 0.65F;
                const float preferredSide = distance.signedDistance >= 0.0F ? 1.0F : -1.0F;
                for (const float sampleOffset : sampleOffsets) {
                    for (const float side : {-1.0F, 1.0F}) {
                        if (sampleSameSideOnly && side != preferredSide) {
                            continue;
                        }
                        for (const float tangentShift : {-5.0F, 0.0F, 5.0F}) {
                            const auto sx = static_cast<std::int32_t>(std::lround(
                                static_cast<float>(x) + normalX * sampleOffset * side + distance.unitX * tangentShift));
                            const auto sy = static_cast<std::int32_t>(std::lround(
                                static_cast<float>(y) + normalY * sampleOffset * side + distance.unitY * tangentShift));
                            if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                sy >= static_cast<std::int32_t>(image.height)) {
                                continue;
                            }
                            const auto sampleDistance =
                                distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                            if (sampleDistance.distance <= bandRadius + 4.0F) {
                                continue;
                            }
                            const auto samplePixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                static_cast<std::uint32_t>(sx);
                            if (likelyArtificialColorSample(image, samplePixel) ||
                                likelyNeutralBrightStarSample(image, samplePixel)) {
                                continue;
                            }
                            const auto sampleBase = samplePixel * output.channels;
                            const float red = output.pixels[sampleBase];
                            const float green = output.pixels[sampleBase + 1];
                            const float blue = output.pixels[sampleBase + 2];
                            targetSamples[0].push_back(red);
                            targetSamples[1].push_back(green);
                            targetSamples[2].push_back(blue);
                            targetLumaSamples.push_back(red * 0.2126F + green * 0.7152F + blue * 0.0722F);
                        }
                    }
                }
                if (targetLumaSamples.size() < 8) {
                    continue;
                }

                float target[3] = {0.0F, 0.0F, 0.0F};
                float channelStd[3] = {0.0F, 0.0F, 0.0F};
                const float targetPercentile = bottomEdgeHorizonTrail ? 0.64F : 0.50F;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    target[channel] = bottomEdgeHorizonTrail ? percentileValue(targetSamples[channel], targetPercentile)
                                                             : median(targetSamples[channel]);
                    const float meanSample =
                        std::accumulate(targetSamples[channel].begin(), targetSamples[channel].end(), 0.0F) /
                        static_cast<float>(targetSamples[channel].size());
                    float variance = 0.0F;
                    for (const float sample : targetSamples[channel]) {
                        const float delta = sample - meanSample;
                        variance += delta * delta;
                    }
                    variance /= static_cast<float>(targetSamples[channel].size());
                    channelStd[channel] = std::sqrt(std::max(0.0F, variance));
                }

                const auto base = pixel * output.channels;
                const float current[3] = {output.pixels[base], output.pixels[base + 1], output.pixels[base + 2]};
                const float currentLuma = current[0] * 0.2126F + current[1] * 0.7152F + current[2] * 0.0722F;
                const float targetLuma = bottomEdgeHorizonTrail ? percentileValue(targetLumaSamples, targetPercentile)
                                                                : median(targetLumaSamples);
                float colorResidual = 0.0F;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    colorResidual = std::max(colorResidual, std::fabs(current[channel] - target[channel]));
                }

                const float normalizedDistance = distance.distance / std::max(0.1F, bandRadius);
                const float distanceWeight = std::pow(1.0F - std::clamp(normalizedDistance, 0.0F, 1.0F),
                                                      (lowHorizonTrail || lowHorizonEndpointDrone) ? 0.54F : 0.62F);
                const bool darkerMidLowBand = midLowTrail && currentLuma + 0.0022F < targetLuma;
                const float lumaThreshold =
                    lowHorizonEndpointDrone ? 0.0024F
                                            : (lowHorizonTrail ? 0.0032F : (midShortEndpointDrone ? 0.0048F : 0.0036F));
                const float colorThreshold =
                    lowHorizonEndpointDrone ? 0.0048F
                                            : (lowHorizonTrail ? 0.0062F : (midShortEndpointDrone ? 0.0080F : 0.0068F));
                const bool visibleBand =
                    bottomEdgeHorizonTrail ||
                    (darkerMidLowBand && (!midShortEndpointDrone || distance.distance <= bandRadius * 0.72F)) ||
                    std::fabs(currentLuma - targetLuma) > lumaThreshold || colorResidual > colorThreshold;
                if (!visibleBand) {
                    continue;
                }
                const float originalPointEvidence =
                    localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                const bool bottomEdgeCore = bottomEdgeHorizonTrail &&
                                            distance.distance <= std::clamp(trail.width * 0.72F + 1.20F, 2.50F, 4.20F);
                const bool originalArtificial =
                    bottomEdgeCore || likelyArtificialColorSample(image, pixel) ||
                    originalPointEvidence > (bottomEdgeHorizonTrail ? 0.0022F : (lowHorizonTrail ? 0.0032F : 0.0045F));
                const float originalRestoreStrength =
                    bottomEdgeHorizonTrail && !originalArtificial
                        ? 0.0F
                        : (midLowTrail && !originalArtificial ? 0.22F * distanceWeight : 0.0F);
                const float toneStrength =
                    (bottomEdgeHorizonTrail
                         ? (originalArtificial ? 0.86F : 0.035F)
                         : (lowHorizonEndpointDrone
                                ? 0.74F
                                : (lowHorizonTrail ? 0.58F
                                                   : (midShortEndpointDrone ? (darkerMidLowBand ? 0.50F : 0.42F)
                                                                            : (darkerMidLowBand ? 0.68F : 0.54F))))) *
                    distanceWeight;
                const float textureStrength =
                    (bottomEdgeHorizonTrail
                         ? (originalArtificial ? 0.028F : 0.006F)
                         : (lowHorizonEndpointDrone
                                ? 0.045F
                                : (lowHorizonTrail ? 0.055F : (midShortEndpointDrone ? 0.095F : 0.060F)))) *
                    distanceWeight;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    const float noise = deterministicNoise(static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y),
                                                           static_cast<std::uint16_t>(channel + 607U)) *
                                        channelStd[channel] * textureStrength;
                    const float originalValue = image.pixels[base + channel];
                    const float restored =
                        current[channel] * (1.0F - originalRestoreStrength) + originalValue * originalRestoreStrength;
                    const float toned = restored * (1.0F - toneStrength) + target[channel] * toneStrength;
                    endpointBandTextured[base + channel] = std::clamp(toned + noise, 0.0F, 1.0F);
                }
            }
        }
    }
    endpointBandTextured.apply();
}

void TrailRepair::matchShortCores() const {
    TrailPatch midShortCoreMatched(output);
    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool midShortEndpointDrone = trail.kind == ArtifactTrailKind::Drone && trail.path.size() < 2 &&
                                           centerRatio >= 0.60F && centerRatio < 0.74F && trail.length >= 140.0F &&
                                           trail.length <= 460.0F;
        const bool midLowerShortEndpointDrone = trail.kind == ArtifactTrailKind::Drone && trail.path.size() < 2 &&
                                                centerRatio >= 0.78F && centerRatio <= 0.88F &&
                                                trail.length >= 220.0F && trail.length <= 340.0F;
        const bool bottomEdgeHorizonAirplane = isBottomEdgeAirplane(trail, centerRatio);
        if (!midShortEndpointDrone && !midLowerShortEndpointDrone && !bottomEdgeHorizonAirplane) {
            continue;
        }
        const float coreRadius =
            bottomEdgeHorizonAirplane
                ? std::clamp(trail.width * 1.35F + 4.60F, 7.20F, 9.80F)
                : (midLowerShortEndpointDrone ? std::clamp(trail.width * 0.92F + 2.70F, 4.80F, 6.40F)
                                              : std::clamp(trail.width * 1.55F + 4.80F, 8.20F, 10.80F));
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, coreRadius, 2.0F, TrailExtent::Endpoints);
        for (std::int32_t y = minY; y <= maxY; ++y) {
            for (std::int32_t x = minX; x <= maxX; ++x) {
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance > coreRadius) {
                    continue;
                }

                const auto pixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                   static_cast<std::uint32_t>(x);
                if (likelyNeutralBrightStarSample(image, pixel)) {
                    continue;
                }

                const float normalX = -distance.unitY;
                const float normalY = distance.unitX;
                std::vector<float> targetSamples[3];
                std::vector<float> targetLumaSamples;
                for (auto& samples : targetSamples) {
                    samples.reserve(24);
                }
                targetLumaSamples.reserve(24);
                const std::array<float, 5> repairOffsets =
                    bottomEdgeHorizonAirplane
                        ? std::array<float, 5>{14.0F, 24.0F, 38.0F, 56.0F, 78.0F}
                        : (midLowerShortEndpointDrone ? std::array<float, 5>{20.0F, 34.0F, 52.0F, 72.0F, 96.0F}
                                                      : std::array<float, 5>{24.0F, 40.0F, 62.0F, 88.0F, 118.0F});
                const bool sampleSameSideOnly = bottomEdgeHorizonAirplane && std::fabs(distance.signedDistance) > 0.65F;
                const float preferredSide = distance.signedDistance >= 0.0F ? 1.0F : -1.0F;
                for (const float offset : repairOffsets) {
                    for (const float side : {-1.0F, 1.0F}) {
                        if (sampleSameSideOnly && side != preferredSide) {
                            continue;
                        }
                        for (const float shift : {-5.0F, 0.0F, 5.0F}) {
                            const auto sx = static_cast<std::int32_t>(
                                std::lround(static_cast<float>(x) + normalX * offset * side + distance.unitX * shift));
                            const auto sy = static_cast<std::int32_t>(
                                std::lround(static_cast<float>(y) + normalY * offset * side + distance.unitY * shift));
                            if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                sy >= static_cast<std::int32_t>(image.height)) {
                                continue;
                            }
                            const auto sampleDistance =
                                distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                            if (sampleDistance.distance <= coreRadius + 3.0F) {
                                continue;
                            }
                            const auto samplePixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                static_cast<std::uint32_t>(sx);
                            if (likelyArtificialColorSample(image, samplePixel)) {
                                continue;
                            }
                            const auto sampleBase = samplePixel * output.channels;
                            const float red = output.pixels[sampleBase];
                            const float green = output.pixels[sampleBase + 1];
                            const float blue = output.pixels[sampleBase + 2];
                            targetSamples[0].push_back(red);
                            targetSamples[1].push_back(green);
                            targetSamples[2].push_back(blue);
                            targetLumaSamples.push_back(red * 0.2126F + green * 0.7152F + blue * 0.0722F);
                        }
                    }
                }
                if (targetLumaSamples.size() < 4) {
                    continue;
                }

                float target[3] = {0.0F, 0.0F, 0.0F};
                float channelStd[3] = {0.0F, 0.0F, 0.0F};
                const float targetPercentile =
                    bottomEdgeHorizonAirplane ? 0.64F : (midLowerShortEndpointDrone ? 0.48F : 0.55F);
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    target[channel] = percentileValue(targetSamples[channel], targetPercentile);
                    const float meanSample =
                        std::accumulate(targetSamples[channel].begin(), targetSamples[channel].end(), 0.0F) /
                        static_cast<float>(targetSamples[channel].size());
                    float variance = 0.0F;
                    for (const float sample : targetSamples[channel]) {
                        const float delta = sample - meanSample;
                        variance += delta * delta;
                    }
                    channelStd[channel] =
                        std::sqrt(std::max(0.0F, variance / static_cast<float>(targetSamples[channel].size())));
                }

                const auto base = pixel * output.channels;
                const float current[3] = {output.pixels[base], output.pixels[base + 1], output.pixels[base + 2]};
                const float currentLuma = current[0] * 0.2126F + current[1] * 0.7152F + current[2] * 0.0722F;
                const float targetLuma = percentileValue(targetLumaSamples, targetPercentile);
                float colorResidual = 0.0F;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    colorResidual = std::max(colorResidual, std::fabs(current[channel] - target[channel]));
                }
                const float distanceWeight =
                    std::pow(1.0F - std::clamp(distance.distance / std::max(0.1F, coreRadius), 0.0F, 1.0F), 0.70F);
                const float originalPointEvidence =
                    localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                const bool bottomEdgeCore = bottomEdgeHorizonAirplane &&
                                            distance.distance <= std::clamp(trail.width * 0.72F + 1.20F, 2.50F, 4.20F);
                const bool originalArtificial = bottomEdgeCore || likelyArtificialColorSample(image, pixel) ||
                                                originalPointEvidence > (bottomEdgeHorizonAirplane ? 0.0022F : 0.0048F);
                const float evidence = std::max(std::fabs(currentLuma - targetLuma), colorResidual * 0.75F);
                const bool visibleMismatch = std::fabs(currentLuma - targetLuma) >= 0.0016F || colorResidual >= 0.0038F;
                const float baseToneStrength =
                    bottomEdgeHorizonAirplane ? (originalArtificial ? 0.90F : 0.025F)
                                              : (midLowerShortEndpointDrone ? (originalArtificial ? 0.58F : 0.34F)
                                                                            : (originalArtificial ? 0.70F : 0.54F));
                const float evidenceToneStrength =
                    bottomEdgeHorizonAirplane && !originalArtificial
                        ? 0.0F
                        : (visibleMismatch ? std::clamp((evidence - 0.0008F) / 0.009F, 0.34F, 0.94F) : 0.0F);
                const float toneStrength = std::max(baseToneStrength, evidenceToneStrength) * distanceWeight;
                const float textureStrength =
                    (bottomEdgeHorizonAirplane ? (originalArtificial ? 0.040F : 0.006F)
                                               : (midLowerShortEndpointDrone ? (visibleMismatch ? 0.11F : 0.04F)
                                                                             : (visibleMismatch ? 0.18F : 0.07F))) *
                    distanceWeight;
                const float originalRestoreStrength =
                    originalArtificial ? 0.0F
                                       : (bottomEdgeHorizonAirplane
                                              ? 0.0F
                                              : (midLowerShortEndpointDrone ? (visibleMismatch ? 0.28F : 0.42F)
                                                                            : (visibleMismatch ? 0.72F : 0.88F))) *
                                             distanceWeight;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    const float noise = deterministicNoise(static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y),
                                                           static_cast<std::uint16_t>(channel + 719U)) *
                                        channelStd[channel] * textureStrength;
                    const float restored = current[channel] * (1.0F - originalRestoreStrength) +
                                           image.pixels[base + channel] * originalRestoreStrength;
                    const float toned = restored * (1.0F - toneStrength) + target[channel] * toneStrength;
                    midShortCoreMatched[base + channel] = std::clamp(toned + noise, 0.0F, 1.0F);
                }
            }
        }
    }
    midShortCoreMatched.apply();
}

void TrailRepair::matchBottomEdge() const {
    TrailPatch bottomEdgeScratchMatched(output);
    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool bottomEdgeHorizonAirplane = isBottomEdgeAirplane(trail, centerRatio);
        if (!bottomEdgeHorizonAirplane) {
            continue;
        }

        const float coreRadius = std::clamp(trail.width * 0.65F + 1.15F, 2.25F, 3.80F);
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, coreRadius, 2.0F, TrailExtent::Endpoints);
        for (std::int32_t y = minY; y <= maxY; ++y) {
            for (std::int32_t x = minX; x <= maxX; ++x) {
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance > coreRadius) {
                    continue;
                }

                const auto pixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                   static_cast<std::uint32_t>(x);
                const float originalPointEvidence =
                    localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                if (likelyNeutralBrightStarSample(image, pixel) && originalPointEvidence < 0.0035F) {
                    continue;
                }

                std::vector<float> targetSamples[3];
                for (auto& samples : targetSamples) {
                    samples.reserve(40);
                }
                const float normalX = -distance.unitY;
                const float normalY = distance.unitX;
                for (const float offset : {18.0F, 28.0F, 42.0F}) {
                    for (const float side : {-1.0F, 1.0F}) {
                        for (const float shift : {-7.0F, 0.0F, 7.0F}) {
                            const auto sx = static_cast<std::int32_t>(
                                std::lround(static_cast<float>(x) + normalX * offset * side + distance.unitX * shift));
                            const auto sy = static_cast<std::int32_t>(
                                std::lround(static_cast<float>(y) + normalY * offset * side + distance.unitY * shift));
                            if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                sy >= static_cast<std::int32_t>(image.height)) {
                                continue;
                            }
                            const auto sampleDistance =
                                distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                            if (sampleDistance.distance <= coreRadius + 1.25F) {
                                continue;
                            }
                            const auto samplePixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                static_cast<std::uint32_t>(sx);
                            if (likelyArtificialColorSample(image, samplePixel) ||
                                likelyNeutralBrightStarSample(image, samplePixel)) {
                                continue;
                            }
                            const auto sampleBase = samplePixel * output.channels;
                            targetSamples[0].push_back(output.pixels[sampleBase]);
                            targetSamples[1].push_back(output.pixels[sampleBase + 1]);
                            targetSamples[2].push_back(output.pixels[sampleBase + 2]);
                        }
                    }
                }
                if (targetSamples[0].size() < 12 || targetSamples[1].size() < 12 || targetSamples[2].size() < 12) {
                    continue;
                }

                float target[3] = {0.0F, 0.0F, 0.0F};
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    target[channel] = percentileValue(targetSamples[channel], 0.62F);
                }
                const float distanceWeight =
                    std::pow(1.0F - std::clamp(distance.distance / std::max(0.1F, coreRadius), 0.0F, 1.0F), 0.52F);
                const float strength = std::clamp(0.58F + distanceWeight * 0.40F, 0.58F, 0.98F);
                const auto base = pixel * output.channels;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    bottomEdgeScratchMatched[base + channel] =
                        output.pixels[base + channel] * (1.0F - strength) + target[channel] * strength;
                }
            }
        }
    }
    bottomEdgeScratchMatched.apply();
}

void TrailRepair::restoreShoulders() const {
    TrailPatch lowHorizonShoulderRestored(output);
    const auto restoreShoulder = [&](const ArtifactTrail& trail, float coreRadius, float shoulderRadius,
                                     float evidenceThreshold, float strengthCeiling) {
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, shoulderRadius, 2.0F, TrailExtent::Endpoints);
        for (std::int32_t y = minY; y <= maxY; ++y) {
            for (std::int32_t x = minX; x <= maxX; ++x) {
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance <= coreRadius || distance.distance > shoulderRadius) {
                    continue;
                }

                const auto pixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                   static_cast<std::uint32_t>(x);
                const float originalPointEvidence =
                    localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                if (likelyArtificialColorSample(image, pixel) || originalPointEvidence > evidenceThreshold) {
                    continue;
                }

                std::vector<float> targetSamples[3];
                std::vector<float> targetLumaSamples;
                for (auto& samples : targetSamples) {
                    samples.reserve(24);
                }
                targetLumaSamples.reserve(24);
                const float normalX = -distance.unitY;
                const float normalY = distance.unitX;
                const float sampleInner = std::max(shoulderRadius + 8.0F, distance.distance + 12.0F);
                const float preferredSide = distance.signedDistance >= 0.0F ? 1.0F : -1.0F;
                for (const float offset : {sampleInner, sampleInner + 18.0F, sampleInner + 42.0F}) {
                    for (const float side : {-1.0F, 1.0F}) {
                        if (side != preferredSide) {
                            continue;
                        }
                        for (const float shift : {-9.0F, 0.0F, 9.0F}) {
                            const auto sx = static_cast<std::int32_t>(
                                std::lround(static_cast<float>(x) + normalX * offset * side + distance.unitX * shift));
                            const auto sy = static_cast<std::int32_t>(
                                std::lround(static_cast<float>(y) + normalY * offset * side + distance.unitY * shift));
                            if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                sy >= static_cast<std::int32_t>(image.height)) {
                                continue;
                            }
                            const auto sampleDistance =
                                distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                            if (sampleDistance.distance <= shoulderRadius + 4.0F) {
                                continue;
                            }
                            const auto samplePixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                static_cast<std::uint32_t>(sx);
                            if (likelyArtificialColorSample(image, samplePixel) ||
                                likelyNeutralBrightStarSample(image, samplePixel)) {
                                continue;
                            }
                            const auto sampleBase = samplePixel * output.channels;
                            const float red = output.pixels[sampleBase];
                            const float green = output.pixels[sampleBase + 1];
                            const float blue = output.pixels[sampleBase + 2];
                            targetSamples[0].push_back(red);
                            targetSamples[1].push_back(green);
                            targetSamples[2].push_back(blue);
                            targetLumaSamples.push_back(red * 0.2126F + green * 0.7152F + blue * 0.0722F);
                        }
                    }
                }
                if (targetSamples[0].size() < 8 || targetSamples[1].size() < 8 || targetSamples[2].size() < 8 ||
                    targetLumaSamples.size() < 8) {
                    continue;
                }

                const float targetLuma = percentileValue(targetLumaSamples, 0.52F);
                float channelStd[3] = {0.0F, 0.0F, 0.0F};
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    const float meanSample =
                        std::accumulate(targetSamples[channel].begin(), targetSamples[channel].end(), 0.0F) /
                        static_cast<float>(targetSamples[channel].size());
                    float variance = 0.0F;
                    for (const float sample : targetSamples[channel]) {
                        const float delta = sample - meanSample;
                        variance += delta * delta;
                    }
                    channelStd[channel] =
                        std::sqrt(std::max(0.0F, variance / static_cast<float>(targetSamples[channel].size())));
                }

                const float shoulderPosition = std::clamp(
                    (shoulderRadius - distance.distance) / std::max(0.1F, shoulderRadius - coreRadius), 0.0F, 1.0F);
                const float strength = std::pow(shoulderPosition, 0.42F) * strengthCeiling;
                const auto base = pixel * output.channels;
                const float currentLuma = output.pixels[base] * 0.2126F + output.pixels[base + 1] * 0.7152F +
                                          output.pixels[base + 2] * 0.0722F;
                const float lumaOffset = std::clamp(targetLuma - currentLuma, -0.040F, 0.040F) * strength;
                std::vector<float> originalLumaSamples;
                originalLumaSamples.reserve(24);
                for (std::int32_t dy = -9; dy <= 9; dy += 3) {
                    for (std::int32_t dx = -9; dx <= 9; dx += 3) {
                        if (dx == 0 && dy == 0) {
                            continue;
                        }
                        const auto sx = x + dx;
                        const auto sy = y + dy;
                        if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                            sy >= static_cast<std::int32_t>(image.height)) {
                            continue;
                        }
                        const auto sampleDistance =
                            distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                        if (sampleDistance.distance <= coreRadius + 1.5F) {
                            continue;
                        }
                        const auto samplePixel =
                            static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                            static_cast<std::uint32_t>(sx);
                        if (likelyArtificialColorSample(image, samplePixel) ||
                            likelyNeutralBrightStarSample(image, samplePixel)) {
                            continue;
                        }
                        originalLumaSamples.push_back(luminanceAt(image, samplePixel));
                    }
                }
                float originalTexture = 0.0F;
                if (originalLumaSamples.size() >= 8) {
                    originalTexture =
                        std::clamp(luminanceAt(image, pixel) - median(originalLumaSamples), -0.020F, 0.020F) * 1.10F *
                        strength;
                }
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    const float texture =
                        deterministicNoise(static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y),
                                           static_cast<std::uint16_t>(channel + 911U)) *
                        channelStd[channel] * 0.68F * strength;
                    lowHorizonShoulderRestored[base + channel] =
                        std::clamp(output.pixels[base + channel] + lumaOffset + texture + originalTexture, 0.0F, 1.0F);
                }
            }
        }
    };

    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool bottomEdgeHorizonAirplane = isBottomEdgeAirplane(trail, centerRatio);
        if (!bottomEdgeHorizonAirplane) {
            continue;
        }
        const float coreRadius = std::clamp(trail.width * 0.68F + 1.35F, 2.50F, 4.20F);
        const float shoulderRadius = std::clamp(trail.width * 10.0F + 60.0F, 72.0F, 96.0F);
        restoreShoulder(trail, coreRadius, shoulderRadius, 0.0020F, 0.62F);
    }

    lowHorizonShoulderRestored.apply();
}

void TrailRepair::matchCrossSections() const {
    TrailPatch lowHorizonCrossSectionMatched(output);
    const auto repairCrossSection = [&](const ArtifactTrail& trail, float repairRadius, float sampleRadius,
                                        float strengthCeiling, float evidenceThreshold) {
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, sampleRadius, 3.0F, TrailExtent::FullPath);
        for (std::int32_t y = minY; y <= maxY; ++y) {
            for (std::int32_t x = minX; x <= maxX; ++x) {
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance > repairRadius) {
                    continue;
                }

                const auto pixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                   static_cast<std::uint32_t>(x);
                const float originalPointEvidence =
                    localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                const bool artificialBacked =
                    likelyArtificialColorSample(image, pixel) || originalPointEvidence > evidenceThreshold;
                if (likelyNeutralBrightStarSample(image, pixel) && !artificialBacked) {
                    continue;
                }

                const float normalX = -distance.unitY;
                const float normalY = distance.unitX;
                const float anchorX = static_cast<float>(x) - normalX * distance.signedDistance;
                const float anchorY = static_cast<float>(y) - normalY * distance.signedDistance;
                std::vector<float> negativeSamples[3];
                std::vector<float> positiveSamples[3];
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    negativeSamples[channel].reserve(12);
                    positiveSamples[channel].reserve(12);
                }

                for (const float sampleSide : {-1.0F, 1.0F}) {
                    for (const float offset : {sampleRadius, sampleRadius + 16.0F, sampleRadius + 34.0F}) {
                        for (const float shift : {-8.0F, 0.0F, 8.0F}) {
                            const auto sx = static_cast<std::int32_t>(
                                std::lround(anchorX + normalX * offset * sampleSide + distance.unitX * shift));
                            const auto sy = static_cast<std::int32_t>(
                                std::lround(anchorY + normalY * offset * sampleSide + distance.unitY * shift));
                            if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                sy >= static_cast<std::int32_t>(image.height)) {
                                continue;
                            }
                            const auto sampleDistance =
                                distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                            if (sampleDistance.distance <= repairRadius + 3.0F) {
                                continue;
                            }
                            const auto samplePixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                static_cast<std::uint32_t>(sx);
                            if (likelyArtificialColorSample(image, samplePixel) ||
                                likelyNeutralBrightStarSample(image, samplePixel)) {
                                continue;
                            }
                            const auto sampleBase = samplePixel * output.channels;
                            auto& samples = sampleSide < 0.0F ? negativeSamples : positiveSamples;
                            samples[0].push_back(output.pixels[sampleBase]);
                            samples[1].push_back(output.pixels[sampleBase + 1]);
                            samples[2].push_back(output.pixels[sampleBase + 2]);
                        }
                    }
                }
                if (negativeSamples[0].size() < 4 || positiveSamples[0].size() < 4) {
                    continue;
                }

                float negative[3] = {0.0F, 0.0F, 0.0F};
                float positive[3] = {0.0F, 0.0F, 0.0F};
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    negative[channel] = percentileValue(negativeSamples[channel], 0.50F);
                    positive[channel] = percentileValue(positiveSamples[channel], 0.50F);
                }
                const float blend = std::clamp(
                    (distance.signedDistance + repairRadius) / std::max(0.1F, repairRadius * 2.0F), 0.0F, 1.0F);
                const float distanceWeight =
                    std::pow(1.0F - std::clamp(distance.distance / std::max(0.1F, repairRadius), 0.0F, 1.0F), 0.70F);
                const float strength =
                    (artificialBacked ? std::max(0.72F, strengthCeiling) : strengthCeiling) * distanceWeight;
                const auto base = pixel * output.channels;
                const float targetRed = negative[0] * (1.0F - blend) + positive[0] * blend;
                const float targetGreen = negative[1] * (1.0F - blend) + positive[1] * blend;
                const float targetBlue = negative[2] * (1.0F - blend) + positive[2] * blend;
                const float targetLuma = targetRed * 0.2126F + targetGreen * 0.7152F + targetBlue * 0.0722F;
                const float currentLuma = output.pixels[base] * 0.2126F + output.pixels[base + 1] * 0.7152F +
                                          output.pixels[base + 2] * 0.0722F;
                const float lumaOffset = std::clamp(targetLuma - currentLuma, -0.024F, 0.024F) * strength;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    lowHorizonCrossSectionMatched[base + channel] =
                        std::clamp(output.pixels[base + channel] + lumaOffset, 0.0F, 1.0F);
                }
            }
        }
    };

    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool bottomEdgeHorizonAirplane = isBottomEdgeAirplane(trail, centerRatio);
        if (!bottomEdgeHorizonAirplane) {
            continue;
        }
        repairCrossSection(trail, std::clamp(trail.width * 1.05F + 4.4F, 7.0F, 10.0F),
                           std::clamp(trail.width * 2.6F + 16.0F, 22.0F, 34.0F), 0.20F, 0.0022F);
        repairCrossSection(trail, std::clamp(trail.width * 9.0F + 54.0F, 64.0F, 88.0F),
                           std::clamp(trail.width * 10.0F + 66.0F, 78.0F, 104.0F), 0.16F, 0.0022F);
    }

    lowHorizonCrossSectionMatched.apply();
}

void TrailRepair::diffuseCores() const {
    TrailPatch lowHorizonCoreDiffused(output);
    const auto diffuseLowHorizonCore = [&](const ArtifactTrail& trail, float diffuseRadius, float evidenceThreshold,
                                           float blendStrength) {
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, diffuseRadius, 3.0F, TrailExtent::FullPath);
        if (maxX < minX || maxY < minY) {
            return;
        }

        const auto patchWidth = static_cast<std::uint32_t>(maxX - minX + 1);
        const auto patchHeight = static_cast<std::uint32_t>(maxY - minY + 1);
        std::vector<std::uint8_t> patchMask(static_cast<std::size_t>(patchWidth) * patchHeight, 0);
        std::vector<float> patch(static_cast<std::size_t>(patchWidth) * patchHeight * output.channels, 0.0F);
        for (std::uint32_t py = 0; py < patchHeight; ++py) {
            for (std::uint32_t px = 0; px < patchWidth; ++px) {
                const auto x = minX + static_cast<std::int32_t>(px);
                const auto y = minY + static_cast<std::int32_t>(py);
                const auto imagePixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                        static_cast<std::uint32_t>(x);
                const auto patchPixel = static_cast<std::size_t>(py) * patchWidth + px;
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance <= diffuseRadius) {
                    const float originalPointEvidence =
                        localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                    const bool artificialBacked =
                        likelyArtificialColorSample(image, imagePixel) || originalPointEvidence > evidenceThreshold;
                    if (!likelyNeutralBrightStarSample(image, imagePixel) || artificialBacked) {
                        patchMask[patchPixel] = 1;
                    }
                }
                const auto imageBase = imagePixel * output.channels;
                const auto patchBase = patchPixel * output.channels;
                for (std::uint16_t channel = 0; channel < output.channels; ++channel) {
                    patch[patchBase + channel] = lowHorizonCoreDiffused[imageBase + channel];
                }
            }
        }

        std::vector<float> nextPatch = patch;
        for (std::uint8_t iteration = 0; iteration < 7; ++iteration) {
            nextPatch = patch;
            for (std::uint32_t py = 0; py < patchHeight; ++py) {
                for (std::uint32_t px = 0; px < patchWidth; ++px) {
                    const auto patchPixel = static_cast<std::size_t>(py) * patchWidth + px;
                    if (!patchMask[patchPixel]) {
                        continue;
                    }
                    float sum[3] = {0.0F, 0.0F, 0.0F};
                    float weightSum = 0.0F;
                    for (std::int32_t dy = -1; dy <= 1; ++dy) {
                        for (std::int32_t dx = -1; dx <= 1; ++dx) {
                            if (dx == 0 && dy == 0) {
                                continue;
                            }
                            const auto nx = static_cast<std::int32_t>(px) + dx;
                            const auto ny = static_cast<std::int32_t>(py) + dy;
                            if (nx < 0 || ny < 0 || nx >= static_cast<std::int32_t>(patchWidth) ||
                                ny >= static_cast<std::int32_t>(patchHeight)) {
                                continue;
                            }
                            const auto neighborPixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(ny)) * patchWidth +
                                static_cast<std::uint32_t>(nx);
                            const float weight = (dx == 0 || dy == 0) ? 1.0F : 0.70F;
                            const auto neighborBase = neighborPixel * output.channels;
                            for (std::uint16_t channel = 0; channel < 3; ++channel) {
                                sum[channel] += patch[neighborBase + channel] * weight;
                            }
                            weightSum += weight;
                        }
                    }
                    if (weightSum <= 0.0F) {
                        continue;
                    }
                    const auto base = patchPixel * output.channels;
                    const float iterationBlend = 0.58F;
                    for (std::uint16_t channel = 0; channel < 3; ++channel) {
                        const float neighborAverage = sum[channel] / weightSum;
                        nextPatch[base + channel] =
                            patch[base + channel] * (1.0F - iterationBlend) + neighborAverage * iterationBlend;
                    }
                }
            }
            patch.swap(nextPatch);
        }

        for (std::uint32_t py = 0; py < patchHeight; ++py) {
            for (std::uint32_t px = 0; px < patchWidth; ++px) {
                const auto patchPixel = static_cast<std::size_t>(py) * patchWidth + px;
                if (!patchMask[patchPixel]) {
                    continue;
                }
                const auto x = minX + static_cast<std::int32_t>(px);
                const auto y = minY + static_cast<std::int32_t>(py);
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                const float distanceWeight =
                    std::pow(1.0F - std::clamp(distance.distance / std::max(0.1F, diffuseRadius), 0.0F, 1.0F), 0.62F);
                const float strength = blendStrength * distanceWeight;
                const auto imagePixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                        static_cast<std::uint32_t>(x);
                const auto imageBase = imagePixel * output.channels;
                const auto patchBase = patchPixel * output.channels;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    lowHorizonCoreDiffused[imageBase + channel] =
                        lowHorizonCoreDiffused[imageBase + channel] * (1.0F - strength) +
                        patch[patchBase + channel] * strength;
                }
            }
        }
    };

    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool bottomEdgeHorizonAirplane = isBottomEdgeAirplane(trail, centerRatio);
        const bool midLowArtificial = centerRatio >= 0.86F && centerRatio <= 0.955F &&
                                      trail.kind != ArtifactTrailKind::Meteor && trail.length >= 150.0F;
        if (!bottomEdgeHorizonAirplane && !midLowArtificial) {
            continue;
        }
        diffuseLowHorizonCore(trail,
                              bottomEdgeHorizonAirplane ? std::clamp(trail.width * 0.90F + 3.8F, 5.8F, 8.2F)
                                                        : std::clamp(trail.width * 0.82F + 3.4F, 5.2F, 7.2F),
                              bottomEdgeHorizonAirplane ? 0.0022F : 0.0025F, bottomEdgeHorizonAirplane ? 0.68F : 0.56F);
    }

    lowHorizonCoreDiffused.apply();
}

void TrailRepair::rebalanceTexture() const {
    TrailPatch lowHorizonTextureRebalanced(output);
    const auto rebalanceLowHorizonTexture = [&](const ArtifactTrail& trail, float repairRadius, float sampleRadius,
                                                float evidenceThreshold, float lumaStrength, float textureStrength) {
        const auto [minX, maxX, minY, maxY] = trailBounds(trail, image, sampleRadius, 4.0F, TrailExtent::FullPath);
        for (std::int32_t y = minY; y <= maxY; ++y) {
            for (std::int32_t x = minX; x <= maxX; ++x) {
                const auto distance = distanceToPath(static_cast<float>(x), static_cast<float>(y), trail);
                if (distance.distance > repairRadius) {
                    continue;
                }

                const auto pixel = static_cast<std::size_t>(static_cast<std::uint32_t>(y)) * image.width +
                                   static_cast<std::uint32_t>(x);
                const float originalPointEvidence =
                    localDottedPointScore(trail, luminance, image, static_cast<float>(x), static_cast<float>(y));
                const bool artificialBacked =
                    likelyArtificialColorSample(image, pixel) || originalPointEvidence > evidenceThreshold;
                if (likelyNeutralBrightStarSample(image, pixel) && !artificialBacked) {
                    continue;
                }

                const float normalX = -distance.unitY;
                const float normalY = distance.unitX;
                const float anchorX = static_cast<float>(x) - normalX * distance.signedDistance;
                const float anchorY = static_cast<float>(y) - normalY * distance.signedDistance;
                std::vector<float> targetSamples[3];
                std::vector<float> targetLumaSamples;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    targetSamples[channel].reserve(24);
                }
                targetLumaSamples.reserve(24);

                for (const float sampleSide : {-1.0F, 1.0F}) {
                    for (const float offset : {sampleRadius, sampleRadius + 10.0F, sampleRadius + 24.0F}) {
                        for (const float shift : {-7.0F, 0.0F, 7.0F}) {
                            const auto sx = static_cast<std::int32_t>(
                                std::lround(anchorX + normalX * offset * sampleSide + distance.unitX * shift));
                            const auto sy = static_cast<std::int32_t>(
                                std::lround(anchorY + normalY * offset * sampleSide + distance.unitY * shift));
                            if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                                sy >= static_cast<std::int32_t>(image.height)) {
                                continue;
                            }
                            const auto sampleDistance =
                                distanceToPath(static_cast<float>(sx), static_cast<float>(sy), trail);
                            if (sampleDistance.distance <= repairRadius + 2.0F) {
                                continue;
                            }
                            const auto samplePixel =
                                static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                                static_cast<std::uint32_t>(sx);
                            if (likelyArtificialColorSample(image, samplePixel) ||
                                likelyNeutralBrightStarSample(image, samplePixel)) {
                                continue;
                            }
                            const auto sampleBase = samplePixel * output.channels;
                            const float red = output.pixels[sampleBase];
                            const float green = output.pixels[sampleBase + 1];
                            const float blue = output.pixels[sampleBase + 2];
                            targetSamples[0].push_back(red);
                            targetSamples[1].push_back(green);
                            targetSamples[2].push_back(blue);
                            targetLumaSamples.push_back(red * 0.2126F + green * 0.7152F + blue * 0.0722F);
                        }
                    }
                }
                if (targetLumaSamples.size() < 8) {
                    continue;
                }

                std::vector<float> localLumaSamples;
                std::vector<float> originalLumaSamples;
                localLumaSamples.reserve(24);
                originalLumaSamples.reserve(24);
                for (std::int32_t dy = -3; dy <= 3; ++dy) {
                    for (std::int32_t dx = -3; dx <= 3; ++dx) {
                        if (std::abs(dx) + std::abs(dy) > 4) {
                            continue;
                        }
                        const auto sx = x + dx;
                        const auto sy = y + dy;
                        if (sx < 0 || sy < 0 || sx >= static_cast<std::int32_t>(image.width) ||
                            sy >= static_cast<std::int32_t>(image.height)) {
                            continue;
                        }
                        const auto samplePixel =
                            static_cast<std::size_t>(static_cast<std::uint32_t>(sy)) * image.width +
                            static_cast<std::uint32_t>(sx);
                        if (likelyNeutralBrightStarSample(image, samplePixel)) {
                            continue;
                        }
                        const auto sampleBase = samplePixel * output.channels;
                        localLumaSamples.push_back(output.pixels[sampleBase] * 0.2126F +
                                                   output.pixels[sampleBase + 1] * 0.7152F +
                                                   output.pixels[sampleBase + 2] * 0.0722F);
                        if (!likelyArtificialColorSample(image, samplePixel)) {
                            originalLumaSamples.push_back(luminanceAt(image, samplePixel));
                        }
                    }
                }
                if (localLumaSamples.size() < 6) {
                    continue;
                }

                float targetLumaMean = 0.0F;
                for (const float sample : targetLumaSamples) {
                    targetLumaMean += sample;
                }
                targetLumaMean /= static_cast<float>(targetLumaSamples.size());
                float targetLumaVariance = 0.0F;
                for (const float sample : targetLumaSamples) {
                    const float delta = sample - targetLumaMean;
                    targetLumaVariance += delta * delta;
                }
                const float targetLumaStd =
                    std::sqrt(std::max(0.0F, targetLumaVariance / static_cast<float>(targetLumaSamples.size())));

                float localLumaMean = 0.0F;
                for (const float sample : localLumaSamples) {
                    localLumaMean += sample;
                }
                localLumaMean /= static_cast<float>(localLumaSamples.size());
                float localLumaVariance = 0.0F;
                for (const float sample : localLumaSamples) {
                    const float delta = sample - localLumaMean;
                    localLumaVariance += delta * delta;
                }
                const float localLumaStd =
                    std::sqrt(std::max(0.0F, localLumaVariance / static_cast<float>(localLumaSamples.size())));

                float channelStd[3] = {0.0F, 0.0F, 0.0F};
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    if (targetSamples[channel].empty()) {
                        continue;
                    }
                    const float meanSample =
                        std::accumulate(targetSamples[channel].begin(), targetSamples[channel].end(), 0.0F) /
                        static_cast<float>(targetSamples[channel].size());
                    float varianceSample = 0.0F;
                    for (const float sample : targetSamples[channel]) {
                        const float delta = sample - meanSample;
                        varianceSample += delta * delta;
                    }
                    channelStd[channel] =
                        std::sqrt(std::max(0.0F, varianceSample / static_cast<float>(targetSamples[channel].size())));
                }

                const float targetLuma = percentileValue(targetLumaSamples, 0.50F);
                const auto base = pixel * output.channels;
                const float currentLuma = output.pixels[base] * 0.2126F + output.pixels[base + 1] * 0.7152F +
                                          output.pixels[base + 2] * 0.0722F;
                const float smoothnessGap = std::max(0.0F, targetLumaStd * 0.92F - localLumaStd);
                const float smoothnessWeight =
                    std::clamp(smoothnessGap / std::max(0.0025F, targetLumaStd * 0.92F), 0.0F, 1.0F);
                const float residualWeight =
                    std::clamp((std::fabs(targetLuma - currentLuma) - 0.0014F) / 0.012F, 0.0F, 1.0F);
                if (!artificialBacked && smoothnessWeight < 0.16F && residualWeight < 0.12F) {
                    continue;
                }

                const float distanceWeight =
                    std::pow(1.0F - std::clamp(distance.distance / std::max(0.1F, repairRadius), 0.0F, 1.0F), 0.55F);
                const float evidenceWeight = std::max(smoothnessWeight * 0.82F, residualWeight);
                const float strength =
                    distanceWeight *
                    std::clamp((artificialBacked ? 0.36F : 0.18F) + evidenceWeight * 0.82F, 0.0F, 1.0F);
                const float lumaOffset =
                    std::clamp(targetLuma - currentLuma, -0.018F, 0.018F) * lumaStrength * strength;

                float originalTexture = 0.0F;
                if (!artificialBacked && originalLumaSamples.size() >= 8) {
                    originalTexture =
                        std::clamp(luminanceAt(image, pixel) - median(originalLumaSamples), -0.012F, 0.012F) * 0.58F *
                        strength;
                }
                const float missingTexture = std::min(0.018F, std::max(0.0F, targetLumaStd - localLumaStd * 0.55F));
                const float lumaGrain =
                    deterministicNoise(static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y), 1319U) *
                    missingTexture * textureStrength * strength;
                for (std::uint16_t channel = 0; channel < 3; ++channel) {
                    const float chromaGrain =
                        deterministicNoise(static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y),
                                           static_cast<std::uint16_t>(channel + 1471U)) *
                        channelStd[channel] * textureStrength * 0.18F * strength;
                    lowHorizonTextureRebalanced[base + channel] = std::clamp(
                        output.pixels[base + channel] + lumaOffset + lumaGrain + chromaGrain + originalTexture, 0.0F,
                        1.0F);
                }
            }
        }
    };

    for (const auto& trail : horizonTrails) {
        const float centerRatio = centerY(trail) / std::max(1.0F, static_cast<float>(image.height));
        const bool bottomEdgeHorizonAirplane = isBottomEdgeAirplane(trail, centerRatio);
        const bool midLowArtificial = centerRatio >= 0.86F && centerRatio <= 0.955F &&
                                      trail.kind != ArtifactTrailKind::Meteor && trail.length >= 150.0F;
        if (!bottomEdgeHorizonAirplane && !midLowArtificial) {
            continue;
        }
        const float repairRadius = bottomEdgeHorizonAirplane ? std::clamp(trail.width * 1.15F + 4.8F, 7.5F, 11.0F)
                                                             : std::clamp(trail.width * 1.05F + 4.2F, 6.3F, 8.8F);
        const float sampleRadius = bottomEdgeHorizonAirplane ? std::clamp(trail.width * 1.5F + 8.0F, 12.0F, 18.0F)
                                                             : std::clamp(trail.width * 1.4F + 8.0F, 11.0F, 17.0F);
        rebalanceLowHorizonTexture(trail, repairRadius, sampleRadius, bottomEdgeHorizonAirplane ? 0.0022F : 0.0024F,
                                   bottomEdgeHorizonAirplane ? 1.00F : 0.74F,
                                   bottomEdgeHorizonAirplane ? 1.24F : 0.86F);
    }

    lowHorizonTextureRebalanced.apply();
}

} // namespace photonstack::detail::artifacts
