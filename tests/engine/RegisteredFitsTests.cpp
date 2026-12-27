#include "../../engine/src/RegisteredStackCache.hpp"
#include "../../engine/src/Platform/Accelerator.hpp"
#include "photonstack/FitsCodec.hpp"
#include <chrono>
#include <cstring>
#include <fstream>
#include <source_location>
#include <stdexcept>

using namespace photonstack;
namespace fs = std::filesystem;

namespace {
void require(bool condition, std::source_location where = std::source_location::current()) {
    if (!condition) throw std::runtime_error("Windowed FITS regression at line " + std::to_string(where.line()));
}

constexpr unsigned width = 133, height = 117;
void writeLight(const fs::path& path, const std::string& pattern, int zero, bool blank = false,
                unsigned w = width, unsigned h = height) {
    std::string bytes;
    for (std::string card : {"SIMPLE  =                    T", "BITPIX  =                   16",
                             "NAXIS   =                    2"}) {
        card.resize(80, ' ');
        bytes += card;
    }
    const auto add = [&](std::string card) { card.resize(80, ' '); bytes += card; };
    add("NAXIS1  = " + std::to_string(w));
    add("NAXIS2  = " + std::to_string(h));
    add("XBAYROFF=                    1");
    add("BAYERPAT= '" + pattern + "'");
    add("BZERO   = " + std::to_string(zero));
    if (blank) add("BLANK   = -32768");
    bytes.resize(2880, ' ');
    add("END");
    bytes.resize(5760, ' ');
    for (unsigned i = 0; i < w * h; ++i) {
        auto sample = std::uint16_t(i * 31337 + (i / w) * 193);
        bytes.push_back(char(sample >> 8));
        bytes.push_back(char(sample & 255));
    }
    bytes.resize((bytes.size() + 2879) / 2880 * 2880, 0);
    std::ofstream file(path, std::ios::binary);
    require(bool(file.write(bytes.data(), bytes.size())));
}

void equal(const ImageBuffer& a, const ImageBuffer& b) {
    require(!a.empty() && a.pixels.size() == b.pixels.size());
    require(!std::memcmp(a.pixels.data(), b.pixels.data(), a.pixels.size() * sizeof(float)));
}

void checkWindows(const std::shared_ptr<const detail::RegisteredFits>& source, const ImageBuffer& input, const ImageBuffer& reference) {
    require(bool(source));
    for (unsigned y = 0; y < height; ++y) {
        for (unsigned x = 0; x < width; ++x) {
            float pixel[4];
            source->sample(input, x, y, pixel);
            require(!std::memcmp(pixel, reference.pixels.data() + 4 * (y * width + x), sizeof(pixel)));
        }
    }
    for (const unsigned rows : {0, 1, 7, 96}) {
        detail::RegisteredFits::Window window;
        detail::RegisteredFits::Scratch scratch;
        ImageBuffer result = reference;
        std::fill(result.pixels.begin(), result.pixels.end(), -1.F);
        for (std::size_t first = 0; first < result.pixelCount(); first += 457) {
            const auto n = std::min<std::size_t>(457, result.pixelCount() - first);
            require(window.read(*source, first, {result.pixels.data() + first * 4, n * 4}, rows, scratch));
        }
        equal(reference, result);
        require(window.data.size() <= rows * width * 4);
    }
}
void checkDeviceWindows(const fs::path& path, FitsDecodeOptions options) {
    if (!detail::accelerator.available()) return;
    using Frame = detail::RegisteredFits;
    constexpr unsigned w = 521, h = 279;
    writeLight(path, "GRBG", 32768, false, w, h);
    const auto version = regularFileVersion(path).value();
    options.preferMetal = true;
    detail::DenseCFA layout;
    const auto decoded = detail::readRegistrationFits(path, options, layout);
    require(decoded.ok && layout.offset == 5760);
    const auto& image = decoded.image;
    const auto native = Frame::make(path, version, layout, image, {}, RegistrationInterpolation::Bicubic, 4U << 20);
    ImageBuffer restored;
    restored.width = w;
    restored.height = h;
    require(native && native->restoreNative(restored));
    equal(image, restored);
    const RegistrationPixelGrid grid{{0, 1, 17, 18, 132, 133, w-1}, {0, 1, 95, 96, 192, 193, h-1}};
    for (auto interpolation : {RegistrationInterpolation::Bilinear, RegistrationInterpolation::Bicubic}) {
        Registration registration(interpolation, ComputeBackend::Metal);
        const auto check = [&](Frame::Transform t, const ImageBuffer& full) {
            const auto frame = Frame::make(path, version, layout, restored, t, interpolation, 4U << 20, true, native.get());
            require(frame && frame->usesMetal());
            auto sparse = frame->measure(restored, grid);
            require(sparse.width == grid.columns.size() && sparse.height == grid.rows.size());
            std::size_t n = 0;
            for (auto y : grid.rows) for (auto x : grid.columns) {
                require(!std::memcmp(full.pixels.data() + 4 * (y*w+x), sparse.pixels.data() + 4*n, 4*sizeof(float)));
                ++n;
            }
            detail::RegisteredFrame metadata;
            require(detail::writeRegisteredFrame({}, full, true, metadata, true).ok);
            require(metadata.background == detail::registeredBackground(restored, *frame));
            for (unsigned rows : {7, 96, 192}) {
                Frame::Window window;
                Frame::Scratch scratch;
                auto result = full;
                require(window.read(*frame, 0, result.pixels, rows, scratch));
                equal(full, result);
            }
        };
        const SimilarityTransform t{.97F, -.102F, 3.25F, -11.5F};
        check(t, registration.applySimilarity(image, t));
        const AffineTransform affine{1.001F, -.024F, .02F, .989F, 4.5F, -8.25F};
        check(affine, registration.applyAffine(image, affine));
        if (interpolation == RegistrationInterpolation::Bicubic)
            check(Translation{1.5F, -1.5F}, registration.applyTranslation(image, {1.5F, -1.5F}));
    }
    // A missing halo must decline instead of reading past the supplied band.
    restored.height = 4;
    restored.pixels.resize(restored.sampleCount());
    PixelStorage samples;
    require(!detail::accelerator.warpBand(restored,
        {SimilarityTransform{1, 0, 0, 0}, RegistrationInterpolation::Bicubic, h, 0, 3, 2}, samples));
}
} // namespace

int main() {
    const auto root = fs::temp_directory_path() / ("photonstack-rows-" +
        std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    require(fs::create_directory(root));
    struct Cleanup { fs::path path; ~Cleanup() { std::error_code e; fs::remove_all(path, e); } } cleanup{root};
    FitsDecodeOptions options{.mode = FitsDecodeMode::Scientific, .maskNonFinitePixels = true,
                              .debayer = true, .demosaic = FitsDemosaic::Malvar};
    checkDeviceWindows(root / "device.fit", options);
    std::vector<fs::path> paths;
    std::vector<detail::RegisteredFrame> whole, mixed;
    const std::array transforms{
        SimilarityTransform{1, 0, 0, 0}, SimilarityTransform{1.01F, .038F, -5.25F, 9.75F},
        SimilarityTransform{.97F, -.13F, .1F, -12.13F}, SimilarityTransform{1, 3.13F, 130, 115}};
    for (const auto& pattern : {"RGGB", "BGGR", "GBRG", "GRBG"}) {
        const auto i = paths.size();
        const auto path = root / (std::string(pattern) + ".fit");
        writeLight(path, pattern, i % 2 ? 0 : 32768);
        const auto version = regularFileVersion(path).value();
        detail::DenseCFA layout;
        auto decoded = detail::readRegistrationFits(path, options, layout);
        require(decoded.ok && layout.offset == 5760);
        auto& image = decoded.image;
        // A guard changes interpolated channels only. Preserve signed zero
        // and values off the 1/16 ADU grid on both sides of strip boundaries.
        const auto channel = (layout.colors[0] + 1) % 3;
        image.pixels[4 * (60 * width + 20) + channel] = -0.F;
        image.pixels[4 * (62 * width + 20) + channel] = .12345F;
        const auto interpolation = i % 2 ? RegistrationInterpolation::Bilinear : RegistrationInterpolation::Bicubic;
        const auto create = [&](auto t, std::size_t limit) {
            return detail::RegisteredFits::make(path, version, layout, image, t, interpolation, limit);
        };
        require(!create(transforms[i], 128) && !create(SimilarityTransform{1, 1, 0, 0}, 1U << 20));
        const auto source = create(transforms[i], 1U << 20);
        require(bool(source));
        Registration registration(interpolation, ComputeBackend::CPU);
        auto reference = registration.applySimilarity(image, transforms[i]);
        checkWindows(source, image, reference);
        checkWindows(create(std::monostate{}, 1U << 20), image, image);
        const Translation offset{i % 2 ? .5F : -1.25F, i == 1 ? -2.5F : 3.5F};
        checkWindows(create(offset, 1U << 20), image, registration.applyTranslation(image, offset));
        const AffineTransform affine{1.01F, -.023F, .041F, .98F, -1.125F, 4.75F};
        checkWindows(create(affine, 1U << 20), image, registration.applyAffine(image, affine));
        require(!create(AffineTransform{1, 1, 1, 1}, 1U << 20));
        require(!create(AffineTransform{1, 0, .8F, 1}, 1U << 20));

        for (bool debayer : {false, true}) {
            auto simple = options;
            simple.debayer = debayer;
            simple.demosaic = FitsDemosaic::Bilinear;
            detail::DenseCFA plane;
            auto input = detail::readRegistrationFits(path, simple, plane);
            require(input.ok && plane.offset == 5760);
            const auto frame = detail::RegisteredFits::make(path, version, plane, input.image,
                                                            affine, interpolation, 1U << 20);
            require(bool(frame));
            checkWindows(frame, input.image, registration.applyAffine(input.image, affine));
        }
        paths.push_back(root / (std::to_string(i) + ".f32"));
        detail::RegisteredFrame registered;
        require(detail::writeRegisteredFrame(paths.back(), reference, true, registered, i != 0).ok);
        require(registered.background == detail::registeredBackground(image, *source));
        whole.push_back(registered);
        if (i > 1) {
            registered.resident.reset();
            registered.deferred = source;
        }
        mixed.push_back(registered);
    }

    StackOptions stack;
    stack.method = StackMethod::WinsorizedSigmaClip;
    stack.normalizeBackground = stack.ensembleBackground = stack.collectRejectionMaps = true;
    stack.combineTileBytes = paths.size() * 4 * sizeof(float) * 817;
    stack.combineWorkers = 3;
    const auto expected = detail::combineRegisteredFrames(paths, whole, stack);
    const auto actual = detail::combineRegisteredFrames(paths, mixed, stack);
    require(expected.ok && actual.ok);
    equal(expected.image, actual.image);
    equal(expected.rejectionLow, actual.rejectionLow);
    equal(expected.rejectionHigh, actual.rejectionHigh);
    require(expected.comparedSamples == actual.comparedSamples && expected.rejectedLowSamples == actual.rejectedLowSamples &&
            expected.rejectedHighSamples == actual.rejectedHighSamples);

    // The same pathname and mtime do not authorize a different source.
    const auto path = root / "GRBG.fit";
    const auto stamp = fs::last_write_time(path);
    fs::rename(path, root / "original.fit");
    writeLight(path, "RGGB", 0, true);
    fs::last_write_time(path, stamp);
    const auto changed = detail::combineRegisteredFrames(paths, mixed, stack);
    require(!changed.ok && changed.errorCode == "InputReadFailed");
    detail::DenseCFA layout{123};
    require(detail::readRegistrationFits(path, options, layout).ok && !layout.offset);
    options.cfaInterpolationGains = {1, .9F, 1};
    require(detail::readRegistrationFits(root / "original.fit", options, layout).ok && !layout.offset);
}
