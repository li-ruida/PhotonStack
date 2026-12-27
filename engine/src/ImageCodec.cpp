#include "ImageTransfer.hpp"
#include "Platform/RasterBackend.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/RawCodec.hpp"

#include <array>
#include <limits>

namespace photonstack {
namespace {
using detail::transfer::finiteUnitValue;
using detail::transfer::linearToSRGB;
using detail::transfer::srgbToLinear;
using raster::readError;

bool validRawDecodeOptionsImpl(const RawDecodeOptions& options) {
    const auto validWhiteBalance = [&] {
        switch (options.whiteBalanceMode) {
        case RawWhiteBalanceMode::Camera:
        case RawWhiteBalanceMode::Auto:
        case RawWhiteBalanceMode::Daylight:
        case RawWhiteBalanceMode::Manual:
            return true;
        }
        return false;
    }();
    const auto validBlackLevel = [&] {
        switch (options.blackLevelMode) {
        case RawBlackLevelMode::Camera:
        case RawBlackLevelMode::Auto:
        case RawBlackLevelMode::Manual:
            return true;
        }
        return false;
    }();
    const auto validDemosaic = [&] {
        switch (options.demosaicQuality) {
        case RawDemosaicQuality::Fast:
        case RawDemosaicQuality::Balanced:
        case RawDemosaicQuality::High:
            return true;
        }
        return false;
    }();
    return validWhiteBalance && validBlackLevel && validDemosaic &&
           std::isfinite(options.manualWhiteBalanceTemperature) &&
           options.manualWhiteBalanceTemperature >= 2000.0F &&
           options.manualWhiteBalanceTemperature <= 50000.0F &&
           std::isfinite(options.manualWhiteBalanceTint) &&
           options.manualWhiteBalanceTint >= -150.0F && options.manualWhiteBalanceTint <= 150.0F &&
           std::isfinite(options.exposureBias) && options.exposureBias >= -5.0F && options.exposureBias <= 5.0F &&
           std::isfinite(options.manualBlackLevel) &&
           options.manualBlackLevel >= 0.0F && options.manualBlackLevel <= 1.0F;
}

bool validFitsDecodeOptions(const FitsDecodeOptions& options) {
    switch (options.mode) {
    case FitsDecodeMode::DisplayNormalized:
    case FitsDecodeMode::Scientific:
        return true;
    }
    return false;
}

float pixelCoverage(const ImageBuffer& image, std::size_t offset) {
    if (image.channels != 4) {
        return 1.0F;
    }
    const float alpha = image.pixels[offset + 3];
    return std::isfinite(alpha) ? std::clamp(alpha, 0.0F, 1.0F) : 0.0F;
}

float scaledColorValue(float value, float gain) {
    if (!std::isfinite(value)) {
        return 0.0F;
    }
    const double product = std::max(0.0, static_cast<double>(value) * static_cast<double>(gain));
    return static_cast<float>(
        std::min(product, static_cast<double>(std::numeric_limits<float>::max()))
    );
}

std::array<float, 3> automaticBlackLevel(const ImageBuffer& image) {
    constexpr std::size_t binCount = 4096;
    constexpr double percentile = 0.001;
    std::array<std::array<double, binCount>, 3> histograms{};
    double totalWeight = 0.0;
    for (std::size_t offset = 0; offset + 2 < image.pixels.size(); offset += image.channels) {
        const double coverage = pixelCoverage(image, offset);
        if (!(coverage > 0.0)) {
            continue;
        }
        bool valid = true;
        for (std::size_t channel = 0; channel < 3; ++channel) {
            valid = valid && std::isfinite(image.pixels[offset + channel]);
        }
        if (!valid) {
            continue;
        }
        for (std::size_t channel = 0; channel < 3; ++channel) {
            const double value = std::clamp(static_cast<double>(image.pixels[offset + channel]), 0.0, 1.0);
            const auto bin = std::min<std::size_t>(
                binCount - 1,
                static_cast<std::size_t>(value * static_cast<double>(binCount - 1))
            );
            histograms[channel][bin] += coverage;
        }
        totalWeight += coverage;
    }

    std::array<float, 3> levels{};
    if (!(totalWeight > 0.0)) {
        return levels;
    }
    const double targetWeight = totalWeight * percentile;
    for (std::size_t channel = 0; channel < 3; ++channel) {
        double cumulative = 0.0;
        for (std::size_t bin = 0; bin < binCount; ++bin) {
            cumulative += histograms[channel][bin];
            if (cumulative >= targetWeight) {
                levels[channel] = static_cast<float>(bin) / static_cast<float>(binCount - 1);
                break;
            }
        }
    }
    return levels;
}

void applyBlackLevel(ImageBuffer& image, const RawDecodeOptions& options) {
    if (image.channels < 3 || options.blackLevelMode == RawBlackLevelMode::Camera) {
        return;
    }

    const auto levels = options.blackLevelMode == RawBlackLevelMode::Manual
                            ? std::array<float, 3>{options.manualBlackLevel, options.manualBlackLevel,
                                                   options.manualBlackLevel}
                            : automaticBlackLevel(image);

    detail::parallelRanges(image.pixelCount(), 65536, [&](std::size_t begin, std::size_t end) {
        for (std::size_t pixel = begin; pixel < end; ++pixel) {
            const auto offset = pixel * image.channels;
            if (!(pixelCoverage(image, offset) > 0.0F)) {
                image.pixels[offset] = 0.0F;
                image.pixels[offset + 1] = 0.0F;
                image.pixels[offset + 2] = 0.0F;
                continue;
            }
            image.pixels[offset] = std::max(0.0F, image.pixels[offset] - levels[0]);
            image.pixels[offset + 1] = std::max(0.0F, image.pixels[offset + 1] - levels[1]);
            image.pixels[offset + 2] = std::max(0.0F, image.pixels[offset + 2] - levels[2]);
        }
    });
}

std::array<double, 3> correlatedColorTemperatureRGB(double temperature) {
    const double t = std::clamp(temperature, 1667.0, 50000.0);
    const double t2 = t * t;
    const double t3 = t2 * t;
    const double x = t <= 4000.0
                         ? -0.2661239e9 / t3 - 0.2343580e6 / t2 + 0.8776956e3 / t + 0.179910
                         : -3.0258469e9 / t3 + 2.1070379e6 / t2 + 0.2226347e3 / t + 0.240390;
    double y = 0.0;
    if (t <= 2222.0) {
        y = -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683;
    } else if (t <= 4000.0) {
        y = -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867;
    } else {
        y = 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483;
    }
    const double safeY = std::max(y, 1.0e-6);
    const double X = x / safeY;
    const double Y = 1.0;
    const double Z = std::max(0.0, (1.0 - x - y) / safeY);
    return {
        std::max(1.0e-6, 3.2404542 * X - 1.5371385 * Y - 0.4985314 * Z),
        std::max(1.0e-6, -0.9692660 * X + 1.8760108 * Y + 0.0415560 * Z),
        std::max(1.0e-6, 0.0556434 * X - 0.2040259 * Y + 1.0572252 * Z),
    };
}

std::array<float, 3> manualWhiteBalanceGains(float temperature, float tint) {
    const auto reference = correlatedColorTemperatureRGB(6500.0);
    const auto source = correlatedColorTemperatureRGB(temperature);
    std::array<double, 3> gains{
        reference[0] / source[0],
        reference[1] / source[1],
        reference[2] / source[2],
    };
    gains[1] *= std::exp2(-static_cast<double>(tint) / 150.0);
    const double normalization = std::max(gains[1], 1.0e-6);
    return {
        static_cast<float>(gains[0] / normalization),
        1.0F,
        static_cast<float>(gains[2] / normalization),
    };
}

std::array<float, 3> whiteBalanceGains(const ImageBuffer& image, const RawDecodeOptions& options) {
    if (image.channels < 3 || options.whiteBalanceMode == RawWhiteBalanceMode::Camera) {
        return {1, 1, 1};
    }

    std::array<float, 3> gains = {1.0F, 1.0F, 1.0F};
    if (options.whiteBalanceMode == RawWhiteBalanceMode::Daylight ||
        options.whiteBalanceMode == RawWhiteBalanceMode::Manual) {
        const auto manual = manualWhiteBalanceGains(
            options.whiteBalanceMode == RawWhiteBalanceMode::Daylight
                ? 5500.0F
                : options.manualWhiteBalanceTemperature,
            options.whiteBalanceMode == RawWhiteBalanceMode::Daylight ? 0.0F : options.manualWhiteBalanceTint
        );
        gains[0] = manual[0];
        gains[1] = manual[1];
        gains[2] = manual[2];
    } else if (options.whiteBalanceMode == RawWhiteBalanceMode::Auto) {
        double sum[3] = {0.0, 0.0, 0.0};
        double totalWeight = 0.0;
        for (std::size_t offset = 0; offset + 2 < image.pixels.size(); offset += image.channels) {
            const double coverage = pixelCoverage(image, offset);
            if (!(coverage > 0.0) || !std::isfinite(image.pixels[offset]) ||
                !std::isfinite(image.pixels[offset + 1]) || !std::isfinite(image.pixels[offset + 2])) {
                continue;
            }
            sum[0] += static_cast<double>(image.pixels[offset]) * coverage;
            sum[1] += static_cast<double>(image.pixels[offset + 1]) * coverage;
            sum[2] += static_cast<double>(image.pixels[offset + 2]) * coverage;
            totalWeight += coverage;
        }
        if (totalWeight > 0.0) {
            const double meanR = sum[0] / totalWeight;
            const double meanG = sum[1] / totalWeight;
            const double meanB = sum[2] / totalWeight;
            const double target = (meanR + meanG + meanB) / 3.0;
            gains[0] = meanR > 0.000001 ? static_cast<float>(target / meanR) : 1.0F;
            gains[1] = meanG > 0.000001 ? static_cast<float>(target / meanG) : 1.0F;
            gains[2] = meanB > 0.000001 ? static_cast<float>(target / meanB) : 1.0F;
        }
    }

    return gains;
}

void convertSRGBToLinear(ImageBuffer& image) {
    if (image.channels < 3 || image.colorEncoding == ColorEncoding::Linear) {
        return;
    }

    detail::parallelRanges(image.pixelCount(), 65536, [&](std::size_t begin, std::size_t end) {
        for (std::size_t pixel = begin; pixel < end; ++pixel) {
            const auto offset = pixel * image.channels;
            image.pixels[offset] = srgbToLinear(image.pixels[offset]);
            image.pixels[offset + 1] = srgbToLinear(image.pixels[offset + 1]);
            image.pixels[offset + 2] = srgbToLinear(image.pixels[offset + 2]);
        }
    });
    image.colorEncoding = ColorEncoding::Linear;
}

void applyRawDecodeOptionsImpl(ImageBuffer& image, const RawDecodeOptions& options) {
    if (image.channels < 3) {
        if (options.linearOutput) image.colorEncoding = ColorEncoding::Linear;
        return;
    }
    const bool fromSRGB = image.colorEncoding == ColorEncoding::SRGB;
    const bool autoBlack = options.blackLevelMode == RawBlackLevelMode::Auto;
    const bool autoWhite = options.whiteBalanceMode == RawWhiteBalanceMode::Auto;
    // Automatic levels need the preceding stage's pixels to compute their statistics.
    if (autoBlack || autoWhite) {
        if (fromSRGB) convertSRGBToLinear(image);
        applyBlackLevel(image, options);
    }
    const auto gains = whiteBalanceGains(image, options);
    const bool balance = options.whiteBalanceMode != RawWhiteBalanceMode::Camera;
    const bool expose = std::isfinite(options.exposureBias) && std::abs(options.exposureBias) >= .0001F;
    const double multiplier = expose ? std::exp2(static_cast<double>(options.exposureBias)) : 1;
    detail::parallelRanges(image.pixelCount(), 32768, [&](std::size_t first, std::size_t last) {
        for (auto p = first; p < last; ++p) {
            auto* sample = image.pixels.data() + p * image.channels;
            if (image.channels == 4) {
                sample[3] = finiteUnitValue(sample[3]);
                if (sample[3] == 0) { std::fill_n(sample, 3, 0.F); continue; }
            }
            for (int c = 0; c < 3; ++c) {
                float v = sample[c];
                if (!autoBlack && !autoWhite) {
                    if (fromSRGB) v = srgbToLinear(v);
                    if (options.blackLevelMode == RawBlackLevelMode::Manual)
                        v = std::max(0.F, v - options.manualBlackLevel);
                }
                if (balance) v = scaledColorValue(v, gains[c]);
                if (expose) v = static_cast<float>(std::min(std::max(0., double(v) * multiplier), double(std::numeric_limits<float>::max())));
                sample[c] = options.linearOutput ? v : linearToSRGB(v);
            }
        }
    });
    image.colorEncoding = options.linearOutput ? ColorEncoding::Linear : ColorEncoding::SRGB;
}

} // namespace

const char* imageReadBackendName(ImageReadBackend backend) {
    switch (backend) {
    case ImageReadBackend::ImageIO:
        return "imageio";
    case ImageReadBackend::AppleRaw:
        return "apple-raw";
    case ImageReadBackend::Fits:
        return "fits";
    case ImageReadBackend::SystemRaster:
        return "system-raster";
    case ImageReadBackend::LibRaw:
        return "libraw";
    case ImageReadBackend::Unknown:
        return "unknown";
    }
    return "unknown";
}

bool isValidRawDecodeOptions(const RawDecodeOptions& options) {
    return validRawDecodeOptionsImpl(options);
}

void applyRawDecodeOptions(ImageBuffer& image, const RawDecodeOptions& options) {
    if (!isValidRawDecodeOptions(options) || image.empty() ||
        (image.channels != 3 && image.channels != 4) || image.pixels.size() != image.sampleCount()) {
        return;
    }
    applyRawDecodeOptionsImpl(image, options);
}

ImageReadResult ImageCodec::read(const std::filesystem::path& path) const {
    return read(path, {});
}

ImageReadResult ImageCodec::read(const std::filesystem::path& path, const ImageReadOptions& options) const {
    if (isFitsPath(path)) {
        if (!validFitsDecodeOptions(options.fits)) {
            return readError("ArgumentInvalid", "FITS decode options are invalid");
        }
        const FitsCodec fits;
        return fits.read(path, options.fits);
    }
    if (isRawPath(path) && !isValidRawDecodeOptions(options.raw)) {
        return readError("ArgumentInvalid", "RAW decode options are invalid");
    }

    return raster::read(path, options);
}

} // namespace photonstack
