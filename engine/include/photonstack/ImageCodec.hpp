#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>

#include "photonstack/ImageBuffer.hpp"

namespace photonstack {

enum class ImageReadBackend {
    Unknown,
    ImageIO,
    AppleRaw,
    Fits,
    SystemRaster,
    LibRaw,
};

struct ImageReadResult {
    bool ok = false;
    ImageBuffer image;
    ImageReadBackend backend = ImageReadBackend::Unknown;
    bool usedFallback = false;
    std::string fallbackErrorCode;
    std::string fallbackMessage;
    std::string errorCode;
    std::string message;
};

struct ImageWriteResult {
    bool ok = false;
    std::string errorCode;
    std::string message;
};

enum class ImageWriteBitDepth {
    Auto,
    Eight,
    Sixteen,
};

enum class ImageWriteColorSpace {
    SRGB,
    LinearSRGB,
};

enum class RawWhiteBalanceMode {
    Camera,
    Auto,
    Daylight,
    Manual,
};

enum class RawBlackLevelMode {
    Camera,
    Auto,
    Manual,
};

enum class RawDemosaicQuality {
    Fast,
    Balanced,
    High,
};

enum class FitsDecodeMode {
    DisplayNormalized,
    Scientific,
};

struct RawDecodeOptions {
    RawWhiteBalanceMode whiteBalanceMode = RawWhiteBalanceMode::Camera;
    float manualWhiteBalanceTemperature = 6500.0F;
    float manualWhiteBalanceTint = 0.0F;
    float exposureBias = 0.0F;
    RawBlackLevelMode blackLevelMode = RawBlackLevelMode::Camera;
    float manualBlackLevel = 0.0F;
    RawDemosaicQuality demosaicQuality = RawDemosaicQuality::High;
    bool linearOutput = true;
    // Apple Core Image RAW rendering only. Other decoders ignore this flag.
    bool useGPU = true;
    // Opt in for linear integration. Keep the camera decoder's appearance
    // for ordinary RAW conversion and for existing calibration masters.
    bool suppressSharpening = false;
};

enum class FitsDemosaic { Bilinear, Malvar, Menon, Ratio, MalvarGuarded };

struct FitsDecodeOptions {
    FitsDecodeMode mode = FitsDecodeMode::DisplayNormalized;
    bool maskNonFinitePixels = false;
    // Opt in after sensor calibration; untagged mono/RGB FITS are unchanged.
    bool debayer = false;
    bool preferMetal = false;
    FitsDemosaic demosaic = FitsDemosaic::Bilinear;
    // Normalize channel responses for cross-channel interpolation, then undo
    // them in the result. Measured samples and output physical units are retained.
    std::array<float, 3> cfaInterpolationGains = {1, 1, 1};
    // Keep native mono when the caller does not need an alpha coverage plane.
    bool preferGray = false;
};

struct ImageReadOptions {
    RawDecodeOptions raw;
    FitsDecodeOptions fits;
    // Zero decodes at source resolution. A positive value asks ImageIO for an
    // orientation-correct proxy whose longest edge does not exceed this size.
    std::uint32_t maximumDecodePixelSize = 0;
    // Preserve unassociated RGB in full-size, untransformed sRGB PNG layers.
    bool straightPNG = false;
};

struct ImageWriteOptions {
    ImageWriteBitDepth bitDepth = ImageWriteBitDepth::Auto;
    ImageWriteColorSpace colorSpace = ImageWriteColorSpace::SRGB;
    float quality = 0.92F;
    // Quantize PNG color independently of coverage, including invisible RGB.
    bool straightPNG = false;
};

bool isValidRawDecodeOptions(const RawDecodeOptions& options);

const char* imageReadBackendName(ImageReadBackend backend);

bool isSupportedImageWritePath(const std::filesystem::path& path);

ImageWriteBitDepth effectiveImageWriteBitDepth(
    const std::filesystem::path& path,
    const ImageWriteOptions& options
);

// The row pointer remains valid only for the duration of each callback.
using ImageRowConsumer = std::function<bool(std::uint32_t row, const float* samples, std::size_t sampleCount)>;
using ImageRowProducer = std::function<bool(const ImageRowConsumer& consumer)>;

void applyRawDecodeOptions(ImageBuffer& image, const RawDecodeOptions& options);

std::vector<std::uint8_t> displayRGBA8(const ImageBuffer& image);

class ImageCodec {
  public:
    ImageReadResult read(const std::filesystem::path& path) const;
    ImageReadResult read(const std::filesystem::path& path, const ImageReadOptions& options) const;
    ImageWriteResult write(const ImageBuffer& image, const std::filesystem::path& path) const;
    ImageWriteResult write(const ImageBuffer& image, const std::filesystem::path& path, const ImageWriteOptions& options) const;
    ImageWriteResult encodedTIFFSHA256(const ImageBuffer& image, const ImageWriteOptions& options,
                                       std::string& digest) const;
    ImageWriteResult writeRows(const ImageBuffer& prototype, const std::filesystem::path& path,
                               const ImageRowProducer& producer) const;
    ImageWriteResult writeRows(const ImageBuffer& prototype, const std::filesystem::path& path,
                               const ImageRowProducer& producer, const ImageWriteOptions& options) const;
};

} // namespace photonstack
