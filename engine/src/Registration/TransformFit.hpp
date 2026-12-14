#pragma once
#include "photonstack/Registration.hpp"
#include <array>
#include <vector>

namespace photonstack::registration {

inline constexpr std::size_t kPolynomialFitTermCount = 6;

struct MatchedStarPair {
    Star reference;
    Star moving;
    std::size_t referenceIndex = 0;
};

struct AffineFit {
    bool ok = false;
    AffineTransform transform;
    float rms = 0.0F;
};

struct SimilarityFit {
    bool ok = false;
    SimilarityTransform transform;
    AffineTransform affine;
    float rms = 0.0F;
};

struct ProjectiveFit {
    bool ok = false;
    ProjectiveTransform transform;
    float rms = 0.0F;
};

struct PolynomialCorrectionFit {
    bool ok = false;
    std::array<float, DistortionTransform::polynomialTermCount> dx = {};
    std::array<float, DistortionTransform::polynomialTermCount> dy = {};
    float rms = 0.0F;
};

bool solveLinearSystem(std::vector<std::vector<double>>& matrix, std::vector<double>& out);
float affineResidual(const MatchedStarPair& pair, const AffineTransform& transform);
float similarityResidual(const MatchedStarPair& pair, const SimilarityTransform& transform);
Star applySimilarityToStar(const Star& star, SimilarityTransform transform);
std::pair<float, float> inverseSimilarityPoint(float x, float y, SimilarityTransform transform);
Star applyProjectiveToStar(const Star& star, ProjectiveTransform transform);
float projectiveResidual(const MatchedStarPair& pair, const ProjectiveTransform& transform);
std::pair<float, float> inverseProjectivePoint(float x, float y, ProjectiveTransform t);
void multiply3x3(const double left[3][3], const double right[3][3], double output[3][3]);
SimilarityFit fitSimilarityTransform(const std::vector<MatchedStarPair>& pairs, const std::vector<std::size_t>& indices);
AffineFit fitAffineTransform(const std::vector<MatchedStarPair>& pairs, const std::vector<std::size_t>& indices);
bool plausibleAffineTransform(const AffineTransform& transform);
AffineFit fitAffineTransformRansac(
    const std::vector<MatchedStarPair>& pairs,
    std::size_t requiredMatches,
    float matchTolerance,
    std::vector<std::size_t>& inliers
);
ProjectiveFit fitProjectiveTransform(const std::vector<MatchedStarPair>& pairs,
                                     const std::vector<std::size_t>& indices);
ProjectiveFit fitProjectiveTransformRobust(const std::vector<MatchedStarPair>& pairs, std::size_t requiredMatches,
                                           float matchTolerance, std::vector<std::size_t>& inliers);
PolynomialCorrectionFit fitPolynomialCorrection(const std::vector<MatchedStarPair>& pairs,
                                                const std::vector<std::size_t>& indices,
                                                const DistortionTransform& transform,
                                                std::uint32_t width,
                                                std::uint32_t height,
                                                std::size_t termCount = kPolynomialFitTermCount);
PolynomialCorrectionFit fitPolynomialCorrectionRobust(const std::vector<MatchedStarPair>& pairs,
                                                      const DistortionTransform& transform,
                                                      std::uint32_t width,
                                                      std::uint32_t height,
                                                      std::size_t requiredMatches,
                                                      float matchTolerance,
                                                      std::vector<std::size_t>& inliers);
void populateSimilaritySummary(RegistrationResult& result, const AffineTransform& affine);

} // namespace photonstack::registration
