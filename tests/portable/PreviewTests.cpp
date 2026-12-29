#include "Platform/Paths.hpp"
#include "Preview/FitsThumbnail.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageResizer.hpp"
#include "photonstack/PhotonStackBridge.h"

#include <cstring>
#include <fstream>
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
