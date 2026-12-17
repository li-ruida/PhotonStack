#pragma once

#include "photonstack/ImageBuffer.hpp"
#include <array>
#include <cstddef>
#include <string>

namespace photonstack {
enum class AstroToneCurve { Rational, Asinh };

struct AstroDevelopOptions {
    bool stellarBalance = true;
    std::array<float, 3> gains = {1, 1, 1};
    float background = 0.025F;
    // Per-channel sky-reference quantile. Lower values retain diffuse signal
    // that a whole-frame median can mistake for sky. Remove gradients first;
    // this is a display black-point control, not a measured sky calibration.
    // 0.5 preserves historical rendering and recipe replay.
    float skyPercentile = 0.5F;
    // Half-response in input physical units; zero estimates it from the scene.
    float toneScale = 0.0F;
    float brightness = 1.0F;
    float saturation = 1.0F;
    // Display-only neutralization of color below three robust sky-noise sigmas.
    // Zero bypasses; the luminance transfer and scientific master are unchanged.
    float shadowNeutralization = 0.0F;
    // Redistribute stellar chroma without smoothing luminance; zero bypasses.
    float starColorCleanup = 0.0F;
    float starExposure = 1.0F; // Linear stellar flux multiplier, 0.05...1.
    // Display-mapped local-background-subtracted stellar peak at which
    // attenuation begins, ramping smoothly to full strength at white.
    // Zero preserves attenuation of all detected stars.
    float starPeakThreshold = 0.0F;
    AstroToneCurve toneCurve = AstroToneCurve::Rational;
    float whitePoint = 0; // Asinh normalization in physical units, zero estimates it.
    // Mix calibrated RGB in linear display light. False replays the earlier sRGB-code transfer.
    bool linearDisplayColor = true;
    // Optional display-only S curve. Zero preserves previous recipes.
    float skyContrast = 0;
    bool operator==(const AstroDevelopOptions&) const = default;
};
struct AstroDevelopResult {
    bool ok = false;
    ImageBuffer image;
    std::array<float, 3> gains = {1, 1, 1};
    std::array<float, 3> sky = {};
    std::size_t calibrationStars = 0;
    std::size_t adjustedStars = 0;
    std::size_t colorCleanedStars = 0;
    float toneScale = 0;
    float whitePoint = 0;
    double shadowNoise = 0;
    // Display-domain counts before export quantization; exclude masked pixels.
    // Near black: all RGB <= 1/255; near white: all RGB >= 0.995.
    // These describe rendering, not acquisition clipping or a quality grade.
    std::size_t displayPixels = 0, nearBlackPixels = 0, nearWhitePixels = 0;
    std::string errorCode;
    std::string message;
};
class AstroDevelop {
  public:
    // Statistical stellar white balance, not catalog-based photometric calibration.
    // Optional same-geometry linear reference supplies sky, stellar gains,
    // noise and tone statistics only. Pixels still come from the input. Use
    // matching units/calibration/crop and identical options for before/after
    // denoise comparisons. Local star operations are still input-dependent;
    // disable those for a strictly pointwise shared transfer.
    AstroDevelopResult apply(const ImageBuffer&, const AstroDevelopOptions& = {},
                             const ImageBuffer* statisticsReference = nullptr) const;
};
} // namespace photonstack
