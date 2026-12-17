#pragma once

#include "TransformFit.hpp"
#include <optional>
#include <span>

namespace photonstack::registration {

struct WideFieldFit {
    DistortionTransform transform;
    std::size_t matches = 0;
    DistortionValidation validation;
    std::vector<MatchedStarPair> heldOut;
};

WideFieldFit fitWideField(std::span<const Star> reference, std::span<const Star> moving,
                          std::uint32_t width, std::uint32_t height, const DistortionTransform& seed);
std::optional<DistortionTransform> bootstrapWideField(const ImageBuffer& reference, const ImageBuffer& moving,
                                                     SimilarityTransform seed);
void refinePatches(const ImageBuffer& reference, const ImageBuffer& moving, std::span<const Star> stars,
                   WideFieldFit& fit);
void validateDistortionPatches(const ImageBuffer& reference, const ImageBuffer& moving,
                               std::span<const Star> stars, const DistortionTransform& transform,
                               DistortionValidation& validation, std::span<const MatchedStarPair> heldOut = {});
std::vector<std::pair<float, float>> distortionSourcePositions(const DistortionTransform& transform,
    std::uint32_t width, std::uint32_t height, std::span<const MatchedStarPair> pairs);

} // namespace photonstack::registration
