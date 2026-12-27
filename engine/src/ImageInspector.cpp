#include "photonstack/ImageInspector.hpp"

#include "photonstack/FitsCodec.hpp"
#include "photonstack/RawCodec.hpp"

#include "Platform/RasterBackend.hpp"
#include <algorithm>
#include <array>
#include <cctype>
#include <cstddef>
#include <cstdio>
#include <cstdint>
#include <fstream>
#include <limits>
#include <string>

namespace photonstack {
namespace {
using raster::error;

std::uint16_t readBig16(const unsigned char* data) {
    return static_cast<std::uint16_t>((data[0] << 8U) | data[1]);
}

std::uint32_t readBig32(const unsigned char* data) {
    return (static_cast<std::uint32_t>(data[0]) << 24U) | (static_cast<std::uint32_t>(data[1]) << 16U) |
           (static_cast<std::uint32_t>(data[2]) << 8U) | static_cast<std::uint32_t>(data[3]);
}

std::uint16_t read16(const unsigned char* data, bool littleEndian) {
    if (littleEndian) {
        return static_cast<std::uint16_t>(data[0] | (data[1] << 8U));
    }
    return readBig16(data);
}

std::uint32_t read32(const unsigned char* data, bool littleEndian) {
    if (littleEndian) {
        return static_cast<std::uint32_t>(data[0]) | (static_cast<std::uint32_t>(data[1]) << 8U) |
               (static_cast<std::uint32_t>(data[2]) << 16U) | (static_cast<std::uint32_t>(data[3]) << 24U);
    }
    return readBig32(data);
}

bool readAt(std::ifstream& file, std::uintmax_t fileSize, std::uintmax_t offset, unsigned char* destination,
            std::size_t byteCount) {
    if (offset > fileSize || byteCount > fileSize - offset ||
        offset > static_cast<std::uintmax_t>(std::numeric_limits<std::streamoff>::max())) {
        return false;
    }
    file.clear();
    file.seekg(static_cast<std::streamoff>(offset), std::ios::beg);
    if (!file) {
        return false;
    }
    file.read(reinterpret_cast<char*>(destination), static_cast<std::streamsize>(byteCount));
    return file.gcount() == static_cast<std::streamsize>(byteCount);
}

bool isJpegStartOfFrame(unsigned char marker) {
    switch (marker) {
    case 0xC0:
    case 0xC1:
    case 0xC2:
    case 0xC3:
    case 0xC5:
    case 0xC6:
    case 0xC7:
    case 0xC9:
    case 0xCA:
    case 0xCB:
    case 0xCD:
    case 0xCE:
    case 0xCF:
        return true;
    default:
        return false;
    }
}

InspectResult inspectPng(std::ifstream& file, std::uintmax_t fileSize, const std::filesystem::path& path) {
    const std::array<unsigned char, 8> signature = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    std::array<unsigned char, 33> data{};
    if (!readAt(file, fileSize, 0, data.data(), data.size()) ||
        !std::equal(signature.begin(), signature.end(), data.begin())) {
        return error("InputFormatUnsupported", "File is not a supported PNG image", path);
    }

    const std::string chunkType(data.begin() + 12, data.begin() + 16);
    if (chunkType != "IHDR") {
        return error("ImageHeaderInvalid", "PNG image is missing an IHDR chunk", path);
    }

    InspectResult result;
    result.ok = true;
    result.metadata.path = platform::utf8Path(path);
    result.metadata.format = ImageFormat::PNG;
    result.metadata.width = readBig32(data.data() + 16);
    result.metadata.height = readBig32(data.data() + 20);
    result.metadata.bitsPerChannel = data[24];

    const auto colorType = data[25];
    switch (colorType) {
    case 0:
        result.metadata.channels = 1;
        break;
    case 2:
        result.metadata.channels = 3;
        break;
    case 3:
        result.metadata.channels = 1;
        break;
    case 4:
        result.metadata.channels = 2;
        break;
    case 6:
        result.metadata.channels = 4;
        break;
    default:
        result.metadata.channels = 0;
        break;
    }
    return result;
}

InspectResult inspectJpeg(std::ifstream& file, std::uintmax_t fileSize, const std::filesystem::path& path) {
    std::array<unsigned char, 2> start{};
    if (fileSize < 4 || !readAt(file, fileSize, 0, start.data(), start.size()) || start[0] != 0xFF ||
        start[1] != 0xD8) {
        return error("InputFormatUnsupported", "File is not a supported JPEG image", path);
    }

    std::uintmax_t offset = 2;
    while (offset < fileSize) {
        unsigned char markerByte = 0;
        bool foundMarker = false;
        while (offset < fileSize) {
            if (!readAt(file, fileSize, offset++, &markerByte, 1)) {
                break;
            }
            if (markerByte == 0xFF) {
                foundMarker = true;
                break;
            }
        }
        if (!foundMarker) {
            break;
        }

        do {
            if (offset >= fileSize || !readAt(file, fileSize, offset++, &markerByte, 1)) {
                return error("ImageHeaderInvalid", "JPEG image dimensions were not found", path);
            }
        } while (markerByte == 0xFF);

        const unsigned char marker = markerByte;
        if (marker == 0x00) {
            continue;
        }
        if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
            continue;
        }
        if (marker == 0xD9 || marker == 0xDA) {
            break;
        }

        std::array<unsigned char, 2> lengthBytes{};
        if (!readAt(file, fileSize, offset, lengthBytes.data(), lengthBytes.size())) {
            break;
        }
        const std::uint16_t segmentLength = readBig16(lengthBytes.data());
        if (segmentLength < 2 || segmentLength > fileSize - offset) {
            return error("ImageHeaderInvalid", "JPEG segment length is invalid", path);
        }

        if (isJpegStartOfFrame(marker)) {
            if (segmentLength < 8) {
                return error("ImageHeaderInvalid", "JPEG SOF segment is too short", path);
            }
            std::array<unsigned char, 6> frameHeader{};
            if (!readAt(file, fileSize, offset + 2, frameHeader.data(), frameHeader.size())) {
                return error("ImageHeaderInvalid", "JPEG SOF segment is too short", path);
            }

            InspectResult result;
            result.ok = true;
            result.metadata.path = platform::utf8Path(path);
            result.metadata.format = ImageFormat::JPEG;
            result.metadata.bitsPerChannel = frameHeader[0];
            result.metadata.height = readBig16(frameHeader.data() + 1);
            result.metadata.width = readBig16(frameHeader.data() + 3);
            result.metadata.channels = frameHeader[5];
            return result;
        }

        offset += segmentLength;
    }

    return error("ImageHeaderInvalid", "JPEG image dimensions were not found", path);
}

InspectResult inspectTiff(std::ifstream& file, std::uintmax_t fileSize, const std::filesystem::path& path) {
    std::array<unsigned char, 8> header{};
    if (!readAt(file, fileSize, 0, header.data(), header.size())) {
        return error("InputFormatUnsupported", "File is not a supported TIFF image", path);
    }

    const bool littleEndian = header[0] == 'I' && header[1] == 'I';
    const bool bigEndian = header[0] == 'M' && header[1] == 'M';
    if (!littleEndian && !bigEndian) {
        return error("InputFormatUnsupported", "File is not a supported TIFF image", path);
    }
    if (read16(header.data() + 2, littleEndian) != 42) {
        return error("InputFormatUnsupported", "TIFF magic number is invalid", path);
    }

    const std::uint32_t ifdOffset = read32(header.data() + 4, littleEndian);
    std::array<unsigned char, 2> countBytes{};
    if (!readAt(file, fileSize, ifdOffset, countBytes.data(), countBytes.size())) {
        return error("ImageHeaderInvalid", "TIFF IFD offset is outside the file", path);
    }

    const std::uint16_t entryCount = read16(countBytes.data(), littleEndian);
    std::uintmax_t entryOffset = static_cast<std::uintmax_t>(ifdOffset) + 2;

    InspectResult result;
    result.ok = true;
    result.metadata.path = platform::utf8Path(path);
    result.metadata.format = ImageFormat::TIFF;

    for (std::uint16_t i = 0; i < entryCount; ++i) {
        std::array<unsigned char, 12> entry{};
        if (!readAt(file, fileSize, entryOffset, entry.data(), entry.size())) {
            return error("ImageHeaderInvalid", "TIFF IFD entry is outside the file", path);
        }

        const std::uint16_t tag = read16(entry.data(), littleEndian);
        const std::uint16_t type = read16(entry.data() + 2, littleEndian);
        const std::uint32_t count = read32(entry.data() + 4, littleEndian);
        const std::uint32_t valueOrOffset = read32(entry.data() + 8, littleEndian);

        auto readShortOrLongValue = [&]() -> std::uint32_t {
            if (type == 3 && (count == 1 || count == 2)) {
                return read16(entry.data() + 8, littleEndian);
            }
            if (type == 3 && count > 2) {
                std::array<unsigned char, 2> valueBytes{};
                if (readAt(file, fileSize, valueOrOffset, valueBytes.data(), valueBytes.size())) {
                    return read16(valueBytes.data(), littleEndian);
                }
            }
            if (type == 4 && count == 1) {
                return valueOrOffset;
            }
            return 0;
        };

        switch (tag) {
        case 256:
            result.metadata.width = readShortOrLongValue();
            break;
        case 257:
            result.metadata.height = readShortOrLongValue();
            break;
        case 258:
            result.metadata.bitsPerChannel = static_cast<std::uint16_t>(readShortOrLongValue());
            break;
        case 277:
            result.metadata.channels = static_cast<std::uint16_t>(readShortOrLongValue());
            break;
        default:
            break;
        }

        entryOffset += 12;
    }

    if (result.metadata.width == 0 || result.metadata.height == 0) {
        return error("ImageHeaderInvalid", "TIFF image dimensions were not found", path);
    }
    return result;
}


} // namespace

std::string toString(ImageFormat format) {
    switch (format) {
    case ImageFormat::PNG:
        return "PNG";
    case ImageFormat::JPEG:
        return "JPEG";
    case ImageFormat::HEIF:
        return "HEIF";
    case ImageFormat::TIFF:
        return "TIFF";
    case ImageFormat::FITS:
        return "FITS";
    case ImageFormat::RAW:
        return "RAW";
    case ImageFormat::Unknown:
    default:
        return "UNKNOWN";
    }
}

InspectResult ImageInspector::inspect(const std::filesystem::path& path) const {
    if (!std::filesystem::exists(path)) {
        return error("InputFileNotFound", "Input file does not exist", path);
    }
    if (!std::filesystem::is_regular_file(path)) {
        return error("InputPathInvalid", "Input path is not a regular file", path);
    }

    if (isRawPath(path)) {
        return raster::inspect(path, ImageFormat::RAW);
    }

    if (isFitsPath(path)) {
        const FitsCodec fits;
        return fits.inspect(path);
    }

    std::error_code sizeError;
    const auto fileSize = std::filesystem::file_size(path, sizeError);
    if (sizeError || fileSize == 0) {
        return error("InputReadFailed", "Input file could not be read or is empty", path);
    }

    const auto extension = platform::utf8Path(path.extension());
    std::string lowerExtension = extension;
    std::transform(lowerExtension.begin(), lowerExtension.end(), lowerExtension.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    if (lowerExtension == ".heic" || lowerExtension == ".heif" || lowerExtension == ".hif") {
        return raster::inspect(path, ImageFormat::HEIF);
    }

    std::ifstream file(path, std::ios::binary);
    if (!file) {
        return error("InputReadFailed", "Input file could not be read or is empty", path);
    }
    std::array<unsigned char, 8> prefix{};
    const auto prefixSize = static_cast<std::size_t>(std::min<std::uintmax_t>(fileSize, prefix.size()));
    if (!readAt(file, fileSize, 0, prefix.data(), prefixSize)) {
        return error("InputReadFailed", "Input file could not be read or is empty", path);
    }

    if (prefixSize >= 8 && prefix[0] == 0x89 && prefix[1] == 'P' && prefix[2] == 'N' && prefix[3] == 'G') {
        auto result = inspectPng(file, fileSize, path);
        if (result.ok) return raster::enrich(path, std::move(result));
        return result;
    }
    if (prefixSize >= 2 && prefix[0] == 0xFF && prefix[1] == 0xD8) {
        auto result = inspectJpeg(file, fileSize, path);
        if (result.ok) return raster::enrich(path, std::move(result));
        return result;
    }
    if (prefixSize >= 4 && ((prefix[0] == 'I' && prefix[1] == 'I') ||
                            (prefix[0] == 'M' && prefix[1] == 'M'))) {
        auto result = inspectTiff(file, fileSize, path);
        if (result.ok && isRawPath(path)) {
            result.metadata.format = ImageFormat::RAW;
        }
        if (result.ok) return raster::enrich(path, std::move(result));
        return result;
    }

    return error("InputFormatUnsupported", "Supported formats are PNG, JPEG, TIFF, FITS, and Apple RAW formats", path);
}

} // namespace photonstack
