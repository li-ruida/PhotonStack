#pragma once

#include "photonstack/SkyProjection.hpp"
#include "photonstack/MosaicDiagnostics.hpp"
#include <cstdint>
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <vector>

#include "photonstack/ImageBuffer.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/Registration.hpp"

namespace photonstack {

enum class MosaicProjection {
    Planar,
    Cylindrical,
    CylindricalPrecise,
};

enum class MosaicLayout {
    Horizontal,
    Grid,
};

enum class MosaicAlignment {
    Manual,
    Auto,
    Wcs,
};

enum class MosaicBlendMode {
    Average,
    Feather,
    Multiband,
};

enum class MosaicTransformModel {
    Manual,
    Translation,
    Similarity,
    Affine,
    Wcs,
};

enum class MosaicProgressStage {
    Reading,
    Resizing,
    Projecting,
    Aligning,
    ExposureMatching,
    Blending,
    Normalizing,
};

struct MosaicProgress {
    MosaicProgressStage stage = MosaicProgressStage::Reading;
    double progress = 0.0;
    std::size_t panel = 0;
    std::size_t panelCount = 0;
    std::uint32_t row = 0;
    std::uint32_t rowCount = 0;
    std::size_t level = 0;
    std::size_t levelCount = 0;
};

using MosaicProgressCallback = std::function<void(const MosaicProgress&)>;

struct MosaicResidualKnot {
    float position, x, y;
    // Optional transverse derivative, limited to the overlap and a small guard band.
    float slopeX = 0, slopeY = 0, crossMin = 0, crossMax = 0;
};

struct MosaicPlacement {
    std::optional<SkyProjection> sky;
    // Piecewise-linear residual in canvas pixels along the common sky strip.
    std::vector<MosaicResidualKnot> residuals;
    bool residualAlongY = true;
    // Normalized output coordinates, measured from the top left at pixel centers.
    std::vector<std::array<float, 2>> alignmentStars;
    float x = 0.0F;
    float y = 0.0F;
    float a = 1.0F;
    float b = 0.0F;
    float c = 0.0F;
    float d = 1.0F;
    float dx = 0.0F;
    float dy = 0.0F;
    std::size_t matches = 0;
    std::size_t referenceCount = 0;
    MosaicTransformModel transformModel = MosaicTransformModel::Manual;
    bool autoAligned = false;
    bool usedFallback = false;
    bool usedReducedModel = false;
    bool usedCoarseAlignment = false;
};

struct MosaicOptions {
    std::uint32_t overlapPixels = 0;
    MosaicProjection projection = MosaicProjection::Planar;
    MosaicLayout layout = MosaicLayout::Horizontal;
    MosaicAlignment alignment = MosaicAlignment::Manual;
    MosaicBlendMode blendMode = MosaicBlendMode::Feather;
    bool exposureMatching = true;
    bool seamDiagnostics = true;
    std::uint32_t columns = 1;
    std::uint32_t previewWidth = 0;
    // Keep 2160-wide camera panels at native resolution; avoid a near-1:1
    // copy of every panel solely for star detection.
    std::uint32_t alignmentWidth = 2304;
    FitsDecodeMode fitsDecodeMode = FitsDecodeMode::Scientific;
    RegistrationOptions registration;
    MosaicProgressCallback progress;
    // Replays of recipes recorded before spatial matching set this to false.
    bool adaptiveBackground = true;
};

struct MosaicResult {
    bool ok = false;
    ImageBuffer image;
    std::optional<TanGrid> outputGrid;
    std::optional<MosaicSeamDiagnostics> seams;
    std::optional<double> wcsMedian, wcsP95; // full resolution reference pixels
    std::vector<MosaicPlacement> placements;
    bool usedAutoAlignment = false;
    std::size_t matchedPairs = 0;
    std::size_t fallbackPanels = 0;
    bool exposureMatched = false;
    MosaicBlendMode blendMode = MosaicBlendMode::Feather;
    std::string errorCode;
    std::string message;
};

class MosaicBuilder {
  public:
    MosaicResult stitchHorizontal(const std::vector<std::filesystem::path>& inputs,
                                  const MosaicOptions& options = {}) const;
    MosaicResult stitchHorizontal(const std::vector<ImageBuffer>& images, const MosaicOptions& options = {}) const;
};

} // namespace photonstack
