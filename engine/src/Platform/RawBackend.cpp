#if defined(PHOTONSTACK_SYSTEM_RASTER) || defined(PHOTONSTACK_APPLE_LIBRAW)
#include "SystemRaster.hpp"
#include "RasterTransform.hpp"
#include "photonstack/StageProfile.hpp"
#include <libraw/libraw.h>
#include <cmath>
#include <cstring>
#include <memory>

namespace photonstack::raster {
namespace {
using Raw = std::unique_ptr<libraw_data_t, decltype(&libraw_close)>;
Raw openRaw(const std::filesystem::path& path) {
    Raw raw(libraw_init(0), libraw_close);
    if (raw) {
#ifdef _WIN32
        if (libraw_open_wfile(raw.get(), path.c_str()))
            raw.reset();
#else
        if (libraw_open_file(raw.get(), path.c_str()))
            raw.reset();
#endif
    }
    return raw;
}
} // namespace

InspectResult inspectLibRaw(const std::filesystem::path& path) {
    auto raw = openRaw(path);
    if (!raw)
        return error("ImageHeaderInvalid", "LibRaw cannot identify this RAW file", path);
    InspectResult result;
    auto& m = result.metadata;
    m.path = platform::utf8Path(path);
    m.format = ImageFormat::RAW;
    m.width = raw->sizes.width;
    m.height = raw->sizes.height;
    if (raw->sizes.flip & 4)
        std::swap(m.width, m.height);
    m.bitsPerChannel = 16;
    m.channels = 4;
    m.rawDecoder = "LibRaw";
    m.cameraMake = raw->idata.make;
    m.cameraModel = raw->idata.model;
    m.lensModel = raw->lens.Lens;
    m.exposureTimeSeconds = raw->other.shutter;
    m.fNumber = raw->other.aperture;
    m.focalLengthMM = raw->other.focal_len;
    if (raw->other.iso_speed > 0 && raw->other.iso_speed < 1e8F)
        m.iso = static_cast<unsigned>(std::round(raw->other.iso_speed));
    result.ok = true;
    return result;
}

static ImageReadResult decodeRaw(const std::filesystem::path& path, const RawDecodeOptions& options) {
    const detail::StageScope timer(detail::Stage::RawDecode);
    auto raw = openRaw(path);
    if (!raw)
        return readError("ImageDecodeFailed", "LibRaw cannot identify this RAW file");
    auto& params = raw->params;
    // Camera WB and sensor black correction happen in the decoder. Scene
    // adjustments and the optional display transfer run once in shared code.
    params.use_camera_wb = 1;
    params.use_auto_wb = 0;
    params.no_auto_bright = 1;
    params.output_color = 1;
    params.output_bps = 16;
    params.gamm[0] = params.gamm[1] = 1;
    params.user_qual = options.demosaicQuality == RawDemosaicQuality::Fast       ? 0
                       : options.demosaicQuality == RawDemosaicQuality::Balanced ? 1
                                                                                 : 3;
    if (std::uint64_t(raw->sizes.raw_width) * raw->sizes.raw_height > maxRasterPixels)
        return readError("ImageDimensionsInvalid", "RAW image exceeds the decoder limit");
    if (int rc = libraw_unpack(raw.get()))
        return readError("ImageDecodeFailed", libraw_strerror(rc));
    if (int rc = libraw_dcraw_process(raw.get()))
        return readError("ImageDecodeFailed", libraw_strerror(rc));
    int status = 0;
    std::unique_ptr<libraw_processed_image_t, decltype(&libraw_dcraw_clear_mem)> bitmap(
        libraw_dcraw_make_mem_image(raw.get(), &status), libraw_dcraw_clear_mem);
    if (status || !bitmap || bitmap->type != LIBRAW_IMAGE_BITMAP || bitmap->bits != 16 ||
        (bitmap->colors != 3 && bitmap->colors != 1) || !bitmap->width || !bitmap->height ||
        std::size_t(bitmap->width) * bitmap->height > maxRasterPixels ||
        std::size_t(bitmap->width) * bitmap->height * bitmap->colors * 2 != bitmap->data_size)
        return readError("ImageDecodeFailed", "Unsupported LibRaw output layout");
    ImageReadResult result;
    auto& image = result.image;
    image.width = bitmap->width;
    image.height = bitmap->height;
    image.sourceBitsPerChannel = 16;
    image.colorEncoding = ColorEncoding::Linear;
    image.pixels.resize(image.sampleCount());
    for (std::size_t i = 0; i < image.pixelCount(); ++i) {
        for (unsigned c = 0; c < 3; ++c) {
            std::uint16_t value;
            const auto j = i * bitmap->colors + (bitmap->colors == 1 ? 0 : c);
            std::memcpy(&value, bitmap->data + 2 * j, sizeof(value));
            image.pixels[4 * i + c] = value / 65535.F;
        }
        image.pixels[4 * i + 3] = 1;
    }
    bitmap.reset();
    raw.reset();
    // The normalized bitmap is already linear, camera-balanced and opaque.
    if (!options.linearOutput || options.exposureBias != 0.F ||
        options.blackLevelMode != RawBlackLevelMode::Camera ||
        options.whiteBalanceMode != RawWhiteBalanceMode::Camera)
        applyRawDecodeOptions(image, options);
    result.backend = ImageReadBackend::LibRaw;
    result.ok = true;
    return result;
}

ImageReadResult readLibRaw(const std::filesystem::path& path, const ImageReadOptions& options) try {
    if (!std::filesystem::exists(path))
        return readError("InputFileNotFound", "Input file does not exist");
    auto result = decodeRaw(path, options.raw);
    if (result.ok)
        orientAndScale(result.image, 1, options.maximumDecodePixelSize); // LibRaw applied the orientation.
    return result;
} catch (const std::exception& ex) {
    return readError("ImageDecodeFailed", ex.what());
}
} // namespace photonstack::raster
#endif
