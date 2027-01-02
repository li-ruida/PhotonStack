#include "Luminance.hpp"
#include "photonstack/StarDetector.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/StageProfile.hpp"
#include <atomic>

#include "Platform/Accelerator.hpp"
#include <algorithm>
#include <bit>
#include <cmath>
#include <limits>
#include <span>
#include <string>
#include <vector>

#include "MaskedImageSampling.hpp"
#include "StarDetectionStatistics.hpp"

namespace photonstack {
namespace {

StarDetectionResult detectionError(std::string code, std::string message) {
    StarDetectionResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

float luminanceAt(const ImageBuffer& image, std::uint32_t x, std::uint32_t y) {
    const auto offset = (static_cast<std::size_t>(y) * image.width + x) * image.channels;
    if (image.channels < 3) {
        return image.pixels[offset];
    }
    // Preserve the native peak thresholds and the centroids used to register frames.
    return detail::rec709Luminance(image.pixels[offset], image.pixels[offset + 1], image.pixels[offset + 2]);
}

StarDetectionResult detectLuminanceBuffer(
    std::uint32_t width,
    std::uint32_t height,
    std::span<const float> luminance,
    const StarDetectionOptions& options,
    std::span<const float> coverage = {}
) {
    if (width == 0 || height == 0 || luminance.size() != static_cast<std::size_t>(width) * height) {
        return detectionError("ImageBufferInvalid", "Input luminance must match the image dimensions");
    }
    if (!coverage.empty() && coverage.size() != luminance.size()) {
        return detectionError("ImageBufferInvalid", "Input coverage must match the image dimensions");
    }
    if (std::any_of(coverage.begin(), coverage.end(), [](float value) { return !std::isfinite(value); })) {
        return detectionError("ImageBufferInvalid", "Input coverage must be finite");
    }
    if (options.border == 0) {
        return detectionError("ArgumentInvalid", "Star detection border must be at least one pixel");
    }
    const auto requiredSize = static_cast<std::uint64_t>(options.border) * 2U + 1U;
    if (width < requiredSize || height < requiredSize) {
        return detectionError("ImageTooSmall", "Input image is too small for star detection");
    }
    if (!std::isfinite(options.sigmaThreshold) || !std::isfinite(options.minPeak) ||
        options.sigmaThreshold <= 0.0F) {
        return detectionError("ArgumentInvalid", "Star detection thresholds must be finite and sigmaThreshold positive");
    }
    if (options.maxStars == 0) {
        return detectionError("ArgumentInvalid", "maxStars must be greater than zero");
    }

    const auto coverageAt = [&](std::size_t index) {
        return coverage.empty() ? 1.0F : coverage[index];
    };
    const auto isValid = [&](std::size_t index) {
        return std::isfinite(luminance[index]) && std::isfinite(coverageAt(index)) &&
               coverageAt(index) > 1.0e-6F;
    };
    double mean = 0.0;
    double standardDeviation = 0.0;
    if (options.robustStatistics) {
        std::vector<float> valid;
        bool anyCovered = false;
        if (coverage.empty()) {
            // Guard luminance is usually a dense plane. Copy it in bulk
            // and retain the same finite samples in the same order.
            valid.assign(luminance.begin(), luminance.end());
            std::erase_if(valid, [](float v) { return !std::isfinite(v); });
            anyCovered = !valid.empty();
        } else {
            valid.reserve(luminance.size());
            for (std::size_t i = 0; i < luminance.size(); ++i) {
                if (!isValid(i)) continue;
                anyCovered = true;
                if (coverageAt(i) >= .99F) valid.push_back(luminance[i]);
            }
        }
        if (!anyCovered) {
            return detectionError("ImageCoverageEmpty", "Star detection requires at least one valid pixel");
        }
        if (valid.size() < 16) return detectionError("ImageCoverageEmpty", "Robust stellar statistics need complete pixel coverage");
        mean = detail::stellarMedian(valid);
        detail::parallelRanges(valid.size(), 65536, [&](std::size_t first, std::size_t last) noexcept {
            for (auto i = first; i < last; ++i)
                valid[i] = float(std::abs(valid[i] - mean));
        });
        standardDeviation = detail::stellarMedian(valid) * 1.482602218505602;
    } else {
        double sum = 0.0;
        double totalCoverage = 0.0;
        for (std::size_t index = 0; index < luminance.size(); ++index) {
            if (!isValid(index)) continue;
            const double weight = std::clamp(static_cast<double>(coverageAt(index)), 0.0, 1.0);
            sum += static_cast<double>(luminance[index]) * weight;
            totalCoverage += weight;
        }
        if (!(totalCoverage > 1.0e-6) || !std::isfinite(totalCoverage)) {
            return detectionError("ImageCoverageEmpty", "Star detection requires at least one valid pixel");
        }
        mean = sum / totalCoverage;
        double variance = 0.0;
        for (std::size_t index = 0; index < luminance.size(); ++index) {
            if (!isValid(index)) continue;
            const double delta = static_cast<double>(luminance[index]) - mean;
            variance += delta * delta * std::clamp(static_cast<double>(coverageAt(index)), 0.0, 1.0);
        }
        standardDeviation = std::sqrt(std::max(0.0, variance / totalCoverage));
    }
    const double threshold = std::max(static_cast<double>(options.minPeak),
                                      mean + static_cast<double>(options.sigmaThreshold) * standardDeviation);

    const auto effectiveLuminance = [&](std::size_t index) {
        const double weight = std::clamp(static_cast<double>(coverageAt(index)), 0.0, 1.0);
        return mean + (static_cast<double>(luminance[index]) - mean) * weight;
    };

    PixelStorage peakMask;
    if constexpr (detail::accelerator.peakMask.invoke != nullptr) {
        if (detail::currentStage.preferMetal && threshold > mean && runtime::ComputePolicy::image(luminance.size()))
            detail::accelerator.peakMask(luminance, std::nextafter(float(threshold), -INFINITY), peakMask);
    }
    struct RankedStar {
        Star star;
        double flux = 0.0;
    };
    std::vector<std::vector<RankedStar>> rowStars(height);
    detail::parallelRanges(
        height - 2 * options.border, std::max<std::size_t>(1, 65536 / width), [&](std::size_t first, std::size_t last) {
            for (auto row = first; row < last; ++row) {
                const auto y = static_cast<std::uint32_t>(row) + options.border;
                auto& stars = rowStars[y];
                for (std::uint32_t x = options.border; x < width - options.border; ++x) {
                    if (!peakMask.empty()) {
                        const std::size_t index = static_cast<std::size_t>(y) * width + x;
                        const auto word = index / 32;
                        if (word < peakMask.size()) {
                            const auto bits = std::bit_cast<std::uint32_t>(peakMask[word]) >> (index % 32);
                            const auto skip = bits ? unsigned(std::countr_zero(bits)) : unsigned(32 - index % 32);
                            if (skip) {
                                x += std::min(skip, width - options.border - x) - 1;
                                continue;
                            }
                        }
                    }
                    const auto centerIndex = static_cast<std::size_t>(y) * width + x;
                    if (!isValid(centerIndex)) {
                        continue;
                    }
                    const double center = effectiveLuminance(centerIndex);
                    if (center < threshold) {
                        continue;
                    }

                    bool isLocalMaximum = true;
                    for (int dy = -1; dy <= 1 && isLocalMaximum; ++dy) {
                        for (int dx = -1; dx <= 1; ++dx) {
                            if (dx == 0 && dy == 0) {
                                continue;
                            }
                            const auto neighborX = static_cast<std::uint32_t>(static_cast<int>(x) + dx);
                            const auto neighborY = static_cast<std::uint32_t>(static_cast<int>(y) + dy);
                            const auto neighborIndex = static_cast<std::size_t>(neighborY) * width + neighborX;
                            if (!isValid(neighborIndex)) {
                                continue;
                            }
                            const double neighbor = effectiveLuminance(neighborIndex);
                            const bool equalEarlierPixel =
                                neighbor == center && (neighborY < y || (neighborY == y && neighborX < x));
                            if (neighbor > center || equalEarlierPixel) {
                                isLocalMaximum = false;
                                break;
                            }
                        }
                    }
                    if (!isLocalMaximum) {
                        continue;
                    }

                    double weightedX = 0.0;
                    double weightedY = 0.0;
                    double flux = 0.0;
                    for (int dy = -1; dy <= 1; ++dy) {
                        for (int dx = -1; dx <= 1; ++dx) {
                            const auto sampleX = static_cast<std::uint32_t>(static_cast<int>(x) + dx);
                            const auto sampleY = static_cast<std::uint32_t>(static_cast<int>(y) + dy);
                            const auto sampleIndex = static_cast<std::size_t>(sampleY) * width + sampleX;
                            if (!isValid(sampleIndex)) {
                                continue;
                            }
                            const double sample = luminance[sampleIndex];
                            const double signal = std::max(0.0, sample - mean) *
                                                  std::clamp(static_cast<double>(coverageAt(sampleIndex)), 0.0, 1.0);
                            weightedX += static_cast<double>(sampleX) * signal;
                            weightedY += static_cast<double>(sampleY) * signal;
                            flux += signal;
                        }
                    }

                    if (!(flux > 0.0) || !std::isfinite(flux)) {
                        continue;
                    }

                    const double centroidX = weightedX / flux;
                    const double centroidY = weightedY / flux;
                    double momentXX = 0.0;
                    double momentYY = 0.0;
                    double momentXY = 0.0;
                    for (int dy = -1; dy <= 1; ++dy) {
                        for (int dx = -1; dx <= 1; ++dx) {
                            const auto sampleX = static_cast<std::uint32_t>(static_cast<int>(x) + dx);
                            const auto sampleY = static_cast<std::uint32_t>(static_cast<int>(y) + dy);
                            const auto sampleIndex = static_cast<std::size_t>(sampleY) * width + sampleX;
                            if (!isValid(sampleIndex)) {
                                continue;
                            }
                            const double sample = luminance[sampleIndex];
                            const double signal = std::max(0.0, sample - mean) *
                                                  std::clamp(static_cast<double>(coverageAt(sampleIndex)), 0.0, 1.0);
                            const double offsetX = static_cast<double>(sampleX) - centroidX;
                            const double offsetY = static_cast<double>(sampleY) - centroidY;
                            momentXX += offsetX * offsetX * signal;
                            momentYY += offsetY * offsetY * signal;
                            momentXY += offsetX * offsetY * signal;
                        }
                    }
                    momentXX /= flux;
                    momentYY /= flux;
                    momentXY /= flux;
                    const double trace = momentXX + momentYY;
                    const double determinant = std::max(0.0, momentXX * momentYY - momentXY * momentXY);
                    const double discriminant = std::max(0.0, trace * trace * 0.25 - determinant);
                    const double majorVariance = std::max(0.0, trace * 0.5 + std::sqrt(discriminant));
                    const double minorVariance = std::max(0.0, trace * 0.5 - std::sqrt(discriminant));
                    const double sigmaMajor = std::sqrt(majorVariance);
                    const double sigmaMinor = std::sqrt(minorVariance);
                    const double fwhm = 2.35482 * sigmaMajor;
                    const double eccentricity =
                        sigmaMajor <= 0.0
                            ? 0.0
                            : std::sqrt(std::max(0.0, 1.0 - (sigmaMinor * sigmaMinor) / (sigmaMajor * sigmaMajor)));

                    stars.push_back({
                        .star =
                            {
                                .x = static_cast<float>(centroidX),
                                .y = static_cast<float>(centroidY),
                                .flux = static_cast<float>(
                                    std::min(flux, static_cast<double>(std::numeric_limits<float>::max()))),
                                .peak = luminance[centerIndex],
                                .fwhm = static_cast<float>(fwhm),
                                .eccentricity = static_cast<float>(eccentricity),
                            },
                        .flux = flux,
                    });
                }
            }
        });
    std::size_t starCount = 0;
    for (const auto& row : rowStars)
        starCount += row.size();
    std::vector<RankedStar> stars;
    stars.reserve(starCount);
    for (auto& row : rowStars) {
        stars.insert(stars.end(), row.begin(), row.end());
        std::vector<RankedStar>().swap(row);
    }

    std::sort(stars.begin(), stars.end(), [](const RankedStar& left, const RankedStar& right) {
        // Descriptor matching can cut a catalog inside a group of equally
        // bright stars. Break exact ties before filtering or taking a prefix,
        // using the original double flux before rounding to float.
        if (left.flux != right.flux) return left.flux > right.flux;
        if (left.star.y != right.star.y) return left.star.y < right.star.y;
        return left.star.x < right.star.x;
    });
    std::vector<Star> filteredStars;
    filteredStars.reserve(std::min(stars.size(), options.maxStars));
    constexpr float minSeparationSquared = 3.0F * 3.0F;
    // A spatial index keeps complete counting linear in typical dense fields.
    // Every accepted center participates, including those beyond the return cap.
    constexpr auto missing = std::numeric_limits<std::size_t>::max();
    struct Center { float x, y; std::size_t next; };
    const auto columns = (std::size_t(width) + 2) / 3;
    const auto rows = (std::size_t(height) + 2) / 3;
    std::vector<std::size_t> heads;
    std::vector<Center> centers;
    if (options.countAllDetections) heads.assign(columns * rows, missing);
    for (const auto& ranked : stars) {
        const auto& star = ranked.star;
        if (options.countAllDetections) {
            const auto cx = std::min(columns - 1, std::size_t(star.x / 3));
            const auto cy = std::min(rows - 1, std::size_t(star.y / 3));
            bool tooClose = false;
            for (auto y = cy == 0 ? 0 : cy - 1; y <= std::min(rows - 1, cy + 1) && !tooClose; ++y)
                for (auto x = cx == 0 ? 0 : cx - 1; x <= std::min(columns - 1, cx + 1) && !tooClose; ++x)
                    for (auto index = heads[y * columns + x]; index != missing; index = centers[index].next) {
                        const float dx = centers[index].x - star.x, dy = centers[index].y - star.y;
                        if (dx * dx + dy * dy < minSeparationSquared) { tooClose = true; break; }
                    }
            if (tooClose) continue;
            const auto cell = cy * columns + cx;
            centers.push_back({star.x, star.y, heads[cell]});
            heads[cell] = centers.size() - 1;
            if (filteredStars.size() < options.maxStars) filteredStars.push_back(star);
            continue;
        }
        const bool tooClose = std::any_of(filteredStars.begin(), filteredStars.end(), [&](const Star& selected) {
            const float dx = selected.x - star.x;
            const float dy = selected.y - star.y;
            return dx * dx + dy * dy < minSeparationSquared;
        });
        if (tooClose) {
            continue;
        }
        filteredStars.push_back(star);
        if (filteredStars.size() >= options.maxStars) {
            break;
        }
    }

    StarDetectionResult result;
    result.ok = true;
    result.detectedCount = options.countAllDetections ? centers.size() : filteredStars.size();
    result.stars = std::move(filteredStars);
    return result;
}

} // namespace

StarDetectionResult StarDetector::detect(const ImageBuffer& image, const StarDetectionOptions& options) const {
    const detail::StageScope timer(detail::Stage::Stars);
    if (image.empty() || image.channels == 0 || image.pixels.size() != image.sampleCount()) {
        return detectionError("ImageBufferInvalid", "Input image must be a non-empty float buffer");
    }
    if (options.border == 0) {
        return detectionError("ArgumentInvalid", "Star detection border must be at least one pixel");
    }
    const auto requiredSize = static_cast<std::uint64_t>(options.border) * 2U + 1U;
    if (image.width < requiredSize || image.height < requiredSize) {
        return detectionError("ImageTooSmall", "Input image is too small for star detection");
    }
    if (!std::isfinite(options.sigmaThreshold) || !std::isfinite(options.minPeak) ||
        options.sigmaThreshold <= 0.0F) {
        return detectionError("ArgumentInvalid", "Star detection thresholds must be finite and sigmaThreshold positive");
    }
    if (options.maxStars == 0) {
        return detectionError("ArgumentInvalid", "maxStars must be greater than zero");
    }
    if (image.channels == 1) {
        if (!std::all_of(image.pixels.begin(), image.pixels.end(), [](float value) { return std::isfinite(value); })) {
            return detectionError("ImageBufferInvalid", "Covered image colors must be finite");
        }
        return detectLuminanceBuffer(image.width, image.height, image.pixels, options);
    }
    std::vector<float> luminance(image.pixelCount(), 0.0F);
    std::vector<float> coverage(image.channels == 4 ? image.pixelCount() : 0, 0.0F);
    // Preserve the serial scan's first invalid pixel and diagnostic text.
    std::atomic<std::size_t> invalid{std::numeric_limits<std::size_t>::max()};
    const auto markInvalid = [&](std::size_t pixel, std::size_t kind) noexcept {
        const auto candidate = pixel * 4 + kind;
        auto current = invalid.load(std::memory_order_relaxed);
        while (candidate < current && !invalid.compare_exchange_weak(current, candidate, std::memory_order_relaxed)) {
        }
    };
    detail::parallelRows(image.width, image.height, [&](int y) noexcept {
        for (std::uint32_t x = 0; x < image.width; ++x) {
            const auto pixel = static_cast<std::size_t>(y) * image.width + x;
            const auto offset = pixel * image.channels;
            float pixelCoverage = 1.0F;
            if (image.channels == 4) {
                const float alpha = image.pixels[offset + 3];
                if (!std::isfinite(alpha)) {
                    markInvalid(pixel, 0);
                    continue;
                }
                pixelCoverage = std::clamp(alpha, 0.0F, 1.0F);
                coverage[pixel] = pixelCoverage;
            }
            if (pixelCoverage <= 1.0e-6F) {
                continue;
            }
            for (std::uint16_t channel = 0; channel < detail::colorChannelCount(image); ++channel) {
                if (!std::isfinite(image.pixels[offset + channel])) {
                    markInvalid(pixel, 1);
                }
            }
            const float value = luminanceAt(image, x, y);
            if (!std::isfinite(value)) {
                markInvalid(pixel, 2);
                continue;
            }
            luminance[pixel] = value;
        }
    });
    if (const auto first = invalid.load(std::memory_order_relaxed); first != std::numeric_limits<std::size_t>::max()) {
        constexpr const char* messages[] = {"Input image alpha must be finite", "Covered image colors must be finite",
                                            "Covered image luminance must be finite"};
        return detectionError("ImageBufferInvalid", messages[first % 4]);
    }

    return detectLuminanceBuffer(image.width, image.height, luminance, options, coverage);
}

StarDetectionResult StarDetector::detectLuminance(std::uint32_t width, std::uint32_t height,
                                                  std::span<const float> luminance,
                                                  const StarDetectionOptions& options) const {
    return detectLuminanceBuffer(width, height, luminance, options);
}

StarDetectionResult StarDetector::detectLuminanceWithCoverage(std::uint32_t width, std::uint32_t height,
                                                              std::span<const float> luminance,
                                                              std::span<const float> coverage,
                                                              const StarDetectionOptions& options) const {
    const detail::StageScope timer(detail::Stage::Stars);
    return detectLuminanceBuffer(width, height, luminance, options, coverage);
}

} // namespace photonstack
