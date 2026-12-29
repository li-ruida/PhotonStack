#pragma once
#include "RasterBackend.hpp"

namespace photonstack::raster {
// Bound expanded buffers before multiplying channel and sample counts.
inline constexpr std::uint64_t maxRasterPixels = 1ULL << 28;
using Bytes = std::vector<unsigned char>;
struct RasterData {
    ImageBuffer image;
    Bytes profile;
    unsigned orientation = 1;
    bool linear = false;
    bool gray = false;

    bool dimensions(unsigned width, unsigned height, unsigned bits) {
        if (!width || !height || std::uint64_t(width) * height > maxRasterPixels)
            return false;
        image.width = width;
        image.height = height;
        image.sourceBitsPerChannel = static_cast<std::uint16_t>(bits);
        return true;
    }
};
bool decodeFile(const std::filesystem::path&, ImageFormat, RasterData&, bool metadataOnly);
ImageWriteResult encodeTiffRows(const std::filesystem::path&, const ImageBuffer&, bool wide,
                                const ImageWriteOptions&, const Bytes& profile, const ImageRowProducer&,
                                std::string* digest, bool direct);
bool encodeFile(const std::filesystem::path&, const ImageBuffer&, Bytes&, bool wide, const ImageWriteOptions&,
                const Bytes& profile, std::string* digest);
InspectResult inspectLibRaw(const std::filesystem::path&);
ImageReadResult readLibRaw(const std::filesystem::path&, const ImageReadOptions&);
} // namespace photonstack::raster
