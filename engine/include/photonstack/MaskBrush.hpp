#pragma once

#include "photonstack/ImageBuffer.hpp"
#include <span>
#include <vector>

namespace photonstack {

enum class MaskBrushMode { Hide, Reveal };

struct MaskBrushPoint {
    double x, y; // Normalized image coordinates, origin at the top left.
};

struct MaskBrushStroke {
    MaskBrushMode mode;
    double diameterFraction; // Fraction of the shorter side, at least one pixel after scaling.
    double opacity;
    std::vector<MaskBrushPoint> points;
};

inline constexpr std::size_t maxMaskBrushStrokes = 65536;
inline constexpr std::size_t maxMaskBrushPoints = 1000000;

void validateMaskBrushSize(std::uint32_t width, std::uint32_t height);

// Converts display RGBA to an opaque 8-bit coverage mask. Draws in order,
// compositing the union of the segments of each stroke exactly once.
ImageBuffer renderMaskBrushStrokes(ImageBuffer mask, std::span<const MaskBrushStroke> strokes);

} // namespace photonstack
