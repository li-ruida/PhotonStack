#include "Platform/Paths.hpp"
#include "Preview/FitsThumbnail.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageResizer.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/PhotonStackBridge.h"

#include <bit>
#include <cmath>
#include <cstring>
#include <fstream>
#include <limits>
#include <stdexcept>

namespace fs = std::filesystem;
using namespace photonstack;
namespace {
void require(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}
void fixture(const fs::path& path, int w, int h, std::string pattern, int zero, int phase, int type) {
    std::ofstream file(path, std::ios::binary);
    auto card = [&](std::string text) { text.resize(80, ' '); file << text; };
    card("SIMPLE  = T");
    card("BITPIX  = 16");
    card("NAXIS   = 2");
    card("NAXIS1  = " + std::to_string(w));
    card("NAXIS2  = " + std::to_string(h));
    card("BZERO   = " + std::to_string(zero));
    if (type == 3) card("BLANK   = -32768");
    if (type == 4) card("BSCALE  = -2.5");
    if (!pattern.empty()) {
        card("BAYERPAT= '" + pattern + "'");
        card("XBAYROFF= " + std::to_string(-phase));
        card("YBAYROFF= " + std::to_string(phase / 2));
    }
    card("END");
    file << std::string(2880 - std::size_t(file.tellp()), ' ');
    for (int i = 0; i < w*h; ++i) {
        const auto v = std::uint16_t(type == 1 ? 4 : type == 2 ? i % 2 - zero :
            i % 31 == 0 ? -32768 : i % 37 == 0 ? 32767 : (unsigned(i) * 3557 + phase * 41));
        file.put(char(v >> 8)).put(char(v));
    }
    file << std::string((2880 - 2*w*h % 2880) % 2880, '\0');
    require(bool(file), "FITS fixture");
}

void check(const fs::path& path, unsigned width, bool fast = true) {
    const auto dense = FitsCodec{}.read(path, {.debayer = true});
    require(dense.ok, "full FITS decode");
    const auto expected = ImageResizer{}.resizeToWidth(dense.image, width);
    require(expected.ok, "full resize");
    preview::FitsThumbnail request{width};
    auto result = preview::readFitsThumbnail(path, request);
    require(result.ok && request.sourceWidth == dense.image.width && request.sourceHeight == dense.image.height,
            "original dimensions");
    const auto& reference = fast ? expected.image : dense.image;
    require(result.image.width == reference.width && result.image.height == reference.height &&
            result.image.pixels.size() == reference.pixels.size() &&
            !std::memcmp(result.image.pixels.data(), reference.pixels.data(), reference.pixels.size() * sizeof(float)),
            "preview float bits");
    const auto bytes = displayRGBA8(expected.image);
    auto options = photonstack_default_curve_preview_request();
    options.width = width;
    options.retainDecodedSource = 1;
    const auto name = platform::utf8Path(path);
    for (int pass = 0; pass < 3; ++pass) {
        options.retainDecodedSource = pass != 1;
        PhotonStackPreviewPixels pixels{};
        char error[256]{};
        const auto output = photonstack_curve_preview_pixels(name.c_str(), options, &pixels, error, sizeof(error));
        require(output.ok && pixels.data && pixels.storage && output.width == width &&
                output.height == expected.image.height && output.decodedWidth == dense.image.width &&
                output.decodedHeight == dense.image.height && output.backend == PHOTONSTACK_IMAGE_READ_BACKEND_FITS,
                "preview bridge result");
        require(!std::memcmp(pixels.data, bytes.data(), bytes.size()), "RGBA bytes or stale preview cache");
        photonstack_free_preview_pixels(pixels.storage);
    }
}

void checkPlanes(const fs::path& path, unsigned channels) {
    // An odd plane length splits both channel boundaries and the one-MiB input chunks.
    constexpr std::size_t count = 1021 * 325;
    std::ofstream file(path, std::ios::binary);
    auto card = [&](std::string text) { text.resize(80, ' '); file << text; };
    card("SIMPLE  = T"); card("BITPIX  = -32"); card("NAXIS   = 3");
    card("NAXIS1  = 1021"); card("NAXIS2  = 325"); card("NAXIS3  = " + std::to_string(channels));
    card("BZERO   = -0.0"); card("END");
    file << std::string(2880 - std::size_t(file.tellp()), ' ');
    PixelStorage expected(count * 4);
    for (unsigned c = 0; c < channels; ++c) {
        for (std::size_t i = 0; i < count; ++i) {
            float v = c == 3 ? .75f : float(int(i % 31) - int(c) * 3);
            if (c == 3 && i % 19 == 0) v = -1;
            if (i % 113 == 0) v = -0.0f;
            if (i % 151 == c) v = std::numeric_limits<float>::infinity();
            if ((c == 0 && i < 32768) || i % 163 == c) v = std::numeric_limits<float>::quiet_NaN();
            expected[4*i+c] = v;
            const auto bits = std::bit_cast<std::uint32_t>(v);
            file.put(char(bits >> 24)).put(char(bits >> 16)).put(char(bits >> 8)).put(char(bits));
        }
    }
    file << std::string((2880 - count*channels*4 % 2880) % 2880, '\0');
    file.close();
    require(bool(file), "FITS plane fixture");
    FitsDecodeOptions options{.mode = FitsDecodeMode::Scientific};
    for (bool mask : {false, true}) {
        options.maskNonFinitePixels = mask;
        for (std::size_t i = 0; i < count; ++i) {
            auto* p = expected.data() + i*4;
            if (channels == 1) p[1] = p[2] = p[0];
            if (channels < 4) p[3] = 1;
            if (mask && (!(p[3] > 0) || !std::isfinite(p[3]) || !std::isfinite(p[0]) ||
                         !std::isfinite(p[1]) || !std::isfinite(p[2])))
                p[0] = p[1] = p[2] = p[3] = 0;
        }
        auto result = FitsCodec{}.read(path, options);
        require(result.ok && result.image.channels == 4 && result.image.pixels.size() == expected.size() &&
                !std::memcmp(expected.data(), result.image.pixels.data(), expected.size()*sizeof(float)),
                "scientific channels and masks");
    }
    options.mode = FitsDecodeMode::DisplayNormalized;
    const auto parallel = FitsCodec{}.read(path, options);
    const detail::ScopedRangeWorkerLimit serial(1);
    const auto single = FitsCodec{}.read(path, options);
    require(parallel.ok && single.ok && single.image.pixels.size() == parallel.image.pixels.size() &&
            !std::memcmp(single.image.pixels.data(), parallel.image.pixels.data(), single.image.pixels.size()*sizeof(float)),
            "display range must be independent of worker count");
}
} // namespace

int main() {
    std::error_code ec;
    const auto root = platform::createCacheDirectory(fs::temp_directory_path(), platform::CacheKind::Stack, ec);
    require(!ec && !root.empty(), "temporary directory");
    struct Cleanup {
        fs::path root;
        ~Cleanup() { std::error_code ignored; fs::remove_all(root, ignored); }
    } cleanup{root};
    auto path = root / platform::nativePath("\xe6\x98\x9f light.fit");
    for (unsigned channels = 1; channels <= 4; ++channels) checkPlanes(path, channels);
    for (const auto* pattern : {"", "RGGB", "GRBG", "GBRG", "BGGR"}) {
        for (int zero : {0, 32768}) {
            for (int phase = 0; phase < 4; ++phase) {
                fixture(path, 101, 57, pattern, zero, phase, 0);
                for (unsigned width : {1, 7, 31, 33, 34}) check(path, width, width <= 33);
            }
            for (int type : {1, 2, 3, 4}) {
                fixture(path, 57, 101, pattern, zero, 1, type);
                check(path, 15, type <= 2);
            }
        }
    }
    fixture(path, 63, 1, "", 32768, 0, 0);
    check(path, 7);
    fixture(path, 63, 1, "", 32768, 1, 0);
    check(path, 7);
    fixture(path, 3, 2, "bggr", 0, 0, 0);
    check(path, 1);
    fixture(path, 411, 13, "", 0, 0, 0);
    check(path, 1);
    fixture(path, 1023, 769, "RGGB", 32768, 3, 0);
    check(path, 337);
    const FitsDecodeOptions scientific{.mode = FitsDecodeMode::Scientific, .debayer = true,
                                       .demosaic = FitsDemosaic::Malvar};
    preview::FitsThumbnail request{133};
    auto full = preview::readFitsThumbnail(path, request, scientific);
    require(full.ok && full.image.pixels == FitsCodec{}.read(path, scientific).image.pixels,
            "scientific input must bypass display sampling");
    PhotonStackToneRequest tone{};
    tone.background = .18f;
    PhotonStackPreviewPixels pixels{};
    auto session = photonstack_create_tone_session();
    char error[256]{};
    auto name = platform::utf8Path(path);
    const auto output = photonstack_tone_preview_pixels(session, name.c_str(), tone, &pixels, error, sizeof(error));
    require(output.ok && pixels.storage && output.width == 1023 && output.height == 769, "tone session");
    photonstack_free_preview_pixels(pixels.storage);
    photonstack_free_tone_session(session);
    fixture(path, 75, 52, "ZZZZ", 0, 1, 0);
    preview::FitsThumbnail small{12};
    require(preview::readFitsThumbnail(path, small).errorCode == "BayerPatternUnsupported", "invalid pattern");
    fixture(path, 75, 52, "RGGB", 0, 1, 0);
    fs::resize_file(path, 2884);
    require(!preview::readFitsThumbnail(path, small).ok, "truncated input");
    photonstack_clear_curve_preview_cache();
}
