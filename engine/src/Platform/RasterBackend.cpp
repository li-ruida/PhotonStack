#include "RasterBackend.hpp"
#ifdef PHOTONSTACK_APPLE_LIBRAW
#include "SystemRaster.hpp"
#endif
#if defined(__APPLE__) && !defined(PHOTONSTACK_CPU_ONLY)
#include "../AppleRawDecoder.hpp"
#include "ImageRowCache.hpp"
#include "photonstack/RawCodec.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/WorkingMemory.hpp"
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <atomic>
#include <fstream>
#include <limits>

namespace photonstack::raster {
namespace {
template <typename T> class CFRef {
  public:
    explicit CFRef(T value = nullptr) : value_(value) {}
    ~CFRef() {
        if (value_ != nullptr) {
            CFRelease(value_);
        }
    }

    CFRef(const CFRef&) = delete;
    CFRef& operator=(const CFRef&) = delete;

    [[nodiscard]] T get() const { return value_; }
    [[nodiscard]] T release() {
        T value = value_;
        value_ = nullptr;
        return value;
    }

  private:
    T value_;
};

CFStringRef outputTypeForPath(const std::filesystem::path& path) {
    const auto extension = lowercaseExtension(path);
    if (extension == ".jpg" || extension == ".jpeg") {
        return CFSTR("public.jpeg");
    }
    if (extension == ".tif" || extension == ".tiff") {
        return CFSTR("public.tiff");
    }
    if (extension == ".heic" || extension == ".heif" || extension == ".hif") {
        return CFSTR("public.heic");
    }
    if (extension == ".png") {
        return CFSTR("public.png");
    }
    return nullptr;
}

bool shouldWrite16Bit(const std::filesystem::path& path, const ImageWriteOptions& options) {
    return effectiveImageWriteBitDepth(path, options) == ImageWriteBitDepth::Sixteen;
}

CFRef<CGColorSpaceRef> createOutputColorSpace(const ImageWriteOptions& options) {
    switch (options.colorSpace) {
    case ImageWriteColorSpace::LinearSRGB:
        return CFRef<CGColorSpaceRef>(CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB));
    case ImageWriteColorSpace::SRGB:
        return CFRef<CGColorSpaceRef>(CGColorSpaceCreateWithName(kCGColorSpaceSRGB));
    }
    return CFRef<CGColorSpaceRef>(CGColorSpaceCreateWithName(kCGColorSpaceSRGB));
}

CFRef<CFDictionaryRef> createDestinationProperties(const std::filesystem::path& path, const ImageWriteOptions& options) {
    if (!isJpegPath(path) && !isHeifPath(path)) {
        return CFRef<CFDictionaryRef>();
    }

    const float quality = std::clamp(options.quality, 0.0F, 1.0F);
    CFRef<CFNumberRef> qualityNumber(CFNumberCreate(nullptr, kCFNumberFloatType, &quality));
    if (qualityNumber.get() == nullptr) {
        return CFRef<CFDictionaryRef>();
    }

    CFRef<CFMutableDictionaryRef> properties(
        CFDictionaryCreateMutable(nullptr, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
    if (properties.get() == nullptr) {
        return CFRef<CFDictionaryRef>();
    }
    CFDictionarySetValue(properties.get(), kCGImageDestinationLossyCompressionQuality, qualityNumber.get());
    return CFRef<CFDictionaryRef>(properties.release());
}

CFRef<CFURLRef> createFileUrl(const std::filesystem::path& path) {
    const auto absolute = std::filesystem::absolute(path).string();
    CFRef<CFStringRef> cfPath(CFStringCreateWithCString(nullptr, absolute.c_str(), kCFStringEncodingUTF8));
    if (cfPath.get() == nullptr) {
        return CFRef<CFURLRef>();
    }
    return CFRef<CFURLRef>(CFURLCreateWithFileSystemPath(nullptr, cfPath.get(), kCFURLPOSIXPathStyle, false));
}

CFRef<CFDictionaryRef> createImageSourceDecodeOptions() {
    const void* keys[] = {
        kCGImageSourceShouldCache,
        kCGImageSourceShouldCacheImmediately,
    };
    const void* values[] = {
        kCFBooleanTrue,
        kCFBooleanTrue,
    };
    return CFRef<CFDictionaryRef>(CFDictionaryCreate(
        nullptr,
        keys,
        values,
        2,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    ));
}

CFRef<CFDictionaryRef> createTransformedImageDecodeOptions(std::uint32_t maxPixelSize) {
    const auto clampedSize = std::min<std::uint32_t>(
        std::max<std::uint32_t>(maxPixelSize, 1),
        static_cast<std::uint32_t>(std::numeric_limits<int>::max())
    );
    const int size = static_cast<int>(clampedSize);
    CFRef<CFNumberRef> sizeNumber(CFNumberCreate(nullptr, kCFNumberIntType, &size));
    if (sizeNumber.get() == nullptr) {
        return CFRef<CFDictionaryRef>();
    }

    const void* keys[] = {
        kCGImageSourceCreateThumbnailFromImageAlways,
        kCGImageSourceCreateThumbnailWithTransform,
        kCGImageSourceShouldCacheImmediately,
        kCGImageSourceThumbnailMaxPixelSize,
    };
    const void* values[] = {
        kCFBooleanTrue,
        kCFBooleanTrue,
        kCFBooleanTrue,
        sizeNumber.get(),
    };
    return CFRef<CFDictionaryRef>(CFDictionaryCreate(
        nullptr,
        keys,
        values,
        4,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    ));
}

struct ImageSourceGeometry {
    std::uint32_t width = 0;
    std::uint32_t height = 0;
    std::uint32_t orientation = 1;
};

ImageSourceGeometry imageSourceGeometry(CGImageSourceRef source) {
    ImageSourceGeometry geometry;
    CFRef<CFDictionaryRef> properties(CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr));
    if (properties.get() == nullptr) {
        return geometry;
    }

    const auto readNumber = [&](CFStringRef key, std::uint32_t& value) {
        auto number = static_cast<CFNumberRef>(CFDictionaryGetValue(properties.get(), key));
        if (number != nullptr && CFGetTypeID(number) == CFNumberGetTypeID()) {
            std::int64_t rawValue = 0;
            if (CFNumberGetValue(number, kCFNumberSInt64Type, &rawValue) && rawValue > 0 &&
                rawValue <= std::numeric_limits<std::uint32_t>::max()) {
                value = static_cast<std::uint32_t>(rawValue);
            }
        }
    };
    readNumber(kCGImagePropertyPixelWidth, geometry.width);
    readNumber(kCGImagePropertyPixelHeight, geometry.height);
    readNumber(kCGImagePropertyOrientation, geometry.orientation);
    if (geometry.orientation < 1 || geometry.orientation > 8) {
        geometry.orientation = 1;
    }
    return geometry;
}

CFRef<CGColorSpaceRef> createDecodeColorSpace() {
    return CFRef<CGColorSpaceRef>(CGColorSpaceCreateWithName(kCGColorSpaceSRGB));
}

// A bitmap context premultiplies RGB before quantization. For sRGB layers
// ImageIO can expose the original straight components, even under zero alpha.
bool readStraightPNG(CGImageSourceRef source, CGImageRef image, ImageBuffer& out) {
    const auto type = CGImageSourceGetType(source);
    const auto space = CGImageGetColorSpace(image);
    const auto name = space ? CGColorSpaceGetName(space) : nullptr;
    if (!type || !CFEqual(type, CFSTR("public.png")) || !name || !CFEqual(name, kCGColorSpaceSRGB) ||
        CGImageGetAlphaInfo(image) != kCGImageAlphaLast || CGImageGetDecode(image))
        return false;

    const auto bits = CGImageGetBitsPerComponent(image);
    const auto order = CGImageGetByteOrderInfo(image);
    const bool little = order == kCGImageByteOrder16Little;
    const bool rgba8 = bits == 8 && (order == kCGImageByteOrderDefault || order == kCGImageByteOrder32Big);
    const bool rgba16 = bits == 16 && (little || order == kCGImageByteOrder16Big);
    if ((!rgba8 && !rgba16) || CGImageGetBitsPerPixel(image) != bits * 4) return false;

    const auto provider = CGImageGetDataProvider(image);
    if (!provider) return false;
    CFRef<CFDataRef> data(CGDataProviderCopyData(provider));
    if (!data.get()) return false;
    const auto stride = CGImageGetBytesPerRow(image);
    const auto width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    const auto rowBytes = width * (bits / 2);
    const auto size = static_cast<std::size_t>(CFDataGetLength(data.get()));
    if (stride < rowBytes || size < rowBytes || (size - rowBytes) / stride < height - 1) return false;

    out.width = static_cast<std::uint32_t>(width);
    out.height = static_cast<std::uint32_t>(height);
    out.colorEncoding = ColorEncoding::SRGB;
    out.sourceBitsPerChannel = static_cast<std::uint16_t>(bits);
    out.pixels.resize(out.sampleCount());
    const auto bytes = CFDataGetBytePtr(data.get());
    for (std::size_t y = 0; y < height; ++y) {
        const auto src = bytes + stride * y;
        auto dst = out.pixels.data() + width * 4 * y;
        if (bits == 8) {
            for (std::size_t i = 0; i < width * 4; ++i) dst[i] = src[i] / 255.F;
        } else {
            for (std::size_t i = 0; i < width * 4; ++i)
                dst[i] = (src[2 * i + little] * 256 + src[2 * i + !little]) / 65535.F;
        }
    }
    return true;
}

// ImageIO may ask for overlapping or out-of-order ranges. Never propagate
// a C++ exception through a Core Graphics callback.
struct DirectPixels {
    PixelSource source;
    std::atomic<bool> failed{false};

    static std::size_t get(void* context, void* dest, off_t offset, std::size_t count) noexcept {
        auto& pixels = *static_cast<DirectPixels*>(context);
        try {
            if (offset >= 0 && dest)
                return pixels.source.read(offset, {static_cast<std::uint8_t*>(dest), count});
        } catch (...) {
            pixels.failed = true;
        }
        return 0;
    }
};

} // namespace

static ImageReadResult readImpl(const std::filesystem::path& path, const ImageReadOptions& options,
                                const RawBands* bands) {
    if (!std::filesystem::exists(path)) {
        return readError("InputFileNotFound", "Input file does not exist");
    }

    auto url = createFileUrl(path);
    if (url.get() == nullptr) {
        return readError("InputPathInvalid", "Could not create file URL for input");
    }

    CFRef<CGImageSourceRef> source(CGImageSourceCreateWithURL(url.get(), nullptr));
    if (source.get() == nullptr || CGImageSourceGetCount(source.get()) == 0) {
        return readError("InputFormatUnsupported", "ImageIO could not read the input image");
    }

    const bool rawInput = isRawPath(path);
    const detail::StageScope timer(rawInput ? detail::Stage::RawDecode : detail::currentStage.stage);
    const bool proxyDecode = options.maximumDecodePixelSize > 0;
    std::string rawFallbackErrorCode;
    std::string rawFallbackMessage;
    if (rawInput && !proxyDecode) {
        auto rawResult = decodeAppleRawFloat(path, options.raw, bands);
        if (rawResult.ok || bands) return rawResult;
        detail::recordBackend("imageio", "Core Image RAW failed; ImageIO fallback");
        rawFallbackErrorCode = std::move(rawResult.errorCode);
        rawFallbackMessage = std::move(rawResult.message);
    }

    const auto sourceGeometry = imageSourceGeometry(source.get());
    CGImageRef decodedImage = nullptr;
    if (proxyDecode) {
        auto decodeOptions = createTransformedImageDecodeOptions(options.maximumDecodePixelSize);
        decodedImage = CGImageSourceCreateThumbnailAtIndex(source.get(), 0, decodeOptions.get());
    } else if (rawInput) {
        auto decodeOptions = createTransformedImageDecodeOptions(
            std::max(sourceGeometry.width, sourceGeometry.height)
        );
        decodedImage = CGImageSourceCreateThumbnailAtIndex(source.get(), 0, decodeOptions.get());
    } else if (sourceGeometry.orientation != 1 && sourceGeometry.width > 0 && sourceGeometry.height > 0) {
        auto decodeOptions = createTransformedImageDecodeOptions(
            std::max(sourceGeometry.width, sourceGeometry.height)
        );
        decodedImage = CGImageSourceCreateThumbnailAtIndex(source.get(), 0, decodeOptions.get());
    } else {
        auto decodeOptions = createImageSourceDecodeOptions();
        decodedImage = CGImageSourceCreateImageAtIndex(source.get(), 0, decodeOptions.get());
    }
    CFRef<CGImageRef> image(decodedImage);
    if (image.get() == nullptr) {
        return readError("ImageDecodeFailed", "ImageIO failed to decode the input image");
    }

    const auto width = CGImageGetWidth(image.get());
    const auto height = CGImageGetHeight(image.get());
    if (width == 0 || height == 0 || width > std::numeric_limits<std::uint32_t>::max() ||
        height > std::numeric_limits<std::uint32_t>::max() ||
        width > std::numeric_limits<std::size_t>::max() / 8 ||
        height > std::numeric_limits<std::size_t>::max() / (width * 8)) {
        return readError("ImageDecodeFailed", "Decoded image has invalid dimensions");
    }

    ImageReadResult result;
    result.backend = ImageReadBackend::ImageIO;
    const auto rowBytes = width * 8;
    std::vector<std::uint8_t> rgba;
    try {
        if (options.straightPNG && !rawInput && !proxyDecode && sourceGeometry.orientation == 1 &&
            readStraightPNG(source.get(), image.get(), result.image)) {
            result.ok = true;
            return result;
        }
        rgba.assign(rowBytes * height, 0);
    } catch (const std::bad_alloc&) {
        return readError("ImageAllocationFailed", "Could not allocate the decoded image buffer");
    }
    CFRef<CGColorSpaceRef> colorSpace(createDecodeColorSpace());
    if (colorSpace.get() == nullptr) {
        return readError("ImageDecodeFailed", "Could not create sRGB color space");
    }

    CFRef<CGContextRef> context(
        CGBitmapContextCreate(rgba.data(), width, height, 16, rowBytes, colorSpace.get(),
                              static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedLast) | kCGBitmapByteOrder16Big));
    if (context.get() == nullptr) {
        return readError("ImageDecodeFailed", "Could not create decode bitmap context");
    }

    CGContextDrawImage(context.get(), CGRectMake(0, 0, static_cast<CGFloat>(width), static_cast<CGFloat>(height)),
                       image.get());

    result.ok = true;
    if (rawInput && !proxyDecode) {
        result.usedFallback = true;
        result.fallbackErrorCode = std::move(rawFallbackErrorCode);
        result.fallbackMessage = std::move(rawFallbackMessage);
    }
    result.image.width = static_cast<std::uint32_t>(width);
    result.image.height = static_cast<std::uint32_t>(height);
    result.image.channels = 4;
    result.image.format = PixelFormat::Float32RGBA;
    result.image.colorEncoding = ColorEncoding::SRGB;
    result.image.sourceBitsPerChannel = static_cast<std::uint16_t>(
        std::clamp<std::size_t>(CGImageGetBitsPerComponent(image.get()), 1, 16)
    );
    try {
        result.image.pixels.resize(result.image.sampleCount());
    } catch (const std::bad_alloc&) {
        return readError("ImageAllocationFailed", "Could not allocate the Float32 image buffer");
    }
    for (std::size_t i = 0; i < result.image.pixels.size(); ++i) {
        const auto value =
            static_cast<std::uint16_t>((static_cast<std::uint16_t>(rgba[i * 2]) << 8U) | rgba[i * 2 + 1]);
        result.image.pixels[i] = static_cast<float>(value) / 65535.0F;
    }
    for (std::size_t pixel = 0; pixel < result.image.pixelCount(); ++pixel) {
        const auto offset = pixel * result.image.channels;
        const float alpha = result.image.pixels[offset + 3];
        if (alpha > 1.0e-6F) {
            result.image.pixels[offset] = std::clamp(result.image.pixels[offset] / alpha, 0.0F, 1.0F);
            result.image.pixels[offset + 1] = std::clamp(result.image.pixels[offset + 1] / alpha, 0.0F, 1.0F);
            result.image.pixels[offset + 2] = std::clamp(result.image.pixels[offset + 2] / alpha, 0.0F, 1.0F);
        }
    }
    if (rawInput) {
        applyRawDecodeOptions(result.image, options.raw);
    }
    return result;
}

ImageWriteResult encode(const ImageBuffer& image, const std::filesystem::path& path,
                        const ImageWriteOptions& options, std::string* digest) {
    if (image.empty() || image.channels != 4 || image.pixels.size() != image.sampleCount()) {
        return writeError("ImageBufferInvalid", "Image buffer must be non-empty Float32 RGBA");
    }

    auto colorSpace = createOutputColorSpace(options);
    if (colorSpace.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create output color space");
    }

    const bool write16 = shouldWrite16Bit(path, options);
    const bool flattenToBlack = isJpegPath(path);
    const auto ext = lowercaseExtension(path);
    const bool straight = options.straightPNG && ext == ".png";
    DirectPixels pixels{{image, options.colorSpace, flattenToBlack, write16, straight}};
    const bool stream = (ext == ".tiff" || ext == ".tif") && pixels.source.size() >= (64U << 20);
    const CGDataProviderDirectCallbacks callbacks{0, nullptr, nullptr, DirectPixels::get, nullptr};
    // Keep the provider and its borrowed source alive until the destination is finalized.
    std::vector<std::uint8_t> rgba;
    if (!stream) rgba = encodedPixels(image, options.colorSpace, flattenToBlack, write16, straight);
    CFRef<CGDataProviderRef> provider(stream
        ? CGDataProviderCreateDirect(&pixels, pixels.source.size(), &callbacks)
        : CGDataProviderCreateWithData(nullptr, rgba.data(), rgba.size(), nullptr));
    if (provider.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create image data provider");
    }

    const auto bitsPerComponent = write16 ? 16 : 8;
    const auto bitsPerPixel = write16 ? 64 : 32;
    const auto bytesPerRow = static_cast<std::size_t>(image.width) * (write16 ? 8 : 4);
    const auto byteOrder = write16 ? kCGBitmapByteOrder16Big : kCGBitmapByteOrder32Big;

    const auto alphaInfo = flattenToBlack ? kCGImageAlphaNoneSkipLast :
                           straight ? kCGImageAlphaLast : kCGImageAlphaPremultipliedLast;
    CFRef<CGImageRef> cgImage(CGImageCreate(image.width, image.height, bitsPerComponent, bitsPerPixel, bytesPerRow,
                                            colorSpace.get(), static_cast<CGBitmapInfo>(alphaInfo) | byteOrder,
                                            provider.get(), nullptr, false, kCGRenderingIntentDefault));
    if (cgImage.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create output image");
    }

    CFRef<CFMutableDataRef> bytes(digest ? CFDataCreateMutable(nullptr, 0) : nullptr);
    auto url = createFileUrl(path);
    if ((!digest && !url.get()) || (digest && !bytes.get()))
        return writeError("ImageEncodeFailed", "Could not create image output");
    CFRef<CGImageDestinationRef> destination(digest
        ? CGImageDestinationCreateWithData(bytes.get(), outputTypeForPath(path), 1, nullptr)
        : CGImageDestinationCreateWithURL(url.get(), outputTypeForPath(path), 1, nullptr));
    if (destination.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create image destination");
    }

    auto properties = createDestinationProperties(path, options);
    CGImageDestinationAddImage(destination.get(), cgImage.get(), properties.get());
    if (!CGImageDestinationFinalize(destination.get()) || pixels.failed) {
        return writeError("ImageEncodeFailed", "ImageIO failed to write output image");
    }

    if (digest) *digest = bytesSHA256({CFDataGetBytePtr(bytes.get()), std::size_t(CFDataGetLength(bytes.get()))});
    ImageWriteResult result;
    result.ok = true;
    return result;
}

ImageWriteResult writeRows(const ImageBuffer& prototype, const std::filesystem::path& path,
                           const ImageRowProducer& producer, const ImageWriteOptions& options) {
    if (prototype.empty() || prototype.channels != 4 || prototype.pixels.size() != prototype.sampleCount()) {
        return writeError("ImageBufferInvalid", "Image prototype must be non-empty Float32 RGBA");
    }
    if (!producer) {
        return writeError("ArgumentInvalid", "Image row producer must not be empty");
    }

    auto colorSpace = createOutputColorSpace(options);
    if (colorSpace.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create output color space");
    }

    const bool write16 = shouldWrite16Bit(path, options);
    const bool flattenToBlack = isJpegPath(path);
    const bool straight = options.straightPNG && lowercaseExtension(path) == ".png";
    const std::size_t bytesPerPixel = write16 ? 8 : 4;
    const auto width = static_cast<std::uintmax_t>(prototype.width);
    const auto height = static_cast<std::uintmax_t>(prototype.height);
    if (width > std::numeric_limits<std::uintmax_t>::max() / bytesPerPixel ||
        height > std::numeric_limits<std::uintmax_t>::max() / (width * bytesPerPixel)) {
        return writeError("ImageDimensionsInvalid", "Encoded image size exceeds the supported limit");
    }
    const auto encodedBytes = width * height * bytesPerPixel;

    TemporaryImageRowCache cache;
    std::ofstream output;
    const auto inMemory = encodedBytes <= std::min<std::uint64_t>(128ULL << 20, detail::optionalMemoryBudget() / 8);
    std::vector<std::uint8_t> backing;
    if (inMemory) {
        backing.resize(static_cast<std::size_t>(encodedBytes));
    } else {
        const auto cacheResult = createTemporaryImageRowCache(cache, encodedBytes);
        if (!cacheResult.ok) return cacheResult;
        output.open(cache.pixelPath(), std::ios::binary | std::ios::trunc);
        if (!output) return writeError("TemporaryStorageWriteFailed", "Unable to open the image row cache");
    }
    const auto rowSamples = static_cast<std::size_t>(prototype.width) * 4;
    const auto rowBytes = static_cast<std::size_t>(prototype.width) * bytesPerPixel;
    std::vector<std::uint8_t> encodedRow(inMemory ? 0 : rowBytes);
    std::uint32_t expectedRow = 0;
    const bool produced = producer([&](std::uint32_t row, const float* samples, std::size_t count) {
        if (row != expectedRow || row >= prototype.height || !samples || count != rowSamples) return false;
        auto* dest = inMemory ? backing.data() + row * rowBytes : encodedRow.data();
        encodePixels(samples, prototype.width, dest, prototype.colorEncoding, options.colorSpace, flattenToBlack, write16,
                     straight);
        if (!inMemory && !output.write(reinterpret_cast<const char*>(dest), static_cast<std::streamsize>(rowBytes)))
            return false;
        ++expectedRow;
        return true;
    });
    if (!inMemory) {
        output.close();
        if (!output) return writeError("TemporaryStorageWriteFailed", "Unable to write the image row cache");
    }
    if (!produced || expectedRow != prototype.height)
        return writeError("ImageRowProductionFailed", "Image row producer did not provide every row in order");
    CFRef<CGDataProviderRef> provider(inMemory
        ? CGDataProviderCreateWithData(nullptr, backing.data(), backing.size(), nullptr)
        : CGDataProviderCreateWithFilename(cache.pixelPath().c_str()));
    if (!provider.get()) return writeError("ImageEncodeFailed", "Could not create image data provider");

    const auto bitsPerComponent = write16 ? 16 : 8;
    const auto bitsPerPixel = write16 ? 64 : 32;
    const auto bytesPerRow = static_cast<std::size_t>(prototype.width) * bytesPerPixel;
    const auto byteOrder = write16 ? kCGBitmapByteOrder16Big : kCGBitmapByteOrder32Big;
    const auto alphaInfo = flattenToBlack ? kCGImageAlphaNoneSkipLast :
                           straight ? kCGImageAlphaLast : kCGImageAlphaPremultipliedLast;
    CFRef<CGImageRef> cgImage(CGImageCreate(prototype.width, prototype.height, bitsPerComponent, bitsPerPixel,
                                            bytesPerRow, colorSpace.get(),
                                            static_cast<CGBitmapInfo>(alphaInfo) | byteOrder,
                                            provider.get(), nullptr, false, kCGRenderingIntentDefault));
    if (cgImage.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create output image");
    }

    auto url = createFileUrl(path);
    if (url.get() == nullptr) {
        return writeError("OutputPathInvalid", "Could not create file URL for output");
    }
    CFRef<CGImageDestinationRef> destination(
        CGImageDestinationCreateWithURL(url.get(), outputTypeForPath(path), 1, nullptr));
    if (destination.get() == nullptr) {
        return writeError("ImageEncodeFailed", "Could not create image destination");
    }

    auto properties = createDestinationProperties(path, options);
    CGImageDestinationAddImage(destination.get(), cgImage.get(), properties.get());
    if (!CGImageDestinationFinalize(destination.get())) {
        return writeError("ImageEncodeFailed", "ImageIO failed to write output image");
    }

    ImageWriteResult result;
    result.ok = true;
    return result;
}

ImageReadResult read(const std::filesystem::path& path, const ImageReadOptions& options) {
#ifdef PHOTONSTACK_APPLE_LIBRAW
    if (isRawPath(path))
        return readLibRaw(path, options);
#endif
    return readImpl(path, options, nullptr);
}

#ifndef PHOTONSTACK_APPLE_LIBRAW
bool tryReadRawBands(const std::filesystem::path& path, const ImageReadOptions& options, const RawBands& bands) {
    // Automatic statistics need the complete frame. Never bypass ImageIO
    // validation, or publish partial Core Image output on decoder fallback.
    return bands.consume && !options.maximumDecodePixelSize && isRawPath(path) &&
           isValidRawDecodeOptions(options.raw) && options.raw.blackLevelMode != RawBlackLevelMode::Auto &&
           options.raw.whiteBalanceMode != RawWhiteBalanceMode::Auto && readImpl(path, options, &bands).ok;
}
#endif
} // namespace photonstack::raster
#elif !defined(PHOTONSTACK_SYSTEM_RASTER)
namespace photonstack::raster {
ImageReadResult read(const std::filesystem::path&, const ImageReadOptions&) {
    return readError("PlatformUnsupported", "ImageCodec currently uses Apple ImageIO");
}
ImageWriteResult encode(const ImageBuffer&, const std::filesystem::path&, const ImageWriteOptions&, std::string*) {
    return writeError("PlatformUnsupported", "ImageCodec currently uses Apple ImageIO");
}
ImageWriteResult writeRows(const ImageBuffer&, const std::filesystem::path&, const ImageRowProducer&, const ImageWriteOptions&) {
    return writeError("PlatformUnsupported", "ImageCodec currently uses Apple ImageIO");
}
} // namespace photonstack::raster
#endif

#if !defined(__APPLE__) || defined(PHOTONSTACK_CPU_ONLY) || defined(PHOTONSTACK_APPLE_LIBRAW)
bool photonstack::raster::tryReadRawBands(const std::filesystem::path&, const ImageReadOptions&, const RawBands&) {
    return false;
}
#endif
