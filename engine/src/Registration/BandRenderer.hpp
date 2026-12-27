#pragma once
#include "photonstack/Registration.hpp"
#include <functional>
#include <span>
#include <variant>

namespace photonstack::detail {
// The source remains native and immutable. Bands contain complete output rows
// in increasing order and are valid only during the callback.
using BandTransform = std::variant<Translation, SimilarityTransform, AffineTransform>;
using RegistrationBandConsumer = std::function<bool(std::span<const float>)>;
using RegistrationBandSource = std::function<bool(unsigned overlap, const std::function<bool(const ImageBuffer&)>&)>;
bool renderRegistrationBands(const ImageBuffer&, BandTransform, RegistrationInterpolation,
                             ComputeBackend, const RegistrationBandConsumer&);

// A forward-only RGBA source delivers up to 512 new rows plus the requested
// leading overlap. Source buffers remain valid through the callback.
// A declined pass may have delivered a prefix. Only publish on success.
bool renderRegistrationRegions(unsigned width, unsigned height, BandTransform, RegistrationInterpolation,
                               ComputeBackend, const RegistrationBandSource&, const RegistrationBandConsumer&);
} // namespace photonstack::detail
