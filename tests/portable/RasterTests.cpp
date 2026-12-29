#include "Platform/Paths.hpp"
#include "StarMaskDisplay.hpp"
#include "Platform/RasterBackend.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/IntegerExportRange.hpp"
#include <bit>
#include <cmath>
#include <fstream>
#include <stdexcept>

using namespace photonstack;
namespace fs = std::filesystem;

namespace {
void require(bool ok, const char* message) {
    if (!ok)
        throw std::runtime_error(message);
}

void check(const fs::path& file, const ImageBuffer& input, ImageWriteOptions options) {
    ImageCodec codec;
    const bool jpeg = file.extension() == ".jpg";
    const bool wide = options.bitDepth == ImageWriteBitDepth::Sixteen;
    require(codec.write(input, file, options).ok, "write image");
    const auto metadata = ImageInspector{}.inspect(file);
    require(metadata.ok && metadata.metadata.width == input.width && metadata.metadata.height == input.height &&
                metadata.metadata.bitsPerChannel == (wide ? 16 : 8),
            "raster geometry and depth");
    if (file.extension() == ".tiff") {
        std::string hash;
        require(codec.encodedTIFFSHA256(input, options, hash).ok && hash == fileSHA256(file), "exact TIFF digest");
    }
    auto decoded = codec.read(file);
    require(decoded.ok && decoded.image.width == input.width && decoded.image.height == input.height &&
                decoded.image.colorEncoding == ColorEncoding::SRGB,
            "decode in sRGB");
    // Compare to an independent transfer, including a half-covered patch.
    const float tolerance = jpeg ? .035F : wide ? .0005F : .015F;
    for (unsigned x : {8U, 24U, 40U, 56U}) {
        const auto i = (input.width * 8 + x) * 4;
        const float alpha = input.pixels[i + 3];
        require(std::abs(decoded.image.pixels[i + 3] - (jpeg ? 1.F : alpha)) < tolerance, "coverage");
        for (int c = 0; c < 3; ++c) {
            const float v = input.pixels[i + c] * (jpeg ? alpha : 1.F);
            const float reference = v <= .0031308F ? 12.92F * v : 1.055F * std::pow(v, 1.F / 2.4F) - .055F;
            require(std::abs(decoded.image.pixels[i + c] - reference) < tolerance, "ICC transfer or alpha mismatch");
        }
    }
    const auto proxy = codec.read(file, {.maximumDecodePixelSize = 13});
    require(proxy.ok && proxy.image.width == 13 && proxy.image.height <= 4, "proxy dimensions");
}

void checkStraightPNG(const fs::path& dir, ImageWriteBitDepth depth) {
    ImageBuffer input;
    input.width = 7;
    input.height = 3;
    input.colorEncoding = ColorEncoding::SRGB;
    const unsigned max = depth == ImageWriteBitDepth::Sixteen ? 65535 : 255;
    const unsigned alpha[] = {0, 1, 2, 7, max / 2, max - 1, max};
    input.pixels.resize(input.sampleCount());
    for (unsigned p = 0; p < input.pixelCount(); ++p) {
        const float scale = static_cast<float>(max);
        input.pixels[4 * p] = (max - p) / scale;
        input.pixels[4 * p + 1] = (max / 2 + p) / scale;
        input.pixels[4 * p + 2] = (p + 1) / scale;
        input.pixels[4 * p + 3] = alpha[p % input.width] / scale;
    }
    const ImageCodec codec;
    const ImageWriteOptions options{.bitDepth = depth, .straightPNG = true};
    const auto file = dir / "straight.PNG", rows = dir / "straight-rows.png";
    require(codec.write(input, file, options).ok, "write straight PNG");
    require(codec.writeRows(input, rows, [&](const auto& consume) {
        const auto stride = input.width * 4;
        for (unsigned y = 0; y < input.height; ++y)
            if (!consume(y, input.pixels.data() + y * stride, stride)) return false;
        return true;
    }, options).ok, "write straight PNG rows");
    for (const auto& path : {file, rows}) {
        const auto decoded = codec.read(path, {.straightPNG = true});
        require(decoded.ok && decoded.image.width == input.width && decoded.image.height == input.height &&
                    decoded.image.colorEncoding == ColorEncoding::SRGB && decoded.image.channels == 4 &&
                    decoded.image.pixels == input.pixels,
                "straight PNG changed RGB or coverage");
    }
    std::string original, requested;
    require(codec.encodedTIFFSHA256(input, {.bitDepth = depth}, original).ok &&
                codec.encodedTIFFSHA256(input, options, requested).ok && original == requested,
            "PNG option changed TIFF export");

    // At one alpha code a premultiplied middle gray rounds to an endpoint,
    // while straight RGB retains its original code. Invisible pixels do not
    // contribute to either endpoint, even if their RGB is still present.
    const float colors[] = {0.F, 1.F, .3F, .7F, 1.F, 0.F, .3F};
    for (unsigned p = 0; p < input.pixelCount(); ++p) {
        const auto x = p % input.width;
        for (unsigned c = 0; c < 3; ++c) input.pixels[p * 4 + c] = colors[x];
        input.pixels[p * 4 + 3] = (x == 4 || x == 5 ? .25F : 1.F) / max;
    }
    const auto straight = measureIntegerExport(input, file, options);
    const auto legacy = measureIntegerExport(input, file, {.bitDepth = depth});
    const auto tiff = measureIntegerExport(input, "other.tiff", options);
    require(straight.covered == 21 && straight.visible == 15 && straight.nearWhite == 3 && straight.nearBlack == 3,
            "straight PNG preflight must compare RGB against full scale");
    require(legacy.nearBlack == 9 && legacy.nearWhite == 6 && tiff.nearBlack == 9 && tiff.nearWhite == 6,
            "associated RGB must still be compared against its quantized alpha");
}

// Frozen oracle from a real RGBA16 linear TIFF decoded through ImageIO on
// macOS 26.6.2. Exercise all 65,536 code values at 14 coverage levels.
void checkStarMaskDisplay() {
    constexpr unsigned alpha[] = {65535, 65534, 65000, 57442, 32768, 24555, 14500, 4014, 256, 100, 22, 5, 1, 0};
    ImageBuffer image;
    image.width = 4096;
    image.height = 16 * std::size(alpha);
    image.colorEncoding = ColorEncoding::Linear;
    image.pixels.resize(image.sampleCount());
    for (unsigned i = 0; i < image.pixelCount(); ++i) {
        auto* p = image.pixels.data() + 4 * i;
        p[0] = p[2] = float(i % 65536) / 65535.F;
        p[1] = float((i % 65536) ^ 4095) / 65535.F;
        p[3] = float(alpha[i / 65536]) / 65535.F;
    }
    detail::star_mask_display::apply(image);
    std::vector<unsigned char> bytes;
    bytes.reserve(image.pixels.size() * sizeof(float));
    for (float x : image.pixels) {
        const auto bits = std::bit_cast<std::uint32_t>(x);
        for (unsigned shift = 0; shift < 32; shift += 8)
            bytes.push_back(static_cast<unsigned char>(bits >> shift));
    }
    require(bytesSHA256(bytes) == "cc838ed687b542b72fac49b0b26bfaff71b60b3be6f0a2f91504d116610f1c07",
            "native star mask detection input differs at a color or coverage boundary");
}

void run(const fs::path& dir) {
    checkStarMaskDisplay();
    checkStraightPNG(dir, ImageWriteBitDepth::Eight);
    checkStraightPNG(dir, ImageWriteBitDepth::Sixteen);
    // Independently rounded sRGB values at two 16-bit code boundaries.
    const float linear[] = {3182.F / 4096, 2733.F / 4096, 0.F, 1.F};
    std::uint8_t codes[8]{};
    raster::encodePixels(linear, 1, codes, ColorEncoding::Linear, ImageWriteColorSpace::SRGB, false, true);
    require(codes[0] * 256 + codes[1] == 58631 && codes[2] * 256 + codes[3] == 54809,
            "linear FITS to 16-bit sRGB boundary");

    ImageBuffer image;
    image.width = 64;
    image.height = 16;
    image.pixels.resize(image.sampleCount());
    for (unsigned i = 0; i < image.pixelCount(); ++i) {
        const auto patch = (i % image.width) / 16;
        image.pixels[4 * i] = .125F + .125F * patch;
        image.pixels[4 * i + 1] = .25F;
        image.pixels[4 * i + 2] = .75F;
        image.pixels[4 * i + 3] = patch == 3 ? .5F : 1.F;
    }
    for (auto space : {ImageWriteColorSpace::SRGB, ImageWriteColorSpace::LinearSRGB}) {
        for (auto depth : {ImageWriteBitDepth::Eight, ImageWriteBitDepth::Sixteen}) {
            check(dir / "test.png", image, {depth, space});
            check(dir / "test.tiff", image, {depth, space});
        }
        check(dir / "test.jpg", image, {ImageWriteBitDepth::Eight, space, 1.F});
    }
    ImageCodec codec;
    const auto file = dir / "rows.tiff";
    require(!codec.writeRows(image, file,
                             [&](const auto& consume) { return consume(1, image.pixels.data(), image.width * 4); })
                    .ok &&
                !fs::exists(file),
            "reject out-of-order rows before publishing");
    require(codec
                .writeRows(image, file,
                           [&](const auto& consume) {
                               for (unsigned i = 0; i < image.height; ++i)
                                   if (!consume(i, image.pixels.data() + i * image.width * 4, image.width * 4))
                                       return false;
                               return true;
                           })
                .ok,
            "write ordered rows");
    std::string hash;
    require(codec.encodedTIFFSHA256(image, {}, hash).ok && fileSHA256(file) == hash, "row and buffer parity");
    // Cross the 64 MiB boundary by a partial scanline. Check both the
    // seekable TIFF digest and publication after a rejected row sequence.
    ImageBuffer large;
    large.width = 4097;
    large.height = 2048;
    large.pixels.resize(large.sampleCount(), .5F);
    const ImageWriteOptions wide{ImageWriteBitDepth::Sixteen, ImageWriteColorSpace::SRGB};
    const auto bigFile = dir / "large.tiff";
    require(codec.write(large, bigFile, wide).ok, "write large TIFF");
    require(codec.encodedTIFFSHA256(large, wide, hash).ok && fileSHA256(bigFile) == hash,
            "large TIFF digest differs from output");
    const auto stride = std::size_t(large.width) * 4;
    require(!codec.writeRows(large, bigFile, [&](const auto& consume) {
        return consume(0, large.pixels.data(), stride) && consume(2, large.pixels.data(), stride);
    }, wide).ok && fileSHA256(bigFile) == hash, "failed row sequence changed an existing output");
    const auto rows = dir / "large-rows.tiff";
    require(codec.writeRows(large, rows, [&](const auto& consume) {
        for (unsigned y = 0; y < large.height; ++y)
            if (!consume(y, large.pixels.data() + y * stride, stride)) return false;
        return true;
    }, wide).ok && fileSHA256(rows) == hash, "large TIFF row parity");
#ifdef PHOTONSTACK_SYSTEM_RASTER
    require(!isSupportedImageWritePath("x.heic") && !codec.write(image, dir / "x.heic").ok &&
                !fs::exists(dir / "x.heic"),
            "unsupported HEIF");
    for (const auto* name : {"test.png", "test.tiff", "test.jpg"}) {
        fs::resize_file(dir / name, fs::file_size(dir / name) / 2);
        require(!codec.read(dir / name).ok, "reject truncated raster");
    }
#endif
}
} // namespace

int main() {
    std::error_code ec;
    auto root = platform::createCacheDirectory(fs::temp_directory_path(), platform::CacheKind::Stack, ec);
    require(!ec && !root.empty(), "temporary directory");
    struct Cleanup {
        fs::path path;
        ~Cleanup() {
            std::error_code ignored;
            fs::remove_all(path, ignored);
        }
    } cleanup{root};
    auto dir = root / platform::nativePath("\xe6\x98\x9f \xe9\x87\x8e");
    fs::create_directory(dir);
    run(dir);
}
