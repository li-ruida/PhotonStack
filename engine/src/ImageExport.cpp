#include "ImageTransfer.hpp"
#include "Platform/RasterBackend.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/IntegerExportRange.hpp"

#include <array>
#include <stdexcept>
#include <vector>

namespace photonstack {
namespace {
using detail::transfer::finiteUnitValue;
using detail::transfer::linearToSRGB;
using detail::transfer::srgbToLinear;
using raster::writeError;
using raster::lowercaseExtension;
using raster::isHeifPath;
using raster::isJpegPath;
using raster::encodePixels;

std::uint8_t floatToByte(float value) {
    const float clamped = finiteUnitValue(value);
    return static_cast<std::uint8_t>(std::fma(clamped, 255.0F, 0.5F));
}

std::uint16_t floatToUInt16(float value) {
    const float clamped = finiteUnitValue(value);
    return static_cast<std::uint16_t>(std::fma(clamped, 65535.0F, 0.5F));
}

bool isRasterOutputPath(const std::filesystem::path& path) {
    const auto extension = lowercaseExtension(path);
    return extension == ".png" || extension == ".jpg" || extension == ".jpeg" || extension == ".heic" ||
           extension == ".heif" || extension == ".hif" || extension == ".tif" || extension == ".tiff";
}

bool validImageWriteOptions(const std::filesystem::path& path, const ImageWriteOptions& options) {
    const auto validBitDepth = [&] {
        switch (options.bitDepth) {
        case ImageWriteBitDepth::Auto:
        case ImageWriteBitDepth::Eight:
        case ImageWriteBitDepth::Sixteen:
            return true;
        }
        return false;
    }();
    const auto validColorSpace = [&] {
        switch (options.colorSpace) {
        case ImageWriteColorSpace::SRGB:
        case ImageWriteColorSpace::LinearSRGB:
            return true;
        }
        return false;
    }();
    const bool validQuality = (!isJpegPath(path) && !isHeifPath(path)) ||
                              (std::isfinite(options.quality) && options.quality >= 0.0F &&
                               options.quality <= 1.0F);
    return validBitDepth && validColorSpace && validQuality;
}

float colorComponentForOutput(
    float value,
    ColorEncoding sourceEncoding,
    ImageWriteColorSpace outputColorSpace
) {
    if (sourceEncoding == ColorEncoding::SRGB && outputColorSpace == ImageWriteColorSpace::LinearSRGB) {
        return srgbToLinear(value);
    }
    if (sourceEncoding == ColorEncoding::Linear && outputColorSpace == ImageWriteColorSpace::SRGB) {
        return linearToSRGB(value);
    }
    return finiteUnitValue(value);
}

float colorComponentFlattenedToBlack(
    float value,
    float alpha,
    ColorEncoding sourceEncoding,
    ImageWriteColorSpace outputColorSpace
) {
    if (sourceEncoding == ColorEncoding::Unknown) {
        return colorComponentForOutput(value, sourceEncoding, outputColorSpace) * alpha;
    }
    const float linear = sourceEncoding == ColorEncoding::SRGB
                             ? srgbToLinear(value)
                             : finiteUnitValue(value);
    const float composited = linear * alpha;
    return outputColorSpace == ImageWriteColorSpace::SRGB ? linearToSRGB(composited) : composited;
}

// Quantization thresholds are derived from the scalar transfer itself, including
// its Float32 rounding. A coarse bucket narrows each lookup to a few thresholds.
template<unsigned Max> class LinearSRGBCodes {
    std::array<float, Max + 1> lower_{};
    std::array<unsigned, 4097> bucket_{};

    static unsigned encode(float x) { return static_cast<unsigned>(std::fma(linearToSRGB(x), float(Max), .5F)); }
public:
    LinearSRGBCodes() {
        for (unsigned code = 1; code <= Max; ++code) {
            const double y = (code - .5) / Max;
            float x = static_cast<float>(y <= .04045 ? y / 12.92 : std::pow((y + .055) / 1.055, 2.4));
            while (encode(x) < code) x = std::nextafter(x, 1.F);
            while (encode(std::nextafter(x, 0.F)) >= code) x = std::nextafter(x, 0.F);
            lower_[code] = x;
        }
        for (unsigned i = 0; i <= 4096; ++i) bucket_[i] = encode(i / 4096.F);
    }
    unsigned operator()(float x) const {
        x = finiteUnitValue(x);
        const auto i = std::min(4095U, static_cast<unsigned>(4096 * x));
        const auto lo = lower_.begin() + bucket_[i] + 1, hi = lower_.begin() + bucket_[i + 1] + 1;
        return static_cast<unsigned>(std::upper_bound(lo, hi, x) - lower_.begin() - 1);
    }
};

} // namespace

namespace raster {
void encodePixels(const float* src, std::size_t count, std::uint8_t* dst, ColorEncoding encoding,
                  ImageWriteColorSpace space, bool flatten, bool wide, bool straight) {
    const bool transfer = encoding == ColorEncoding::Linear && space == ImageWriteColorSpace::SRGB;
    for (std::size_t pixel = 0; pixel < count; ++pixel, src += 4, dst += wide ? 8 : 4) {
        const float alpha = finiteUnitValue(src[3]);
        const auto put = [&](int c, unsigned code) {
            if (wide) {
                dst[c * 2] = static_cast<std::uint8_t>(code >> 8);
                dst[c * 2 + 1] = static_cast<std::uint8_t>(code);
            } else dst[c] = static_cast<std::uint8_t>(code);
        };
        for (int c = 0; c < 3; ++c) {
            if (transfer && (alpha == 1.F || flatten || straight)) {
                const float x = flatten ? finiteUnitValue(src[c]) * alpha : src[c];
                if (wide) {
                    static const LinearSRGBCodes<65535> codes;
                    put(c, codes(x));
                } else {
                    static const LinearSRGBCodes<255> codes;
                    put(c, codes(x));
                }
            } else {
                const float v = flatten ? colorComponentFlattenedToBlack(src[c], alpha, encoding, space)
                                        : colorComponentForOutput(src[c], encoding, space) * (straight ? 1.F : alpha);
                put(c, wide ? floatToUInt16(v) : floatToByte(v));
            }
        }
        const float a = flatten ? 1.F : alpha;
        put(3, wide ? floatToUInt16(a) : floatToByte(a));
    }
}

std::size_t PixelSource::read(std::uint64_t position, std::span<std::uint8_t> output) const {
    if (position >= size() || output.empty()) return 0;
    const std::size_t stride = wide ? 8 : 4;
    const auto count = std::min(output.size(), size() - static_cast<std::size_t>(position));
    output = output.first(count);
    std::size_t pixel = position / stride;
    auto partial = [&](std::size_t skip, std::size_t n) {
        std::array<std::uint8_t, 8> temp;
        encodePixels(image.pixels.data() + pixel * 4, 1, temp.data(), image.colorEncoding, space, flatten, wide, straight);
        std::copy_n(temp.data() + skip, n, output.data());
        output = output.subspan(n);
        ++pixel;
    };
    if (const std::size_t skip = position % stride) partial(skip, std::min(count, stride - skip));
    const auto whole = output.size() / stride;
    if (whole) {
        detail::parallelRanges(whole, 16384, [&](std::size_t first, std::size_t last) {
            encodePixels(image.pixels.data() + (pixel + first) * 4, last - first, output.data() + first * stride,
                         image.colorEncoding, space, flatten, wide, straight);
        });
        pixel += whole;
        output = output.subspan(whole * stride);
    }
    if (!output.empty()) partial(0, output.size());
    return count;
}

std::vector<std::uint8_t> encodedPixels(const ImageBuffer& image, ImageWriteColorSpace space,
                                        bool flatten, bool wide, bool straight) {
    const PixelSource source{image, space, flatten, wide, straight};
    std::vector<std::uint8_t> bytes(source.size());
    source.read(0, bytes);
    return bytes;
}
} // namespace raster

std::vector<std::uint8_t> displayRGBA8(const ImageBuffer& image) {
    if (image.empty() || image.channels != 4 || image.pixels.size() != image.sampleCount())
        throw std::invalid_argument("Display preview requires RGBA pixels");
    return raster::encodedPixels(image, ImageWriteColorSpace::SRGB, false, false);
}

bool isSupportedImageWritePath(const std::filesystem::path& path) {
#ifdef PHOTONSTACK_SYSTEM_RASTER
    if (isHeifPath(path)) return false;
#endif
    return isFitsPath(path) || isRasterOutputPath(path);
}

ImageWriteBitDepth effectiveImageWriteBitDepth(
    const std::filesystem::path& path,
    const ImageWriteOptions& options
) {
    if (!isRasterOutputPath(path)) {
        return ImageWriteBitDepth::Auto;
    }
    const auto extension = lowercaseExtension(path);
    if (extension == ".jpg" || extension == ".jpeg" || extension == ".heic" || extension == ".heif" ||
        extension == ".hif") {
        return ImageWriteBitDepth::Eight;
    }
    switch (options.bitDepth) {
    case ImageWriteBitDepth::Eight:
        return ImageWriteBitDepth::Eight;
    case ImageWriteBitDepth::Sixteen:
        return ImageWriteBitDepth::Sixteen;
    case ImageWriteBitDepth::Auto:
        return extension == ".tif" || extension == ".tiff" ? ImageWriteBitDepth::Sixteen
                                                             : ImageWriteBitDepth::Eight;
    }
    return ImageWriteBitDepth::Eight;
}

IntegerExportRange measureIntegerExport(const ImageBuffer& image, const std::filesystem::path& path,
                                        const ImageWriteOptions& options) {
    if (!isRasterOutputPath(path) || !validImageWriteOptions(path, options) || image.empty() ||
        image.channels != 4 || image.sampleCount() != image.pixels.size())
        throw std::invalid_argument("Integer export requires a valid RGBA image and raster encoding");

    const bool wide = effectiveImageWriteBitDepth(path, options) == ImageWriteBitDepth::Sixteen;
    const bool flatten = isJpegPath(path);
    const bool straight = options.straightPNG && lowercaseExtension(path) == ".png";
    // Measure the exact codes produced by the writer. Each worker needs
    // only a small scratch buffer, and all reductions are integer counts.
    constexpr std::size_t block = 65536, chunk = 2048;
    const auto count = image.pixelCount();
    auto measure = [&](std::size_t begin, std::size_t end) {
        std::array<std::uint8_t, chunk * 8> bytes;
        IntegerExportRange part;
        for (auto start = begin; start < end; start += chunk) {
            const auto size = std::min(chunk, end - start);
            const float* src = image.pixels.data() + 4 * start;
            encodePixels(src, size, bytes.data(), image.colorEncoding, options.colorSpace, flatten, wide, straight);
            for (std::size_t i = 0; i < size; ++i, src += 4) {
                if (!finiteUnitValue(src[3]) || !std::isfinite(src[0]) || !std::isfinite(src[1]) || !std::isfinite(src[2]))
                    continue;
                ++part.covered;
                part.partial += src[3] < 1;
                const auto code = [&](unsigned channel) -> unsigned {
                    const auto j = i * 4 + channel;
                    return wide ? (bytes[2 * j] << 8) | bytes[2 * j + 1] : bytes[j];
                };
                const auto alpha = code(3);
                // Straight PNG retains its full color range even at tiny coverage.
                const auto whiteCode = straight ? (wide ? 65535U : 255U) : alpha;
                bool clipped = false, black = true, white = true;
                for (unsigned c = 0; c < 3; ++c) {
                    part.below[c] += src[c] < 0;
                    part.above[c] += src[c] > 1;
                    clipped |= src[c] < 0 || src[c] > 1;
                    black &= code(c) * 255 <= whiteCode;
                    white &= code(c) * 255 >= 254 * whiteCode;
                }
                part.clipped += clipped;
                part.visible += alpha != 0;
                part.nearBlack += black && alpha;
                part.nearWhite += white && alpha;
            }
        }
        return part;
    };
    std::vector<IntegerExportRange> parts(1 + (count - 1) / block);
    detail::parallelRanges(parts.size(), 1, [&](std::size_t first, std::size_t last) {
        for (auto i = first; i < last; ++i) parts[i] = measure(i * block, std::min(count, (i + 1) * block));
    });
    IntegerExportRange result;
    result.total = count;
    for (const auto& part : parts) {
        result.covered += part.covered;
        result.partial += part.partial;
        result.visible += part.visible;
        result.clipped += part.clipped;
        result.nearBlack += part.nearBlack;
        result.nearWhite += part.nearWhite;
        for (unsigned c = 0; c < 3; ++c) {
            result.below[c] += part.below[c];
            result.above[c] += part.above[c];
        }
    }
    return result;
}

ImageWriteResult ImageCodec::write(const ImageBuffer& image, const std::filesystem::path& path) const {
    ImageWriteOptions options;
    if (image.colorEncoding == ColorEncoding::Linear && image.sourceBitsPerChannel <= 16) {
        options.colorSpace = ImageWriteColorSpace::LinearSRGB;
    }
    return write(image, path, options);
}

static ImageWriteResult encodeImage(const ImageBuffer& image, const std::filesystem::path& path,
                                    const ImageWriteOptions& options, std::string* digest) {
    if (!validImageWriteOptions(path, options)) {
        return writeError("ArgumentInvalid", "Image write options are invalid");
    }
    if (isFitsPath(path)) {
        const FitsCodec fits;
        return fits.write(image, path);
    }
    if (!isRasterOutputPath(path)) {
        return writeError("OutputFormatUnsupported", "Output image extension must be PNG, JPEG, HEIF, or TIFF");
    }
    return raster::encode(image, path, options, digest);
}

ImageWriteResult ImageCodec::write(const ImageBuffer& image, const std::filesystem::path& path,
                                  const ImageWriteOptions& options) const {
    return encodeImage(image, path, options, nullptr);
}

ImageWriteResult ImageCodec::encodedTIFFSHA256(const ImageBuffer& image, const ImageWriteOptions& options,
                                             std::string& digest) const {
    return encodeImage(image, "preview.tiff", options, &digest);
}

ImageWriteResult ImageCodec::writeRows(const ImageBuffer& prototype, const std::filesystem::path& path,
                                       const ImageRowProducer& producer) const {
    ImageWriteOptions options;
    if (prototype.colorEncoding == ColorEncoding::Linear && prototype.sourceBitsPerChannel <= 16) {
        options.colorSpace = ImageWriteColorSpace::LinearSRGB;
    }
    return writeRows(prototype, path, producer, options);
}

ImageWriteResult ImageCodec::writeRows(const ImageBuffer& prototype, const std::filesystem::path& path,
                                       const ImageRowProducer& producer, const ImageWriteOptions& options) const {
    if (!validImageWriteOptions(path, options)) {
        return writeError("ArgumentInvalid", "Image write options are invalid");
    }
    if (isFitsPath(path)) {
        return writeError("ImageRowWriteUnsupported", "FITS output requires a complete image buffer");
    }
    if (!isRasterOutputPath(path)) {
        return writeError("OutputFormatUnsupported", "Output image extension must be PNG, JPEG, HEIF, or TIFF");
    }
    return raster::writeRows(prototype, path, producer, options);
}

} // namespace photonstack
