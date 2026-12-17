#pragma once
#include "photonstack/Core/TileLayout.hpp"
#include "photonstack/Stretch.hpp"
#include <array>
#include <optional>

namespace photonstack {
// Neutral takes linear scientific samples (including detector units).
// Spectral requires native linear RGB whose spectral calibration the
// caller has verified. It never derives a second stellar colour balance.
// Structure uses the input RGB ratios. SpectralStructure applies the same
// transfer to a verified SPCC input, retaining its distinct provenance.
// Auto and Unstretched take the historical display-normalized decoder output.
// Tagged FITS displays must use Saved to avoid a second display transfer.
enum class ReviewMode { Neutral, Auto, Unstretched, Saved, Spectral, Structure, SpectralStructure };
enum class ReviewCoverage { Keep, TrimFull };
// A saved editing branch is bound to its original display transfer.
enum class StructureTransfer : unsigned { Legacy = 2, Aperture = 3, Clarity = 4 };
inline constexpr auto currentStructureTransfer = StructureTransfer::Clarity;
struct ReviewDiagnostics {
    unsigned version = 2;
    ReviewMode appliedMode = ReviewMode::Auto;
    bool neutral = false, spatialSky = false, stretched = false;
    std::size_t skyCells = 0, references = 0, corrected = 0;
    float confidence = 0;
    std::array<float, 3> gain{1, 1, 1}, shiftX{}, shiftY{};
    double transferMilliseconds = 0, stretchMilliseconds = 0;
};
struct ReviewResult : StretchResult {
    ReviewDiagnostics diagnostics;
    // True if any alpha in the original full frame is nonfinite or below
    // 1 - 1e-6. Opaque RGBA and images without alpha report false.
    bool hasIncompleteCoverage = false;
    // Present only for TrimFull. Coordinates refer to the rendered full frame.
    std::optional<image::Region> coverageCrop;
};
class ReviewRenderer {
  public:
    // Takes ownership of a display copy. Never touches acquisition data or
    // writes intermediate files. Output precision is chosen by the caller.
    ReviewResult render(ImageBuffer image, ReviewMode mode, ReviewCoverage coverage = ReviewCoverage::Keep,
                        StructureTransfer transfer = currentStructureTransfer) const;
};
} // namespace photonstack
