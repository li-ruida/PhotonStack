#include "Platform/Paths.hpp"
#include "Platform/RasterBackend.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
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

void run(const fs::path& dir) {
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
