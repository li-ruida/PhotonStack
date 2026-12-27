#pragma once

#include <filesystem>

#include "photonstack/ImageCodec.hpp"

namespace photonstack {

namespace raster { struct RawBands; }
ImageReadResult decodeAppleRawFloat(const std::filesystem::path& path, const RawDecodeOptions& options,
                                    const raster::RawBands* bands);

} // namespace photonstack
