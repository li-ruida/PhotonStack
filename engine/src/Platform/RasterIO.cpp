#ifdef PHOTONSTACK_SYSTEM_RASTER
#include "SystemRaster.hpp"
#include "ImageRowCache.hpp"
#include "photonstack/FileDigest.hpp"
#include <bit>
#include <csetjmp>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <jpeglib.h>
#include <png.h>
#include <tiffio.h>

namespace photonstack::raster {
namespace {
using File = std::unique_ptr<FILE, decltype(&std::fclose)>;
File openFile(const std::filesystem::path& path, bool writing) {
#ifdef _WIN32
    return File(_wfopen(path.c_str(), writing ? L"wb" : L"rb"), std::fclose);
#else
    return File(std::fopen(path.c_str(), writing ? "wb" : "rb"), std::fclose);
#endif
}

// The C libraries report errors through longjmp. All owning objects are
// constructed outside the jump region, including temporary row buffers.
struct Png {
    bool writing;
    png_structp png;
    png_infop info;
    Bytes bytes;
    std::vector<png_bytep> rows;
    explicit Png(bool write)
        : writing(write), png(write ? png_create_write_struct(PNG_LIBPNG_VER_STRING, nullptr, nullptr, nullptr)
                                    : png_create_read_struct(PNG_LIBPNG_VER_STRING, nullptr, nullptr, nullptr)),
          info(png ? png_create_info_struct(png) : nullptr) {}
    ~Png() {
        if (writing)
            png_destroy_write_struct(&png, &info);
        else
            png_destroy_read_struct(&png, &info, nullptr);
    }
    bool decode(FILE* file, RasterData& data, bool header) {
        if (!info)
            return false;
        if (setjmp(png_jmpbuf(png)))
            return false;
        png_init_io(png, file);
        png_set_chunk_malloc_max(png, 16U << 20);
        png_read_info(png, info);
        auto& image = data.image;
        const auto type = png_get_color_type(png, info);
        const auto depth = png_get_bit_depth(png, info);
        if (!data.dimensions(png_get_image_width(png, info), png_get_image_height(png, info), depth))
            return false;
        data.gray = type == PNG_COLOR_TYPE_GRAY || type == PNG_COLOR_TYPE_GRAY_ALPHA;
        png_charp name = nullptr;
        int compression = 0;
        png_bytep profile = nullptr;
        png_uint_32 length = 0;
        double gamma;
        if (png_get_iCCP(png, info, &name, &compression, &profile, &length))
            data.profile.assign(profile, profile + length);
        else if (png_get_gAMA(png, info, &gamma))
            data.linear = gamma == 1;
        if (header)
            return true;
        png_set_expand(png);
        if (data.gray)
            png_set_gray_to_rgb(png);
        if (!(type & PNG_COLOR_MASK_ALPHA) && !png_get_valid(png, info, PNG_INFO_tRNS))
            png_set_add_alpha(png, 65535, PNG_FILLER_AFTER);
        png_set_interlace_handling(png);
        png_read_update_info(png, info);
        const auto stride = png_get_rowbytes(png, info);
        if (stride != std::size_t(image.width) * (depth == 16 ? 8 : 4))
            return false;
        bytes.resize(stride * image.height);
        rows.resize(image.height);
        for (unsigned y = 0; y < image.height; ++y)
            rows[y] = bytes.data() + y * stride;
        png_read_image(png, rows.data());
        png_read_end(png, nullptr);
        image.pixels.resize(image.sampleCount());
        for (std::size_t i = 0; i < image.sampleCount(); ++i)
            image.pixels[i] = depth == 16 ? (bytes[i * 2] * 256 + bytes[i * 2 + 1]) / 65535.F : bytes[i] / 255.F;
        return true;
    }
    bool encode(FILE* file, const ImageBuffer& image, Bytes& rgba, bool wide, const Bytes& profile,
                const ImageWriteOptions& options) {
        if (!info)
            return false;
        if (setjmp(png_jmpbuf(png)))
            return false;
        png_init_io(png, file);
        png_set_IHDR(png, info, image.width, image.height, wide ? 16 : 8, PNG_COLOR_TYPE_RGBA, PNG_INTERLACE_NONE,
                     PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
        // ImageIO recognizes the standard sRGB chunk without re-rendering
        // through an ICC transform and a premultiplied bitmap context.
        if (options.straightPNG && options.colorSpace == ImageWriteColorSpace::SRGB)
            png_set_sRGB(png, info, PNG_sRGB_INTENT_PERCEPTUAL);
        else
            png_set_iCCP(png, info, "RGB", PNG_COMPRESSION_TYPE_BASE, profile.data(),
                         static_cast<unsigned>(profile.size()));
        png_write_info(png, info);
        // Legacy callers supply associated colors. Layer exports are already straight.
        const unsigned max = wide ? 65535 : 255;
        for (std::size_t p = 0; !options.straightPNG && p < image.pixelCount(); ++p) {
            auto* pixel = rgba.data() + p * (wide ? 8 : 4);
            const unsigned alpha = wide ? pixel[6] * 256 + pixel[7] : pixel[3];
            if (alpha == max)
                continue;
            for (unsigned c = 0; c < 3; ++c) {
                const unsigned value = wide ? pixel[2 * c] * 256 + pixel[2 * c + 1] : pixel[c];
                const unsigned straight = alpha ? std::min(max, (value * max + alpha / 2) / alpha) : 0;
                if (wide) {
                    pixel[2 * c] = static_cast<unsigned char>(straight >> 8);
                    pixel[2 * c + 1] = static_cast<unsigned char>(straight);
                } else
                    pixel[c] = static_cast<unsigned char>(straight);
            }
        }
        for (unsigned y = 0; y < image.height; ++y)
            png_write_row(png, rgba.data() + std::size_t(y) * image.width * (wide ? 8 : 4));
        png_write_end(png, info);
        return true;
    }
};

unsigned exifOrientation(const unsigned char* exif, std::size_t size) {
    if (size < 14 || std::memcmp(exif, "Exif\0\0", 6))
        return 1;
    auto* p = exif + 6;
    size -= 6;
    const bool le = p[0] == 'I' && p[1] == 'I';
    if (!le && !(p[0] == 'M' && p[1] == 'M'))
        return 1;
    const auto word = [&](std::size_t i) -> unsigned { return p[i + le] * 256 + p[i + !le]; };
    if (word(2) != 42)
        return 1;
    std::size_t pos = word(le ? 4 : 6) + (word(le ? 6 : 4) << 16);
    if (pos > size - 2)
        return 1;
    const auto count = word(pos);
    pos += 2;
    for (unsigned i = 0; i < count && pos + 12 <= size; ++i, pos += 12)
        if (word(pos) == 274 && word(pos + 2) == 3 && word(pos + 8) >= 1 && word(pos + 8) <= 8)
            return word(pos + 8);
    return 1;
}

struct Jpeg {
    jpeg_error_mgr errors{};
    std::jmp_buf jump;
    jpeg_compress_struct out{};
    jpeg_decompress_struct in{};
    Bytes row;
    unsigned char* icc = nullptr;
    Jpeg() {
        jpeg_std_error(&errors);
        errors.error_exit = [](j_common_ptr ptr) {
            auto* self = static_cast<Jpeg*>(ptr->client_data);
            std::longjmp(self->jump, 1);
        };
    }
    ~Jpeg() {
        std::free(icc);
        if (out.mem)
            jpeg_destroy_compress(&out);
        if (in.mem)
            jpeg_destroy_decompress(&in);
    }
    bool decode(FILE* file, RasterData& data, bool header) {
        in.err = &errors;
        in.client_data = this;
        if (setjmp(jump))
            return false;
        jpeg_create_decompress(&in);
        jpeg_stdio_src(&in, file);
        jpeg_save_markers(&in, JPEG_APP0 + 1, 65535);
        jpeg_save_markers(&in, JPEG_APP0 + 2, 65535);
        if (jpeg_read_header(&in, TRUE) != JPEG_HEADER_OK || in.data_precision != 8 ||
            !data.dimensions(in.image_width, in.image_height, 8))
            return false;
        data.gray = in.jpeg_color_space == JCS_GRAYSCALE;
        for (auto* marker = in.marker_list; marker; marker = marker->next)
            if (marker->marker == JPEG_APP0 + 1 && marker->data_length >= 6 && !std::memcmp(marker->data, "Exif", 4))
                data.orientation = exifOrientation(marker->data, marker->data_length);
        unsigned length = 0;
        if (jpeg_read_icc_profile(&in, &icc, &length))
            data.profile.assign(icc, icc + length);
        if (header)
            return true;
        in.out_color_space = JCS_RGB;
        if (!jpeg_start_decompress(&in) || in.output_components != 3)
            return false;
        auto& image = data.image;
        image.pixels.resize(image.sampleCount());
        row.resize(image.width * 3);
        while (in.output_scanline < image.height) {
            auto* dst = image.pixels.data() + std::size_t(in.output_scanline) * image.width * 4;
            auto* ptr = row.data();
            if (jpeg_read_scanlines(&in, &ptr, 1) != 1)
                return false;
            for (unsigned x = 0; x < image.width; ++x) {
                for (unsigned c = 0; c < 3; ++c)
                    dst[x * 4 + c] = row[x * 3 + c] / 255.F;
                dst[x * 4 + 3] = 1;
            }
        }
        return jpeg_finish_decompress(&in) && !errors.num_warnings;
    }
    bool encode(FILE* file, const ImageBuffer& image, const Bytes& rgba, float quality, const Bytes& profile) {
        out.err = &errors;
        out.client_data = this;
        if (setjmp(jump))
            return false;
        jpeg_create_compress(&out);
        jpeg_stdio_dest(&out, file);
        out.image_width = image.width;
        out.image_height = image.height;
        out.input_components = 3;
        out.in_color_space = JCS_RGB;
        jpeg_set_defaults(&out);
        jpeg_set_quality(&out, static_cast<int>(quality * 100 + .5F), TRUE);
        jpeg_start_compress(&out, TRUE);
        jpeg_write_icc_profile(&out, profile.data(), static_cast<unsigned>(profile.size()));
        row.resize(std::size_t(image.width) * 3);
        while (out.next_scanline < image.height) {
            const auto* src = rgba.data() + std::size_t(out.next_scanline) * image.width * 4;
            for (unsigned x = 0; x < image.width; ++x)
                std::copy_n(src + 4 * x, 3, row.data() + 3 * x);
            auto* ptr = row.data();
            if (jpeg_write_scanlines(&out, &ptr, 1) != 1)
                return false;
        }
        jpeg_finish_compress(&out);
        return true;
    }
};

using Tiff = std::unique_ptr<TIFF, decltype(&TIFFClose)>;
bool readTiff(const std::filesystem::path& path, RasterData& data, bool header) {
#ifdef _WIN32
    Tiff t(TIFFOpenW(path.c_str(), "r"), TIFFClose);
#else
    Tiff t(TIFFOpen(path.c_str(), "r"), TIFFClose);
#endif
    if (!t)
        return false;
    std::uint32_t w, h, length;
    std::uint16_t channels, bits, photo, layout, format, orientation, extras, *alpha;
    if (!TIFFGetField(t.get(), TIFFTAG_IMAGEWIDTH, &w) || !TIFFGetField(t.get(), TIFFTAG_IMAGELENGTH, &h) ||
        !TIFFGetFieldDefaulted(t.get(), TIFFTAG_BITSPERSAMPLE, &bits) ||
        !TIFFGetFieldDefaulted(t.get(), TIFFTAG_SAMPLESPERPIXEL, &channels) ||
        !TIFFGetField(t.get(), TIFFTAG_PHOTOMETRIC, &photo) ||
        !TIFFGetFieldDefaulted(t.get(), TIFFTAG_ORIENTATION, &orientation) || !data.dimensions(w, h, bits))
        return false;
    data.gray = photo == PHOTOMETRIC_MINISBLACK || photo == PHOTOMETRIC_MINISWHITE;
    data.orientation = orientation;
    void* profile = nullptr;
    if (TIFFGetField(t.get(), TIFFTAG_ICCPROFILE, &length, &profile)) {
        if (length > (16U << 20))
            return false;
        auto* p = static_cast<unsigned char*>(profile);
        data.profile.assign(p, p + length);
    }
    if (header)
        return true;
    const unsigned colors = data.gray ? 1 : 3;
    if ((!data.gray && photo != PHOTOMETRIC_RGB) || (channels != colors && channels != colors + 1) ||
        !TIFFGetFieldDefaulted(t.get(), TIFFTAG_PLANARCONFIG, &layout) || layout != PLANARCONFIG_CONTIG ||
        !TIFFGetFieldDefaulted(t.get(), TIFFTAG_SAMPLEFORMAT, &format) || format != SAMPLEFORMAT_UINT ||
        (bits != 8 && bits != 16) || TIFFIsTiled(t.get()))
        return false;
    const bool associated = channels > colors && TIFFGetField(t.get(), TIFFTAG_EXTRASAMPLES, &extras, &alpha) &&
                            extras == 1 && alpha[0] == EXTRASAMPLE_ASSOCALPHA;
    auto& image = data.image;
    const auto stride = std::size_t(w) * channels * (bits / 8);
    if (TIFFScanlineSize64(t.get()) != stride)
        return false;
    Bytes row(stride);
    image.pixels.resize(image.sampleCount());
    for (unsigned y = 0; y < h; ++y) {
        if (TIFFReadScanline(t.get(), row.data(), y) < 0)
            return false;
        auto sample = [&](std::size_t i) {
            if (bits == 8)
                return row[i] / 255.F;
            std::uint16_t v;
            std::memcpy(&v, row.data() + i * 2, 2);
            return v / 65535.F;
        };
        for (unsigned x = 0; x < w; ++x) {
            auto* dst = image.pixels.data() + (std::size_t(y) * w + x) * 4;
            dst[3] = channels > colors ? sample(x * channels + colors) : 1.F;
            for (unsigned c = 0; c < 3; ++c) {
                float v = sample(x * channels + (data.gray ? 0 : c));
                if (associated)
                    v = dst[3] > 0 ? std::min(v / dst[3], 1.F) : 0;
                dst[c] = photo == PHOTOMETRIC_MINISWHITE ? 1 - v : v;
            }
        }
    }
    return true;
}

// TIFF rewrites the directory offset after the last strip. Use one seekable
// sink so a preview digest always covers the exact finalized file bytes.
struct TiffSink {
    Bytes bytes;
    std::size_t offset = 0;
    bool failed = false;
    static tmsize_t write(thandle_t handle, void* src, tmsize_t n) {
        auto& sink = *static_cast<TiffSink*>(handle);
        if (n < 0 || std::uint64_t(n) > UINT32_MAX - sink.offset) {
            sink.failed = true;
            return -1;
        }
        try {
            if (sink.offset + n > sink.bytes.size())
                sink.bytes.resize(sink.offset + n);
        } catch (...) {
            sink.failed = true;
            return -1;
        }
        std::memcpy(sink.bytes.data() + sink.offset, src, n);
        sink.offset += n;
        return n;
    }
    static toff_t seek(thandle_t handle, toff_t n, int whence) {
        auto& sink = *static_cast<TiffSink*>(handle);
        const auto base = whence == SEEK_SET ? 0 : whence == SEEK_CUR ? sink.offset : sink.bytes.size();
        if (n > UINT32_MAX - base) {
            sink.failed = true;
            return toff_t(-1);
        }
        return sink.offset = base + n;
    }
    Tiff open() {
        return Tiff(TIFFClientOpen(
                   "preview", "wl", this, [](thandle_t, void*, tmsize_t) -> tmsize_t { return 0; }, write, seek,
                   [](thandle_t) { return 0; },
                   [](thandle_t h) -> toff_t { return static_cast<TiffSink*>(h)->bytes.size(); }, nullptr, nullptr),
               TIFFClose);
    }
};
} // namespace

ImageWriteResult encodeTiffRows(const std::filesystem::path& path, const ImageBuffer& image, bool wide,
                                const ImageWriteOptions& options, const Bytes& profile,
                                const ImageRowProducer& producer, std::string* digest, bool direct) {
    // A rejected row sequence must not create or truncate the destination.
    // Use a private seekable file only when a large staged output is needed.
    const auto bytes = image.sampleCount() * (wide ? 2 : 1);
    const bool staged = digest || !direct;
    const bool memory = staged && bytes < (64U << 20);
    TiffSink sink;
    TemporaryImageRowCache cache;
    auto target = path;
    if (staged && !memory) {
        const auto result = createTemporaryImageRowCache(cache, bytes);
        if (!result.ok) return result;
        target = cache.pixelPath();
    }
    Tiff t(nullptr, TIFFClose);
    if (memory) {
        sink.bytes.reserve(bytes + profile.size() + 4096);
        t = sink.open();
    } else {
#ifdef _WIN32
        t.reset(TIFFOpenW(target.c_str(), "wl"));
#else
        t.reset(TIFFOpen(target.c_str(), "wl"));
#endif
    }
    std::uint16_t alpha = EXTRASAMPLE_ASSOCALPHA;
    if (!t || !TIFFSetField(t.get(), TIFFTAG_IMAGEWIDTH, image.width) ||
        !TIFFSetField(t.get(), TIFFTAG_IMAGELENGTH, image.height) ||
        !TIFFSetField(t.get(), TIFFTAG_SAMPLESPERPIXEL, 4) ||
        !TIFFSetField(t.get(), TIFFTAG_BITSPERSAMPLE, wide ? 16 : 8) ||
        !TIFFSetField(t.get(), TIFFTAG_PLANARCONFIG, PLANARCONFIG_CONTIG) ||
        !TIFFSetField(t.get(), TIFFTAG_PHOTOMETRIC, PHOTOMETRIC_RGB) ||
        !TIFFSetField(t.get(), TIFFTAG_EXTRASAMPLES, 1, &alpha) ||
        !TIFFSetField(t.get(), TIFFTAG_ICCPROFILE, static_cast<unsigned>(profile.size()), profile.data()) ||
        !TIFFSetField(t.get(), TIFFTAG_ROWSPERSTRIP, TIFFDefaultStripSize(t.get(), 0)))
        return writeError("ImageEncodeFailed", "Cannot configure TIFF output");
    const auto stride = std::size_t(image.width) * 4;
    Bytes row(stride * (wide ? 2 : 1));
    unsigned next = 0;
    bool invalid = false, ioError = false;
    const bool done = producer && producer([&](unsigned y, const float* src, std::size_t n) {
        if (invalid || ioError || !src || y != next || y >= image.height || n != stride) {
            invalid = true;
            return false;
        }
        encodePixels(src, image.width, row.data(), image.colorEncoding, options.colorSpace, false, wide);
        if (wide && std::endian::native == std::endian::little)
            for (std::size_t i = 0; i < row.size(); i += 2) std::swap(row[i], row[i + 1]);
        ioError = TIFFWriteScanline(t.get(), row.data(), y) < 0;
        ++next;
        return !ioError;
    });
    if (ioError) return writeError("ImageEncodeFailed", "Cannot write TIFF scanline");
    if (!done || invalid || next != image.height)
        return writeError("ImageRowProductionFailed", "Expected every image row in order");
    if (!TIFFWriteDirectory(t.get())) return writeError("ImageEncodeFailed", "Cannot finish TIFF directory");
    t.reset();
    if (sink.failed) return writeError("ImageEncodeFailed", "Cannot finalize TIFF");
    if (digest) {
        *digest = memory ? bytesSHA256(sink.bytes) : fileSHA256(target);
    } else if (memory) {
        auto file = openFile(path, true);
        if (!file || std::fwrite(sink.bytes.data(), 1, sink.bytes.size(), file.get()) != sink.bytes.size() ||
            std::fclose(file.release()) != 0)
            return writeError("ImageEncodeFailed", "Cannot write TIFF");
    } else if (staged) {
        std::filesystem::copy_file(target, path, std::filesystem::copy_options::overwrite_existing);
    }
    ImageWriteResult result;
    result.ok = true;
    return result;
}

bool decodeFile(const std::filesystem::path& path, ImageFormat format, RasterData& data, bool header) {
    if (format == ImageFormat::TIFF)
        return readTiff(path, data, header);
    auto file = openFile(path, false);
    if (!file)
        return false;
    if (format == ImageFormat::PNG)
        return Png(false).decode(file.get(), data, header);
    if (format == ImageFormat::JPEG)
        return Jpeg().decode(file.get(), data, header);
    return false;
}

bool encodeFile(const std::filesystem::path& path, const ImageBuffer& image, Bytes& rgba, bool wide,
                const ImageWriteOptions& options,
                const Bytes& profile, std::string* digest) {
    const auto ext = lowercaseExtension(path);
    if (digest) return false;
    auto file = openFile(path, true);
    if (!file)
        return false;
    const bool ok = ext == ".png" ? Png(true).encode(file.get(), image, rgba, wide, profile, options)
                                   : Jpeg().encode(file.get(), image, rgba, options.quality, profile);
    return std::fclose(file.release()) == 0 && ok;
}
} // namespace photonstack::raster
#endif
