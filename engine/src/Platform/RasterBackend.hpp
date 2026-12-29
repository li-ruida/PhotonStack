#pragma once
#include "Paths.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include <algorithm>
#include <cctype>
#include <span>
#include <functional>

namespace photonstack::raster {
#if defined(__APPLE__) && !defined(PHOTONSTACK_CPU_ONLY) && !defined(PHOTONSTACK_APPLE_LIBRAW)
inline constexpr bool supportsRawBands = true;
#else
inline constexpr bool supportsRawBands = false;
#endif
// Host adapter entry points. All channel, range and transfer conversions
// use the same pixel code as the export range measurement.
ImageReadResult read(const std::filesystem::path&, const ImageReadOptions&);
// Optional synchronous decode into a private cache. A failed attempt can
// have delivered a prefix. The owner must discard it and use read().
struct RawBands {
    std::uint32_t width, height;
    const std::function<bool(const ImageBuffer&)>& consume;
    // A leading overlap is carried from the preceding completed render.
    // It never changes the Core Image render rectangles or the decode count.
    unsigned overlap = 0;
};
bool tryReadRawBands(const std::filesystem::path&, const ImageReadOptions&, const RawBands&);

ImageWriteResult encode(const ImageBuffer&, const std::filesystem::path&, const ImageWriteOptions&, std::string* digest);
ImageWriteResult writeRows(const ImageBuffer&, const std::filesystem::path&, const ImageRowProducer&, const ImageWriteOptions&);
InspectResult inspect(const std::filesystem::path&, ImageFormat);
InspectResult enrich(const std::filesystem::path&, InspectResult);

void encodePixels(const float* src, std::size_t count, std::uint8_t* dst, ColorEncoding encoding,
                  ImageWriteColorSpace space, bool flatten, bool wide, bool straight = false);
// Byte-addressed reads may straddle component and pixel boundaries. The
// source is immutable for the duration of the synchronous encode.
struct PixelSource {
    const ImageBuffer& image;
    ImageWriteColorSpace space;
    bool flatten, wide;
    bool straight = false;
    std::size_t size() const { return image.pixelCount() * (wide ? 8 : 4); }
    std::size_t read(std::uint64_t position, std::span<std::uint8_t> output) const;
};
std::vector<std::uint8_t> encodedPixels(const ImageBuffer& image, ImageWriteColorSpace space,
                                        bool flatten, bool wide, bool straight = false);

inline ImageReadResult readError(std::string code, std::string message) {
    ImageReadResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

inline ImageWriteResult writeError(std::string code, std::string message) {
    ImageWriteResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

inline std::string lowercaseExtension(const std::filesystem::path& path) {
    auto extension = platform::utf8Path(path.extension());
    std::transform(extension.begin(), extension.end(), extension.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return extension;
}

inline bool isJpegPath(const std::filesystem::path& path) {
    const auto extension = lowercaseExtension(path);
    return extension == ".jpg" || extension == ".jpeg";
}

inline bool isHeifPath(const std::filesystem::path& path) {
    const auto extension = lowercaseExtension(path);
    return extension == ".heic" || extension == ".heif" || extension == ".hif";
}

inline InspectResult error(std::string code, std::string message, const std::filesystem::path& path) {
    InspectResult result;
    result.ok = false;
    result.metadata.path = platform::utf8Path(path);
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

} // namespace photonstack::raster
