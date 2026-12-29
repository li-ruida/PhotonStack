#pragma once

#include "photonstack/ImageBuffer.hpp"
#include "photonstack/ParallelRanges.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace photonstack::detail::star_mask_display {

// Reference: Workspace+Export's display-normalized linear RGBA16 TIFF,
// decoded into a premultiplied sRGB16 CGContext on macOS 26.6.2 (25G83).
// This mapping applies only to the in-memory equivalent of that intermediate.
inline const auto& transfer() {
    static const auto codes = [] {
        std::array<std::uint16_t, 65536> result{};
        for (unsigned i = 0; i < result.size(); ++i) {
            const double x = i / 65535.;
            const double y = x <= .0031308 ? 12.92 * x : 1.055 * std::pow(x, 1. / 2.4) - .055;
            result[i] = static_cast<std::uint16_t>(y * 65535 + .5);
        }
        // A full linear ramp locates these 171 near-half-code differences
        // from the analytical curve. The sign is the direction of rounding.
        constexpr int corrections[] = {
            1312, 1642, 2542, 3207, 4591, 5180, 5234, -6116, 6195, 6527, 6801, -7147, 8576, 9003, 9948, 10062,
            10091, 10421, 10474, 10851, 11248, 11587, -11996, 12158, 12263, -13074, 13509, 13587, 14042, 14553,
            15094, -15184, -15250, -15404, 16725, 16764, 17053, 18141, 18714, 19427, -20269, -20354, 21099,
            21691, 21993, 22380, 22782, -22841, 22889, 23000, 23581, -23704, -23941, 24041, 24126, -25324,
            -26006, 27144, 27193, 27901, 28732, 29065, 29133, -29194, -29975, 30063, -30076, 30102, 30115,
            30196, 30711, 30875, 31302, 31453, -32264, 32822, -32994, 33139, 33217, 33467, 33624, 33732, 34138,
            -34152, 34644, 35497, 35816, -35824, -35872, 36201, 36459, 36822, 37505, 37602, 37917, 37960, 38836,
            -39019, 39189, 40201, -40773, 41124, -41209, -41543, 42627, 42806, 42893, 43410, 43837, 43846,
            43891, 43909, 44046, -44886, -44959, 45129, 45540, 45691, 46042, 46469, 46523, -47743, 48067, 48086,
            49114, 49840, 50412, 50582, 50627, 51360, 51609, 51821, 52131, 52979, 53904, 55204, 55923, 56322,
            56347, 56372, 56543, 56821, 56932, -56997, 57083, 57188, 57626, 57869, -58102, 58172, 58444, 59548,
            59977, 60124, 60525, 60725, 60945, 61065, -61347, 62063, -62456, 62560, 62622, 63816, 63946, 64463,
            -64745, 64806, -64858, 64996, 65141
        };
        for (int i : corrections) result[std::abs(i)] += i > 0 ? 1 : -1;
        return result;
    }();
    return codes;
}

// Fixed-point unpremultiplication for partial coverage. The five reciprocal
// adjustments preserve native rounding at ties. Exhaustively checked over
// 0 <= component <= alpha <= 65535 after conversion and reassociation.
inline std::uint64_t reciprocal(unsigned alpha) {
    constexpr auto unit = std::uint64_t{1} << 32;
    const auto q = unit / alpha;
    const auto rem = unit % alpha;
    const bool tie = alpha == 43621 || alpha == 45083 || alpha == 48590 || alpha == 49750 || alpha == 49981;
    return q * 65535 + ((rem * q) >> 16) - tie;
}

inline void apply(ImageBuffer& image) {
    const auto& codes = transfer();
    auto* pixels = image.pixels.data();
    detail::parallelRanges(image.pixelCount(), 16384, [&](std::size_t begin, std::size_t end) {
        const auto unit = [](float v) { return std::isfinite(v) ? std::clamp(v, 0.F, 1.F) : 0.F; };
        const auto code = [](float v) { return static_cast<unsigned>(std::fma(v, 65535.F, .5F)); };
        for (auto i = begin; i < end; ++i) {
            auto* p = pixels + 4 * i;
            const float coverage = unit(p[3]);
            const auto a = code(coverage);
            p[3] = float(a) / 65535.F;
            if (a == 0) {
                p[0] = p[1] = p[2] = 0;
                continue;
            }
            const auto scale = a < 65535 ? reciprocal(a) : 0;
            for (int c = 0; c < 3; ++c) {
                const auto v = code(unit(p[c]) * coverage);
                if (a == 65535) {
                    p[c] = float(codes[v]) / 65535.F;
                } else {
                    const auto straight = (v * scale + 0x80010000ULL) >> 32;
                    const auto associated = (codes[straight] * a + 32767) / 65535;
                    p[c] = std::clamp((float(associated) / 65535.F) / p[3], 0.F, 1.F);
                }
            }
        }
    });
    image.colorEncoding = ColorEncoding::SRGB;
}

} // namespace photonstack::detail::star_mask_display
