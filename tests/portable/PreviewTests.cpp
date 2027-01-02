#include "ImageResizer.hpp"
#include "Platform/Paths.hpp"
#include "Preview/CurveSource.hpp"
#include "Preview/DisplayRange.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageResizer.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/PhotonStackBridge.h"

#include <array>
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
            result.image.channels == reference.channels && result.image.format == reference.format &&
            result.image.colorEncoding == reference.colorEncoding &&
            result.image.sourceBitsPerChannel == reference.sourceBitsPerChannel &&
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

// Non-CFA input with a bright pixel outside the interpolation footprint.
// Use explicit big-endian bytes so the oracle never reads an engine writer.
void planarFixture(const fs::path& path, unsigned w, unsigned h, unsigned channels, int bits,
                   bool displayDomain = false, bool onlyNaN = false) {
    std::ofstream file(path, std::ios::binary);
    auto card = [&](std::string text) { text.resize(80, ' '); file << text; };
    card("SIMPLE  = T");
    card("BITPIX  = " + std::to_string(bits));
    card("NAXIS   = 3");
    card("NAXIS1  = " + std::to_string(w));
    card("NAXIS2  = " + std::to_string(h));
    card("NAXIS3  = " + std::to_string(channels));
    card("BSCALE  = -0.125"); card("BZERO   = 1.25");
    if (bits == 16) card("BLANK   = -56");
    if (displayDomain) card("PSCOLOR = 'SRGB-DISPLAY'");
    card("END");
    file << std::string(2880 - std::size_t(file.tellp()), ' ');
    for (unsigned c = 0; c < channels; ++c) {
        for (unsigned i = 0; i < w * h; ++i) {
            const int value = i == 0 ? 32001 : int((i * 1009 + c * 157) % 701) - 321;
            float f = float(value);
            if (onlyNaN) f = std::numeric_limits<float>::quiet_NaN();
            else if (i % 17 == 3) f = -0.f;
            std::uint64_t word = bits == -64 ? std::bit_cast<std::uint64_t>(double(f)) :
                bits == -32 ? std::bit_cast<std::uint32_t>(f) : std::uint32_t(value);
            for (int shift = std::abs(bits) - 8; shift >= 0; shift -= 8) file.put(char(word >> shift));
        }
    }
    file << std::string((2880 - std::size_t(file.tellp()) % 2880) % 2880, '\0');
    require(bool(file), "planar fixture");
}

void checkPlanarThumbnails(const fs::path& path) {
    for (int bits : {8, 16, 32, -32, -64}) {
        for (unsigned channels : {1, 3, 4}) {
            if (channels == 1 && bits == 16) continue; // existing single-plane suite
            planarFixture(path, 127, 63, channels, bits);
            for (unsigned width : {1, 17, 42, 43}) check(path, width, width <= 42);
        }
    }
    planarFixture(path, 93, 21, 2, -32);
    check(path, 31, false);
    planarFixture(path, 93, 1, 4, -32);
    check(path, 31);
    planarFixture(path, 3, 71, 3, -32);
    check(path, 1);
    planarFixture(path, 123, 41, 4, -32, false, true);
    check(path, 21);
    planarFixture(path, 121, 72, 4, -32, true);
    check(path, 17, false);
    planarFixture(path, 257, 129, 4, -32);
    for (auto opts : {FitsDecodeOptions{.mode = FitsDecodeMode::Scientific},
                      FitsDecodeOptions{.maskNonFinitePixels = true}}) {
        preview::FitsThumbnail t{31};
        const auto result = preview::readFitsThumbnail(path, t, opts);
        require(result.ok && result.image.width == 257 &&
                result.image.pixels == FitsCodec{}.read(path, opts).image.pixels, "unsafe preview shortcut");
    }
    fs::resize_file(path, 2880 + 257 * 129 * 4 * 4 - 1);
    preview::FitsThumbnail t{31};
    require(preview::readFitsThumbnail(path, t).errorCode == "InputReadFailed", "truncated fourth plane");
}

void checkResizeLimits() {
    // Metadata only. A square of side 2^30 on a 64-bit host has a representable
    // RGBA sample count, but even its column table alone would consume 4 GiB.
    ImageBuffer output;
    output.width = output.height = 1u << (std::numeric_limits<std::size_t>::digits / 2 - 2);
    const auto oversized = detail::resizeStorageError(output);
    require(oversized && oversized->errorCode == "MemoryAllocationFailed", "resize storage capacity");
    output.width = output.height = std::numeric_limits<std::uint32_t>::max();
    const auto overflow = detail::resizeStorageError(output);
    require(overflow && overflow->errorCode == "ImageDimensionsInvalid", "resize sample count overflow");
    output.width = 8256;
    output.height = 5504;
    require(!detail::resizeStorageError(output), "normal full-resolution resize");
}

void checkHalfCodeBoundary(const fs::path& path) {
    // At column 3, fma(3.5f, 32.f / 7, -.5f) rounds to 15.50000095.
    // Separate multiply/add would quantize alpha to 128 rather than 127.
    ImageBuffer input;
    input.width = 32;
    input.height = 1;
    input.pixels.assign(input.sampleCount(), 1.F);
    for (int i = 0; i < 32; ++i) input.pixels[4 * i + 3] = i == 15 ? 1.F : 0.F;
    const auto resized = ImageResizer{}.resizeToWidth(input, 7);
    require(resized.ok && displayRGBA8(resized.image)[15] == 127, "cross-platform half-code boundary");
    require(FitsCodec{}.write(input, path).ok, "half-code FITS fixture");
    check(path, 7);
}

void checkCacheAdmission(const fs::path& path) {
    struct Key {
        FileVersion version;
        bool needsScientificSource = false;
        bool operator==(const Key&) const = default;
    };
    fixture(path, 63, 3, "", 32768, 0, 0);
    preview::CurveCache<Key> cache;
    const Key key{regularFileVersion(path).value()};
    ImageReadOptions options;
    options.maximumDecodePixelSize = 7;
    const auto load = [&](int age) {
        return cache.load(key, path, options, 7, key.version.changedSeconds + age);
    };
    const auto recent = load(0);
    require(load(2) != recent, "must not reuse an unsettled preview");
    const auto stable = load(3);
    require(stable != recent && load(4) == stable, "settled preview must be reusable");
    options.maximumDecodePixelSize = 0;
    require(load(5) != stable, "one-off render must not reuse retained grid");
    options.maximumDecodePixelSize = 7;
    require(load(6) == stable, "one-off render must not evict retained grid");
    cache.clear();
    require(load(7) != stable, "explicit invalidation must drop the preview");
    // With simulated age, force distinct versions even on a filesystem
    // where two writes land on the same tick. FITS pads in 2880-byte blocks.
    fixture(path, 91, 17, "", 32768, 1, 0);
    const Key changed{regularFileVersion(path).value()};
    require(changed.version.size != key.version.size, "fixture must cross a FITS block boundary");
    const auto updated = cache.load(changed, path, options, 7, changed.version.changedSeconds + 3);
    require(updated->decodedWidth == 91, "version replacement must decode again");
}

void checkDisplayRanges() {
    // The reference folds in file order, with no grouping by lane or chunk.
    using Limits = std::numeric_limits<float>;
    const float inf = Limits::infinity(), nan = Limits::quiet_NaN();
    std::array<float, 35> samples;
    for (float fill : {nan, inf, -inf, 1.f, -1.f, Limits::max(), Limits::lowest(), Limits::denorm_min()}) {
        for (float first : {-0.f, 0.f, nan}) {
            samples.fill(fill);
            samples[7] = first;
            samples[8] = -first;
            samples[18] = nan;
            samples[34] = -first;
            for (std::size_t n = 0; n <= samples.size(); ++n) {
                preview::DisplayRange expected, actual;
                for (std::size_t i = 0; i < n; ++i) expected.include(samples[i]);
                const auto all = std::span(samples).first(n);
                const auto split = n / 3;
                actual.include(all.first(split));
                actual.include(all.subspan(split));
                require(actual.hasFiniteValue == expected.hasFiniteValue &&
                        std::bit_cast<unsigned>(actual.minimum) == std::bit_cast<unsigned>(expected.minimum) &&
                        std::bit_cast<unsigned>(actual.maximum) == std::bit_cast<unsigned>(expected.maximum),
                        "display extrema must match ordered Float32 reduction");
            }
        }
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
    if (channels != 2) {
        check(path, 181);
        check(path, 340);
    }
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
    FileVersion version{};
    version.changedSeconds = 100;
    require(!preview::settledVersion(version, 99) && !preview::settledVersion(version, 100) &&
            !preview::settledVersion(version, 102) && preview::settledVersion(version, 103),
            "coarse file change ticks must settle before preview reuse");
    checkResizeLimits();
    checkHalfCodeBoundary(path);
    checkCacheAdmission(path);
    checkDisplayRanges();
    checkPlanarThumbnails(path);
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
