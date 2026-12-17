#include "Preview/PreviewApertures.hpp"
#include "photonstack/ReviewRenderer.hpp"
#include "CoverageCrop.hpp"
#include "Preview/PreviewStars.hpp"
#include "Preview/PreviewTone.hpp"
#include <chrono>
#include <optional>

namespace photonstack {
namespace {
constexpr float fullCoverage = 1.F - 1.e-6F;
bool incomplete(float alpha) {
    return !std::isfinite(alpha) || alpha < fullCoverage;
}
bool hasIncompleteCoverage(const ImageBuffer& image) {
    if (image.channels != 4) return false;
    for (size_t i = 3; i < image.pixels.size(); i += 4)
        if (incomplete(image.pixels[i])) return true;
    return false;
}

// Ignore transparent padding in both photometry and spatial coordinates.
// A single affine transform after demosaicing preserves channel differences.
using preview::Field;
std::optional<Field> condition(ImageBuffer& im, bool& incompleteCoverage) {
    struct Bounds {
        size_t left = SIZE_MAX, top = SIZE_MAX, right = 0, bottom = 0;
        float low = INFINITY, high = -INFINITY;
        bool valid = true;
        bool partial = false;
    };
    const auto rows = std::max<size_t>(1, 65536 / im.width);
    std::vector<Bounds> bands(1 + (im.height - 1) / rows);
    const int channels = std::min<int>(im.channels, 3);
    detail::parallelRanges(bands.size(), 1, [&](size_t first, size_t last) {
        for (size_t band = first; band < last; ++band) {
            Bounds range;
            for (size_t y = band * rows; y < std::min<size_t>(im.height, (band + 1) * rows); ++y)
                for (size_t x = 0; x < im.width; ++x) {
                    const auto* p = im.pixels.data() + (y * im.width + x) * im.channels;
                    if (im.channels == 4) {
                        range.partial |= incomplete(p[3]);
                        range.valid &= std::isfinite(p[3]);
                        if (!(p[3] > 0)) continue;
                    }
                    for (int c = 0; c < channels; ++c) {
                        range.valid &= std::isfinite(p[c]);
                        range.low = std::min(range.low, p[c]);
                        range.high = std::max(range.high, p[c]);
                    }
                    range.left = std::min(range.left, x);
                    range.top = std::min(range.top, y);
                    range.right = std::max(range.right, x + 1);
                    range.bottom = std::max(range.bottom, y + 1);
                }
            bands[band] = range;
        }
    });
    auto [left, top, right, bottom, low, high, valid, partial] = bands.front();
    for (const auto& band : bands) {
        valid &= band.valid;
        partial |= band.partial;
        left = std::min(left, band.left);
        top = std::min(top, band.top);
        right = std::max(right, band.right);
        bottom = std::max(bottom, band.bottom);
        low = std::min(low, band.low);
        high = std::max(high, band.high);
    }
    incompleteCoverage = partial;
    if (!valid)
        return std::nullopt;
    if (!right)
        return Field{};
    // Use the same conditioning for unit floats and detector counts.
    // Otherwise the peak exclusion, sky limit and noise floor change
    // merely because the FITS was saved with another numeric scale.
    if (high > low || low < 0 || high > 1) {
        const double span = double(high) - low;
        detail::parallelRanges(im.pixelCount(), 65536, [&](size_t first, size_t last) {
            for (size_t i = first; i < last; ++i) {
                auto p = im.pixels.data() + i * im.channels;
                if (im.channels == 4 && !(p[3] > 0))
                    continue;
                for (int c = 0; c < channels; ++c)
                    p[c] = span > 0 ? float((double(p[c]) - low) / span) : std::clamp(p[c], 0.F, 1.F);
            }
        });
    }
    return Field{left, top, right - left, bottom - top};
}
ReviewResult renderFull(ImageBuffer image, ReviewMode mode, StructureTransfer transfer) {
    ReviewResult out;
    if (image.empty() || (image.channels != 1 && image.channels != 3 && image.channels != 4) ||
        image.pixels.size() != image.sampleCount()) {
        out.errorCode = "ImageBufferInvalid";
        out.message = "Invalid review image";
        return out;
    }
    const bool structure = mode == ReviewMode::Structure || mode == ReviewMode::SpectralStructure;
    const bool preserveColor = mode == ReviewMode::Spectral || structure;
    if (preserveColor && (image.channels < 3 || image.colorEncoding != ColorEncoding::Linear)) {
        out.errorCode = mode == ReviewMode::Structure ? "StructureInputInvalid" : "SpectralInputInvalid";
        out.message = mode == ReviewMode::Structure ? "Structure stretch requires linear RGB"
                                                    : "Spectral review requires calibrated linear RGB";
        return out;
    }
    if (mode == ReviewMode::Saved || (mode == ReviewMode::Neutral && image.colorEncoding == ColorEncoding::SRGB)) {
        out.diagnostics.appliedMode = ReviewMode::Saved;
        out.hasIncompleteCoverage = hasIncompleteCoverage(image);
        out.ok = true;
        out.image = std::move(image);
        return out;
    }
    using Clock = std::chrono::steady_clock;
    const auto start = Clock::now();
    auto& report = out.diagnostics;
    const bool estimate = mode == ReviewMode::Neutral || preserveColor;
    const auto bounds = estimate ? condition(image, out.hasIncompleteCoverage) : std::optional{Field{}};
    if (!estimate)
        out.hasIncompleteCoverage = hasIncompleteCoverage(image);
    if (!bounds) {
        out.errorCode = "ImageBufferInvalid";
        out.message = "Nonfinite samples in covered review pixels";
        return out;
    }
    const auto field = *bounds;
    const auto sky = field.width ? preview::estimateSky(image, field, preserveColor) : preview::Sky{};
    if (preserveColor && !sky.enabled) {
        out.errorCode = "CoverageInsufficient";
        out.message = "This stretch needs sufficient covered pixels to estimate the sky";
        return out;
    }
    report.neutral = sky.enabled;
    report.appliedMode = mode == ReviewMode::Neutral && !sky.enabled ? ReviewMode::Auto : mode;
    report.spatialSky = sky.spatial;
    report.skyCells = sky.cellsUsed;
    preview::StellarPreview stellar;
    if (!preserveColor || structure)
        stellar.analyze(image, sky, field, structure);
    report.references = stellar.references;
    report.corrected = stellar.stars.size();
    report.confidence = stellar.confidence;
    report.gain = stellar.gain;
    report.shiftX = stellar.shiftX;
    report.shiftY = stellar.shiftY;
    if (!preserveColor)
        stellar.align(image);
    if (structure)
        report.version = static_cast<unsigned>(transfer);
    const bool protectStars = structure && transfer != StructureTransfer::Legacy;
    // In v4 the aperture protects colour only. Reusing its feathered mask
    // in the noise estimator and the stretch changes the stellar profile.
    const bool makeToneMask = !structure || transfer != StructureTransfer::Clarity;
    if (!preserveColor || structure)
        stellar.prepare(image, sky, field, structure, makeToneMask);
    if (!protectStars) {
        std::vector<uint16_t>().swap(stellar.owner);
        std::vector<preview::StellarPreview::Star>().swap(stellar.stars);
    }
    detail::parallelRanges(image.pixelCount(), 262144, [&](size_t begin, size_t end) noexcept {
        for (size_t i = begin; i < end; ++i) {
            auto p = image.pixels.data() + i * image.channels;
            if (sky.enabled) {
                if (image.channels != 4 || p[3] > 0)
                    sky.correct(p, (2.F * (i % image.width - field.x) + 1) / field.width - 1,
                                (2.F * (i / image.width - field.y) + 1) / field.height - 1, report.gain);
                continue;
            }
            for (int c = 0; c < std::min<int>(3, image.channels); ++c) {
                float v = std::isfinite(p[c]) ? std::clamp(p[c], 0.F, 1.F) : 0.F;
                if (image.colorEncoding == ColorEncoding::Linear)
                    v = v <= .0031308F ? 12.92F * v : 1.055F * std::pow(v, 1.F / 2.4F) - .055F;
                p[c] = std::round(std::clamp(v, 0.F, 1.F) * 65535.F) / 65535.F;
            }
        }
    });
    const auto transferred = Clock::now();
    report.transferMilliseconds = std::chrono::duration<double, std::milli>(transferred - start).count();
    if (!sky.enabled)
        image.colorEncoding = ColorEncoding::SRGB;
    if (mode == ReviewMode::Unstretched) {
        out.ok = true;
        out.image = std::move(image);
        return out;
    }
    report.stretched = true;
    static_cast<StretchResult&>(out) = sky.enabled
        ? preview::renderTone(std::move(image), stellar.starMask, field, preserveColor, structure, transfer)
        : Stretch().applyAuto(std::move(image), {.targetBackground = .18F});
    if (out.ok && protectStars) preview::protectStellarColor(out.image, stellar);
    report.stretchMilliseconds = std::chrono::duration<double, std::milli>(Clock::now() - transferred).count();
    return out;
}
} // namespace

ReviewResult ReviewRenderer::render(ImageBuffer image, ReviewMode mode, ReviewCoverage coverage,
                                    StructureTransfer transfer) const {
    // Use exactly the same sky, stellar references and transfer as a full
    // preview. The trim changes only the display copy sent to the encoder.
    auto out = renderFull(std::move(image), mode, transfer);
    if (coverage == ReviewCoverage::Keep) return out;
    if (!out.ok && out.errorCode != "ImageCoverageEmpty") return out;
    const auto region = out.ok ? detail::coverageRectangle(out.image, fullCoverage) : image::Region{};
    if (region.width < 16 || region.height < 16) {
        out.ok = false;
        out.errorCode = "CoverageInsufficient";
        out.message = "Full coverage trim requires a fully covered rectangle of at least 16 by 16 pixels";
        return out;
    }
    out.coverageCrop = region;
    out.image = detail::crop(std::move(out.image), region);
    // Set accepted near-unit samples to exactly opaque after rendering.
    if (out.image.channels == 4)
        for (size_t i = 3; i < out.image.pixels.size(); i += 4)
            out.image.pixels[i] = 1.F;
    return out;
}
} // namespace photonstack
