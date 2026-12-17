#pragma once

#include "photonstack/ImageCodec.hpp"

namespace photonstack {

struct ScientificFitsExport {
    ImageWriteResult result;
    std::string wcs, unit;
    unsigned channels = 0;
};

// Only for immediate, unresampled scientific conversions. Never attach
// source coordinates to arbitrary edit results based on dimensions alone.
ScientificFitsExport writeSameGridFits(const ImageBuffer& decoded, const std::filesystem::path& source,
                                       const std::filesystem::path& output, bool debayer);

} // namespace photonstack
