#ifdef PHOTONSTACK_SYSTEM_RASTER
#include "SystemRaster.hpp"
#include "../StraightAlphaSampling.hpp"
#include "photonstack/RawCodec.hpp"
#define CMS_NO_REGISTER_KEYWORD
#include <lcms2.h>
#include <cmath>
#include <memory>
#include <stdexcept>

namespace photonstack::raster {
namespace {
using Profile = std::unique_ptr<void, decltype(&cmsCloseProfile)>;
Bytes makeProfile(bool linear) {
    Profile rgb(cmsCreate_sRGBProfile(), cmsCloseProfile);
    if (!rgb)
        throw std::runtime_error("Cannot create sRGB profile");
    if (linear) {
        std::unique_ptr<cmsToneCurve, decltype(&cmsFreeToneCurve)> curve(cmsBuildGamma(nullptr, 1), cmsFreeToneCurve);
        std::unique_ptr<cmsMLU, decltype(&cmsMLUfree)> name(cmsMLUalloc(nullptr, 1), cmsMLUfree);
        if (!curve || !name || !cmsMLUsetASCII(name.get(), "en", "US", "Linear sRGB") ||
            !cmsWriteTag(rgb.get(), cmsSigProfileDescriptionTag, name.get()))
            throw std::runtime_error("Cannot label linear sRGB profile");
        for (auto tag : {cmsSigRedTRCTag, cmsSigGreenTRCTag, cmsSigBlueTRCTag})
            if (!cmsWriteTag(rgb.get(), tag, curve.get()))
                throw std::runtime_error("Cannot set linear response");
    }
    cmsUInt32Number size = 0;
    if (!cmsSaveProfileToMem(rgb.get(), nullptr, &size) || size < 128)
        throw std::runtime_error("Cannot measure ICC profile");
    Bytes bytes(size);
    if (!cmsSaveProfileToMem(rgb.get(), bytes.data(), &size))
        throw std::runtime_error("Cannot serialize ICC profile");
    // ICC creation time is part of the TIFF receipt. Keep the generated
    // profile identical between processes and between digest and file sinks.
    constexpr unsigned char date[] = {7, 208, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0};
    std::copy_n(date, sizeof date, bytes.begin() + 24);
    return bytes;
}
const Bytes& outputProfile(ImageWriteColorSpace space) {
    static const Bytes srgb = makeProfile(false);
    static const Bytes linear = makeProfile(true);
    return space == ImageWriteColorSpace::SRGB ? srgb : linear;
}

bool convert(RasterData& data) {
    auto& image = data.image;
    image.colorEncoding = ColorEncoding::SRGB;
    if (data.profile.empty() && !data.linear)
        return true;
    const auto& bytes = data.profile.empty() ? outputProfile(ImageWriteColorSpace::LinearSRGB) : data.profile;
    if (bytes == outputProfile(ImageWriteColorSpace::SRGB))
        return true;
    Profile source(cmsOpenProfileFromMem(bytes.data(), static_cast<unsigned>(bytes.size())), cmsCloseProfile);
    Profile target(cmsCreate_sRGBProfile(), cmsCloseProfile);
    if (!source || !target)
        return false;
    const bool gray = cmsGetColorSpace(source.get()) == cmsSigGrayData;
    if (gray ? !data.gray : cmsGetColorSpace(source.get()) != cmsSigRgbData)
        return false;
    std::unique_ptr<void, decltype(&cmsDeleteTransform)> transform(
        cmsCreateTransform(source.get(), gray ? TYPE_GRAY_FLT : TYPE_RGB_FLT, target.get(), TYPE_RGB_FLT,
                           INTENT_RELATIVE_COLORIMETRIC, 0),
        cmsDeleteTransform);
    if (!transform)
        return false;
    std::vector<float> input(image.width * (gray ? 1 : 3)), output(image.width * 3);
    for (unsigned y = 0; y < image.height; ++y) {
        auto* row = image.pixels.data() + std::size_t(y) * image.width * 4;
        for (unsigned x = 0; x < image.width; ++x)
            if (gray)
                input[x] = row[x * 4];
            else
                std::copy_n(row + x * 4, 3, input.data() + x * 3);
        cmsDoTransform(transform.get(), input.data(), output.data(), image.width);
        for (unsigned x = 0; x < image.width; ++x)
            for (unsigned c = 0; c < 3; ++c)
                row[x * 4 + c] = std::clamp(output[x * 3 + c], 0.F, 1.F);
    }
    return true;
}

// Apply EXIF orientation and the longest-edge limit in a single sampling pass.
void orientAndScale(ImageBuffer& image, unsigned orientation, unsigned limit) {
    const bool transpose = orientation >= 5 && orientation <= 8;
    const unsigned longest = std::max(image.width, image.height);
    const double scale = limit && limit < longest ? double(limit) / longest : 1;
    if (orientation == 1 && scale == 1)
        return;
    ImageBuffer out;
    out.width = std::max(1L, std::lround((transpose ? image.height : image.width) * scale));
    out.height = std::max(1L, std::lround((transpose ? image.width : image.height) * scale));
    out.sourceBitsPerChannel = image.sourceBitsPerChannel;
    out.colorEncoding = image.colorEncoding;
    out.pixels.resize(out.sampleCount());
    for (unsigned y = 0; y < out.height; ++y)
        for (unsigned x = 0; x < out.width; ++x) {
            double u = (x + .5) / out.width, v = (y + .5) / out.height;
            if (transpose)
                std::swap(u, v);
            if (orientation == 2 || orientation == 3 || orientation == 7 || orientation == 8)
                u = 1 - u;
            if (orientation == 3 || orientation == 4 || orientation == 6 || orientation == 7)
                v = 1 - v;
            detail::sampleBilinearPixel(image, float(u * image.width - .5), float(v * image.height - .5), true,
                                        out.pixels.data() + 4 * (std::size_t(y) * out.width + x));
        }
    image = std::move(out);
}
} // namespace

InspectResult enrich(const std::filesystem::path& path, InspectResult result) {
    RasterData data;
    if (!decodeFile(path, result.metadata.format, data, true))
        return result;
    result.metadata.orientation = data.orientation;
    result.metadata.colorModel = data.gray ? "Gray" : "RGB";
    if (!data.profile.empty()) {
        Profile p(cmsOpenProfileFromMem(data.profile.data(), static_cast<unsigned>(data.profile.size())),
                  cmsCloseProfile);
        char name[256]{};
        if (p && cmsGetProfileInfoASCII(p.get(), cmsInfoDescription, "en", "US", name, sizeof name))
            result.metadata.colorProfile = name;
    }
    return result;
}

ImageReadResult read(const std::filesystem::path& path, const ImageReadOptions& options) try {
    ImageReadResult result;
    if (!std::filesystem::exists(path))
        return readError("InputFileNotFound", "Input file does not exist");
    if (isRawPath(path)) {
        result = decodeRaw(path, options.raw);
        if (result.ok)
            orientAndScale(result.image, 1, options.maximumDecodePixelSize);
        return result;
    }
    const auto info = ImageInspector{}.inspect(path);
    if (!info.ok)
        return readError(info.errorCode, info.message);
    RasterData data;
    if (!decodeFile(path, info.metadata.format, data, false))
        return readError("ImageDecodeFailed", "Invalid or unsupported raster data");
    if (!convert(data))
        return readError("ImageColorSpaceInvalid", "Cannot convert the embedded ICC profile");
    orientAndScale(data.image, data.orientation, options.maximumDecodePixelSize);
    result.image = std::move(data.image);
    result.backend = ImageReadBackend::SystemRaster;
    result.ok = true;
    return result;
} catch (const std::exception& ex) {
    return readError("ImageDecodeFailed", ex.what());
}

static ImageWriteResult write(const ImageBuffer& image, const std::filesystem::path& path,
                              const ImageWriteOptions& options, const ImageRowProducer& producer, std::string* digest, bool direct) {
    if (image.empty() || image.channels != 4 || image.pixels.size() != image.sampleCount())
        return writeError("ImageBufferInvalid", "Expected a complete Float32 RGBA image");
    if (isHeifPath(path))
        return writeError("PlatformUnsupported", "HEIF requires the Apple image backend");
    if (!isSupportedImageWritePath(path))
        return writeError("OutputFormatUnsupported", "Unknown raster output format");
    const bool wide = effectiveImageWriteBitDepth(path, options) == ImageWriteBitDepth::Sixteen;
    const bool flatten = isJpegPath(path);
    if (image.pixelCount() > maxRasterPixels)
        return writeError("ImageDimensionsInvalid", "Raster image exceeds the encoder limit");
    const auto ext = lowercaseExtension(path);
    if (ext == ".tif" || ext == ".tiff") {
        try {
            return encodeTiffRows(path, image, wide, options, outputProfile(options.colorSpace), producer, digest, direct);
        } catch (const std::exception& ex) {
            return writeError("ImageEncodeFailed", ex.what());
        }
    }
    Bytes bytes;
    try {
        bytes.resize(image.sampleCount() * (wide ? 2 : 1));
    } catch (const std::bad_alloc&) {
        return writeError("ImageAllocationFailed", "Cannot allocate the encoded image buffer");
    }
    const auto stride = std::size_t(image.width) * 4;
    unsigned next = 0;
    bool failed = false;
    if (!producer || !producer([&](unsigned y, const float* samples, std::size_t count) {
            if (failed || !samples || count != stride || y != next || y >= image.height) {
                failed = true;
                return false;
            }
            encodePixels(samples, image.width, bytes.data() + y * stride * (wide ? 2 : 1), image.colorEncoding,
                         options.colorSpace, flatten, wide);
            ++next;
            return true;
        }) ||
        failed || next != image.height)
        return writeError("ImageRowProductionFailed", "Expected every image row in order");
    try {
        if (!encodeFile(path, image, bytes, wide, options.quality, outputProfile(options.colorSpace), digest))
            return writeError("ImageEncodeFailed", "Cannot encode raster image");
    } catch (const std::exception& ex) {
        return writeError("ImageEncodeFailed", ex.what());
    }
    ImageWriteResult result;
    result.ok = true;
    return result;
}

ImageWriteResult encode(const ImageBuffer& image, const std::filesystem::path& path, const ImageWriteOptions& options,
                        std::string* digest) {
    return write(
        image, path, options,
        [&](const ImageRowConsumer& consume) {
            const auto stride = std::size_t(image.width) * 4;
            for (unsigned y = 0; y < image.height; ++y)
                if (!consume(y, image.pixels.data() + y * stride, stride))
                    return false;
            return true;
        },
        digest, true);
}
ImageWriteResult writeRows(const ImageBuffer& image, const std::filesystem::path& path,
                           const ImageRowProducer& producer, const ImageWriteOptions& options) {
    return write(image, path, options, producer, nullptr, false);
}
} // namespace photonstack::raster
#endif
