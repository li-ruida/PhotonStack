#include "TonePreview.hpp"
#include "photonstack/Stretch.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <string>
#include <utility>
#include <vector>

#include "ExactSampleRanks.hpp"
#include "MaskedImageSampling.hpp"
#include "photonstack/ParallelRanges.hpp"

namespace photonstack {
namespace {

StretchResult stretchError(std::string code, std::string message) {
    StretchResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

float stretchSample(float value, const StretchOptions& options, double gamma) {
    const double normalized = std::clamp(
        (static_cast<double>(value) - options.blackPoint) /
            (static_cast<double>(options.whitePoint) - options.blackPoint),
        0.0, 1.0
    );

    double stretched = std::pow(normalized, gamma);

    if (options.arcsinhStrength > 0.0F) {
        const double strength = options.arcsinhStrength;
        stretched = std::asinh(stretched * strength) / std::asinh(strength);
    }
    return static_cast<float>(std::clamp(stretched, 0.0, 1.0));
}

double luminanceAt(const ImageBuffer& image, std::size_t pixel) {
    const auto offset = pixel * image.channels;
    if (image.channels >= 3) {
        return static_cast<double>(image.pixels[offset]) * 0.2126 +
               static_cast<double>(image.pixels[offset + 1]) * 0.7152 +
               static_cast<double>(image.pixels[offset + 2]) * 0.0722;
    }
    return image.pixels[offset];
}

using WeightedSample = detail::WeightedValue;

// Split by rank so the independently sorted ranges concatenate in order.
// Partition boundaries depend only on sample count, not on the worker budget.
void sortCoveredSamples(std::vector<WeightedSample>& samples) {
    const auto less = [](const auto& a, const auto& b) { return a.value < b.value; };
    const auto count = samples.size();
    std::size_t parts = 1;
    while (parts < 32 && count / parts >= 524288) {
        detail::parallelRanges(parts, 1, [&](std::size_t first, std::size_t last) {
            for (auto i = first; i < last; ++i) {
                auto begin = samples.begin() + count * i / parts;
                auto middle = samples.begin() + count * (2 * i + 1) / (2 * parts);
                auto end = samples.begin() + count * (i + 1) / parts;
                std::nth_element(begin, middle, end, less);
            }
        });
        parts *= 2;
    }
    detail::parallelRanges(parts, 1, [&](std::size_t first, std::size_t last) {
        for (auto i = first; i < last; ++i) {
            std::sort(samples.begin() + count * i / parts, samples.begin() + count * (i + 1) / parts, less);
        }
    });
}

// Both consumers supply a nonempty stream ordered by value. Preserve the
// adjacent-sample average when cumulative coverage hits the midpoint.
template<class Next>
double orderedMedian(std::size_t count, double total, Next next) {
    double cumulative = 0;
    const double half = total * 0.5;
    for (std::size_t i = 0; i < count; ++i) {
        const auto sample = next();
        cumulative += sample.weight;
        if (i + 1 == count) return sample.value;
        if (cumulative < half) continue;
        if (cumulative - half <= std::max(1.0, total) * 1.0e-12) {
            return (sample.value + next().value) * 0.5;
        }
        return sample.value;
    }
    return 0;
}

double weightedDeviation(const std::vector<WeightedSample>& samples, double center, double total) {
    // Distance from the median increases in both directions. Merge those
    // two sorted runs lazily, without copying or sorting a second image.
    auto right = std::lower_bound(samples.begin(), samples.end(), center,
        [](const auto& sample, double value) { return sample.value < value; });
    auto left = right;
    return orderedMedian(samples.size(), total, [&] {
        const bool takeLeft = right == samples.end() ||
            (left != samples.begin() && center - (left - 1)->value <= right->value - center);
        const auto& sample = takeLeft ? *--left : *right++;
        return WeightedSample{std::fabs(sample.value - center), sample.weight};
    });
}

std::vector<WeightedSample> validLuminanceSamples(const ImageBuffer& image) {
    std::vector<WeightedSample> values;
    values.reserve(image.pixelCount());
    for (std::size_t pixel = 0; pixel < image.pixelCount(); ++pixel) {
        const auto offset = pixel * image.channels;
        float coverage = 1.0F;
        if (image.channels == 4) {
            const float alpha = image.pixels[offset + 3];
            if (!std::isfinite(alpha)) {
                continue;
            }
            coverage = std::clamp(alpha, 0.0F, 1.0F);
        }
        if (coverage <= 1.0e-6F || !detail::pixelHasValidColor(image, pixel)) {
            continue;
        }
        const double value = luminanceAt(image, pixel);
        if (std::isfinite(value)) {
            values.push_back({.value = value, .weight = coverage});
        }
    }
    return values;
}

using detail::AutoStatistics;

AutoStatistics autoStatistics(const ImageBuffer& image, float clip, bool coveredColorsValidated) {
    // Binary masks have unit weight on every retained pixel. Avoid a full
    // WeightedSample buffer for the common masked-border case.
    bool opaque = true, fractional = false;
    if (image.channels == 4) {
        for (std::size_t p = 0; p < image.pixelCount(); ++p) {
            const auto coverage = detail::pixelCoverage(image, p);
            if (coverage == 1.0F) continue;
            opaque = false;
            if (coverage > 1.0e-6F) { fractional = true; break; }
        }
    }
    if (!fractional) {
        std::vector<double> values;
        if (opaque && coveredColorsValidated) {
            values.resize(image.pixelCount());
            detail::parallelRanges(values.size(), 262144, [&](std::size_t begin, std::size_t end) {
                for (std::size_t pixel = begin; pixel < end; ++pixel) {
                    values[pixel] = luminanceAt(image, pixel);
                }
            });
        } else {
            values.reserve(image.pixelCount());
            for (std::size_t pixel = 0; pixel < image.pixelCount(); ++pixel) {
                if (detail::pixelHasValidColor(image, pixel)) values.push_back(luminanceAt(image, pixel));
            }
        }
        if (values.empty()) return {};
        AutoStatistics result;
        detail::ExactSampleRanks<double> ranks(values);
        result.minimum = ranks.minimum();
        result.maximum = ranks.maximum();
        result.background = ranks.median();
        result.white = ranks.select(static_cast<std::size_t>(static_cast<double>(clip) * (values.size() - 1)));
        detail::parallelRanges(values.size(), 262144, [&](std::size_t first, std::size_t last) {
            for (auto i = first; i < last; ++i) values[i] = std::fabs(values[i] - result.background);
        });
        result.mad = detail::ExactSampleRanks<double>(values).median() * 1.4826;
        result.valid = true;
        return result;
    }
    auto luminance = validLuminanceSamples(image);
    if (luminance.empty()) return {};
    sortCoveredSamples(luminance);
    double total = 0;
    for (const auto& sample : luminance) total += sample.weight;
    AutoStatistics result;
    result.minimum = luminance.front().value;
    result.maximum = luminance.back().value;
    auto current = luminance.begin();
    result.background = orderedMedian(luminance.size(), total, [&] { return *current++; });
    result.mad = weightedDeviation(luminance, result.background, total) * 1.4826;
    const double rank = static_cast<double>(clip) * std::max(0.0, total - 1.0);
    double cumulative = 0;
    for (const auto& sample : luminance) {
        cumulative += sample.weight;
        if (cumulative > rank) { result.white = sample.value; break; }
    }
    result.valid = true;
    return result;
}

StretchOptions autoParameters(const AutoStatistics& stats, const AutoStretchOptions& options) {
    const double background = stats.background;
    const double dataScale =
        std::max({1.0, std::fabs(background), std::fabs(stats.minimum), std::fabs(stats.maximum)});
    const double minimumSpan = dataScale * 1.0e-6;
    double black = std::max(stats.minimum, background - static_cast<double>(options.shadowsSigma) * stats.mad);
    double white = stats.white;
    if (!std::isfinite(black) || !std::isfinite(white) || white - black <= minimumSpan) {
        black = background - minimumSpan;
        white = background + minimumSpan;
    }
    const double floatLimit = std::numeric_limits<float>::max();
    black = std::clamp(black, -floatLimit, floatLimit);
    white = std::clamp(white, -floatLimit, floatLimit);
    float blackPoint = static_cast<float>(black);
    float whitePoint = static_cast<float>(white);
    if (!(whitePoint > blackPoint)) {
        const float center = static_cast<float>(std::clamp(background, -floatLimit, floatLimit));
        if (center >= std::numeric_limits<float>::max()) {
            blackPoint = std::nextafter(center, -std::numeric_limits<float>::infinity());
            whitePoint = center;
        } else if (center <= -std::numeric_limits<float>::max()) {
            blackPoint = center;
            whitePoint = std::nextafter(center, std::numeric_limits<float>::infinity());
        } else {
            blackPoint = std::nextafter(center, -std::numeric_limits<float>::infinity());
            whitePoint = std::nextafter(center, std::numeric_limits<float>::infinity());
        }
    }
    const double normalizedBackground = std::clamp(
        (background - blackPoint) / (static_cast<double>(whitePoint) - blackPoint), 0.001, 0.999
    );
    const double target = std::clamp(static_cast<double>(options.targetBackground), 0.001, 0.999);
    const double gamma = std::log(target) / std::log(normalizedBackground);
    const float midPoint = static_cast<float>(std::clamp(std::pow(0.5, 1.0 / gamma), 0.001, 0.999));

    return {
        .blackPoint = blackPoint,
        .midPoint = midPoint,
        .whitePoint = whitePoint,
        .arcsinhStrength = options.arcsinhStrength,
    };
}

// Once finite covered channels and alpha have been checked, luminance (a
// convex combination of float samples accumulated in double) is finite too.
StretchResult stretchValidatedImage(ImageBuffer image, const StretchOptions& options) {
    const double mid = std::clamp(static_cast<double>(options.midPoint), 0.001, 0.999);
    const double gamma = std::log(0.5) / std::log(mid);
    detail::parallelRanges(image.pixelCount(), 262144, [&](std::size_t begin, std::size_t end) noexcept {
        for (std::size_t pixel = begin; pixel < end; ++pixel) {
            const auto offset = pixel * image.channels;
            if (detail::pixelCoverage(image, pixel) <= 1.0e-6F) {
                detail::clearMaskedPixel(image, pixel);
                continue;
            }
            const auto colorChannels = std::min<std::uint16_t>(3, image.channels);
            if (options.preserveColor && colorChannels >= 3) {
                const double luminance = luminanceAt(image, pixel);
                const float mapped = stretchSample(static_cast<float>(luminance), options, gamma);
                // Measure color ratios from the selected black point. Background
                // subtraction can leave signed samples with luminance near zero;
                // dividing by that original luminance amplifies chroma without bound.
                const double signal = luminance - options.blackPoint;
                if (signal <= 1.0e-6) {
                    image.pixels[offset] = mapped;
                    image.pixels[offset + 1] = mapped;
                    image.pixels[offset + 2] = mapped;
                } else {
                    const double ratio = mapped / signal;
                    image.pixels[offset] =
                        static_cast<float>(std::clamp((image.pixels[offset] - options.blackPoint) * ratio, 0.0, 1.0));
                    image.pixels[offset + 1] =
                        static_cast<float>(std::clamp((image.pixels[offset + 1] - options.blackPoint) * ratio, 0.0, 1.0));
                    image.pixels[offset + 2] =
                        static_cast<float>(std::clamp((image.pixels[offset + 2] - options.blackPoint) * ratio, 0.0, 1.0));
                }
            } else {
                for (std::uint16_t channel = 0; channel < colorChannels; ++channel) {
                    image.pixels[offset + channel] = stretchSample(image.pixels[offset + channel], options, gamma);
                }
            }
        }
    });
    image.colorEncoding = ColorEncoding::SRGB;

    StretchResult result;
    result.ok = true;
    result.image = std::move(image);
    return result;
}

} // namespace

detail::AutoStatistics detail::previewStatistics(const ImageBuffer& image) {
    return autoStatistics(image, AutoStretchOptions{}.highlightClip, false);
}

StretchOptions detail::previewStretch(const AutoStatistics& stats, float target) {
    return autoParameters(stats, AutoStretchOptions{.targetBackground = target});
}

StretchResult Stretch::apply(const ImageBuffer& image, const StretchOptions& options) const {
    if (image.empty() || image.channels == 0 || image.pixels.size() != image.sampleCount()) {
        return stretchError("ImageBufferInvalid", "Input image must be a non-empty float image");
    }
    if (!std::isfinite(options.blackPoint) || !std::isfinite(options.midPoint) ||
        !std::isfinite(options.whitePoint) || !std::isfinite(options.arcsinhStrength)) {
        return stretchError("ArgumentInvalid", "Stretch options must be finite");
    }
    if (options.whitePoint <= options.blackPoint) {
        return stretchError("ArgumentInvalid", "whitePoint must be greater than blackPoint");
    }
    if (options.midPoint <= 0.0F || options.midPoint >= 1.0F) {
        return stretchError("ArgumentInvalid", "midPoint must be between 0 and 1");
    }
    if (options.arcsinhStrength < 0.0F) {
        return stretchError("ArgumentInvalid", "arcsinhStrength must be greater than or equal to zero");
    }
    if (detail::imageHasInvalidCoveredColor(image)) {
        return stretchError("ImageBufferInvalid", "Covered image colors and alpha must be finite");
    }

    return stretchValidatedImage(image, options);
}

StretchOptions Stretch::estimateAuto(const ImageBuffer& image, const AutoStretchOptions& options) const {
    if (image.empty() || image.channels == 0 || image.pixels.size() != image.sampleCount()) {
        return {};
    }
    const AutoStretchOptions defaults;
    const AutoStretchOptions safeOptions{
        .shadowsSigma = std::isfinite(options.shadowsSigma) && options.shadowsSigma > 0.0F
                            ? options.shadowsSigma
                            : defaults.shadowsSigma,
        .targetBackground = std::isfinite(options.targetBackground) && options.targetBackground > 0.0F &&
                                    options.targetBackground < 1.0F
                                ? options.targetBackground
                                : defaults.targetBackground,
        .highlightClip = std::isfinite(options.highlightClip) && options.highlightClip > 0.0F &&
                                 options.highlightClip <= 1.0F
                             ? options.highlightClip
                             : defaults.highlightClip,
        .arcsinhStrength = std::isfinite(options.arcsinhStrength) && options.arcsinhStrength >= 0.0F
                               ? options.arcsinhStrength
                               : defaults.arcsinhStrength,
    };
    const auto stats = autoStatistics(image, safeOptions.highlightClip, false);
    return stats.valid ? autoParameters(stats, safeOptions) : StretchOptions{};
}

namespace {
template<class Buffer>
StretchResult autoStretch(Buffer&& image, const AutoStretchOptions& options) {
    if (image.empty() || image.channels == 0 || image.pixels.size() != image.sampleCount()) {
        return stretchError("ImageBufferInvalid", "Input image must be a non-empty float image");
    }
    if (!std::isfinite(options.shadowsSigma) || !std::isfinite(options.targetBackground) ||
        !std::isfinite(options.highlightClip) || !std::isfinite(options.arcsinhStrength) ||
        options.shadowsSigma <= 0.0F || options.targetBackground <= 0.0F || options.targetBackground >= 1.0F ||
        options.highlightClip <= 0.0F || options.highlightClip > 1.0F || options.arcsinhStrength < 0.0F) {
        return stretchError("ArgumentInvalid", "Auto stretch options are outside valid ranges");
    }

    if (detail::imageHasInvalidCoveredColor(image)) {
        return stretchError("ImageBufferInvalid", "Covered image colors and alpha must be finite");
    }

    const auto stats = autoStatistics(image, options.highlightClip, true);
    if (!stats.valid) {
        return stretchError("ImageCoverageEmpty", "Auto stretch requires at least one valid covered pixel");
    }

    const auto parameters = autoParameters(stats, options);
    return stretchValidatedImage(std::forward<Buffer>(image), parameters);
}

} // namespace

StretchResult Stretch::applyAuto(const ImageBuffer& image, const AutoStretchOptions& options) const {
    return autoStretch(image, options);
}

StretchResult Stretch::applyAuto(ImageBuffer&& image, const AutoStretchOptions& options) const {
    return autoStretch(std::move(image), options);
}

} // namespace photonstack
