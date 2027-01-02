#include "photonstack/Curves.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/SequenceQualityAnalyzer.hpp"
#include "photonstack/StarDetector.hpp"
#include "Luminance.hpp"
#include "Platform/Paths.hpp"
#include "Registration/PixelSampler.hpp"
#include "Registration/TransformGeometry.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <fstream>
#include <stdexcept>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <aclapi.h>
#include <memory>
#endif

namespace fs = std::filesystem;
using namespace photonstack;

namespace {
void require(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

// A small rotation from a 2160-wide frame. Rounding the first product
// separately puts a point just outside the last column back inside it.
void checkSimilaritySampling() {
    volatile float angle = .0002561685396F; // Keep the map at runtime, including under LTO.
    const registration::InverseSimilarity map({1.000067234F, angle, -87.91287231F, -32.47203827F});
    ImageBuffer band;
    band.width = 2160;
    band.height = 4;
    band.pixels.resize(band.sampleCount(), 1.F);
    for (std::size_t i = 0; i < band.pixelCount(); ++i) band.pixels[4 * i] = float(i % band.width);
    auto sample = [&](unsigned x, unsigned y, unsigned firstRow) {
        const auto [u, v] = map(x, y);
        std::array<float, 4> values;
        registration::sampleRegisteredPixel<true>(band, u, v - firstRow,
                                                   RegistrationInterpolation::Bicubic, values.data());
        return values;
    };
    require(sample(2071, 876, 906) == std::array<float, 4>{}, "similarity edge coverage");
    const auto interior = sample(425, 0, 31);
    require(interior[0] == 0x1.00717ep+9F && interior[3] == std::nextafter(1.F, 0.F),
            "similarity ramp color and coverage");
    require(map(339, 0).second == 0x1.02e24ep+5F, "similarity vertical coordinate");
}

#ifdef _WIN32
void checkCachePermissions(const fs::path& path) {
    HANDLE token = nullptr;
    require(OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token), "process token");
    alignas(TOKEN_USER) unsigned char user[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
    DWORD length = 0;
    const auto ok = GetTokenInformation(token, TokenUser, user, sizeof user, &length);
    CloseHandle(token);
    require(ok, "current user SID");

    PACL acl = nullptr;
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    auto name = path.wstring();
    require(GetNamedSecurityInfoW(name.data(), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                                  nullptr, nullptr, &acl, nullptr, &descriptor) == ERROR_SUCCESS, "cache DACL");
    std::unique_ptr<void, decltype(&LocalFree)> release(descriptor, LocalFree);
    require(acl && acl->AceCount == 2, "only current user and System");
    bool hasUser = false, hasSystem = false;
    constexpr auto inherit = OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void* entry = nullptr;
        require(GetAce(acl, i, &entry), "cache access entry");
        auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(entry);
        require(ace->Header.AceType == ACCESS_ALLOWED_ACE_TYPE && ace->Header.AceFlags == inherit &&
                ace->Mask == FILE_ALL_ACCESS, "cache access and inheritance");
        hasUser |= EqualSid(&ace->SidStart, reinterpret_cast<TOKEN_USER*>(user)->User.Sid) != FALSE;
        hasSystem |= IsWellKnownSid(&ace->SidStart, WinLocalSystemSid) != FALSE;
    }
    require(hasUser && hasSystem, "private cache SID mismatch");
}
#endif

void checkSource(const fs::path& path) {
    std::ofstream(path, std::ios::binary) << "abc";
    const std::string expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    require(fileSHA256(path) == expected, "file digest");
    const auto snapshot = digestRegularFile(path, 2);
    require(snapshot.prefix == "ab" && snapshot.size == 3 && snapshot.sha == expected, "prefix digest");
    DigestingFileReader reader(path);
    unsigned char buffer[2]{};
    reader.readAt(1, buffer);
    require(buffer[0] == 'b' && buffer[1] == 'c', "random access");
    reader.readAt(0, buffer);
    require(buffer[0] == 'a' && buffer[1] == 'b' && reader.finish() == expected, "overlapping reads");
    const auto before = regularFileVersion(path);
    fs::rename(path, path.parent_path() / "moved");
    std::ofstream(path, std::ios::binary) << "abc";
    require(before && regularFileVersion(path) != before, "same-size replacement");
    bool rejected = false;
    try { (void)reader.finish(); } catch (const std::runtime_error&) { rejected = true; }
    require(rejected, "replacement during read");
    const auto link = path.parent_path() / "alias";
    std::error_code ec;
    fs::create_symlink(path, link, ec);
#ifndef _WIN32
    require(!ec, "symlink fixture");
#endif
    if (!ec) {
        require(fileSHA256(link) == expected, "follow requested symlink");
        rejected = false;
        try { (void)digestRegularFile(link, 1); } catch (const std::runtime_error&) { rejected = true; }
        require(rejected, "reject symlink by default");
    }
}

void checkEqualFluxOrder() {
    constexpr unsigned width = 96;
    std::array<float, width * width> field{};
    for (unsigned y = 7; y <= 79; y += 12)
        for (unsigned x = 7; x <= 79; x += 12)
            field[y * width + x] = 1;
    // A faint neighbour raises the last star's double flux, but the
    // rounded public flux of all 49 stars is still exactly one.
    field[79 * width + 80] = 0x1p-27F;
    const auto result = StarDetector{}.detectLuminance(width, width, field,
        {.maxStars = 39, .robustStatistics = true, .countAllDetections = true});
    require(result.ok && result.detectedCount == 49 && result.stars.size() == 39, "equal-flux catalog limit");
    const auto& first = result.stars.front();
    require(first.flux == 1 && first.x == 79 && first.y == 79, "double flux must take precedence");
    for (unsigned i = 0; i < 38; ++i) {
        const auto& star = result.stars[i + 1];
        require(star.flux == 1 && star.x == 7 + (i % 7) * 12 && star.y == 7 + (i / 7) * 12,
                "equal-flux stars must retain a deterministic row and column order at the cutoff");
    }
}

// The native RGB weighted sums for (1, 1, 27) and twice that signal
// change by one ULP if the red or blue multiply-add is rounded separately.
void checkLuminance() {
    const auto detailLuma = detail::rec709Luminance<double>(0x1.d20908p+3F, 0x1.b66cep+3F, 0x1.02efcp+5F);
    require(float(detailLuma) == 0x1.e76bf8p+3F, "multiscale luminance before component separation");
    ImageBuffer image;
    image.width = image.height = 16;
    image.colorEncoding = ColorEncoding::Linear;
    image.pixels.resize(image.sampleCount());
    for (std::size_t i = 0; i < image.pixelCount(); ++i) {
        const float signal = i == 8 * 16 + 8 ? 2.F : 1.F;
        image.pixels[i * 4] = image.pixels[i * 4 + 1] = signal;
        image.pixels[i * 4 + 2] = signal * 27;
        image.pixels[i * 4 + 3] = 1;
    }
#ifndef PHOTONSTACK_CPU_ONLY
    const auto measure = SequenceQualityAnalyzer{}.sample(image, {.measureStars = false});
    require(measure.ok && measure.sky == 0x1.704816f0068dbp+1, "double precision sky luminance");
#endif
    const auto peaks = StarDetector{}.detect(image);
    require(peaks.ok && peaks.stars.size() == 1 && peaks.stars.front().peak == 0x1.704818p+2F,
            "single precision registration star luminance");
}
} // namespace

int main() {
    checkLuminance();
    checkEqualFluxOrder();
    checkSimilaritySampling();
    std::error_code error;
    const auto root = platform::createCacheDirectory(fs::temp_directory_path(), platform::CacheKind::Stack, error);
    require(!error && !root.empty(), "temporary directory");
    struct Cleanup {
        fs::path root;
        ~Cleanup() { std::error_code ignored; fs::remove_all(root, ignored); }
    } cleanup{root};
#ifdef _WIN32
    checkCachePermissions(root);
#endif
    const auto directory = root / platform::nativePath("\xe6\x98\x9f \xe9\x87\x8e");
    require(fs::create_directory(directory), "Unicode path");
    const auto fresh = directory / "exclusive.fit";
    auto* stream = platform::createExclusive(fresh);
    require(stream != nullptr, "create new file");
    std::fclose(stream);
    require(!platform::createExclusive(fresh), "prevent overwrite");
    checkSource(directory / "source");
    const auto file = directory / "light.fit";
    require(platform::nativePath(platform::utf8Path(file)) == file, "path round trip");
    ImageBuffer input;
    input.width = 31;
    input.height = 17;
    input.colorEncoding = ColorEncoding::Linear;
    input.pixels.resize(input.sampleCount());
    for (std::size_t i = 0; i < input.pixelCount(); ++i) {
        input.pixels[i*4] = static_cast<float>(i % 16) / 16;
        input.pixels[i*4+1] = 0.25f;
        input.pixels[i*4+2] = 0.5f;
        input.pixels[i*4+3] = 1;
    }
    ImageCodec codec;
    require(codec.write(input, file).ok, "FITS write");
    const auto metadata = ImageInspector{}.inspect(file);
    require(metadata.ok && metadata.metadata.path == platform::utf8Path(file), "FITS inspection");
    const auto decoded = codec.read(file);
    require(decoded.ok && decoded.image.width == input.width && decoded.image.height == input.height &&
            decoded.image.colorEncoding == ColorEncoding::Linear, "FITS decode");
    require(std::equal(input.pixels.begin(), input.pixels.end(), decoded.image.pixels.begin(),
                       decoded.image.pixels.end()), "linear pixel round trip");
    CurvesOptions curve;
    curve.preferMetal = true;
    const auto result = Curves{}.apply(decoded.image, curve);
    require(result.ok, "CPU fallback");
    const auto rgba = displayRGBA8(result.image);
    // Independent sRGB transfer of every linear fixture pixel, rounded to 8 bits.
    require(bytesSHA256(rgba) == "f91bf385fded7378cbc9e179d653bb5255398b5c6dead88a75e695b94fae7d66",
            "complete display buffer mismatch");
    require(rgba.size() == input.sampleCount() && rgba[0] == 0 && rgba[1] == 137 && rgba[2] == 188 &&
            rgba[3] == 255, "linear to display transfer");
#ifdef PHOTONSTACK_CPU_ONLY
    const auto raster = directory / "unsupported.png";
    require(codec.write(input, raster).errorCode == "PlatformUnsupported" && !fs::exists(raster),
            "unsupported codec must not publish a file");
#endif
}
