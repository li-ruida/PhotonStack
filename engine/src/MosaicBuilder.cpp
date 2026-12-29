#include "photonstack/MosaicBuilder.hpp"

#include <algorithm>
#include <atomic>
#include <array>
#include <cmath>
#include <deque>
#include <memory>
#include <limits>
#include <new>
#include <optional>
#include <numeric>
#include <span>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageResizer.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/Registration.hpp"
#include "photonstack/StarDetector.hpp"
#include "photonstack/WorkingMemory.hpp"

#include "StraightAlphaSampling.hpp"
#include "Registration/TransformFit.hpp"
#include "MosaicSampling.hpp"

namespace photonstack {
namespace {

MosaicResult mosaicError(std::string code, std::string message) {
    MosaicResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

bool representableFloat(double value) {
    constexpr double maximum = static_cast<double>(std::numeric_limits<float>::max());
    return std::isfinite(value) && value >= -maximum && value <= maximum;
}

bool validMosaicOptions(const MosaicOptions& options) {
    const auto validProjection = [&] {
        switch (options.projection) {
        case MosaicProjection::Planar:
        case MosaicProjection::Cylindrical:
        case MosaicProjection::CylindricalPrecise:
            return true;
        }
        return false;
    }();
    const auto validLayout = [&] {
        switch (options.layout) {
        case MosaicLayout::Horizontal:
        case MosaicLayout::Grid:
            return true;
        }
        return false;
    }();
    const auto validAlignment = [&] {
        switch (options.alignment) {
        case MosaicAlignment::Wcs:
        case MosaicAlignment::Manual:
        case MosaicAlignment::Auto:
            return true;
        }
        return false;
    }();
    const auto validBlendMode = [&] {
        switch (options.blendMode) {
        case MosaicBlendMode::Average:
        case MosaicBlendMode::Feather:
        case MosaicBlendMode::Multiband:
            return true;
        }
        return false;
    }();
    const auto validFitsDecodeMode = options.fitsDecodeMode == FitsDecodeMode::DisplayNormalized ||
                                     options.fitsDecodeMode == FitsDecodeMode::Scientific;
    if (!validProjection || !validLayout || !validAlignment || !validBlendMode || !validFitsDecodeMode) {
        return false;
    }
    if (options.alignment != MosaicAlignment::Auto) {
        return true;
    }
    return std::isfinite(options.registration.matchTolerance) && options.registration.matchTolerance > 0.0F &&
           options.registration.minimumMatches > 0 &&
           std::isfinite(options.registration.starDetection.sigmaThreshold) &&
           options.registration.starDetection.sigmaThreshold > 0.0F &&
           std::isfinite(options.registration.starDetection.minPeak) &&
           options.registration.starDetection.maxStars > 0;
}

bool validImage(const ImageBuffer& image) {
    return !image.empty() && image.channels > 0 && image.pixels.size() == image.sampleCount() &&
           std::all_of(image.pixels.begin(), image.pixels.end(), [](float value) {
               return std::isfinite(value);
           });
}

class MosaicProgressReporter {
  public:
    MosaicProgressReporter(const MosaicOptions& options, std::size_t panelCount)
        : options_(options), panelCount_(panelCount) {}

    void report(MosaicProgressStage stage, double progress, std::size_t panel = 0,
                std::uint32_t row = 0, std::uint32_t rowCount = 0,
                std::size_t level = 0, std::size_t levelCount = 0) {
        if (!options_.progress) {
            return;
        }
        lastProgress_ = std::max(lastProgress_, std::clamp(progress, 0.0, 1.0));
        options_.progress({
            .stage = stage,
            .progress = lastProgress_,
            .panel = panel,
            .panelCount = panelCount_,
            .row = row,
            .rowCount = rowCount,
            .level = level,
            .levelCount = levelCount,
        });
    }

    void reportRow(MosaicProgressStage stage, std::uint32_t row, std::uint32_t rowCount,
                   double start, double end, std::size_t panel = 0,
                   std::size_t level = 0, std::size_t levelCount = 0) {
        if (rowCount == 0) {
            report(stage, end, panel, 0, 0, level, levelCount);
            return;
        }
        const auto interval = std::max<std::uint32_t>(1, rowCount / 100);
        if (row != rowCount && row % interval != 0) {
            return;
        }
        const double fraction = static_cast<double>(row) / rowCount;
        report(stage, start + (end - start) * fraction, panel, row, rowCount, level, levelCount);
    }

  private:
    const MosaicOptions& options_;
    std::size_t panelCount_ = 0;
    double lastProgress_ = 0.0;
};

// Workers own distinct output rows. Panels and pyramid levels are still accumulated
// in order, and only the calling thread reports progress or propagates an error.
template <class Row, class Progress>
bool blendRows(int first, std::uint32_t count, std::size_t width, Row row, Progress progress) {
    const auto grain = std::max<std::size_t>(1, 16384 / std::max<std::size_t>(1, width));
    constexpr std::size_t batchRows = 256;
    for (std::size_t offset = 0; offset < count; offset += batchRows) {
        const auto batch = std::min(batchRows, count - offset);
        std::atomic<bool> invalid{false};
        detail::parallelRanges(batch, grain, [&](std::size_t begin, std::size_t end) noexcept {
            for (auto y = begin; y < end; ++y) {
                if (!row(first + static_cast<int>(offset + y))) {
                    invalid.store(true, std::memory_order_relaxed);
                    break;
                }
            }
        });
        if (invalid.load(std::memory_order_relaxed)) return false;
        progress(static_cast<std::uint32_t>(offset + batch));
    }
    return true;
}

float sampleBilinear(const ImageBuffer& image, float x, float y, std::uint16_t channel) {
    return detail::sampleBilinearStraightAlpha(image, x, y, channel, false);
}

// Retain Float32 geometry for existing projects. The precision option
// evaluates the full projection in double and rounds at the sampler boundary.
template <class Coordinate>
ImageBuffer cylindricalWarp(const ImageBuffer& image, MosaicProgressReporter& progress,
                            std::size_t panel, double start, double end) {
    ImageBuffer output;
    output.width = image.width;
    output.height = image.height;
    output.channels = image.channels;
    output.format = image.format;
    output.colorEncoding = image.colorEncoding;
    output.sourceBitsPerChannel = image.sourceBitsPerChannel;
    output.pixels.assign(output.sampleCount(), 0.0F);

    const auto focalLength = std::max(Coordinate(1), Coordinate(image.width) * Coordinate(0.65));
    const Coordinate centerX = Coordinate(image.width - 1) * Coordinate(0.5);
    const Coordinate centerY = Coordinate(image.height - 1) * Coordinate(0.5);

    std::vector<float> sourceColumns(image.width);
    std::vector<Coordinate> cosines(image.width);
    for (std::uint32_t x = 0; x < image.width; ++x) {
        const Coordinate theta = (Coordinate(x) - centerX) / focalLength;
        cosines[x] = std::max(Coordinate(1.0e-6), std::cos(theta));
        sourceColumns[x] = static_cast<float>(std::fma(focalLength, std::tan(theta), centerX));
    }
    blendRows(0, image.height, image.width, [&](int y) {
        for (std::uint32_t x = 0; x < image.width; ++x) {
            const float sourceX = sourceColumns[x];
            const float sourceY = static_cast<float>((Coordinate(y) - centerY) / cosines[x] + centerY);
            const auto outputOffset = (static_cast<std::size_t>(y) * image.width + x) * image.channels;
            // stitchHorizontal has validated every sample. Share the four
            // bilinear weights and exact coverage across the three colors.
            if (image.channels == 4) {
                detail::sampleBilinearPixel<true>(image, sourceX, sourceY, false, output.pixels.data() + outputOffset);
                continue;
            }
            for (std::uint16_t channel = 0; channel < image.channels; ++channel) {
                output.pixels[outputOffset + channel] = sampleBilinear(image, sourceX, sourceY, channel);
            }
        }
        return true;
    }, [&](std::uint32_t completed) {
        progress.reportRow(MosaicProgressStage::Projecting, completed, image.height, start, end, panel);
    });

    return output;
}

std::uint32_t clampedColumns(const MosaicOptions& options, std::size_t imageCount) {
    if (imageCount == 0) {
        return 1;
    }
    if (options.layout == MosaicLayout::Horizontal) {
        return static_cast<std::uint32_t>(imageCount);
    }
    return std::clamp<std::uint32_t>(options.columns == 0 ? 1 : options.columns, 1, static_cast<std::uint32_t>(imageCount));
}

std::uint32_t effectiveOverlap(const std::vector<ImageBuffer>& images, std::uint32_t requestedOverlap) {
    const auto minWidth = std::min_element(
        images.begin(),
        images.end(),
        [](const ImageBuffer& left, const ImageBuffer& right) { return left.width < right.width; }
    )->width;
    return minWidth > 1 ? std::min(requestedOverlap, minWidth - 1) : 0;
}

std::vector<MosaicPlacement> manualPlacements(const std::vector<ImageBuffer>& images, const MosaicOptions& options) {
    std::vector<MosaicPlacement> placements(images.size());
    const auto columns = clampedColumns(options, images.size());
    const auto overlap = effectiveOverlap(images, options.overlapPixels);
    float y = 0.0F;
    for (std::size_t rowStart = 0; rowStart < images.size(); rowStart += columns) {
        const auto rowEnd = std::min<std::size_t>(rowStart + columns, images.size());
        float x = 0.0F;
        std::uint32_t rowHeight = 0;
        for (std::size_t index = rowStart; index < rowEnd; ++index) {
            placements[index].x = x;
            placements[index].y = y;
            x += static_cast<float>(images[index].width) - static_cast<float>(overlap);
            rowHeight = std::max(rowHeight, images[index].height);
        }
        y += static_cast<float>(rowHeight) - static_cast<float>(overlap);
    }
    return placements;
}

struct MosaicPoint {
    float x = 0.0F;
    float y = 0.0F;
};

struct MosaicBounds {
    float minX = 0.0F;
    float minY = 0.0F;
    float maxX = 0.0F;
    float maxY = 0.0F;
};

MosaicPoint localResidual(const MosaicPlacement& p, float x, float y, std::size_t* hint = nullptr) {
    if (p.residuals.empty())
        return {};
    const float q = p.residualAlongY ? y : x;
    // A scanline usually stays inside the same strip segment for hundreds
    // of samples. Reuse its upper endpoint only while both bounds still hold.
    const auto& knots = p.residuals;
    const auto it = [&] {
        if (hint && *hint < knots.size() && q <= knots[*hint].position &&
            (*hint == 0 || knots[*hint - 1].position < q)) return knots.begin() + *hint;
        const auto upper = std::lower_bound(knots.begin(), knots.end(), q,
                                           [](const auto& knot, float pos) { return knot.position < pos; });
        if (hint) *hint = upper - knots.begin();
        return upper;
    }();
    const auto evaluate = [&](const MosaicResidualKnot& k) {
        const float u = std::clamp(p.residualAlongY ? x : y, k.crossMin, k.crossMax);
        return MosaicPoint{k.x + u*k.slopeX, k.y + u*k.slopeY};
    };
    if (it == p.residuals.end()) return evaluate(p.residuals.back());
    if (it == p.residuals.begin()) return evaluate(*it);
    const auto& prev = *(it - 1);
    const float t = (q - prev.position) / (it->position - prev.position);
    const auto a = evaluate(prev), b = evaluate(*it);
    return {std::lerp(a.x, b.x, t), std::lerp(a.y, b.y, t)};
}

// Match the established arm64 projection, including which product is rounded
// first. A different inverse map can change both coverage and calibrated values.
MosaicPoint transformPoint(const MosaicPlacement& placement, float x, float y) {
    if (placement.sky) {
        const auto p = placement.sky->toCanvas(x, y);
        return {static_cast<float>(p.x + placement.x), static_cast<float>(p.y + placement.y)};
    }
    const auto residual = localResidual(placement, x, y);
    return {
        .x = std::fma(placement.b, y, std::fma(placement.a, x, residual.x)) + placement.x,
        .y = std::fma(placement.d, y, std::fma(placement.c, x, residual.y)) + placement.y,
    };
}

bool inverseTransformPoint(const MosaicPlacement& placement, float x, float y, MosaicPoint& point,
                           std::size_t* hint = nullptr) {
    if (placement.sky) {
        const auto p = placement.sky->toPanel(x - placement.x, y - placement.y);
        if (!(std::abs(p.x) < 1.e8 && std::abs(p.y) < 1.e8))
            return false;
        point = {static_cast<float>(p.x), static_cast<float>(p.y)};
        return true;
    }
    const float determinant = std::fma(placement.a, placement.d, -(placement.b * placement.c));
    if (!std::isfinite(determinant) || std::fabs(determinant) <= 1.0e-8F) {
        return false;
    }
    const float translatedX = x - placement.x;
    const float translatedY = y - placement.y;
    point = {
        .x = std::fma(placement.d, translatedX, -(placement.b * translatedY)) / determinant,
        .y = std::fma(-placement.c, translatedX, placement.a * translatedY) / determinant,
    };
    if (!placement.residuals.empty()) {
        for (int i = 0; i < 2; ++i) {
            const auto offset = localResidual(placement, point.x, point.y, hint);
            const float u = translatedX - offset.x;
            const float v = translatedY - offset.y;
            point = {std::fma(placement.d, u, -(placement.b * v)) / determinant,
                     std::fma(placement.a, v, -(placement.c * u)) / determinant};
        }
    }
    return std::isfinite(point.x) && std::isfinite(point.y);
}

MosaicBounds transformedBounds(const ImageBuffer& image, const MosaicPlacement& placement) {
    const float maxLocalX = static_cast<float>(image.width - 1);
    const float maxLocalY = static_cast<float>(image.height - 1);
    const std::array<MosaicPoint, 4> corners = {
        transformPoint(placement, 0.0F, 0.0F),
        transformPoint(placement, maxLocalX, 0.0F),
        transformPoint(placement, 0.0F, maxLocalY),
        transformPoint(placement, maxLocalX, maxLocalY),
    };
    MosaicBounds bounds{
        .minX = corners.front().x,
        .minY = corners.front().y,
        .maxX = corners.front().x,
        .maxY = corners.front().y,
    };
    for (const auto& corner : corners) {
        bounds.minX = std::min(bounds.minX, corner.x);
        bounds.minY = std::min(bounds.minY, corner.y);
        bounds.maxX = std::max(bounds.maxX, corner.x);
        bounds.maxY = std::max(bounds.maxY, corner.y);
    }
    if (placement.sky) {
        auto include = [&](float x, float y) {
            auto p = transformPoint(placement, x, y);
            if (!(std::abs(p.x) < 1.e8 && std::abs(p.y) < 1.e8))
                throw std::runtime_error("Panel extends outside the reference tangent plane");
            bounds.minX = std::min(bounds.minX, p.x);
            bounds.maxX = std::max(bounds.maxX, p.x);
            bounds.minY = std::min(bounds.minY, p.y);
            bounds.maxY = std::max(bounds.maxY, p.y);
        };
        // SIP edges are curved; an extremum can lie between the four corners.
        for (unsigned x = 0; x < image.width; ++x) {
            include(x, 0);
            include(x, maxLocalY);
        }
        for (unsigned y = 0; y < image.height; ++y) {
            include(0, y);
            include(maxLocalX, y);
        }
    }
    for (const auto& knot : placement.residuals) {
        for (float edge : {0.f, placement.residualAlongY ? maxLocalX : maxLocalY}) {
            const auto p = placement.residualAlongY ? transformPoint(placement, edge, knot.position)
                                                    : transformPoint(placement, knot.position, edge);
            bounds.minX = std::min(bounds.minX, p.x);
            bounds.maxX = std::max(bounds.maxX, p.x);
            bounds.minY = std::min(bounds.minY, p.y);
            bounds.maxY = std::max(bounds.maxY, p.y);
        }
    }
    return bounds;
}

MosaicPlacement composePlacement(const MosaicPlacement& reference, const AffineTransform& relative) {
    MosaicPlacement placement;
    placement.a = reference.a * relative.a + reference.b * relative.c;
    placement.b = reference.a * relative.b + reference.b * relative.d;
    placement.c = reference.c * relative.a + reference.d * relative.c;
    placement.d = reference.c * relative.b + reference.d * relative.d;
    placement.x = reference.a * relative.dx + reference.b * relative.dy + reference.x;
    placement.y = reference.c * relative.dx + reference.d * relative.dy + reference.y;
    placement.dx = relative.dx;
    placement.dy = relative.dy;
    return placement;
}

MosaicTransformModel registrationTransformModel(const RegistrationResult& result) {
    if (!result.usedFallback) {
        return MosaicTransformModel::Affine;
    }
    constexpr float tolerance = 1.0e-4F;
    const bool translationOnly =
        std::fabs(result.affine.a - 1.0F) <= tolerance && std::fabs(result.affine.b) <= tolerance &&
        std::fabs(result.affine.c) <= tolerance && std::fabs(result.affine.d - 1.0F) <= tolerance;
    return translationOnly ? MosaicTransformModel::Translation : MosaicTransformModel::Similarity;
}

bool saneLinearTransform(const AffineTransform& transform) {
    const float determinant = transform.a * transform.d - transform.b * transform.c;
    const float scaleX = std::hypot(transform.a, transform.c);
    const float scaleY = std::hypot(transform.b, transform.d);
    const float normalizedDot = (transform.a * transform.b + transform.c * transform.d) /
                                std::max(1.0e-6F, scaleX * scaleY);
    const float rotation = std::atan2(transform.c, transform.a);
    return std::isfinite(determinant) && std::isfinite(scaleX) && std::isfinite(scaleY) &&
           determinant > 0.0F && scaleX >= 0.60F && scaleX <= 1.60F &&
           scaleY >= 0.60F && scaleY <= 1.60F && std::fabs(normalizedDot) <= 0.50F &&
           std::fabs(rotation) <= 0.70F;
}

MosaicPoint transformedCenterOffset(
    const ImageBuffer& reference,
    const ImageBuffer& moving,
    const AffineTransform& transform
) {
    const float movingCenterX = static_cast<float>(moving.width - 1) * 0.5F;
    const float movingCenterY = static_cast<float>(moving.height - 1) * 0.5F;
    const float referenceCenterX = static_cast<float>(reference.width - 1) * 0.5F;
    const float referenceCenterY = static_cast<float>(reference.height - 1) * 0.5F;
    return {
        .x = transform.a * movingCenterX + transform.b * movingCenterY + transform.dx - referenceCenterX,
        .y = transform.c * movingCenterX + transform.d * movingCenterY + transform.dy - referenceCenterY,
    };
}

bool saneHorizontalOffset(const ImageBuffer& reference, const ImageBuffer& moving, const AffineTransform& transform, bool forward) {
    if (!saneLinearTransform(transform)) {
        return false;
    }
    const auto offset = transformedCenterOffset(reference, moving, transform);
    const float expectedMinimum = static_cast<float>(std::min(reference.width, moving.width)) * 0.15F;
    const float maxVerticalDrift = static_cast<float>(std::max(reference.height, moving.height)) * 0.75F;
    return (forward ? offset.x : -offset.x) > expectedMinimum && std::fabs(offset.y) <= maxVerticalDrift;
}

bool saneVerticalOffset(const ImageBuffer& reference, const ImageBuffer& moving, const AffineTransform& transform, bool forward) {
    if (!saneLinearTransform(transform)) {
        return false;
    }
    const auto offset = transformedCenterOffset(reference, moving, transform);
    const float expectedMinimum = static_cast<float>(std::min(reference.height, moving.height)) * 0.15F;
    const float maxHorizontalDrift = static_cast<float>(std::max(reference.width, moving.width)) * 0.75F;
    return (forward ? offset.y : -offset.y) > expectedMinimum && std::fabs(offset.x) <= maxHorizontalDrift;
}

struct MosaicAlignmentImage {
    ImageBuffer image;
    float scaleX = 1.0F;
    float scaleY = 1.0F;
};

std::vector<MosaicAlignmentImage> alignmentImages(
    const std::vector<ImageBuffer>& images,
    std::uint32_t alignmentWidth,
    bool& usedCoarseAlignment
) {
    usedCoarseAlignment = false;
    std::vector<MosaicAlignmentImage> result;
    result.reserve(images.size());
    const auto widest = std::max_element(
        images.begin(), images.end(),
        [](const ImageBuffer& left, const ImageBuffer& right) { return left.width < right.width; }
    )->width;
    if (alignmentWidth == 0 || widest <= alignmentWidth) {
        return result;
    }

    usedCoarseAlignment = true;
    const double commonScale = static_cast<double>(alignmentWidth) / static_cast<double>(widest);
    const ImageResizer resizer;
    for (const auto& image : images) {
        const auto targetWidth = static_cast<std::uint32_t>(std::max(
            1.0, std::round(static_cast<double>(image.width) * commonScale)
        ));
        auto resized = resizer.resizeToWidth(image, targetWidth);
        if (!resized.ok) {
            result.clear();
            return result;
        }
        const float scaleX = static_cast<float>(resized.image.width) / static_cast<float>(image.width);
        const float scaleY = static_cast<float>(resized.image.height) / static_cast<float>(image.height);
        result.push_back({
            .image = std::move(resized.image),
            .scaleX = scaleX,
            .scaleY = scaleY,
        });
    }
    return result;
}

AffineTransform liftAlignmentTransform(
    const AffineTransform& transform,
    const MosaicAlignmentImage& reference,
    const MosaicAlignmentImage& moving
) {
    return {
        .a = transform.a * moving.scaleX / reference.scaleX,
        .b = transform.b * moving.scaleY / reference.scaleX,
        .c = transform.c * moving.scaleX / reference.scaleY,
        .d = transform.d * moving.scaleY / reference.scaleY,
        .dx = transform.dx / reference.scaleX,
        .dy = transform.dy / reference.scaleY,
    };
}

struct MosaicRegistrationStrip {
    ImageBuffer image;
    float originX = 0.0F;
    float originY = 0.0F;
};

struct PreparedMosaicStrip {
    std::size_t panel;
    bool horizontal, forward;
    float originX, originY;
    PreparedRegistrationReference reference;
};

MosaicRegistrationStrip registrationStrip(
    const ImageBuffer& image,
    const ImageBuffer& fullResolutionImage,
    std::uint32_t requestedOverlap,
    bool horizontal,
    bool reference
) {
    const auto axisSize = horizontal ? image.width : image.height;
    const auto fullAxisSize = horizontal ? fullResolutionImage.width : fullResolutionImage.height;
    const float scale = static_cast<float>(axisSize) / static_cast<float>(std::max<std::uint32_t>(1, fullAxisSize));
    const auto scaledOverlap = static_cast<std::uint32_t>(std::lround(
        static_cast<double>(requestedOverlap) * static_cast<double>(scale)));
    const auto minimumStrip = static_cast<std::uint32_t>(std::ceil(static_cast<double>(axisSize) * 0.40));
    const auto maximumStrip = std::max<std::uint32_t>(1, static_cast<std::uint32_t>(
        std::ceil(static_cast<double>(axisSize) * 0.85)));
    const auto desiredStrip = scaledOverlap > 0
        ? static_cast<std::uint32_t>(std::ceil(static_cast<double>(scaledOverlap) * 1.5 + 8.0))
        : static_cast<std::uint32_t>(std::ceil(static_cast<double>(axisSize) * 0.60));
    const auto stripSize = std::clamp<std::uint32_t>(
        std::max(minimumStrip, desiredStrip), 1, std::min(axisSize, maximumStrip));

    const auto originX = horizontal && reference ? image.width - stripSize : 0U;
    const auto originY = !horizontal && reference ? image.height - stripSize : 0U;
    const auto width = horizontal ? stripSize : image.width;
    const auto height = horizontal ? image.height : stripSize;
    ImageBuffer strip;
    strip.width = width;
    strip.height = height;
    strip.channels = image.channels;
    strip.format = image.format;
    strip.colorEncoding = image.colorEncoding;
    strip.sourceBitsPerChannel = image.sourceBitsPerChannel;
    strip.pixels.assign(strip.sampleCount(), 0.0F);
    const auto rowSamples = static_cast<std::size_t>(width) * image.channels;
    for (std::uint32_t y = 0; y < height; ++y) {
        const auto sourceOffset =
            (static_cast<std::size_t>(originY + y) * image.width + originX) * image.channels;
        const auto destinationOffset = static_cast<std::size_t>(y) * rowSamples;
        std::copy_n(image.pixels.begin() + static_cast<std::ptrdiff_t>(sourceOffset),
                    rowSamples, strip.pixels.begin() + static_cast<std::ptrdiff_t>(destinationOffset));
    }
    return {
        .image = std::move(strip),
        .originX = static_cast<float>(originX),
        .originY = static_cast<float>(originY),
    };
}

AffineTransform restoreRegistrationStripTransform(
    const AffineTransform& transform,
    const PreparedMosaicStrip& reference,
    const MosaicRegistrationStrip& moving
) {
    auto restored = transform;
    restored.dx += reference.originX - transform.a * moving.originX - transform.b * moving.originY;
    restored.dy += reference.originY - transform.c * moving.originX - transform.d * moving.originY;
    return restored;
}

// Score local contrast in the common sky, independently of the star matches.
double overlapCorrelation(const ImageBuffer& reference, const ImageBuffer& moving, const AffineTransform& t) {
    const auto channel = moving.channels >= 3 ? 1 : 0;
    const auto step = std::max(1U, std::min(moving.width, moving.height) / 180);
    double dot = 0, aa = 0, bb = 0;
    unsigned count = 0;
    for (unsigned y = 2; y + 2 < moving.height; y += step) {
        for (unsigned x = 2; x + 2 < moving.width; x += step) {
            const float rx = t.a*x + t.b*y + t.dx, ry = t.c*x + t.d*y + t.dy;
            if (rx < 3 || ry < 3 || rx + 3 >= reference.width || ry + 3 >= reference.height) continue;
            if (moving.channels == 4 && (sampleBilinear(moving,x,y,3) < 0.99F ||
                sampleBilinear(reference,rx,ry,3) < 0.99F)) continue;
            const double a = sampleBilinear(reference,rx,ry,channel)
                - sampleBilinear(reference,rx+2*t.a,ry+2*t.c,channel);
            const double b = sampleBilinear(moving,x,y,channel) - sampleBilinear(moving,x+2,y,channel);
            dot += a*b;
            aa += a*a;
            bb += b*b;
            ++count;
        }
    }
    return count >= 32 && aa > 0 && bb > 0 ? dot / std::sqrt(aa*bb) : 0;
}

struct MosaicAlignmentCandidate {
    MosaicPlacement placement;
    // Multi-neighbor consensus retains the global affine and discards the local warp.
    std::vector<std::array<float, 2>> affineStars;
    std::size_t affineMatchCount = 0;
    MosaicTransformModel transformModel = MosaicTransformModel::Manual;
    std::size_t matches = 0;
    float score = 0.0F;
    bool usedReducedModel = false;
};

float placementDisagreement(
    const MosaicPlacement& left,
    const MosaicPlacement& right,
    const ImageBuffer& image
) {
    const float maxX = static_cast<float>(image.width - 1);
    const float maxY = static_cast<float>(image.height - 1);
    const std::array<MosaicPoint, 5> samples = {{
        {0.0F, 0.0F}, {maxX, 0.0F}, {0.0F, maxY}, {maxX, maxY}, {maxX * 0.5F, maxY * 0.5F},
    }};
    float maximum = 0.0F;
    for (const auto& sample : samples) {
        const auto leftPoint = transformPoint(left, sample.x, sample.y);
        const auto rightPoint = transformPoint(right, sample.x, sample.y);
        maximum = std::max(maximum, std::hypot(leftPoint.x - rightPoint.x, leftPoint.y - rightPoint.y));
    }
    return maximum;
}

MosaicTransformModel moreExpressiveModel(MosaicTransformModel left, MosaicTransformModel right) {
    return static_cast<int>(left) >= static_cast<int>(right) ? left : right;
}

MosaicPlacement fuseAlignmentCandidates(
    const std::vector<MosaicAlignmentCandidate>& candidates,
    const ImageBuffer& image,
    float matchTolerance,
    std::size_t& acceptedMatches
) {
    const auto best = std::max_element(
        candidates.begin(), candidates.end(),
        [](const MosaicAlignmentCandidate& left, const MosaicAlignmentCandidate& right) {
            return left.score < right.score;
        });
    const float diagonal = std::hypot(static_cast<float>(image.width), static_cast<float>(image.height));
    const float consistencyTolerance = std::max(matchTolerance * 3.0F, diagonal * 0.015F);

    std::vector<const MosaicAlignmentCandidate*> consensus;
    consensus.reserve(candidates.size());
    for (const auto& candidate : candidates) {
        if (&candidate == &*best ||
            placementDisagreement(candidate.placement, best->placement, image) <= consistencyTolerance) {
            consensus.push_back(&candidate);
        }
    }

    MosaicPlacement placement = best->placement;
    float totalWeight = 0.0F;
    float a = 0.0F;
    float b = 0.0F;
    float c = 0.0F;
    float d = 0.0F;
    float x = 0.0F;
    float y = 0.0F;
    acceptedMatches = 0;
    placement.transformModel = MosaicTransformModel::Manual;
    placement.usedReducedModel = false;
    for (const auto* candidate : consensus) {
        const float weight = std::max(1.0F, candidate->score);
        totalWeight += weight;
        a += candidate->placement.a * weight;
        b += candidate->placement.b * weight;
        c += candidate->placement.c * weight;
        d += candidate->placement.d * weight;
        x += candidate->placement.x * weight;
        y += candidate->placement.y * weight;
        acceptedMatches += consensus.size() > 1 ? candidate->affineMatchCount : candidate->matches;
        placement.transformModel = moreExpressiveModel(placement.transformModel, candidate->transformModel);
        placement.usedReducedModel = placement.usedReducedModel || candidate->usedReducedModel;
    }
    if (totalWeight > 0.0F) {
        placement.a = a / totalWeight;
        placement.b = b / totalWeight;
        placement.c = c / totalWeight;
        placement.d = d / totalWeight;
        placement.x = x / totalWeight;
        placement.y = y / totalWeight;
    }
    if (consensus.size() > 1) {
        placement.residuals.clear();
        placement.alignmentStars.clear();
        for (const auto* candidate : consensus) {
            const auto& stars = candidate->affineStars;
            placement.alignmentStars.insert(placement.alignmentStars.end(), stars.begin(), stars.end());
        }
    }
    placement.matches = acceptedMatches;
    placement.referenceCount = consensus.size();
    placement.autoAligned = true;
    placement.usedFallback = false;
    return placement;
}

// Fit drift along the strip plus a transverse shear that may change along
// its length. Clamp outside the measured strip, allowing a small margin for partially
// covered edges where star centroids cannot be measured reliably.
struct StripSample { double t, u, dx, dy; };

std::vector<MosaicResidualKnot> fitStrip(const std::vector<StripSample>& data) {
    if (data.size() < 60) return {};
    auto [t0,t1] = std::minmax_element(data.begin(), data.end(), [](auto a, auto b){ return a.t < b.t; });
    auto [u0,u1] = std::minmax_element(data.begin(), data.end(), [](auto a, auto b){ return a.u < b.u; });
    const double dt = t1->t-t0->t, du = u1->u-u0->u;
    if (dt < 160 || du < 48) return {};
    const auto basis = [&](double t, double u) {
        const double v = 2*(t-t0->t)/dt-1, w = 2*(u-u0->u)/du-1;
        return std::array<double,5>{1,v,v*v,w,v*w};
    };
    std::vector<double> x(5), y(5);
    const auto predict = [](const auto& b, const auto& coefficients) {
        return std::inner_product(b.begin(), b.end(), coefficients.begin(), 0.);
    };
    for (int pass=0; pass<4; ++pass) {
        std::vector<std::vector<double>> a(5,std::vector<double>(6)), b=a;
        for (const auto& s : data) {
            const auto f = basis(s.t,s.u);
            const double r = std::hypot(s.dx-predict(f,x),s.dy-predict(f,y));
            const double weight = pass == 0 ? 1 : 1/(1+64*r*r);
            for (unsigned i=0; i<5; ++i) {
                for (unsigned j=0; j<5; ++j) a[i][j] += weight*f[i]*f[j];
                a[i][5] += weight*f[i]*s.dx;
                b[i][5] += weight*f[i]*s.dy;
            }
        }
        for (unsigned i=0; i<5; ++i) std::copy_n(a[i].begin(),5,b[i].begin());
        if (!registration::solveLinearSystem(a,x) || !registration::solveLinearSystem(b,y)) return {};
    }
    const double margin = std::min(48., .2*du);
    std::vector<MosaicResidualKnot> knots;
    for (int i=0; i<=16; ++i) {
        const double t = t0->t+dt*i/16;
        const auto l = basis(t,u0->u), h = basis(t,u1->u);
        const double lx=predict(l,x), ly=predict(l,y), hx=predict(h,x), hy=predict(h,y);
        const double sx=(hx-lx)/du, sy=(hy-ly)/du;
        if (!(std::max(std::hypot(lx,ly),std::hypot(hx,hy)) < 3 && std::hypot(sx,sy)<.015)) return {};
        knots.push_back({float(t),float(lx-sx*u0->u),float(ly-sy*u0->u),float(sx),float(sy),float(u0->u-margin),float(u1->u+margin)});
    }
    return knots;
}

// Estimate smooth residual drift along the overlap. Use robust bin medians and
// require improvement on independent stars before changing any sampling position.
std::size_t refineCommonSky(const std::vector<std::array<float, 4>>& pairs,
                            const MosaicPlacement& parent, MosaicPlacement& placement, bool horizontal) {
    if (pairs.size() < 64)
        return 0;
    std::vector<MosaicResidualKnot> train;
    std::vector<StripSample> fit, validation;
    for (std::size_t i = 0; i < pairs.size(); ++i) {
        const auto [rx, ry, mx, my] = pairs[i];
        const auto target = transformPoint(parent, rx, ry);
        const auto predicted = transformPoint(placement, mx, my);
        const float t = horizontal ? my : mx, u = horizontal ? mx : my;
        const float dx = target.x - predicted.x, dy = target.y - predicted.y;
        (i % 4 ? fit : validation).push_back({t,u,dx,dy});
        if (i % 4) train.push_back({t,dx,dy});
    }
    std::sort(train.begin(), train.end(), [](auto a, auto b) { return a.position < b.position; });
    auto median = [](std::vector<float>& values) {
        auto mid = values.begin() + values.size() / 2;
        std::nth_element(values.begin(), mid, values.end());
        return *mid;
    };
    placement.residualAlongY = horizontal;
    const auto bins = std::min<std::size_t>(16, train.size() / 12);
    for (std::size_t i = 0; i < bins; ++i) {
        std::vector<float> pos, x, y;
        for (auto j = i * train.size() / bins; j < (i + 1) * train.size() / bins; ++j) {
            pos.push_back(train[j].position);
            x.push_back(train[j].x);
            y.push_back(train[j].y);
        }
        MosaicResidualKnot knot{median(pos), median(x), median(y)};
        if (!placement.residuals.empty() && knot.position <= placement.residuals.back().position + 4)
            continue;
        placement.residuals.push_back(knot);
    }
    auto score = [&] {
        std::vector<double> distances;
        for (const auto& v : validation) {
            auto d = localResidual(placement, horizontal ? v.u : v.t, horizontal ? v.t : v.u);
            distances.push_back(std::hypot(v.dx-d.x, v.dy-d.y));
        }
        std::sort(distances.begin(), distances.end());
        return std::pair{distances[distances.size()/2], distances[distances.size()*9/10]};
    };
    auto simple = std::move(placement.residuals);
    placement.residuals.clear();
    auto best = score();
    auto consider = [&](std::vector<MosaicResidualKnot> proposed) {
        if (proposed.size() < 3) return;
        placement.residuals.swap(proposed);
        auto trial = score();
        if (trial.first + .003 < .85*best.first && trial.second <= best.second + .005)
            best = trial;
        else
            placement.residuals.swap(proposed);
    };
    consider(std::move(simple));
    consider(fitStrip(fit));
    if (placement.residuals.empty()) return 0;
    placement.alignmentStars.clear();
    // Index 0 of each four-star group was reserved for validation.
    for (std::size_t i = 0; i < pairs.size(); ++i) {
        if (i % 4 != 0) placement.alignmentStars.push_back({pairs[i][2], pairs[i][3]});
    }
    return pairs.size();
}

std::vector<MosaicPlacement> automaticPlacements(
    const std::vector<ImageBuffer>& images,
    const MosaicOptions& options,
    std::size_t& matchedPairs,
    std::vector<std::size_t>& connected,
    MosaicProgressReporter& progress
) {
    auto placements = manualPlacements(images, options);
    for (std::size_t index = 1; index < placements.size(); ++index) {
        placements[index].usedFallback = true;
    }
    matchedPairs = 0;
    const auto columns = clampedColumns(options, images.size());
    const Registration registration;
    auto registrationOptions = options.registration;
    registrationOptions.collectAlignmentStars = true;
    bool usedCoarseAlignment = false;
    const auto registrationImages = alignmentImages(images, options.alignmentWidth, usedCoarseAlignment);
    if (usedCoarseAlignment && registrationImages.size() != images.size()) {
        return placements;
    }

    progress.report(MosaicProgressStage::Aligning, 0.24, images.empty() ? 0 : 1);

    struct Neighbor {
        std::size_t index;
        bool horizontal;
    };
    std::set<std::pair<std::size_t, std::size_t>> tried;
    std::deque<std::shared_ptr<const PreparedMosaicStrip>> referenceStrips;
    const auto stripBudget = std::min<std::uint64_t>(24U << 20, detail::optionalMemoryBudget() / 64);
    const auto prepareStrip = [&](std::size_t panel, bool horizontal, bool forward)
        -> std::shared_ptr<const PreparedMosaicStrip> {
        for (const auto& strip : referenceStrips) {
            if (strip->panel == panel && strip->horizontal == horizontal && strip->forward == forward)
                return strip;
        }
        const auto& image = usedCoarseAlignment ? registrationImages[panel].image : images[panel];
        auto strip = registrationStrip(image, images[panel], options.overlapPixels, horizontal, forward);
        const auto bytes = strip.image.pixels.size() * sizeof(float) +
            std::min(registrationOptions.starDetection.maxStars, strip.image.pixelCount()) * sizeof(Star);
        auto prepared = std::make_shared<PreparedMosaicStrip>(PreparedMosaicStrip{panel, horizontal, forward,
            strip.originX, strip.originY, registration.prepareReference(std::move(strip.image), registrationOptions)});
        if (images.size() > 2 && bytes <= stripBudget) {
            if (referenceStrips.size() == 4) referenceStrips.pop_front();
            referenceStrips.push_back(prepared);
        }
        return prepared;
    };
    connected = {0};
    auto attach = [&](std::size_t index, const std::vector<Neighbor>& neighbors, bool layoutNeighbor) {
        std::vector<MosaicAlignmentCandidate> candidates;
        candidates.reserve(neighbors.size());
        for (const auto& neighbor : neighbors) {
            if (placements[neighbor.index].usedFallback || !tried.emplace(neighbor.index, index).second) continue;
            const auto& registrationMovingImage = usedCoarseAlignment
                ? registrationImages[index].image
                : images[index];
            std::optional<MosaicAlignmentCandidate> best;
            AffineTransform bestRelative;
            double bestCorrelation = -1;
            for (unsigned attempt = 0; attempt < 4; ++attempt) {
                const bool horizontal = attempt < 2 ? neighbor.horizontal : !neighbor.horizontal;
                const bool forward = attempt % 2 == 0;
                const auto registrationReference = prepareStrip(neighbor.index, horizontal, forward);
                const auto registrationMoving = registrationStrip(
                    registrationMovingImage,
                    images[index],
                    options.overlapPixels,
                    horizontal,
                    !forward);
                const auto registrationResult = registration.estimateAffine(
                    registrationReference->reference, registrationMoving.image);
                if (!registrationResult.ok) {
                    continue;
                }
                const auto registrationTransform = restoreRegistrationStripTransform(
                    registrationResult.affine, *registrationReference, registrationMoving);
                const auto fullTransform = usedCoarseAlignment
                    ? liftAlignmentTransform(
                          registrationTransform,
                          registrationImages[neighbor.index],
                          registrationImages[index])
                    : registrationTransform;
                const bool sane = horizontal
                    ? saneHorizontalOffset(images[neighbor.index], images[index], fullTransform, forward)
                    : saneVerticalOffset(images[neighbor.index], images[index], fullTransform, forward);
                if (!sane) {
                    continue;
                }

                const float modelWeight = registrationResult.usedFallback ? 0.85F : 1.0F;
                const float score = static_cast<float>(registrationResult.matches) *
                                    std::max(0.05F, registrationResult.inlierRatio) * modelWeight;
                const auto& referenceImage = registrationReference->reference.image();
                const double correlation = overlapCorrelation(referenceImage, registrationMoving.image,
                                                              registrationResult.affine);
                // Tiny synthetic or thumbnail panels have too few interior samples for a contrast test.
                const bool small = std::min({registrationMoving.image.width, registrationMoving.image.height,
                                             referenceImage.width, referenceImage.height}) < 32;
                // Cylindrical resampling changes the local shape of stars. Prefer the
                // configured direction when its star geometry is verified.
                const bool preferredCylinder = layoutNeighbor && attempt == 0 && options.projection != MosaicProjection::Planar;
                if (!preferredCylinder && ((!small && correlation < 0.25) || correlation <= bestCorrelation)) continue;
                bestCorrelation = correlation;
                bestRelative = fullTransform;
                best = MosaicAlignmentCandidate{
                    .placement = composePlacement(placements[neighbor.index], fullTransform),
                    .transformModel = registrationTransformModel(registrationResult),
                    .matches = registrationResult.matches,
                    .score = score,
                    .usedReducedModel = registrationResult.usedFallback,
                };
                for (const auto& star : registrationResult.alignedMovingStars) {
                    const float sx = usedCoarseAlignment ? registrationImages[index].scaleX : 1.0F;
                    const float sy = usedCoarseAlignment ? registrationImages[index].scaleY : 1.0F;
                    best->placement.alignmentStars.push_back({(star[0] + registrationMoving.originX) / sx,
                                                             (star[1] + registrationMoving.originY) / sy});
                }
                if (preferredCylinder || small || correlation >= 0.85) break;
            }
            if (best) {
                best->affineMatchCount = best->matches;
                best->affineStars = best->placement.alignmentStars;
                if (options.projection == MosaicProjection::Planar && images[index].pixelCount() >= 65536) {
                    const auto& parent = placements[neighbor.index];
                    const bool horizontal = std::abs(bestRelative.dx) / images[index].width >=
                                            std::abs(bestRelative.dy) / images[index].height;
                    const auto pairs = Registration::overlapCentroids(images[neighbor.index], images[index], bestRelative);
                    const auto count = refineCommonSky(pairs, parent, best->placement, horizontal);
                    if (count) {
                        best->matches = count;
                    } else {
                        auto refined = Registration::refineOverlapAffine(images[neighbor.index], images[index],
                            bestRelative, pairs, registrationOptions.minimumMatches);
                        if (refined.ok) {
                            best->placement = composePlacement(parent, refined.affine);
                            best->transformModel = MosaicTransformModel::Affine;
                            best->usedReducedModel = false;
                            best->matches = best->affineMatchCount = refined.matches;
                            best->placement.alignmentStars = best->affineStars = std::move(refined.alignedMovingStars);
                        }
                    }
                }
                candidates.push_back(std::move(*best));
            }
        }
        if (candidates.empty()) return;

        std::size_t acceptedMatches = 0;
        auto placement = fuseAlignmentCandidates(
            candidates, images[index], options.registration.matchTolerance, acceptedMatches);
        placement.usedCoarseAlignment = usedCoarseAlignment;
        placements[index] = placement;
        matchedPairs += acceptedMatches;
        connected.push_back(index);
        const double fraction = static_cast<double>(connected.size() - 1) / (images.size() - 1);
        progress.report(MosaicProgressStage::Aligning, 0.24 + 0.20 * fraction, index + 1);
    };

    // Prefer the requested grid: its two adjacent observations can be fused.
    for (std::size_t index = 1; index < images.size(); ++index) {
        std::vector<Neighbor> neighbors;
        if (index % columns != 0) neighbors.push_back({index - 1, true});
        if (index >= columns) neighbors.push_back({index - columns, false});
        attach(index, neighbors, true);
    }
    // A folder's name or selection order need not correspond to a sky coordinate.
    // Grow from verified panels; new connections can bridge an earlier missing edge.
    for (std::size_t cursor = 0; connected.size() < images.size() && cursor < connected.size(); ++cursor) {
        const auto reference = connected[cursor];
        for (std::size_t moving = 1; moving < images.size(); ++moving) {
            if (placements[moving].usedFallback) attach(moving, {{reference, true}}, false);
        }
    }

    progress.report(MosaicProgressStage::Aligning, 0.44, images.size());

    return placements;
}

bool hasAlpha(const ImageBuffer& image) {
    return image.channels >= 4;
}

float sampleCoverage(const ImageBuffer& image, float x, float y) {
    const int x0 = static_cast<int>(std::floor(x));
    const int y0 = static_cast<int>(std::floor(y));
    const float fractionX = x - static_cast<float>(x0);
    const float fractionY = y - static_cast<float>(y0);
    float coverage = 0.0F;
    for (int yIndex = 0; yIndex < 2; ++yIndex) {
        const int sourceY = y0 + yIndex;
        if (sourceY < 0 || sourceY >= static_cast<int>(image.height)) {
            continue;
        }
        const float yWeight = yIndex == 0 ? 1.0F - fractionY : fractionY;
        for (int xIndex = 0; xIndex < 2; ++xIndex) {
            const int sourceX = x0 + xIndex;
            if (sourceX < 0 || sourceX >= static_cast<int>(image.width)) {
                continue;
            }
            const float xWeight = xIndex == 0 ? 1.0F - fractionX : fractionX;
            const float weight = xWeight * yWeight;
            if (hasAlpha(image)) {
                const auto offset =
                    (static_cast<std::size_t>(sourceY) * image.width + static_cast<std::uint32_t>(sourceX)) *
                    image.channels;
                const float alpha = image.pixels[offset + 3];
                if (std::isfinite(alpha)) {
                    // At a pyramid edge even one coverage ULP changes the
                    // weights used to reconstruct the finer color levels.
                    coverage = std::fma(std::clamp(alpha, 0.0F, 1.0F), weight, coverage);
                }
            } else {
                coverage += weight;
            }
        }
    }
    return std::clamp(coverage, 0.0F, 1.0F);
}

float sampleStraightColor(const ImageBuffer& image, float x, float y, std::uint16_t channel) {
    if (channel >= image.channels || (hasAlpha(image) && channel == 3)) {
        return 0.0F;
    }
    const int x0 = static_cast<int>(std::floor(x));
    const int y0 = static_cast<int>(std::floor(y));
    const float fractionX = x - static_cast<float>(x0);
    const float fractionY = y - static_cast<float>(y0);
    double weightedColor = 0.0;
    double colorWeight = 0.0;
    for (int yIndex = 0; yIndex < 2; ++yIndex) {
        const int sourceY = y0 + yIndex;
        if (sourceY < 0 || sourceY >= static_cast<int>(image.height)) {
            continue;
        }
        const float yWeight = yIndex == 0 ? 1.0F - fractionY : fractionY;
        for (int xIndex = 0; xIndex < 2; ++xIndex) {
            const int sourceX = x0 + xIndex;
            if (sourceX < 0 || sourceX >= static_cast<int>(image.width)) {
                continue;
            }
            const float xWeight = xIndex == 0 ? 1.0F - fractionX : fractionX;
            const auto offset =
                (static_cast<std::size_t>(sourceY) * image.width + static_cast<std::uint32_t>(sourceX)) *
                image.channels;
            const float sourceAlpha = hasAlpha(image) ? image.pixels[offset + 3] : 1.0F;
            const float color = image.pixels[offset + channel];
            if (!std::isfinite(sourceAlpha) || !std::isfinite(color)) {
                continue;
            }
            const float alpha = std::clamp(sourceAlpha, 0.0F, 1.0F);
            const float weight = xWeight * yWeight * alpha;
            weightedColor += static_cast<double>(color) * weight;
            colorWeight += weight;
        }
    }
    return colorWeight > 1.0e-8 ? static_cast<float>(weightedColor / colorWeight) : 0.0F;
}

using ExposureCorrection = MosaicExposureCorrection;

struct ChannelSamples {
    std::array<std::vector<double>, 3> reference;
    std::array<std::vector<double>, 3> moving;
    std::size_t samples = 0;
};

double correctedSample(const ImageBuffer& image, float x, float y, std::uint16_t channel,
    const ExposureCorrection& correction, bool clampColor) {
    const double sample = sampleStraightColor(image, x, y, channel);
    if (channel >= correction.offsets.size()) {
        return sample;
    }
    const double corrected = sample * correction.gains[channel] + correction.offsets[channel];
    return clampColor ? std::clamp(corrected, 0.0, 1.0) : corrected;
}

ChannelSamples overlapSamples(
    const std::vector<ImageBuffer>& images,
    const std::vector<MosaicPlacement>& placements,
    const std::vector<ExposureCorrection>& corrections,
    std::size_t movingIndex,
    std::span<const std::size_t> references,
    bool clampColor
) {
    ChannelSamples samples;
    const auto& moving = images[movingIndex];
    const auto movingBounds = transformedBounds(moving, placements[movingIndex]);

    for (const auto referenceIndex : references) {
        const auto& reference = images[referenceIndex];
        const auto referenceBounds = transformedBounds(reference, placements[referenceIndex]);
        const int left = static_cast<int>(std::ceil(std::max(referenceBounds.minX, movingBounds.minX)));
        const int top = static_cast<int>(std::ceil(std::max(referenceBounds.minY, movingBounds.minY)));
        const int right = static_cast<int>(std::floor(std::min(referenceBounds.maxX, movingBounds.maxX)));
        const int bottom = static_cast<int>(std::floor(std::min(referenceBounds.maxY, movingBounds.maxY)));
        if (right < left || bottom < top) {
            continue;
        }

        const int stepX = std::max(1, (right - left + 1) / 48);
        const int stepY = std::max(1, (bottom - top + 1) / 48);
        for (int y = top; y <= bottom; y += stepY) {
            for (int x = left; x <= right; x += stepX) {
                MosaicPoint referenceLocal;
                MosaicPoint movingLocal;
                if (!inverseTransformPoint(
                        placements[referenceIndex], static_cast<float>(x), static_cast<float>(y), referenceLocal) ||
                    !inverseTransformPoint(
                        placements[movingIndex], static_cast<float>(x), static_cast<float>(y), movingLocal) ||
                    sampleCoverage(reference, referenceLocal.x, referenceLocal.y) <= 0.5F ||
                    sampleCoverage(moving, movingLocal.x, movingLocal.y) <= 0.5F) {
                    continue;
                }
                const auto channelCount = std::min<std::uint16_t>(moving.channels, 3);
                for (std::uint16_t channel = 0; channel < channelCount; ++channel) {
                    const double referenceValue = correctedSample(
                        reference, referenceLocal.x, referenceLocal.y, channel, corrections[referenceIndex],
                        clampColor);
                    const double movingValue = sampleStraightColor(
                        moving, movingLocal.x, movingLocal.y, channel);
                    samples.reference[channel].push_back(referenceValue);
                    samples.moving[channel].push_back(movingValue);
                }
                ++samples.samples;
            }
        }
    }

    return samples;
}

double median(std::vector<double>& values) {
    const auto middle = values.begin() + static_cast<std::ptrdiff_t>(values.size() / 2);
    std::nth_element(values.begin(), middle, values.end());
    return *middle;
}

// An isolated bright pixel has high leverage in the overlap regression.
// Use integrated stellar flux instead when a consistent population exists.
std::optional<double> apertureFlux(const ImageBuffer& image, MosaicPoint point, unsigned channel) {
    if (point.x < 8 || point.y < 8 || point.x + 8 >= image.width || point.y + 8 >= image.height)
        return {};
    const int cx = std::lround(point.x), cy = std::lround(point.y);
    std::vector<double> rim;
    rim.reserve(128);
    unsigned count = 0;
    double sum = 0, peak = -std::numeric_limits<double>::infinity();
    for (int y=-7; y<=7; ++y) {
        for (int x=-7; x<=7; ++x) {
            const auto* p = image.pixels.data() + (std::size_t(cy+y)*image.width + cx+x)*image.channels;
            if (hasAlpha(image) && p[3] < .99F) return {};
            const int r2 = x*x + y*y;
            if (r2 < 25) {
                sum += p[channel];
                ++count;
                peak = std::max(peak, double(p[channel]));
            } else if (r2 > 36) rim.push_back(p[channel]);
        }
    }
    const double sky = median(rim);
    for (auto& value : rim) value = std::abs(value-sky);
    const double noise = median(rim)*1.4826;
    const double signal = sum - count*sky;
    if (peak-sky <= 10*noise || signal <= 60*noise) return {};
    return signal;
}

std::optional<double> stellarGain(const std::vector<ImageBuffer>& images,
    const std::vector<MosaicPlacement>& placements, const std::vector<ExposureCorrection>& corrections,
    std::size_t moving, std::span<const std::size_t> references, unsigned channel) {
    const auto& p = placements[moving];
    if (!p.autoAligned || p.sky || p.alignmentStars.size() < 20) return {};
    std::vector<double> ratios;
    for (const auto& star : p.alignmentStars) {
        const auto flux = apertureFlux(images[moving], {star[0],star[1]}, channel);
        if (!flux) continue;
        const auto canvas = transformPoint(p, star[0], star[1]);
        for (auto i : references) {
            MosaicPoint local;
            if (!inverseTransformPoint(placements[i],canvas.x,canvas.y,local)) continue;
            if (auto ref = apertureFlux(images[i],local,channel)) {
                ratios.push_back(*ref * corrections[i].gains[channel] / *flux);
                break;
            }
        }
    }
    if (ratios.size() < 20) return {};
    const double gain = median(ratios);
    for (auto& r : ratios) r = std::abs(r-gain);
    if (gain < .5 || gain > 2 || median(ratios) > .1*gain) return {};
    return gain;
}

std::vector<ExposureCorrection> exposureCorrections(
    const std::vector<ImageBuffer>& images,
    const std::vector<MosaicPlacement>& placements,
    std::span<const std::size_t> order,
    bool& applied,
    bool& stellarMatched,
    MosaicProgressReporter& progress,
    bool clampColor
) {
    std::vector<ExposureCorrection> corrections(images.size());
    applied = false;
    progress.report(MosaicProgressStage::ExposureMatching, 0.44, images.empty() ? 0 : 1);
    for (std::size_t position = 1; position < order.size(); ++position) {
        const auto imageIndex = order[position];
        auto samples = overlapSamples(images, placements, corrections, imageIndex, order.first(position), clampColor);
        if (samples.samples < 16) {
            const double fraction = images.size() <= 1
                ? 1.0
                : static_cast<double>(position) / static_cast<double>(images.size() - 1);
            progress.report(MosaicProgressStage::ExposureMatching, 0.44 + 0.06 * fraction, imageIndex + 1);
            continue;
        }

        const auto channelCount = std::min<std::uint16_t>(images[imageIndex].channels, 3);
        unsigned stellarChannels = 0;
        for (std::uint16_t channel = 0; channel < channelCount; ++channel) {
            if (samples.reference[channel].empty()) {
                continue;
            }
            double referenceMean = 0.0;
            double movingMean = 0.0;
            double minimumSample = std::numeric_limits<double>::max();
            double maximumSample = std::numeric_limits<double>::lowest();
            for (std::size_t sample = 0; sample < samples.reference[channel].size(); ++sample) {
                const double referenceValue = samples.reference[channel][sample];
                const double movingValue = samples.moving[channel][sample];
                referenceMean += referenceValue;
                movingMean += movingValue;
                minimumSample = std::min({minimumSample, referenceValue, movingValue});
                maximumSample = std::max({maximumSample, referenceValue, movingValue});
            }
            referenceMean /= static_cast<double>(samples.reference[channel].size());
            movingMean /= static_cast<double>(samples.moving[channel].size());

            double covariance = 0.0;
            double movingVariance = 0.0;
            double movingEnergy = 0.0;
            for (std::size_t sample = 0; sample < samples.reference[channel].size(); ++sample) {
                const double referenceDelta = samples.reference[channel][sample] - referenceMean;
                const double movingDelta = samples.moving[channel][sample] - movingMean;
                covariance += referenceDelta * movingDelta;
                movingVariance += movingDelta * movingDelta;
                movingEnergy += samples.moving[channel][sample] * samples.moving[channel][sample];
            }
            const double varianceFloor = std::numeric_limits<double>::epsilon() *
                std::max(movingEnergy, std::numeric_limits<double>::min());
            const double fittedGain = movingVariance > varianceFloor
                ? covariance / movingVariance
                : 1.0;
            float gain = std::isfinite(fittedGain)
                ? static_cast<float>(std::clamp(fittedGain, 0.5, 2.0))
                : 1.0F;
            if (!clampColor && images[imageIndex].colorEncoding == ColorEncoding::Linear) {
                if (auto measured = stellarGain(images, placements, corrections, imageIndex, order.first(position), channel)) {
                    gain = static_cast<float>(*measured);
                    ++stellarChannels;
                }
            }
            corrections[imageIndex].gains[channel] = gain;

            std::vector<double> residuals;
            residuals.reserve(samples.reference[channel].size());
            for (std::size_t sample = 0; sample < samples.reference[channel].size(); ++sample) {
                residuals.push_back(
                    samples.reference[channel][sample] - gain * samples.moving[channel][sample]);
            }
            if (!residuals.empty()) {
                const double sampleSpan = maximumSample - minimumSample;
                const double offsetLimit = clampColor ? 0.25 : 0.25 * std::max(1.0, sampleSpan);
                const double offset = std::clamp(median(residuals), -offsetLimit, offsetLimit);
                if (representableFloat(offset)) {
                    corrections[imageIndex].offsets[channel] = static_cast<float>(offset);
                }
            }
        }
        applied = true;
        stellarMatched = images.size() == 2 && stellarChannels == 3;
        const double fraction = images.size() <= 1
            ? 1.0
            : static_cast<double>(position) / static_cast<double>(images.size() - 1);
        progress.report(MosaicProgressStage::ExposureMatching, 0.44 + 0.06 * fraction, imageIndex + 1);
    }
    progress.report(MosaicProgressStage::ExposureMatching, 0.50, images.size());
    return corrections;
}

float featherWeight(const ImageBuffer& image, float x, float y) {
    const float edgeDistance = std::min({
        x + 1.0F,
        y + 1.0F,
        static_cast<float>(image.width) - x,
        static_cast<float>(image.height) - y,
    });
    const float featherRadius = std::max(1.0F, static_cast<float>(std::min(image.width, image.height)) * 0.08F);
    return std::clamp(edgeDistance / featherRadius, 1.0e-4F, 1.0F);
}

float multibandWeight(const ImageBuffer& image, float x, float y) {
    const float edgeDistance = std::min({
        x + 1.0F,
        y + 1.0F,
        static_cast<float>(image.width) - x,
        static_cast<float>(image.height) - y,
    });
    const float normalized = std::clamp(edgeDistance / 4.0F, 0.02F, 1.0F);
    return normalized * normalized * (3.0F - 2.0F * normalized);
}

ImageBuffer emptyLike(const ImageBuffer& source, std::uint32_t width, std::uint32_t height) {
    ImageBuffer output;
    output.width = width;
    output.height = height;
    output.channels = source.channels;
    output.format = source.format;
    output.colorEncoding = source.colorEncoding;
    output.sourceBitsPerChannel = source.sourceBitsPerChannel;
    output.pixels.assign(output.sampleCount(), 0.0F);
    return output;
}

// Reconstruct all color channels with one clamped neighborhood. The detail
// plane already has the final coverage, so the pyramid never adds to alpha.
bool reconstructPixel(const ImageBuffer& image, float x, float y, float* detail) {
    x = std::clamp(x, 0.0F, static_cast<float>(image.width - 1));
    y = std::clamp(y, 0.0F, static_cast<float>(image.height - 1));
    const auto x0 = static_cast<std::uint32_t>(x);
    const auto y0 = static_cast<std::uint32_t>(y);
    const float tx = x - static_cast<float>(x0), ty = y - static_cast<float>(y0);
    const auto stride = static_cast<std::size_t>(image.width) * image.channels;
    const auto* upper = image.pixels.data() + y0 * stride + std::size_t(x0) * image.channels;
    const auto* lower = y0 + 1 < image.height ? upper + stride : upper;
    const auto next = x0 + 1 < image.width ? image.channels : 0;
    for (unsigned c = 0; c < image.channels; ++c) {
        if (c == 3) continue;
        const float top = std::fma(upper[c], 1.0F - tx, upper[next + c] * tx);
        const float bottom = std::fma(lower[c], 1.0F - tx, lower[next + c] * tx);
        const double value = double(detail[c]) + std::fma(top, 1.0F - ty, bottom * ty);
        if (!representableFloat(value)) return false;
        detail[c] = static_cast<float>(value);
    }
    return true;
}

ImageBuffer gaussianDownsample(const ImageBuffer& image, const ExposureCorrection* correction,
                               bool clampColor) {
    const auto width = std::max<std::uint32_t>(1, (image.width + 1) / 2);
    const auto height = std::max<std::uint32_t>(1, (image.height + 1) / 2);
    auto output = emptyLike(image, width, height);
    constexpr std::array<float, 5> kernel = {1.0F / 16.0F, 4.0F / 16.0F, 6.0F / 16.0F, 4.0F / 16.0F, 1.0F / 16.0F};
    detail::parallelRanges(height, std::max<std::size_t>(1, 16384 / width), [&](std::size_t first, std::size_t last) {
        std::array<std::vector<float>, 5> horizontalRows;
        std::array<int, 5> horizontalRowIDs;
        horizontalRowIDs.fill(-1);
        for (auto& row : horizontalRows) {
            row.assign(static_cast<std::size_t>(width) * image.channels, 0.0F);
        }

        const auto fillHorizontalRow = [&](std::vector<float>& row, int sourceY) {
            for (std::uint32_t x = 0; x < width; ++x) {
                const int centerX = static_cast<int>(x * 2);
                const auto rowOffset = static_cast<std::size_t>(x) * image.channels;
                for (std::uint16_t channel = 0; channel < image.channels; ++channel) {
                    double value = 0.0;
                    for (int kernelX = -2; kernelX <= 2; ++kernelX) {
                        const auto sourceX = static_cast<std::uint32_t>(
                            std::clamp(centerX + kernelX, 0, static_cast<int>(image.width) - 1));
                        const auto sourceOffset =
                            (static_cast<std::size_t>(sourceY) * image.width + sourceX) * image.channels + channel;
                        double sample = image.pixels[sourceOffset];
                        if (correction != nullptr && channel < correction->offsets.size()) {
                            sample = sample * correction->gains[channel] + correction->offsets[channel];
                            if (clampColor) {
                                sample = std::clamp(sample, 0.0, 1.0);
                            }
                        }
                        value += sample * kernel[kernelX + 2];
                    }
                    row[rowOffset + channel] = static_cast<float>(value);
                }
            }
        };

        for (std::uint32_t y = first; y < last; ++y) {
            const int centerY = static_cast<int>(y * 2);
            std::array<int, 5> neededRows;
            for (int kernelY = -2; kernelY <= 2; ++kernelY) {
                neededRows[kernelY + 2] = std::clamp(centerY + kernelY, 0, static_cast<int>(image.height) - 1);
            }
            for (const int neededRow : neededRows) {
                if (std::find(horizontalRowIDs.begin(), horizontalRowIDs.end(), neededRow) != horizontalRowIDs.end()) {
                    continue;
                }
                const auto reusable =
                    std::find_if(horizontalRowIDs.begin(), horizontalRowIDs.end(), [&](int existingRow) {
                        return std::find(neededRows.begin(), neededRows.end(), existingRow) == neededRows.end();
                    });
                const auto slot = static_cast<std::size_t>(std::distance(horizontalRowIDs.begin(), reusable));
                horizontalRowIDs[slot] = neededRow;
                fillHorizontalRow(horizontalRows[slot], neededRow);
            }
            std::array<std::size_t, 5> rowSlots;
            for (std::size_t rowIndex = 0; rowIndex < neededRows.size(); ++rowIndex) {
                rowSlots[rowIndex] = static_cast<std::size_t>(
                    std::distance(horizontalRowIDs.begin(),
                                  std::find(horizontalRowIDs.begin(), horizontalRowIDs.end(), neededRows[rowIndex])));
            }

            for (std::uint32_t x = 0; x < width; ++x) {
                const auto outputOffset = (static_cast<std::size_t>(y) * width + x) * output.channels;
                for (std::uint16_t channel = 0; channel < output.channels; ++channel) {
                    double value = 0.0;
                    for (int kernelY = -2; kernelY <= 2; ++kernelY) {
                        value += horizontalRows[rowSlots[kernelY + 2]]
                                               [static_cast<std::size_t>(x) * image.channels + channel] *
                                 kernel[kernelY + 2];
                    }
                    output.pixels[outputOffset + channel] = static_cast<float>(value);
                }
            }
        }
    });
    return output;
}

std::size_t multibandLevelCount(std::uint32_t width, std::uint32_t height) {
    std::size_t levels = 1;
    while (levels < 5 && width > 1 && height > 1) {
        width = (width + 1) / 2;
        height = (height + 1) / 2;
        ++levels;
    }
    return levels;
}

struct MultibandLevel {
    ImageBuffer image;
    std::vector<float> weights;
};

MosaicResult composeMultiband(const std::vector<ImageBuffer>& images, std::vector<MosaicPlacement> placements,
                              const std::vector<ExposureCorrection>& corrections, std::uint32_t width,
                              std::uint32_t height, bool exposureMatched, MosaicProgressReporter& progress,
                              const std::vector<detail::MosaicSampling>& samplers,
                              bool clampColor) {
    try {
        const auto levelCount = multibandLevelCount(width, height);
        std::vector<MultibandLevel> levels;
        levels.reserve(levelCount);
        auto levelWidth = width;
        auto levelHeight = height;
        for (std::size_t level = 0; level < levelCount; ++level) {
            MultibandLevel accumulator;
            accumulator.image = emptyLike(images.front(), levelWidth, levelHeight);
            accumulator.weights.assign(accumulator.image.pixelCount(), 0.0F);
            levels.push_back(std::move(accumulator));
            levelWidth = std::max<std::uint32_t>(1, (levelWidth + 1) / 2);
            levelHeight = std::max<std::uint32_t>(1, (levelHeight + 1) / 2);
        }

        for (std::size_t imageIndex = 0; imageIndex < images.size(); ++imageIndex) {
            const auto originalBounds = transformedBounds(images[imageIndex], placements[imageIndex]);
            const ImageBuffer* source = &images[imageIndex];
            ImageBuffer ownedSource;
            for (std::size_t levelIndex = 0; levelIndex < levelCount; ++levelIndex) {
                ImageBuffer coarserStorage;
                const ImageBuffer* coarser = nullptr;
                if (levelIndex + 1 < levelCount) {
                    coarserStorage = gaussianDownsample(
                        *source, levelIndex == 0 ? &corrections[imageIndex] : nullptr, clampColor);
                    coarser = &coarserStorage;
                }
                auto& accumulator = levels[levelIndex];
                const float outputScaleX = static_cast<float>(accumulator.image.width) / static_cast<float>(width);
                const float outputScaleY = static_cast<float>(accumulator.image.height) / static_cast<float>(height);
                const float sourceScaleX = static_cast<float>(images[imageIndex].width) /
                                           static_cast<float>(source->width);
                const float sourceScaleY = static_cast<float>(images[imageIndex].height) /
                                           static_cast<float>(source->height);
                const float minimumTargetX = (originalBounds.minX + 0.5F) * outputScaleX - 0.5F;
                const float minimumTargetY = (originalBounds.minY + 0.5F) * outputScaleY - 0.5F;
                const float maximumTargetX = (originalBounds.maxX + 0.5F) * outputScaleX - 0.5F;
                const float maximumTargetY = (originalBounds.maxY + 0.5F) * outputScaleY - 0.5F;
                const int left = std::max(0, static_cast<int>(std::floor(minimumTargetX)) - 1);
                const int top = std::max(0, static_cast<int>(std::floor(minimumTargetY)) - 1);
                const int right = std::min(
                    static_cast<int>(accumulator.image.width) - 1,
                    static_cast<int>(std::ceil(maximumTargetX)) + 1);
                const int bottom = std::min(
                    static_cast<int>(accumulator.image.height) - 1,
                    static_cast<int>(std::ceil(maximumTargetY)) + 1);

                const auto workIndex = imageIndex * levelCount + levelIndex;
                const auto workCount = std::max<std::size_t>(1, images.size() * levelCount);
                const double workStart = 0.50 + 0.38 * static_cast<double>(workIndex) /
                    static_cast<double>(workCount);
                const double workEnd = 0.50 + 0.38 * static_cast<double>(workIndex + 1) /
                    static_cast<double>(workCount);
                const auto workRows = bottom >= top
                    ? static_cast<std::uint32_t>(bottom - top + 1)
                    : 0;
                progress.report(MosaicProgressStage::Blending, workStart, imageIndex + 1,
                                0, workRows, levelIndex + 1, levelCount);

                const bool valid = blendRows(top, workRows, right - left + 1, [&](int outY) {
                    const float globalY = (static_cast<float>(outY) + 0.5F) / outputScaleY - 0.5F;
                    std::size_t segment = 0;
                    for (int outX = left; outX <= right; ++outX) {
                        const float globalX = (static_cast<float>(outX) + 0.5F) / outputScaleX - 0.5F;
                        MosaicPoint originalLocal;
                        if (!inverseTransformPoint(
                                placements[imageIndex], globalX, globalY, originalLocal, &segment)) {
                            continue;
                        }
                        const float sourceX = (originalLocal.x + 0.5F) / sourceScaleX - 0.5F;
                        const float sourceY = (originalLocal.y + 0.5F) / sourceScaleY - 0.5F;
                        const float alpha = sampleCoverage(*source, sourceX, sourceY);
                        if (alpha <= 1.0e-6F) {
                            continue;
                        }
                        std::array<float, 4> sampled;
                        const bool reconstructed = levelIndex == 0 &&
                            samplers[imageIndex].sample(sourceX, sourceY, sampled);
                        const float maskWeight = multibandWeight(*source, sourceX, sourceY);
                        const float baseWeight = maskWeight;
                        const float colorWeight = alpha * baseWeight;
                        const auto outputPixel = static_cast<std::size_t>(outY) * accumulator.image.width +
                                                 static_cast<std::uint32_t>(outX);
                        const auto outputOffset = outputPixel * accumulator.image.channels;
                        const double previousColorWeight = hasAlpha(accumulator.image)
                            ? accumulator.image.pixels[outputOffset + 3]
                            : accumulator.weights[outputPixel];
                        const double combinedColorWeight = previousColorWeight + colorWeight;
                        const double incomingFraction = colorWeight / combinedColorWeight;
                        for (std::uint16_t channel = 0; channel < accumulator.image.channels; ++channel) {
                            if (hasAlpha(accumulator.image) && channel == 3) {
                                continue;
                            }
                            double value = reconstructed ? sampled[channel]
                                                         : sampleStraightColor(*source, sourceX, sourceY, channel);
                            if (levelIndex == 0 && channel < corrections[imageIndex].offsets.size()) {
                                value = value * corrections[imageIndex].gains[channel] +
                                        corrections[imageIndex].offsets[channel];
                                if (clampColor) {
                                    value = std::clamp(value, 0.0, 1.0);
                                }
                            }
                            if (coarser != nullptr) {
                                const float coarseX = (sourceX + 0.5F) *
                                                      static_cast<float>(coarser->width) /
                                                      static_cast<float>(source->width) - 0.5F;
                                const float coarseY = (sourceY + 0.5F) *
                                                      static_cast<float>(coarser->height) /
                                                      static_cast<float>(source->height) - 0.5F;
                                value -= static_cast<double>(
                                    sampleStraightColor(*coarser, coarseX, coarseY, channel));
                            }
                            const double previous = accumulator.image.pixels[outputOffset + channel];
                            const double blended = previous + (value - previous) * incomingFraction;
                            if (!representableFloat(blended)) {
                                return false;
                            }
                            accumulator.image.pixels[outputOffset + channel] = static_cast<float>(blended);
                        }
                        if (hasAlpha(accumulator.image)) {
                            accumulator.image.pixels[outputOffset + 3] =
                                static_cast<float>(combinedColorWeight);
                        }
                        accumulator.weights[outputPixel] +=
                            hasAlpha(accumulator.image) ? baseWeight : colorWeight;
                    }
                    return true;
                }, [&](std::uint32_t completed) {
                    progress.report(MosaicProgressStage::Blending,
                                    workStart + (workEnd - workStart) * completed / workRows,
                                    imageIndex + 1, completed, workRows, levelIndex + 1, levelCount);
                });
                if (!valid) return mosaicError("ImageValueInvalid", "Multiband mosaic values exceed the Float32 range");
                if (coarser != nullptr) {
                    ownedSource = std::move(coarserStorage);
                    source = &ownedSource;
                }
            }
        }

        for (std::size_t levelIndex = 0; levelIndex < levels.size(); ++levelIndex) {
            auto& level = levels[levelIndex];
            const double levelStart = 0.88 + 0.04 * static_cast<double>(levelIndex) /
                static_cast<double>(levels.size());
            const double levelEnd = 0.88 + 0.04 * static_cast<double>(levelIndex + 1) /
                static_cast<double>(levels.size());
            const bool valid = blendRows(0, level.image.height, level.image.width, [&](int y) {
                for (std::uint32_t x = 0; x < level.image.width; ++x) {
                    const auto pixel = static_cast<std::size_t>(y) * level.image.width + x;
                    const auto offset = pixel * level.image.channels;
                    const float colorWeight = hasAlpha(level.image)
                        ? level.image.pixels[offset + 3]
                        : level.weights[pixel];
                    if (colorWeight <= 0.0F) {
                        continue;
                    }
                    for (std::uint16_t channel = 0; channel < level.image.channels; ++channel) {
                        if (hasAlpha(level.image) && channel == 3) {
                            continue;
                        }
                        if (!std::isfinite(level.image.pixels[offset + channel])) {
                            return false;
                        }
                    }
                    if (hasAlpha(level.image)) {
                        level.image.pixels[offset + 3] =
                            std::clamp(colorWeight / level.weights[pixel], 0.0F, 1.0F);
                    }
                }
                return true;
            }, [&](std::uint32_t completed) {
                progress.reportRow(MosaicProgressStage::Normalizing, completed, level.image.height,
                                   levelStart, levelEnd, 0, levelIndex + 1, levels.size());
            });
            if (!valid) return mosaicError("ImageValueInvalid", "Multiband mosaic contains non-finite values");
            std::vector<float>().swap(level.weights);
        }

        ImageBuffer reconstructed = std::move(levels.back().image);
        for (std::size_t levelIndex = levels.size() - 1; levelIndex-- > 0;) {
            auto& detail = levels[levelIndex].image;
            const float scaleX = static_cast<float>(reconstructed.width) / static_cast<float>(detail.width);
            const float scaleY = static_cast<float>(reconstructed.height) / static_cast<float>(detail.height);
            const bool valid = blendRows(0, detail.height, detail.width, [&](int y) {
                const float sourceY = std::fma(static_cast<float>(y) + 0.5F, scaleY, -0.5F);
                for (std::uint32_t x = 0; x < detail.width; ++x) {
                    const float sourceX = std::fma(static_cast<float>(x) + 0.5F, scaleX, -0.5F);
                    const auto offset = (static_cast<std::size_t>(y) * detail.width + x) * detail.channels;
                    if (!reconstructPixel(reconstructed, sourceX, sourceY, detail.pixels.data() + offset))
                        return false;
                }
                return true;
            }, [](std::uint32_t) {});
            if (!valid) return mosaicError("ImageValueInvalid", "Multiband reconstruction exceeds the Float32 range");
            reconstructed = std::move(detail);
            const auto completed = levels.size() - 1 - levelIndex;
            const auto total = std::max<std::size_t>(1, levels.size() - 1);
            progress.report(
                MosaicProgressStage::Normalizing,
                0.92 + 0.04 * static_cast<double>(completed) / static_cast<double>(total),
                0, 0, 0, completed, total);
        }

        for (std::uint32_t y = 0; y < reconstructed.height; ++y) {
            for (std::uint32_t x = 0; x < reconstructed.width; ++x) {
                const auto pixel = static_cast<std::size_t>(y) * reconstructed.width + x;
                const auto offset = pixel * reconstructed.channels;
                for (std::uint16_t channel = 0; channel < reconstructed.channels; ++channel) {
                    if (!std::isfinite(reconstructed.pixels[offset + channel])) {
                        return mosaicError("ImageValueInvalid", "Multiband mosaic contains non-finite values");
                    }
                    if ((hasAlpha(reconstructed) && channel == 3) || clampColor) {
                        reconstructed.pixels[offset + channel] =
                            std::clamp(reconstructed.pixels[offset + channel], 0.0F, 1.0F);
                    }
                }
            }
            progress.reportRow(MosaicProgressStage::Normalizing, y + 1, reconstructed.height,
                               0.96, 0.98);
        }

        MosaicResult result;
        result.ok = true;
        result.image = std::move(reconstructed);
        result.placements = std::move(placements);
        result.exposureMatched = exposureMatched;
        result.blendMode = MosaicBlendMode::Multiband;
        return result;
    } catch (const std::bad_alloc&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the multiband mosaic pyramid");
    } catch (const std::length_error&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the multiband mosaic pyramid");
    }
}

// The solutions determine the geometry. These independent detections only check it:
// compare unmodified star centroids with reciprocal neighbours in the common plane.
struct SkyCheck {
    std::size_t pairs = 0;
    std::vector<double> residuals;
};
SkyCheck checkSolvedStars(const std::vector<ImageBuffer>& images, std::vector<MosaicPlacement>& placements,
                          double scale) {
    SkyCheck quality;
    if (images.size() < 2)
        return quality;
    struct Sample {
        Star star;
        SkyPoint pixel;
    };
    std::vector<std::vector<Sample>> catalogs(images.size());
    for (std::size_t i = 0; i < images.size(); ++i) {
        StarDetectionOptions options;
        options.maxStars = 1500;
        options.minPeak = 0;
        options.border = 5;
        auto detected = StarDetector{}.detect(images[i], options);
        if (!detected.ok)
            throw std::runtime_error(detected.message);
        for (const auto& s : detected.stars) {
            const auto p = placements[i].sky->toCanvas(s.x, s.y);
            if (std::isfinite(p.x) && std::isfinite(p.y))
                catalogs[i].push_back({s, p});
        }
    }
    for (std::size_t i = 1; i < images.size(); ++i)
        for (std::size_t j = 0; j < i; ++j) {
            const auto& a = catalogs[i];
            const auto& b = catalogs[j];
            auto overlapping = [&](const auto& catalog, std::size_t panel) {
                std::vector<std::size_t> ids;
                for (std::size_t k = 0; k < catalog.size(); ++k) {
                    const auto p = placements[panel].sky->toPanel(catalog[k].pixel.x, catalog[k].pixel.y);
                    if (p.x >= 5 && p.y >= 5 && p.x + 5 < images[panel].width && p.y + 5 < images[panel].height)
                        ids.push_back(k);
                }
                return ids;
            };
            const auto ia = overlapping(a, j), ib = overlapping(b, i);
            const double radius2 = 64 * scale * scale;
            std::vector<double> da(ia.size(), radius2), db(ib.size(), radius2);
            std::vector<std::size_t> ab(ia.size(), ib.size()), ba(ib.size(), ia.size());
            for (std::size_t u = 0; u < ia.size(); ++u)
                for (std::size_t v = 0; v < ib.size(); ++v) {
                    auto p = a[ia[u]].pixel, q = b[ib[v]].pixel;
                    const double dx = p.x - q.x, dy = p.y - q.y, d = dx * dx + dy * dy;
                    if (d < da[u]) {
                        da[u] = d;
                        ab[u] = v;
                    }
                    if (d < db[v]) {
                        db[v] = d;
                        ba[v] = u;
                    }
                }
            std::vector<double> distances;
            std::vector<std::array<float, 2>> stars;
            for (std::size_t u = 0; u < ia.size(); ++u) {
                if (ab[u] == ib.size() || ba[ab[u]] != u)
                    continue;
                distances.push_back(std::sqrt(da[u]) / scale);
                stars.push_back({a[ia[u]].star.x, a[ia[u]].star.y});
            }
            std::sort(distances.begin(), distances.end());
            if (distances.size() < 6) {
                if (std::min(ia.size(), ib.size()) >= 24)
                    throw std::runtime_error("WCS predicts a populated overlap without enough common stars; check "
                                             "solutions or use star alignment");
                continue;
            }
            if (distances[distances.size() / 2] > 1.8 || distances[std::size_t(.95 * (distances.size() - 1))] > 4)
                throw std::runtime_error("Common stars disagree with the WCS; check solutions or use star alignment");
            quality.pairs += distances.size();
            quality.residuals.insert(quality.residuals.end(), distances.begin(), distances.end());
            placements[i].matches += distances.size();
            ++placements[i].referenceCount;
            placements[i].alignmentStars.insert(placements[i].alignmentStars.end(), stars.begin(), stars.end());
        }
    std::sort(quality.residuals.begin(), quality.residuals.end());
    return quality;
}

MosaicResult composeMosaic(
    const std::vector<ImageBuffer>& images,
    std::vector<MosaicPlacement> placements,
    std::span<const std::size_t> order,
    const MosaicOptions& options,
    MosaicProgressReporter& progress
) {
    const bool clampColor = options.fitsDecodeMode == FitsDecodeMode::DisplayNormalized;
    bool exposureMatched = false, stellarMatched = false;
    const auto corrections = options.exposureMatching
        ? exposureCorrections(images, placements, order, exposureMatched, stellarMatched, progress, clampColor)
        : std::vector<ExposureCorrection>(images.size());
    if (!options.exposureMatching) {
        progress.report(MosaicProgressStage::ExposureMatching, 0.50, images.size());
    }
    float minX = std::numeric_limits<float>::max();
    float minY = std::numeric_limits<float>::max();
    float maxX = std::numeric_limits<float>::lowest();
    float maxY = std::numeric_limits<float>::lowest();
    for (std::size_t index = 0; index < images.size(); ++index) {
        const auto bounds = transformedBounds(images[index], placements[index]);
        minX = std::min(minX, bounds.minX);
        minY = std::min(minY, bounds.minY);
        maxX = std::max(maxX, bounds.maxX);
        maxY = std::max(maxY, bounds.maxY);
    }

    const float shiftX = -std::floor(minX);
    const float shiftY = -std::floor(minY);
    const float outputWidth = std::max(1.0F, std::ceil(maxX + shiftX + 1.0F - 1.0e-4F));
    const float outputHeight = std::max(1.0F, std::ceil(maxY + shiftY + 1.0F - 1.0e-4F));
    if (!std::isfinite(outputWidth) || !std::isfinite(outputHeight) ||
        outputWidth >= static_cast<float>(std::numeric_limits<std::uint32_t>::max()) ||
        outputHeight >= static_cast<float>(std::numeric_limits<std::uint32_t>::max())) {
        return mosaicError("ImageDimensionsInvalid", "Mosaic output dimensions exceed the supported limit");
    }
    if (options.alignment == MosaicAlignment::Wcs && double(outputWidth) * outputHeight > 128.0 * 1024 * 1024)
        return mosaicError("MosaicWcsCanvasTooLarge", "Solved panels require a canvas larger than 128 megapixels");
    const auto width = static_cast<std::uint32_t>(outputWidth);
    const auto height = static_cast<std::uint32_t>(outputHeight);
    for (auto& placement : placements) {
        placement.x += shiftX;
        placement.y += shiftY;
        for (auto& star : placement.alignmentStars) {
            const auto point = transformPoint(placement, star[0], star[1]);
            star = {(point.x + 0.5F) / width, (point.y + 0.5F) / height};
        }
    }

    std::vector<detail::MosaicSampling> samplers;
    samplers.reserve(images.size());
    for (std::size_t i = 0; i < images.size(); ++i) {
        samplers.emplace_back(images[i], options, placements[i]);
    }

    const auto overlapBounds = [&](std::size_t i, std::size_t j) {
        const auto a = transformedBounds(images[i], placements[i]), b = transformedBounds(images[j], placements[j]);
        return std::array<double, 4>{std::ceil(std::max(a.minX, b.minX)), std::ceil(std::max(a.minY, b.minY)),
                                     std::floor(std::min(a.maxX, b.maxX)) + 1., std::floor(std::min(a.maxY, b.maxY)) + 1.};
    };
    std::optional<MosaicBackgroundMatch> field;
    // Blend the fitted low-frequency background across the full common
    // support. High-frequency details retain the original feather weights.
    // A smooth roll-off over 1.5 feather radii avoids sharp transitions
    // both at a low-coverage boundary and where the feather ramp saturates.
    const auto backgroundFraction = [&](MosaicPoint a, MosaicPoint b, float alphaA, float alphaB) {
        const auto weight = [&](unsigned i, MosaicPoint p, float coverage) {
            const float distance = std::max(0.F, std::min({p.x + 1, p.y + 1, images[i].width - p.x, images[i].height - p.y}));
            const float radius = .12F * std::min(images[i].width, images[i].height);
            return coverage * distance / (radius + distance);
        };
        const double wa = weight(0, a, alphaA), wb = weight(1, b, alphaB);
        return wb / std::max(1.e-12, wa + wb);
    };
    const auto applyField = [&](double x, double y, MosaicPoint a, MosaicPoint b, auto& first, auto& second) {
        const double weight = backgroundFraction(a, b, sampleCoverage(images[0], a.x, a.y), sampleCoverage(images[1], b.x, b.y));
        const auto delta = field->evaluate(x, y);
        for (unsigned c = 0; c < 3; ++c) {
            first[c] -= weight * delta;
            second[c] += (1 - weight) * delta;
        }
    };
    const auto overlapSample = [&](std::size_t i, std::size_t j, double x, double y) -> std::optional<detail::MosaicSeamSample> {
        MosaicPoint a, b;
        if (!inverseTransformPoint(placements[i], float(x), float(y), a) ||
            !inverseTransformPoint(placements[j], float(x), float(y), b) ||
            sampleCoverage(images[i], a.x, a.y) < .99F || sampleCoverage(images[j], b.x, b.y) < .99F)
            return {};
        detail::MosaicSeamSample values{};
        for (std::uint16_t c = 0; c < std::min<std::uint16_t>(3, images[i].channels); ++c) {
            values[0][c] = sampleStraightColor(images[i], a.x, a.y, c);
            values[1][c] = sampleStraightColor(images[j], b.x, b.y, c);
            values[2][c] = values[0][c] * corrections[i].gains[c] + corrections[i].offsets[c];
            values[3][c] = values[1][c] * corrections[j].gains[c] + corrections[j].offsets[c];
            if (clampColor) {
                values[2][c] = std::clamp(values[2][c], 0., 1.);
                values[3][c] = std::clamp(values[3][c], 0., 1.);
            }
        }
        if (field) applyField(x, y, a, b, values[2], values[3]);
        return values;
    };
    if (options.adaptiveBackground && stellarMatched && options.blendMode == MosaicBlendMode::Feather) {
        field = detail::fitMosaicBackground(overlapBounds(0, 1),
            [&](double x, double y) { return overlapSample(0, 1, x, y); });
    }

    std::optional<MosaicSeamDiagnostics> seams;
    if (options.seamDiagnostics) {
        seams.emplace();
        seams->width = width; seams->height = height;
        seams->channels = std::min<std::uint16_t>(3, images.front().channels);
        seams->preview = options.previewWidth > 0;
        seams->encoding = images.front().colorEncoding == ColorEncoding::Linear ? "linear" :
                          images.front().colorEncoding == ColorEncoding::SRGB ? "srgb" : "unknown";
        seams->corrections = corrections;
        seams->backgroundMatch = field;
        for (std::size_t j = 1; j < images.size(); ++j) for (std::size_t i = 0; i < j; ++i) {
            const auto bounds = overlapBounds(i, j);
            if (bounds[2] <= bounds[0] || bounds[3] <= bounds[1]) continue;
            seams->pairs.push_back(detail::measureMosaicSeam(i, j, bounds, seams->channels,
                [&](double x, double y) { return overlapSample(i, j, x, y); }));
        }
    }
    const auto inspectFinal = [&](MosaicResult& result) {
        if (!result.ok || !seams)
            return;
        for (auto& pair : seams->pairs) {
            const auto sample = [&](double x, double y) -> std::optional<detail::MosaicFinalSample> {
                if (sampleCoverage(result.image, float(x), float(y)) < .99F)
                    return std::nullopt;
                detail::MosaicFinalSample values{};
                MosaicPoint local[2];
                for (unsigned k = 0; k < 2; ++k) {
                    const auto index = k == 0 ? pair.first : pair.second;
                    auto& source = local[k];
                    if (!inverseTransformPoint(result.placements[index], float(x), float(y), source) ||
                        sampleCoverage(images[index], source.x, source.y) < .99F)
                        return std::nullopt;
                    std::array<float, 4> sampled;
                    const bool reconstructed = samplers[index].sample(source.x, source.y, sampled);
                    for (unsigned c = 0; c < seams->channels; ++c) {
                        const double value =
                            reconstructed ? sampled[c] : sampleStraightColor(images[index], source.x, source.y, c);
                        values[k][c] = value * corrections[index].gains[c] + corrections[index].offsets[c];
                        if (clampColor)
                            values[k][c] = std::clamp(values[k][c], 0., 1.);
                    }
                }
                if (field) applyField(x, y, local[0], local[1], values[0], values[1]);
                for (unsigned c = 0; c < seams->channels; ++c)
                    values[2][c] = sampleStraightColor(result.image, float(x), float(y), c);
                return values;
            };
            pair.final = detail::measureFinalMosaicSeam(pair.summary.bounds, seams->channels, sample);
        }
    };
    if (options.blendMode == MosaicBlendMode::Multiband) {
        auto result = composeMultiband(
            images, std::move(placements), corrections, width, height, exposureMatched, progress, samplers, clampColor);
        inspectFinal(result);
        result.seams = std::move(seams);
        return result;
    }

    ImageBuffer output;
    output.width = width;
    output.height = height;
    output.channels = images.front().channels;
    output.format = images.front().format;
    output.colorEncoding = images.front().colorEncoding;
    output.sourceBitsPerChannel = images.front().sourceBitsPerChannel;
    std::vector<float> weights;
    try {
        output.pixels.assign(output.sampleCount(), 0.0F);
        weights.assign(output.pixelCount(), 0.0F);
    } catch (const std::bad_alloc&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic accumulator");
    } catch (const std::length_error&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic accumulator");
    }

    for (std::size_t imageIndex = 0; imageIndex < images.size(); ++imageIndex) {
        const auto& image = images[imageIndex];
        const auto bounds = transformedBounds(image, placements[imageIndex]);
        const int left = std::max(0, static_cast<int>(std::floor(bounds.minX)) - 1);
        const int top = std::max(0, static_cast<int>(std::floor(bounds.minY)) - 1);
        const int right = std::min(
            static_cast<int>(output.width) - 1,
            static_cast<int>(std::ceil(bounds.maxX)) + 1);
        const int bottom = std::min(
            static_cast<int>(output.height) - 1,
            static_cast<int>(std::ceil(bounds.maxY)) + 1);
        const auto workRows = bottom >= top
            ? static_cast<std::uint32_t>(bottom - top + 1)
            : 0;
        const double workStart = 0.50 + 0.38 * static_cast<double>(imageIndex) /
            static_cast<double>(images.size());
        const double workEnd = 0.50 + 0.38 * static_cast<double>(imageIndex + 1) /
            static_cast<double>(images.size());
        progress.report(MosaicProgressStage::Blending, workStart, imageIndex + 1, 0, workRows);
        // Integral translations need no interpolation, including the anchor panel.
        const auto& place = placements[imageIndex];
        const bool direct = !place.sky && place.residuals.empty() && place.a == 1 && place.d == 1 &&
            place.b == 0 && place.c == 0 && place.x == std::floor(place.x) && place.y == std::floor(place.y);
        const bool valid = blendRows(top, workRows, right - left + 1, [&](int outY) {
            std::size_t segment = 0;
            for (int outX = left; outX <= right; ++outX) {
                MosaicPoint source;
                std::array<float, 4> sampled;
                const float* pixel = nullptr;
                float alpha;
                if (direct) {
                    source = {outX - place.x, outY - place.y};
                    if (source.x < 0 || source.y < 0 || source.x >= image.width || source.y >= image.height)
                        continue;
                    pixel = image.pixels.data() + (std::size_t(source.y)*image.width + std::size_t(source.x))*image.channels;
                    alpha = hasAlpha(image) ? std::clamp(pixel[3],0.F,1.F) : 1.F;
                } else {
                    if (!inverseTransformPoint(place, float(outX), float(outY), source, &segment)) continue;
                    alpha = sampleCoverage(image, source.x, source.y);
                }
                if (alpha <= 1.0e-6F) {
                    continue;
                }
                if (!pixel && samplers[imageIndex].sample(source.x, source.y, sampled)) {
                    pixel = sampled.data();
                }
                float blendWeight = 1.0F;
                if (options.blendMode == MosaicBlendMode::Feather) {
                    blendWeight = featherWeight(image, source.x, source.y);
                }

                const float baseWeight = blendWeight;
                const float colorWeight = baseWeight * alpha;
                const auto outputPixel = static_cast<std::size_t>(outY) * output.width +
                                         static_cast<std::uint32_t>(outX);
                const auto outputOffset = outputPixel * output.channels;
                const double previousColorWeight = hasAlpha(output)
                    ? output.pixels[outputOffset + 3]
                    : weights[outputPixel];
                const double combinedColorWeight = previousColorWeight + colorWeight;
                const bool first = previousColorWeight == 0;
                const double incomingFraction = first ? 1 : colorWeight / combinedColorWeight;
                double shift = 0;
                if (field && !first) {
                    // This is the weighted sum of (-w * delta, (1-w) * delta).
                    // No correction, extrapolation or clipping in one-panel pixels.
                    MosaicPoint a;
                    if (inverseTransformPoint(placements[0], float(outX), float(outY), a)) {
                        const float alphaA = hasAlpha(output) ? weights[outputPixel] : 1.F;
                        const double w = backgroundFraction(a, source, alphaA, alpha);
                        shift = (incomingFraction - w) * field->evaluate(outX, outY);
                    }
                }
                for (std::uint16_t channel = 0; channel < output.channels; ++channel) {
                    if (hasAlpha(output) && channel == 3) {
                        continue;
                    }
                    double value = pixel ? pixel[channel] : sampleStraightColor(image, source.x, source.y, channel);
                    if (channel < corrections[imageIndex].offsets.size()) {
                        value = value * corrections[imageIndex].gains[channel] +
                                corrections[imageIndex].offsets[channel];
                        if (clampColor) {
                            value = std::clamp(value, 0.0, 1.0);
                        }
                    }
                    const double previous = output.pixels[outputOffset + channel];
                    const double blended = first ? value : previous + (value - previous) * incomingFraction + shift;
                    if (!representableFloat(blended)) {
                        return false;
                    }
                    output.pixels[outputOffset + channel] = static_cast<float>(blended);
                }
                if (hasAlpha(output)) {
                    output.pixels[outputOffset + 3] = static_cast<float>(combinedColorWeight);
                }
                if (hasAlpha(output) && options.blendMode == MosaicBlendMode::Feather) {
                    // An opaque panel covers a partial edge of its neighbor.
                    weights[outputPixel] = std::max(weights[outputPixel], alpha);
                } else {
                    weights[outputPixel] += hasAlpha(output) ? baseWeight : colorWeight;
                }
            }
            return true;
        }, [&](std::uint32_t completed) {
            progress.report(MosaicProgressStage::Blending,
                            workStart + (workEnd - workStart) * completed / workRows,
                            imageIndex + 1, completed, workRows);
        });
        if (!valid) return mosaicError("ImageValueInvalid", "Mosaic values exceed the Float32 range");
    }

    const bool normalized = blendRows(0, output.height, output.width, [&](int y) {
        for (std::uint32_t x = 0; x < output.width; ++x) {
            const auto pixel = static_cast<std::size_t>(y) * output.width + x;
            const auto offset = pixel * output.channels;
            const float normalizationWeight = hasAlpha(output) ? output.pixels[offset + 3] : weights[pixel];
            if (normalizationWeight <= 0.0F) {
                continue;
            }
            for (std::uint16_t channel = 0; channel < output.channels; ++channel) {
                if (hasAlpha(output) && channel == 3) {
                    continue;
                }
                if (!std::isfinite(output.pixels[offset + channel])) {
                    return false;
                }
                if (clampColor) {
                    output.pixels[offset + channel] =
                        std::clamp(output.pixels[offset + channel], 0.0F, 1.0F);
                }
            }
            if (hasAlpha(output)) {
                output.pixels[offset + 3] = options.blendMode == MosaicBlendMode::Feather
                    ? weights[pixel] : std::clamp(normalizationWeight / weights[pixel], 0.0F, 1.0F);
            }
        }
        return true;
    }, [&](std::uint32_t completed) {
        progress.reportRow(MosaicProgressStage::Normalizing, completed, output.height, 0.88, 0.98);
    });
    if (!normalized) return mosaicError("ImageValueInvalid", "Mosaic contains non-finite values");

    MosaicResult result;
    result.ok = true;
    result.image = std::move(output);
    result.placements = std::move(placements);
    result.exposureMatched = exposureMatched;
    result.blendMode = options.blendMode;
    inspectFinal(result);
    result.seams = std::move(seams);
    return result;
}

MosaicResult loadInputs(const std::vector<std::filesystem::path>& inputs, const FitsDecodeMode fitsDecodeMode,
                        std::vector<ImageBuffer>& images, MosaicProgressReporter& progress, double scale = 1.0) {
    if (inputs.empty()) {
        return mosaicError("InputMissing", "At least one input image is required");
    }

    const ImageCodec codec;
    ImageReadOptions readOptions;
    readOptions.fits.mode = fitsDecodeMode;
    readOptions.fits.maskNonFinitePixels = true;
    try {
        images.clear();
        images.reserve(inputs.size());
        progress.report(MosaicProgressStage::Reading, 0.0, 1);
        for (std::size_t index = 0; index < inputs.size(); ++index) {
            const auto& input = inputs[index];
            auto read = codec.read(input, readOptions);
            if (!read.ok) {
                return mosaicError(read.errorCode, "Failed to read " + input.string() + ": " + read.message);
            }
            if (scale < 1.0) {
                const auto targetWidth = static_cast<std::uint32_t>(std::max(
                    1.0, std::round(static_cast<double>(read.image.width) * scale)));
                auto resized = ImageResizer{}.resizeToWidth(read.image, targetWidth);
                if (!resized.ok) return mosaicError(resized.errorCode, resized.message);
                read.image = std::move(resized.image);
            }
            images.push_back(std::move(read.image));
            progress.report(
                MosaicProgressStage::Reading,
                0.08 * static_cast<double>(index + 1) / static_cast<double>(inputs.size()),
                index + 1);
        }
    } catch (const std::bad_alloc&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic input sequence");
    } catch (const std::length_error&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic input sequence");
    }

    MosaicResult result;
    result.ok = true;
    return result;
}

} // namespace

MosaicResult MosaicBuilder::stitchHorizontal(const std::vector<std::filesystem::path>& inputs,
                                             const MosaicOptions& options) const {
    if (!validMosaicOptions(options)) {
        return mosaicError("ArgumentInvalid", "Mosaic options are invalid");
    }
    std::vector<SolvedPanel> solutions;
    if (options.alignment == MosaicAlignment::Wcs) {
        if (options.projection != MosaicProjection::Planar)
            return mosaicError("ArgumentInvalid", "WCS mosaics require a tangent-plane projection");
        for (const auto& path : inputs) {
            try {
                if (!isFitsPath(path))
                    throw std::runtime_error("Expected a solved FITS panel");
                solutions.push_back(readSolvedPanel(path));
            } catch (const std::exception& e) {
                return mosaicError("MosaicWcsInvalid", path.filename().string() + ": " + e.what());
            }
        }
    }
    std::vector<ImageBuffer> images;
    MosaicProgressReporter progress(options, inputs.size());
    std::uint32_t inspectedWidest = 0;
    double loadScale = 1.0;
    if (options.previewWidth > 0 && options.alignment != MosaicAlignment::Wcs) {
        for (const auto& path : inputs) {
            const auto inspected = ImageInspector{}.inspect(path);
            // RAW decoder cropping and rotated metadata may have different output dimensions.
            // Preserve the existing decode-first path when header dimensions are insufficient.
            if (!inspected.ok || inspected.metadata.width == 0 ||
                inspected.metadata.format == ImageFormat::RAW || inspected.metadata.orientation >= 5) {
                inspectedWidest = 0;
                break;
            }
            inspectedWidest = std::max(inspectedWidest, inspected.metadata.width);
        }
        const auto registrationWidth = options.alignment == MosaicAlignment::Auto && options.alignmentWidth > 0
            ? options.alignmentWidth : options.previewWidth;
        if (inspectedWidest > 0)
            loadScale = std::min(1.0, double(std::max(options.previewWidth, registrationWidth)) / inspectedWidest);
    }
    const auto loadResult = loadInputs(inputs, options.fitsDecodeMode, images, progress, loadScale);
    if (!loadResult.ok) {
        return loadResult;
    }

    try {
        if (options.alignment == MosaicAlignment::Wcs) {
            TanGrid grid = solutions.front().grid;
            const auto widest = std::max_element(images.begin(), images.end(), [](const auto& a, const auto& b) {
                                    return a.width < b.width;
                                })->width;
            const double scale = options.previewWidth ? std::min(1., double(options.previewWidth) / widest) : 1.;
            grid.x = (grid.x - .5) * scale + .5;
            grid.y = (grid.y - .5) * scale + .5;
            for (auto& cd : grid.cd)
                cd /= scale;
            std::vector<MosaicPlacement> placements(images.size());
            std::vector<std::size_t> order(images.size());
            std::iota(order.begin(), order.end(), 0);
            for (std::size_t i = 0; i < images.size(); ++i) {
                placements[i].sky.emplace(solutions[i], grid);
                placements[i].transformModel = MosaicTransformModel::Wcs;
                for (int u = 0; u <= 8; ++u)
                    for (int v = 0; v <= 8; ++v) {
                        const double x = (images[i].width - 1.) * u / 8., y = (images[i].height - 1.) * v / 8.;
                        const auto p = placements[i].sky->toCanvas(x, y);
                        const auto q = placements[i].sky->toPanel(p.x, p.y);
                        if (!(std::hypot(x - q.x, y - q.y) < 1.e-4))
                            throw std::runtime_error("Non-invertible WCS in " + inputs[i].filename().string());
                    }
            }
            progress.report(MosaicProgressStage::Projecting, 0.24, images.size());
            const auto quality = checkSolvedStars(images, placements, scale);
            progress.report(MosaicProgressStage::Aligning, 0.44, images.size());
            auto result = composeMosaic(images, std::move(placements), order, options, progress);
            if (result.ok) {
                grid.x += result.placements.front().x;
                grid.y += result.placements.front().y;
                result.outputGrid = grid;
                result.matchedPairs = quality.pairs;
                if (!quality.residuals.empty()) {
                    result.wcsMedian = quality.residuals[quality.residuals.size() / 2];
                    result.wcsP95 = quality.residuals[std::size_t(.95 * (quality.residuals.size() - 1))];
                }
                for (auto& p : result.placements) {
                    // JSON affine fields describe the local linearization at the panel origin only.
                    const auto o = p.sky->toCanvas(0, 0), x = p.sky->toCanvas(1, 0), y = p.sky->toCanvas(0, 1);
                    p.a = x.x - o.x;
                    p.b = y.x - o.x;
                    p.c = x.y - o.y;
                    p.d = y.y - o.y;
                    p.dx = p.x += o.x;
                    p.dy = p.y += o.y;
                    p.sky.reset();
                }
            }
            return result;
        }
        MosaicOptions effectiveOptions = options;
        std::uint32_t sourceWidest = inspectedWidest;
        std::uint32_t workingWidest = 0;
        if (loadScale < 1.0) {
            workingWidest = std::max_element(images.begin(), images.end(),
                [](const auto& a, const auto& b) { return a.width < b.width; })->width;
            effectiveOptions.overlapPixels = static_cast<std::uint32_t>(
                std::max(0.0, std::round(double(options.overlapPixels) * loadScale)));
        } else if (options.previewWidth > 0) {
            const ImageResizer resizer;
            sourceWidest = std::max_element(
                images.begin(), images.end(),
                [](const ImageBuffer& left, const ImageBuffer& right) { return left.width < right.width; }
            )->width;
            const auto registrationWidth = options.alignment == MosaicAlignment::Auto && options.alignmentWidth > 0
                ? options.alignmentWidth
                : options.previewWidth;
            workingWidest = std::min(sourceWidest, std::max(options.previewWidth, registrationWidth));
            if (sourceWidest > workingWidest) {
                const double scale = static_cast<double>(workingWidest) / static_cast<double>(sourceWidest);
                progress.report(MosaicProgressStage::Resizing, 0.08, 1);
                for (std::size_t index = 0; index < images.size(); ++index) {
                    auto& image = images[index];
                    const auto targetWidth = static_cast<std::uint32_t>(std::max(
                        1.0, std::round(static_cast<double>(image.width) * scale)
                    ));
                    auto scaled = resizer.resizeToWidth(image, targetWidth);
                    if (!scaled.ok) {
                        return mosaicError(scaled.errorCode, scaled.message);
                    }
                    image = std::move(scaled.image);
                    progress.report(
                        MosaicProgressStage::Resizing,
                        0.08 + 0.06 * static_cast<double>(index + 1) / static_cast<double>(images.size()),
                        index + 1);
                }
                effectiveOptions.overlapPixels = static_cast<std::uint32_t>(
                    std::max(0.0, std::round(static_cast<double>(options.overlapPixels) * scale))
                );
            }
        }

        progress.report(MosaicProgressStage::Resizing, 0.14, images.size());

        auto result = stitchHorizontal(images, effectiveOptions);
        if (!result.ok || options.previewWidth == 0 || workingWidest <= options.previewWidth) {
            return result;
        }

        const double previewScale = static_cast<double>(options.previewWidth) / static_cast<double>(workingWidest);
        const auto targetWidth = static_cast<std::uint32_t>(std::max(
            1.0, std::round(static_cast<double>(result.image.width) * previewScale)
        ));
        const auto sourceOutputWidth = result.image.width;
        const auto sourceOutputHeight = result.image.height;
        const ImageResizer resizer;
        auto preview = resizer.resizeToWidth(result.image, targetWidth);
        if (!preview.ok) {
            return mosaicError(preview.errorCode, preview.message);
        }
        const float outputScaleX = static_cast<float>(preview.image.width) / static_cast<float>(sourceOutputWidth);
        const float outputScaleY = static_cast<float>(preview.image.height) / static_cast<float>(sourceOutputHeight);
        result.image = std::move(preview.image);
        for (auto& placement : result.placements) {
            placement.x *= outputScaleX;
            placement.y *= outputScaleY;
            for (auto& k : placement.residuals) {
                k.position *= placement.residualAlongY ? outputScaleY : outputScaleX;
                k.x *= outputScaleX;
                k.y *= outputScaleY;
                const float cross = placement.residualAlongY ? outputScaleX : outputScaleY;
                k.crossMin *= cross; k.crossMax *= cross;
                k.slopeX *= outputScaleX / cross; k.slopeY *= outputScaleY / cross;
            }
            placement.dx *= outputScaleX;
            placement.dy *= outputScaleY;
            if (placement.autoAligned && sourceWidest > workingWidest) {
                placement.usedCoarseAlignment = true;
            }
        }
        progress.report(MosaicProgressStage::Resizing, 1.0, images.size());
        return result;
    } catch (const std::bad_alloc&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic preview");
    } catch (const std::runtime_error& e) {
        return mosaicError("MosaicWcsInvalid", e.what());
    } catch (const std::length_error&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic preview");
    }
}

MosaicResult MosaicBuilder::stitchHorizontal(const std::vector<ImageBuffer>& images,
                                             const MosaicOptions& options) const {
    if (!validMosaicOptions(options)) {
        return mosaicError("ArgumentInvalid", "Mosaic options are invalid");
    }
    if (options.alignment == MosaicAlignment::Wcs)
        return mosaicError("MosaicWcsInvalid", "WCS mode requires solved FITS files");
    if (images.empty()) {
        return mosaicError("InputMissing", "At least one input image is required");
    }
    if (images.size() == 1 && options.alignment == MosaicAlignment::Auto) {
        return mosaicError("InputMissing", "Star-aligned mosaics require at least two overlapping panels");
    }
    if (!validImage(images.front())) {
        return mosaicError("ImageBufferInvalid", "Input images must be non-empty finite float buffers");
    }
    for (std::size_t index = 1; index < images.size(); ++index) {
        if (!validImage(images[index])) {
            return mosaicError("ImageBufferInvalid", "Input images must be non-empty finite float buffers");
        }
        if (images.front().channels != images[index].channels) {
            return mosaicError("ImageDimensionsMismatch", "Mosaic inputs must share channel count");
        }
        if (images.front().colorEncoding != images[index].colorEncoding) {
            return mosaicError("ImageColorEncodingMismatch",
                               "Mosaic inputs must use the same color encoding");
        }
    }

    try {
        MosaicProgressReporter progress(options, images.size());
        progress.report(MosaicProgressStage::Projecting, 0.14, images.empty() ? 0 : 1);
        std::vector<ImageBuffer> projectedImages;
        const std::vector<ImageBuffer>* sourceImages = &images;
        if (options.projection != MosaicProjection::Planar) {
            const auto warp = options.projection == MosaicProjection::CylindricalPrecise
                ? cylindricalWarp<double> : cylindricalWarp<float>;
            projectedImages.reserve(images.size());
            for (std::size_t index = 0; index < images.size(); ++index) {
                const double start = 0.14 + 0.10 * static_cast<double>(index) /
                    static_cast<double>(images.size());
                const double end = 0.14 + 0.10 * static_cast<double>(index + 1) /
                    static_cast<double>(images.size());
                projectedImages.push_back(warp(images[index], progress, index + 1, start, end));
            }
            sourceImages = &projectedImages;
        } else {
            progress.report(MosaicProgressStage::Projecting, 0.24, images.size());
        }

        const auto& workingImages = *sourceImages;
        std::size_t matchedPairs = 0;
        std::vector<std::size_t> order(workingImages.size());
        std::iota(order.begin(), order.end(), 0);
        const auto placements = options.alignment == MosaicAlignment::Auto
            ? automaticPlacements(workingImages, options, matchedPairs, order, progress)
            : manualPlacements(workingImages, options);
        if (options.alignment != MosaicAlignment::Auto) {
            progress.report(MosaicProgressStage::Aligning, 0.44, workingImages.size());
        }
        if (options.alignment == MosaicAlignment::Auto) {
            for (std::size_t i = 1; i < placements.size(); ++i) {
                if (placements[i].usedFallback)
                    return mosaicError("MosaicInsufficientOverlap", "Panel " + std::to_string(i + 1) +
                        " has no verified common stars connecting it to the first panel");
            }
        }
        auto result = composeMosaic(workingImages, placements, order, options, progress);
        result.usedAutoAlignment = options.alignment == MosaicAlignment::Auto && matchedPairs > 0;
        result.matchedPairs = matchedPairs;
        result.fallbackPanels = static_cast<std::size_t>(std::count_if(
            result.placements.begin(),
            result.placements.end(),
            [](const MosaicPlacement& placement) { return placement.usedFallback; }
        ));
        if (result.ok) {
            progress.report(MosaicProgressStage::Normalizing, 1.0);
        }
        return result;
    } catch (const std::bad_alloc&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic working set");
    } catch (const std::length_error&) {
        return mosaicError("MemoryAllocationFailed", "Unable to allocate the mosaic working set");
    }
}

} // namespace photonstack
