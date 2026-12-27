#include "RegisteredFits.hpp"
#include "DemosaicMalvar16.hpp"
#include "Platform/SourceFile.hpp"
#include "Platform/Accelerator.hpp"
#include "Registration/PixelSampler.hpp"
#include "photonstack/StageProfile.hpp"
#include <cstring>
#include <type_traits>

namespace photonstack::detail {

RegisteredFits::RegisteredFits(const std::filesystem::path& path, FileVersion version, DenseCFA layout,
                               const ImageBuffer& image, Map map, RegistrationInterpolation interpolation)
    : path_(path), version_(version), layout_(layout), width_(image.width), height_(image.height), map_(map),
      interpolation_(interpolation) {}

std::pair<int, int> RegisteredFits::reconstructRow(const float* row, float* out, unsigned y) const {
    if (layout_.reconstruction == DenseCFA::Reconstruction::Mono) {
        for (unsigned x = 0; x < width_; ++x) {
            out[x * 4] = out[x * 4 + 1] = out[x * 4 + 2] = row[x];
            out[x * 4 + 3] = 1;
        }
        return {0, int(width_)};
    }
    if (y < 2 || y + 2 >= height_) return {0, 0};
    const auto* colors = layout_.colors.data() + (y % 2) * 2;
    if (layout_.reconstruction == DenseCFA::Reconstruction::Bilinear) {
        // All sums of 2 or 4 unscaled 16-bit samples are exact in binary32.
        // Keep the scalar decoder's borders, where the divisor can be 3.
        const auto* up = row - width_;
        const auto* down = row + width_;
        for (unsigned x = 1; x + 1 < width_; ++x) {
            auto* p = out + 4 * x;
            const int measured = colors[x % 2];
            p[measured] = row[x];
            if (measured == 1) {
                const int horizontal = colors[1 - x % 2];
                p[horizontal] = (row[x - 1] + row[x + 1]) * .5F;
                p[2 - horizontal] = (up[x] + down[x]) * .5F;
            } else {
                p[1] = (up[x] + row[x - 1] + row[x + 1] + down[x]) * .25F;
                p[2 - measured] = (up[x - 1] + up[x + 1] + down[x - 1] + down[x + 1]) * .25F;
            }
            p[3] = 1;
        }
        return {1, int(width_ - 1)};
    }
    const int start = 2 + (colors[0] == 1);
    return {start, malvar16Interior(row, out, int(width_), start, colors[start % 2] == 0)};
}

bool RegisteredFits::capture(const ImageBuffer& image, std::size_t limit) {
    // Guard corrections never change a measured CFA channel. Use the same
    // five-row stencil in bounded chunks with two rows of halo. Keep every
    // scalar tail, border and non-identical repaired RGB pixel verbatim.
    constexpr unsigned chunk = 64;
    PixelStorage mosaic(std::size_t(chunk + 4) * width_), row(4 * width_);
    for (unsigned first = 0; first < height_; first += chunk) {
        const unsigned last = std::min(height_, first + chunk);
        const unsigned origin = first > 2 ? first - 2 : 0;
        for (unsigned y = origin; y < std::min(height_, last + 2); ++y) {
            const auto* colors = layout_.colors.data() + (y % 2) * 2;
            const auto* src = image.pixels.data() + std::size_t(y) * width_ * 4;
            auto* dst = mosaic.data() + (y - origin) * width_;
            unsigned x = 0;
            for (; x + 1 < width_; x += 2) {
                dst[x] = src[4 * x + colors[0]];
                dst[x + 1] = src[4 * (x + 1) + colors[1]];
            }
            if (x < width_) dst[x] = src[4 * x + colors[0]];
        }
        for (unsigned y = first; y < last; ++y) {
            const auto [begin, end] = reconstructRow(mosaic.data() + (y - origin) * width_, row.data(), y);
            const auto* src = image.pixels.data() + std::size_t(y) * width_ * 4;
            for (int x = 0; x < int(width_);) {
                // Most interior blocks contain no stellar corrections.
                const int stop = x < begin ? begin : x < end ? std::min(x + 64, end) : int(width_);
                const bool interior = x >= begin && x < end;
                if (interior && !std::memcmp(src + 4 * x, row.data() + 4 * x, (stop - x) * 4 * sizeof(float))) {
                    x = stop;
                    continue;
                }
                for (; x < stop; ++x) {
                    const auto* p = src + 4 * x;
                    if (interior && !std::memcmp(p, row.data() + 4 * x, 4 * sizeof(float))) continue;
                    if (p[3] != 1 || patches_.size() >= limit / sizeof(Patch) ||
                        !std::isfinite(p[0]) || !std::isfinite(p[1]) || !std::isfinite(p[2])) return false;
                    patches_.push_back({y * width_ + unsigned(x), {p[0], p[1], p[2]}});
                }
            }
        }
    }
    patches_.shrink_to_fit();
    return bytes() <= limit;
}

std::shared_ptr<const RegisteredFits> RegisteredFits::make(const std::filesystem::path& path, FileVersion version,
        DenseCFA layout, const ImageBuffer& image, Transform transform, RegistrationInterpolation interpolation,
        std::size_t limit, bool metal, const RegisteredFits* native) {
    if (!layout.offset || image.width < 16 || image.height < 16 || image.width > 16384 || image.height > 65536 ||
        image.channels != 4 || image.colorEncoding != ColorEncoding::Linear || !registration::validImageStructure(image) ||
        layout.offset > version.size || image.pixelCount() > (version.size - layout.offset) / 2 ||
        limit < (4ULL * image.width + 4ULL * image.height - 16) * sizeof(Patch) ||
        std::any_of(layout.colors.begin(), layout.colors.end(), [](int c) { return c < 0 || c > 2; })) return {};
    // Bound source overlap at the ends of a rotated or sheared row. Leave
    // singular or extreme transforms to the full-plane renderer.
    Map map = registration::RoundedTranslation{{0, 0}};
    if (const auto* shift = std::get_if<Translation>(&transform)) {
        if (!(std::abs(shift->dx) <= image.width && std::abs(shift->dy) <= image.height)) return {};
        if (interpolation == RegistrationInterpolation::Bilinear) map = registration::RoundedTranslation{*shift};
        else transform = SimilarityTransform{1, 0, shift->dx, shift->dy};
    }
    if (const auto* t = std::get_if<SimilarityTransform>(&transform)) {
        if (!registration::finiteSimilarityTransform(*t) || t->scale < .95F || t->scale > 1.05F ||
            std::abs(std::sin(t->rotationRadians)) * image.width > 64 ||
            std::abs(t->dx) > image.width || std::abs(t->dy) > image.height) return {};
        map = registration::InverseSimilarity(*t);
    } else if (const auto* affine = std::get_if<AffineTransform>(&transform)) {
        const auto det = registration::InverseAffine::determinant(*affine);
        if (!registration::finiteAffineTransform(*affine) || !std::isfinite(det) || std::abs(det) < 1.e-8F ||
            std::abs(affine->dx) > image.width || std::abs(affine->dy) > image.height) return {};
        const registration::InverseAffine inverse(*affine, det);
        if (std::abs(inverse.c) * image.width > 64 || std::abs(inverse.d) > 1.1F ||
            std::abs(inverse.a) > 1.1F || std::abs(inverse.b) > 1.1F) return {};
        map = inverse;
    }
    try {
        auto frame = std::shared_ptr<RegisteredFits>(new RegisteredFits(path, version, layout, image, map, interpolation));
        {
            const StageScope timer(Stage::CachePack);
            if (native) {
                // The solve used the very same unwarped, version-checked pixels.
                if (native->version_ != version || native->path_ != path || image.width != native->width_ ||
                    image.height != native->height_ || native->bytes() > limit ||
                    layout.offset != native->layout_.offset || layout.colors != native->layout_.colors ||
                    layout.unsignedSamples != native->layout_.unsignedSamples ||
                    layout.reconstruction != native->layout_.reconstruction) return {};
                frame->patches_ = native->patches_;
            } else if (!frame->capture(image, limit)) return {};
        }
        if (metal && !std::holds_alternative<registration::RoundedTranslation>(map)) {
            if (!runtime::ComputePolicy::rgba(image.pixelCount(), image.channels)) return {};
            if (const auto* t = std::get_if<SimilarityTransform>(&transform)) {
                frame->metal_ = compute::WarpBand{*t, interpolation, image.height, 0, 0, 0};
            } else {
                const auto affine = std::get<AffineTransform>(transform);
                frame->metal_ = compute::WarpBand{affine, interpolation, image.height, 0, 0, 0};
            }
        }
        return frame;
    } catch (const std::bad_alloc&) {}
    return {};
}

namespace {
template<class Map>
void sampleMapped(const Map& map, const ImageBuffer& image, unsigned origin, unsigned x, unsigned y,
                  RegistrationInterpolation interpolation, float* out) {
    const auto [sx, sy] = map(x, y);
    // Round or transform full-image coordinates before subtracting the
    // window origin. In particular, lround(-0.5) and lround(0.5) differ by 2.
    if constexpr (std::is_same_v<Map, registration::RoundedTranslation>) {
        const int row = sy - int(origin);
        if (sx < 0 || sx >= int(image.width) || row < 0 || row >= int(image.height)) std::fill_n(out, 4, 0.F);
        else std::copy_n(image.pixels.data() + (std::size_t(row) * image.width + sx) * 4, 4, out);
    } else {
        registration::sampleRegisteredPixel<std::is_same_v<Map, registration::InverseSimilarity>>(
            image, sx, sy - origin, interpolation, out);
    }
}
} // namespace

void RegisteredFits::sample(const ImageBuffer& image, unsigned x, unsigned y, float* out) const {
    std::visit([&](const auto& map) { sampleMapped(map, image, 0, x, y, interpolation_, out); }, map_);
}

ImageBuffer RegisteredFits::measure(const ImageBuffer& image, const RegistrationPixelGrid& grid) const {
    const StageScope warp(Stage::Warp);
    if (!metal_ || image.width != width_ || image.height != height_) return {};
    auto band = *metal_;
    band.grid = &grid;
    band.count = unsigned(grid.rows.size());
    ImageBuffer out;
    if (!accelerator.warpBand(image, band, out.pixels)) return {};
    out.width = unsigned(grid.columns.size());
    out.height = band.count;
    return out;
}

bool RegisteredFits::render(unsigned first, unsigned count, PixelStorage& output, Scratch& scratch) const {
    if (!count || first >= height_ || count > height_ - first || output.size() < 4ULL * count * width_) return false;
    auto* out = output.data();
    // The inverse map is affine. Its vertical extrema lie at corners. Leave
    // two rows for bicubic support and another two for the Malvar stencil.
    const auto [lo, hi] = std::visit([&](const auto& map) {
        return std::minmax<float>({float(map(0, first).second), float(map(width_ - 1, first).second),
            float(map(0, first + count - 1).second), float(map(width_ - 1, first + count - 1).second)});
    }, map_);
    // The GPU uses fused multiply-add and its own division. Keep a guard
    // row on both sides of the predicted footprint, including the image edge.
    const int guard = metal_ ? 1 : 0;
    if (hi < -guard || lo > float(height_ - 1 + guard)) {
        std::fill_n(out, std::size_t(count) * width_ * 4, 0.F);
        return true;
    }
    const unsigned begin = std::max(0, int(std::floor(lo)) - 2 - guard);
    const unsigned end = std::min(height_, unsigned(int(std::floor(hi)) + 3 + guard));
    const unsigned origin = begin > 2 ? begin - 2 : 0;
    const auto pixels = std::size_t(std::min(height_, end + 2) - origin) * width_;
    auto& raw = scratch.raw;
    auto& mosaic = scratch.mosaic;
    auto& rows = scratch.rows;
    raw.reserve(2 * pixels);
    raw.resize(2 * pixels);
    platform::SourceFile file(path_, false);
    if (file.version() != version_ || !file.readExact(layout_.offset + 2ULL * origin * width_, raw) ||
        file.version() != version_) return false;
    if (auto* profile = currentStage.profile) profile->io.sourceWindowBytes += raw.size();
    mosaic.reserve(pixels);
    mosaic.resize(pixels);
    const int zero = layout_.unsignedSamples ? 32768 : 0;
    for (std::size_t i = 0; i < pixels; ++i)
        mosaic[i] = float(std::int16_t((raw[i * 2] << 8) | raw[i * 2 + 1]) + zero);

    rows.width = width_;
    rows.height = end - begin;
    // The solver needs the whole native image. Reconstruct directly in its
    // allocation, avoiding a second full-sized RGBA buffer.
    const auto* translation = std::get_if<registration::RoundedTranslation>(&map_);
    const bool native = translation && !translation->shift.dx && !translation->shift.dy && count == height_;
    if (native) rows.pixels.swap(output);
    rows.pixels.reserve(rows.sampleCount());
    rows.pixels.resize(rows.sampleCount());
    for (auto y = begin; y < end; ++y)
        reconstructRow(mosaic.data() + (y - origin) * width_, rows.pixels.data() + (y - begin) * width_ * 4, y);
    const auto base = begin * width_;
    auto it = std::lower_bound(patches_.begin(), patches_.end(), base,
        [](const Patch& p, unsigned index) { return p.pixel < index; });
    for (; it != patches_.end() && it->pixel < end * width_; ++it) {
        auto* p = rows.pixels.data() + std::size_t(it->pixel - base) * 4;
        std::copy_n(it->rgb.data(), 3, p);
        p[3] = 1;
    }
    if (native) {
        rows.pixels.swap(output);
        return true;
    }
    if (metal_) {
        auto band = *metal_;
        band.origin = begin;
        band.first = first;
        band.count = count;
        if (accelerator.warpBand(rows, band, output)) return true;
        scratch.acceleratorDeclined = true;
        return false;
    }
    std::visit([&](const auto& map) {
        if constexpr (std::is_same_v<std::decay_t<decltype(map)>, registration::RoundedTranslation>) {
            if (!map.shift.dx && !map.shift.dy) {
                std::copy_n(rows.pixels.data() + std::size_t(first - begin) * width_ * 4,
                            std::size_t(count) * width_ * 4, out);
                return;
            }
        }
        for (unsigned y = first; y < first + count; ++y)
            for (unsigned x = 0; x < width_; ++x, out += 4)
                sampleMapped(map, rows, begin, x, y, interpolation_, out);
    }, map_);
    return true;
}
bool RegisteredFits::restoreNative(ImageBuffer& image) const {
    const auto* shift = std::get_if<registration::RoundedTranslation>(&map_);
    if (!shift || shift->shift.dx || shift->shift.dy || image.width != width_ ||
        image.height != height_ || image.channels != 4) return false;
    try {
        Scratch scratch;
        image.pixels.resize(image.sampleCount());
        return render(0, height_, image.pixels, scratch);
    } catch (const std::bad_alloc&) { return false; }
}
bool RegisteredFits::Window::read(const RegisteredFits& frame, std::size_t pixel, std::span<float> destination,
                                  unsigned capacity, Scratch& scratch) {
    const auto width = frame.width_;
    const auto total = std::size_t(width) * frame.height_;
    if (destination.size() % 4 || pixel > total || destination.size() / 4 > total - pixel) return false;
    capacity = std::min(capacity, unsigned(frame.usesMetal() ? maximumDeviceRows : maximumRows));
    if (capacity && data.size() < 4ULL * width * capacity) {
        try { data.resize(4ULL * width * capacity); }
        catch (const std::bad_alloc&) { capacity = 0; }
    }
    // Under live memory pressure no optional window is required. Reuse
    // a single output row per worker, even for strips split across rows.
    if (!capacity) {
        length = 0;
        scratch.fallback.resize(4 * width);
    }
    auto& buffer = capacity ? data : scratch.fallback;
    while (!destination.empty()) {
        if (pixel < first || pixel - first >= length) {
            const auto row = unsigned(pixel / width);
            if (row >= frame.height_) return false;
            const auto count = std::min(std::max(1U, capacity), frame.height_ - row);
            first = row * width;
            length = 0;
            if (!frame.render(row, count, buffer, scratch)) return false;
            length = std::size_t(width) * count;
        }
        const auto n = std::min(length - (pixel - first), destination.size() / 4);
        if (!n) return false;
        std::copy_n(buffer.data() + 4 * (pixel - first), 4 * n, destination.data());
        destination = destination.subspan(4 * n);
        pixel += n;
    }
    if (!capacity) length = 0;
    return true;
}
} // namespace photonstack::detail
