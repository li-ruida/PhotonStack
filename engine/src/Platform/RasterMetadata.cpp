#include "RasterBackend.hpp"
#include "photonstack/RawCodec.hpp"
#if defined(PHOTONSTACK_SYSTEM_RASTER) || defined(PHOTONSTACK_APPLE_LIBRAW)
#include "SystemRaster.hpp"
#endif
#if defined(__APPLE__) && !defined(PHOTONSTACK_CPU_ONLY)
#include <CoreFoundation/CoreFoundation.h>
#include <ImageIO/ImageIO.h>
#include <cstdio>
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

  private:
    T value_;
};

CFRef<CFURLRef> createFileUrl(const std::filesystem::path& path) {
    const auto absolute = std::filesystem::absolute(path).string();
    CFRef<CFStringRef> cfPath(CFStringCreateWithCString(nullptr, absolute.c_str(), kCFStringEncodingUTF8));
    if (cfPath.get() == nullptr) {
        return CFRef<CFURLRef>();
    }
    return CFRef<CFURLRef>(CFURLCreateWithFileSystemPath(nullptr, cfPath.get(), kCFURLPOSIXPathStyle, false));
}

CFTypeRef dictionaryValue(CFDictionaryRef dictionary, CFStringRef key) {
    if (dictionary == nullptr) {
        return nullptr;
    }
    return CFDictionaryGetValue(dictionary, key);
}

CFDictionaryRef dictionaryValueAsDictionary(CFDictionaryRef dictionary, CFStringRef key) {
    auto value = dictionaryValue(dictionary, key);
    if (value == nullptr || CFGetTypeID(value) != CFDictionaryGetTypeID()) {
        return nullptr;
    }
    return static_cast<CFDictionaryRef>(value);
}

std::string stringValue(CFDictionaryRef dictionary, CFStringRef key) {
    auto value = dictionaryValue(dictionary, key);
    if (value == nullptr || CFGetTypeID(value) != CFStringGetTypeID()) {
        return {};
    }

    auto string = static_cast<CFStringRef>(value);
    if (const char* cString = CFStringGetCStringPtr(string, kCFStringEncodingUTF8)) {
        return cString;
    }

    const CFIndex length = CFStringGetLength(string);
    const CFIndex maxSize = CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8) + 1;
    std::string buffer(static_cast<std::size_t>(maxSize), '\0');
    if (!CFStringGetCString(string, buffer.data(), maxSize, kCFStringEncodingUTF8)) {
        return {};
    }
    buffer.resize(std::char_traits<char>::length(buffer.c_str()));
    return buffer;
}

double doubleValue(CFDictionaryRef dictionary, CFStringRef key) {
    auto value = dictionaryValue(dictionary, key);
    if (value == nullptr || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return 0.0;
    }

    double result = 0.0;
    CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberDoubleType, &result);
    return result;
}

std::uint32_t uint32Value(CFDictionaryRef dictionary, CFStringRef key) {
    auto value = dictionaryValue(dictionary, key);
    if (value == nullptr || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return 0;
    }

    std::uint32_t result = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt32Type, &result);
    return result;
}

std::uint32_t firstUInt32InArray(CFDictionaryRef dictionary, CFStringRef key) {
    auto value = dictionaryValue(dictionary, key);
    if (value == nullptr) {
        return 0;
    }
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        std::uint32_t result = 0;
        CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt32Type, &result);
        return result;
    }
    if (CFGetTypeID(value) != CFArrayGetTypeID()) {
        return 0;
    }

    auto array = static_cast<CFArrayRef>(value);
    if (CFArrayGetCount(array) == 0) {
        return 0;
    }
    auto first = CFArrayGetValueAtIndex(array, 0);
    if (first == nullptr || CFGetTypeID(first) != CFNumberGetTypeID()) {
        return 0;
    }

    std::uint32_t result = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(first), kCFNumberSInt32Type, &result);
    return result;
}

std::string whiteBalanceName(CFDictionaryRef exif) {
    auto value = dictionaryValue(exif, kCGImagePropertyExifWhiteBalance);
    if (value == nullptr || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return {};
    }

    std::uint32_t whiteBalance = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt32Type, &whiteBalance);
    if (whiteBalance == 0) {
        return "auto";
    }
    if (whiteBalance == 1) {
        return "manual";
    }
    return {};
}

std::string exposureBiasName(CFDictionaryRef exif) {
    auto value = dictionaryValue(exif, kCGImagePropertyExifExposureBiasValue);
    if (value == nullptr || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return {};
    }

    double result = 0.0;
    CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberDoubleType, &result);
    char buffer[32] = {};
    std::snprintf(buffer, sizeof(buffer), "%.2f", result);
    std::string text = buffer;
    text.erase(text.find_last_not_of('0') + 1);
    if (!text.empty() && text.back() == '.') {
        text.pop_back();
    }
    return text.empty() ? "0 EV" : text + " EV";
}

void populateImageIOMetadata(CFDictionaryRef properties, ImageMetadata& metadata) {
    metadata.colorModel = stringValue(properties, kCGImagePropertyColorModel);
    metadata.colorProfile = stringValue(properties, kCGImagePropertyProfileName);
    metadata.orientation = uint32Value(properties, kCGImagePropertyOrientation);
    if (metadata.orientation >= 5 && metadata.orientation <= 8) {
        std::swap(metadata.width, metadata.height);
    }

    if (auto tiff = dictionaryValueAsDictionary(properties, kCGImagePropertyTIFFDictionary)) {
        metadata.cameraMake = stringValue(tiff, kCGImagePropertyTIFFMake);
        metadata.cameraModel = stringValue(tiff, kCGImagePropertyTIFFModel);
        metadata.captureDate = stringValue(tiff, kCGImagePropertyTIFFDateTime);
    }
    if (auto exif = dictionaryValueAsDictionary(properties, kCGImagePropertyExifDictionary)) {
        metadata.exposureTimeSeconds = doubleValue(exif, kCGImagePropertyExifExposureTime);
        metadata.fNumber = doubleValue(exif, kCGImagePropertyExifFNumber);
        metadata.iso = firstUInt32InArray(exif, kCGImagePropertyExifISOSpeedRatings);
        metadata.focalLengthMM = doubleValue(exif, kCGImagePropertyExifFocalLength);
        metadata.lensModel = stringValue(exif, kCGImagePropertyExifLensModel);
        metadata.whiteBalance = whiteBalanceName(exif);
        metadata.exposureBias = exposureBiasName(exif);
        if (metadata.captureDate.empty()) {
            metadata.captureDate = stringValue(exif, kCGImagePropertyExifDateTimeOriginal);
        }
    }
}

} // namespace
InspectResult enrich(const std::filesystem::path& path, InspectResult result) {
    auto url = createFileUrl(path);
    if (url.get() == nullptr) {
        return result;
    }

    CFRef<CGImageSourceRef> source(CGImageSourceCreateWithURL(url.get(), nullptr));
    if (source.get() == nullptr || CGImageSourceGetCount(source.get()) == 0) {
        return result;
    }

    CFRef<CFDictionaryRef> properties(CGImageSourceCopyPropertiesAtIndex(source.get(), 0, nullptr));
    if (properties.get() != nullptr) {
        populateImageIOMetadata(properties.get(), result.metadata);
    }
    return result;
}

InspectResult inspect(const std::filesystem::path& path, ImageFormat format) {
#ifdef PHOTONSTACK_APPLE_LIBRAW
    if (format == ImageFormat::RAW)
        return inspectLibRaw(path);
#endif
    auto url = createFileUrl(path);
    if (url.get() == nullptr) {
        return error("InputPathInvalid", "Could not create file URL for input", path);
    }

    CFRef<CGImageSourceRef> source(CGImageSourceCreateWithURL(url.get(), nullptr));
    if (source.get() == nullptr || CGImageSourceGetCount(source.get()) == 0) {
        return error("InputFormatUnsupported", "ImageIO could not inspect the input image", path);
    }

    CFRef<CFDictionaryRef> properties(CGImageSourceCopyPropertiesAtIndex(source.get(), 0, nullptr));
    if (properties.get() == nullptr) {
        return error("ImageHeaderInvalid", "ImageIO did not return image properties", path);
    }

    std::uint32_t width = 0;
    std::uint32_t height = 0;
    CFNumberRef widthValue =
        static_cast<CFNumberRef>(CFDictionaryGetValue(properties.get(), kCGImagePropertyPixelWidth));
    CFNumberRef heightValue =
        static_cast<CFNumberRef>(CFDictionaryGetValue(properties.get(), kCGImagePropertyPixelHeight));
    if (widthValue != nullptr) {
        CFNumberGetValue(widthValue, kCFNumberSInt32Type, &width);
    }
    if (heightValue != nullptr) {
        CFNumberGetValue(heightValue, kCFNumberSInt32Type, &height);
    }
    if (width == 0 || height == 0) {
        return error("ImageHeaderInvalid", "ImageIO image dimensions were not found", path);
    }

    InspectResult result;
    result.ok = true;
    result.metadata.path = path.string();
    result.metadata.format = format;
    result.metadata.width = width;
    result.metadata.height = height;
    result.metadata.channels = 4;
    result.metadata.bitsPerChannel = 16;
    if (format == ImageFormat::HEIF) {
        const auto depth = uint32Value(properties.get(), kCGImagePropertyDepth);
        if (depth > 0 && depth <= std::numeric_limits<std::uint16_t>::max())
            result.metadata.bitsPerChannel = static_cast<std::uint16_t>(depth);
    }
    populateImageIOMetadata(properties.get(), result.metadata);
    if (format == ImageFormat::RAW) {
        result.metadata.rawDecoder = "Apple RAW / ImageIO";
    }
    return result;
}

} // namespace photonstack::raster
#elif defined(PHOTONSTACK_SYSTEM_RASTER)
namespace photonstack::raster {
InspectResult inspect(const std::filesystem::path& path, ImageFormat format) {
    if (format != ImageFormat::RAW)
        return error("PlatformUnsupported", "HEIF requires the Apple image backend", path);
    return inspectLibRaw(path);
}
} // namespace photonstack::raster
#else
namespace photonstack::raster {
InspectResult inspect(const std::filesystem::path& path, ImageFormat format) {
    return error("PlatformUnsupported", format == ImageFormat::RAW ?
                 "RAW inspection currently uses Apple ImageIO" : "HEIF inspection currently uses Apple ImageIO", path);
}
InspectResult enrich(const std::filesystem::path&, InspectResult result) { return result; }
} // namespace photonstack::raster
#endif
