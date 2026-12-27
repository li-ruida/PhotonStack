#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "photonstack/ImageBuffer.hpp"
#include "photonstack/StarDetector.hpp"

namespace photonstack {
namespace detail { struct ReferenceCatalogCache; class MovingStarCatalog; }

struct Translation {
    float dx = 0.0F;
    float dy = 0.0F;
};

struct SimilarityTransform {
    float scale = 1.0F;
    float rotationRadians = 0.0F;
    float dx = 0.0F;
    float dy = 0.0F;
};

struct AffineTransform {
    float a = 1.0F;
    float b = 0.0F;
    float c = 0.0F;
    float d = 1.0F;
    float dx = 0.0F;
    float dy = 0.0F;
};

struct ProjectiveTransform {
    float h00 = 1.0F;
    float h01 = 0.0F;
    float h02 = 0.0F;
    float h10 = 0.0F;
    float h11 = 1.0F;
    float h12 = 0.0F;
    float h20 = 0.0F;
    float h21 = 0.0F;
    float h22 = 1.0F;
};

struct LocalAlignmentControlPoint {
    float x = 0.0F;
    float y = 0.0F;
    float dx = 0.0F;
    float dy = 0.0F;
};

struct DistortionTransform {
    static constexpr std::size_t polynomialTermCount = 10;

    SimilarityTransform global;
    ProjectiveTransform projective;
    bool useProjective = false;
    std::array<float, polynomialTermCount> polynomialDx = {};
    std::array<float, polynomialTermCount> polynomialDy = {};
    bool usePolynomial = false;
    std::vector<LocalAlignmentControlPoint> controlPoints;
    float influenceRadius = 256.0F;
};

enum class RegistrationInterpolation { Bilinear, Bicubic };

struct RegistrationOptions {
    StarDetectionOptions starDetection;
    // Similarity searches may use a wider radius for initial correspondence,
    // but final fit residuals are bounded by max(2 * matchTolerance, 2.5 px).
    float matchTolerance = 3.0F;
    std::size_t minimumMatches = 3;
    bool similarityFallbackToTranslation = true;
    // Refine coarse similarity matches with native-pixel PSF centers. With
    // estimateAffine, adopt affine geometry only after cross-validation.
    bool refineSimilarityCentroids = false;
    bool collectAlignmentStars = false;
};

struct FieldConfidence {
    static constexpr int columns = 12, rows = 8;
    std::array<float, columns * rows> values;
    FieldConfidence() { values.fill(1.F); }
};

struct DistortionValidation {
    std::size_t stars = 0;
    std::size_t edgeStars = 0;
    float p90 = 0;
    float edgeP90 = 0;
    std::size_t patches = 0;
    std::size_t edgePatches = 0;
    float patchAgreement = 0;
    float edgePatchAgreement = 0;
    FieldConfidence confidence;
    float patchError = 0, edgePatchError = 0;
    bool refined = false;
};

struct RegistrationResult {
    bool ok = false;
    Translation translation;
    SimilarityTransform transform;
    AffineTransform affine;
    std::size_t matches = 0;
    std::size_t detectedReferenceStars = 0;
    std::size_t detectedMovingStars = 0;
    float inlierRatio = 0.0F;
    bool usedFallback = false;
    std::vector<std::array<float, 2>> alignedMovingStars;
    bool usedCentroidRefinement = false;
    float centroidRefinementRms = 0.0F;
    bool usedCentroidAffine = false;
    // Held-out clipped MSE ratio; -1 means model comparison was unavailable.
    float centroidAffineValidationRatio = -1.0F;
    // All native pairs used during refinement (including fit outliers), in
    // [reference x,y, moving x,y] order, to allow independent validation stars.
    std::vector<std::array<float, 4>> centroidRefinementPairs;
    DistortionValidation distortionValidation;
    std::string errorCode;
    std::string message;
};

// Owns the exact image and detection options used to prepare the star list.
// Multiple moving frames may match this reference concurrently.
class PreparedRegistrationReference {
  public:
    PreparedRegistrationReference(PreparedRegistrationReference&&) = default;
    PreparedRegistrationReference& operator=(PreparedRegistrationReference&&) = default;
    const ImageBuffer& image() const { return image_; }
    // Only after all readers of this prepared reference have joined.
    ImageBuffer takeImage() && { return std::move(image_); }

  private:
    friend class Registration;
    friend class detail::MovingStarCatalog;
    PreparedRegistrationReference() = default;
    ImageBuffer image_;
    RegistrationOptions options_;
    StarDetectionResult detection_;
    std::shared_ptr<detail::ReferenceCatalogCache> catalogCache_;
    std::size_t detectionLimit_ = 0;
};

// Coordinates must be strictly increasing and in bounds on each axis. The
// compact image at (i,j) equals the full warp at (columns[i],rows[j]).
// Row consumers receive the packed row index j.
struct RegistrationPixelGrid {
    std::vector<std::uint32_t> columns, rows;
};

// The sample pointer remains valid only for the duration of each callback.
using RegistrationRowConsumer = std::function<bool(std::uint32_t row, const float* samples, std::size_t sampleCount)>;
// Coordinates are emitted as interleaved target x/y pairs for each source pixel in the row.
using RegistrationCoordinateConsumer =
    std::function<bool(std::uint32_t row, const float* coordinates, std::size_t coordinateCount)>;

enum class ComputeBackend { Automatic, CPU, Metal };

class Registration {
  public:
    explicit Registration(RegistrationInterpolation interpolation = RegistrationInterpolation::Bilinear,
                          ComputeBackend backend = ComputeBackend::CPU)
        : interpolation_(interpolation), backend_(backend) {}
    // forDistortion also prepares the denser local star list. Preparation
    // errors are reported on matching, like the single-image-pair overloads.
    PreparedRegistrationReference prepareReference(ImageBuffer&& reference, const RegistrationOptions& options,
                                                    bool forDistortion = false) const;
    // Native centroids in reference x/y, moving x/y order for valid, coarsely aligned panels.
    static std::vector<std::array<float, 4>> overlapCentroids(const ImageBuffer& reference, const ImageBuffer& moving,
                                            const AffineTransform& seed);
    static RegistrationResult refineOverlapAffine(const ImageBuffer& reference, const ImageBuffer& moving,
        const AffineTransform& seed, const std::vector<std::array<float, 4>>& centroids, std::size_t minimumMatches);
    RegistrationResult estimateTranslation(const PreparedRegistrationReference& reference, const ImageBuffer& moving) const;
    RegistrationResult estimateSimilarity(const PreparedRegistrationReference& reference, const ImageBuffer& moving) const;
    RegistrationResult estimateAffine(const PreparedRegistrationReference& reference, const ImageBuffer& moving) const;
    RegistrationResult estimateDistortion(const PreparedRegistrationReference& reference, const ImageBuffer& moving,
                                          DistortionTransform& transform) const;
    RegistrationResult estimateTranslation(const ImageBuffer& reference, const ImageBuffer& moving,
                                           const RegistrationOptions& options = {}) const;
    RegistrationResult estimateSimilarity(const ImageBuffer& reference, const ImageBuffer& moving,
                                          const RegistrationOptions& options = {}) const;
    RegistrationResult estimateAffine(const ImageBuffer& reference, const ImageBuffer& moving,
                                      const RegistrationOptions& options = {}) const;
    RegistrationResult estimateDistortion(const ImageBuffer& reference, const ImageBuffer& moving,
                                          DistortionTransform& transform,
                                          const RegistrationOptions& options = {}) const;
    ImageBuffer applyTranslation(const ImageBuffer& image, Translation translation,
                                 const RegistrationPixelGrid* grid = nullptr) const;
    ImageBuffer applySimilarity(const ImageBuffer& image, SimilarityTransform transform,
                                const RegistrationPixelGrid* grid = nullptr) const;
    ImageBuffer applyAffine(const ImageBuffer& image, AffineTransform transform,
                            const RegistrationPixelGrid* grid = nullptr) const;
    ImageBuffer applyDistortion(const ImageBuffer& image, const DistortionTransform& transform,
                                const RegistrationPixelGrid* grid = nullptr) const;
    bool renderTranslationRows(const ImageBuffer& image, Translation translation,
                               const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid = nullptr) const;
    bool renderSimilarityRows(const ImageBuffer& image, SimilarityTransform transform,
                              const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid = nullptr) const;
    bool renderAffineRows(const ImageBuffer& image, AffineTransform transform,
                          const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid = nullptr) const;
    bool renderDistortionRows(const ImageBuffer& image, const DistortionTransform& transform,
                              const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid = nullptr) const;
    bool renderDistortionForwardRows(const ImageBuffer& image, const DistortionTransform& transform,
                                     const RegistrationCoordinateConsumer& consumer) const;

  private:
    RegistrationInterpolation interpolation_;
    ComputeBackend backend_;
};

} // namespace photonstack
