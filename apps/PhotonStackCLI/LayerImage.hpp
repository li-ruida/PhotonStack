#pragma once

#include "photonstack/ImageBuffer.hpp"
#include <filesystem>
#include <string>

namespace photonstack::cli {

// A layer is display-referred. A mask is a weight map and must never be
// stretched to the range of this frame, including when it comes from FITS.
std::string layerImageExtension(const std::filesystem::path& path);
ImageBuffer readLayerImage(const std::filesystem::path& path, bool mask);

} // namespace photonstack::cli
