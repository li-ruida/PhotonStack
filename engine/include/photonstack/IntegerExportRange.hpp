#pragma once

#include "photonstack/ImageCodec.hpp"

namespace photonstack {

// A pixel counts once for clipping even if multiple RGB components clip.
// Near black/white mean all RGB codes are within one 8-bit step of the
// endpoint, after the encoder's transfer, alpha handling and quantization.
struct IntegerExportRange {
    std::uint64_t total = 0, covered = 0, partial = 0, clipped = 0;
    std::uint64_t visible = 0, nearBlack = 0, nearWhite = 0;
    std::array<std::uint64_t, 3> below{}, above{};

    bool needsConfirmation() const {
        return clipped || !visible || nearBlack >= .99 * visible || nearWhite >= .99 * visible;
    }
};

IntegerExportRange measureIntegerExport(const ImageBuffer& image, const std::filesystem::path& path,
                                        const ImageWriteOptions& options);
} // namespace photonstack
