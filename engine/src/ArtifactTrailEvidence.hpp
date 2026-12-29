#pragma once

#include "photonstack/ArtifactTrailRemover.hpp"
#include <algorithm>
#include <cmath>

namespace photonstack::detail::artifacts {

// Detection and removal sample the same light, color and local background
// evidence. Keep the rounding and boundary behavior identical in both passes.
inline float luminanceAt(const ImageBuffer& image, std::size_t pixel) {
    const auto offset = pixel * image.channels;
    if (image.channels < 3) {
        return image.pixels[offset];
    }
    return image.pixels[offset] * 0.2126F + image.pixels[offset + 1] * 0.7152F + image.pixels[offset + 2] * 0.0722F;
}

inline float colorVarianceAt(const ImageBuffer& image, std::size_t pixel) {
    if (image.channels < 3) {
        return 0.0F;
    }
    const auto offset = pixel * image.channels;
    const float mean = (image.pixels[offset] + image.pixels[offset + 1] + image.pixels[offset + 2]) / 3.0F;
    const float dr = image.pixels[offset] - mean;
    const float dg = image.pixels[offset + 1] - mean;
    const float db = image.pixels[offset + 2] - mean;
    return (dr * dr + dg * dg + db * db) / 3.0F;
}

inline float warmExcessAt(const ImageBuffer& image, std::size_t pixel) {
    if (image.channels < 3) {
        return 0.0F;
    }
    const auto offset = pixel * image.channels;
    return std::max(0.0F, image.pixels[offset] - (image.pixels[offset + 1] + image.pixels[offset + 2]) * 0.5F);
}

inline float navigationLightScoreAt(const ImageBuffer& image, std::size_t pixel) {
    if (image.channels < 3) {
        return 0.0F;
    }
    const auto offset = pixel * image.channels;
    const float red = image.pixels[offset];
    const float green = image.pixels[offset + 1];
    const float blue = image.pixels[offset + 2];
    const float redOrAmber = std::max(0.0F, red - std::max(green, blue) * 1.15F);
    const float greenBeacon = std::max(0.0F, green - std::max(red, blue) * 1.15F);
    const float blueBeacon = std::max(0.0F, blue - std::max(red, green) * 1.12F);
    const float cyanBeacon = std::max(0.0F, std::min(green, blue) - red * 1.20F);
    const float amber = std::max(0.0F, std::min(red, green) - blue * 1.25F);
    return std::max({redOrAmber, greenBeacon * 0.85F, blueBeacon * 0.65F}) + cyanBeacon * 0.35F + amber * 0.35F;
}

inline float centerY(const ArtifactTrail& trail) {
    return (trail.y1 + trail.y2) * 0.5F;
}

inline float luminanceNearest(const std::vector<float>& luminance, std::uint32_t width, std::uint32_t height, float x,
                              float y) {
    const auto ix = static_cast<std::int32_t>(std::round(x));
    const auto iy = static_cast<std::int32_t>(std::round(y));
    if (ix < 0 || iy < 0 || ix >= static_cast<std::int32_t>(width) || iy >= static_cast<std::int32_t>(height)) {
        return 0.0F;
    }
    return luminance[static_cast<std::size_t>(static_cast<std::uint32_t>(iy)) * width + static_cast<std::uint32_t>(ix)];
}

inline std::size_t nearestPixelIndex(const ImageBuffer& image, float x, float y) {
    const auto ix = std::clamp(static_cast<std::int32_t>(std::round(x)), 0, static_cast<std::int32_t>(image.width) - 1);
    const auto iy =
        std::clamp(static_cast<std::int32_t>(std::round(y)), 0, static_cast<std::int32_t>(image.height) - 1);
    return static_cast<std::size_t>(static_cast<std::uint32_t>(iy)) * image.width + static_cast<std::uint32_t>(ix);
}

inline float lineSupportScore(const std::vector<float>& luminance, const ImageBuffer& image, float x, float y,
                              float normalX, float normalY) {
    const float center = (luminanceNearest(luminance, image.width, image.height, x - normalX, y - normalY) +
                          luminanceNearest(luminance, image.width, image.height, x, y) +
                          luminanceNearest(luminance, image.width, image.height, x + normalX, y + normalY)) /
                         3.0F;
    const float sideA =
        (luminanceNearest(luminance, image.width, image.height, x + normalX * 5.0F, y + normalY * 5.0F) +
         luminanceNearest(luminance, image.width, image.height, x + normalX * 7.0F, y + normalY * 7.0F)) *
        0.5F;
    const float sideB =
        (luminanceNearest(luminance, image.width, image.height, x - normalX * 5.0F, y - normalY * 5.0F) +
         luminanceNearest(luminance, image.width, image.height, x - normalX * 7.0F, y - normalY * 7.0F)) *
        0.5F;
    return center - std::max(sideA, sideB);
}

inline float artifactLineSupportScore(const std::vector<float>& luminance, const ImageBuffer& image, float x, float y,
                                      float normalX, float normalY) {
    const auto pixel = nearestPixelIndex(image, x, y);
    return lineSupportScore(luminance, image, x, y, normalX, normalY) + warmExcessAt(image, pixel) * 0.85F +
           colorVarianceAt(image, pixel) * 0.35F;
}

inline float localDottedPointScore(const ArtifactTrail& trail, const std::vector<float>& luminance,
                                   const ImageBuffer& image, float x, float y) {
    if (x < 2.0F || y < 2.0F || x >= static_cast<float>(image.width - 2) || y >= static_cast<float>(image.height - 2)) {
        return 0.0F;
    }

    const auto pixel = nearestPixelIndex(image, x, y);
    const float center = luminance[pixel];
    float backgroundSum = 0.0F;
    std::size_t backgroundCount = 0;
    const float unitX = std::cos(trail.angleRadians);
    const float unitY = std::sin(trail.angleRadians);
    const float normalX = -unitY;
    const float normalY = unitX;
    for (float distance : {6.0F, 10.0F, 15.0F}) {
        backgroundSum +=
            luminanceNearest(luminance, image.width, image.height, x + normalX * distance, y + normalY * distance);
        backgroundSum +=
            luminanceNearest(luminance, image.width, image.height, x - normalX * distance, y - normalY * distance);
        backgroundSum +=
            luminanceNearest(luminance, image.width, image.height, x + unitX * distance, y + unitY * distance);
        backgroundSum +=
            luminanceNearest(luminance, image.width, image.height, x - unitX * distance, y - unitY * distance);
        backgroundCount += 4;
    }
    const float background = backgroundSum / static_cast<float>(std::max<std::size_t>(1, backgroundCount));
    const float pointContrast = center - background;
    const float color = navigationLightScoreAt(image, pixel) + warmExcessAt(image, pixel) * 2.8F +
                        std::sqrt(std::max(0.0F, colorVarianceAt(image, pixel))) * 0.16F;
    return std::max(0.0F, pointContrast) + color * 0.62F;
}

} // namespace photonstack::detail::artifacts
