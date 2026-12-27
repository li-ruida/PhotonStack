#include "photonstack/Curves.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "Platform/Paths.hpp"
#include <algorithm>
#include <cmath>
#include <fstream>
#include <stdexcept>

namespace fs = std::filesystem;
using namespace photonstack;

namespace {
void require(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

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
} // namespace

int main() {
    std::error_code error;
    const auto root = platform::createCacheDirectory(fs::temp_directory_path(), platform::CacheKind::Stack, error);
    require(!error && !root.empty(), "temporary directory");
    struct Cleanup {
        fs::path root;
        ~Cleanup() { std::error_code ignored; fs::remove_all(root, ignored); }
    } cleanup{root};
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
