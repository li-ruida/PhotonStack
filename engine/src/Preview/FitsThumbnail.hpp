#pragma once

#include "photonstack/ImageCodec.hpp"

namespace photonstack::preview {
// Read a display-normalized, bilinear FITS preview. Non-eligible inputs
// use the ordinary decoder. Original dimensions are reported in both cases.
struct FitsThumbnail {
    std::uint32_t width;
    std::uint32_t sourceWidth = 0, sourceHeight = 0;
};

ImageReadResult readFitsThumbnail(const std::filesystem::path&, FitsThumbnail&,
                                  const FitsDecodeOptions& = {.debayer = true});
} // namespace photonstack::preview
