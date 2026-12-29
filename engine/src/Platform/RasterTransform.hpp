#pragma once
#include "../StraightAlphaSampling.hpp"

namespace photonstack::raster {
// Apply EXIF orientation and the longest-edge limit in a single sampling pass.
inline void orientAndScale(ImageBuffer& image, unsigned orientation, unsigned limit) {
    const bool transpose = orientation >= 5 && orientation <= 8;
    const unsigned longest = std::max(image.width, image.height);
    const double scale = limit && limit < longest ? double(limit) / longest : 1;
    if (orientation == 1 && scale == 1)
        return;
    ImageBuffer out;
    out.width = std::max(1L, std::lround((transpose ? image.height : image.width) * scale));
    out.height = std::max(1L, std::lround((transpose ? image.width : image.height) * scale));
    out.sourceBitsPerChannel = image.sourceBitsPerChannel;
    out.colorEncoding = image.colorEncoding;
    out.pixels.resize(out.sampleCount());
    for (unsigned y = 0; y < out.height; ++y)
        for (unsigned x = 0; x < out.width; ++x) {
            double u = (x + .5) / out.width, v = (y + .5) / out.height;
            if (transpose)
                std::swap(u, v);
            if (orientation == 2 || orientation == 3 || orientation == 7 || orientation == 8)
                u = 1 - u;
            if (orientation == 3 || orientation == 4 || orientation == 6 || orientation == 7)
                v = 1 - v;
            detail::sampleBilinearPixel(image, float(u * image.width - .5), float(v * image.height - .5), true,
                                        out.pixels.data() + 4 * (std::size_t(y) * out.width + x));
        }
    image = std::move(out);
}
} // namespace photonstack::raster
