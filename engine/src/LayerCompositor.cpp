#include "photonstack/LayerCompositor.hpp"
#include "photonstack/ParallelRanges.hpp"

#include <cmath>
#include <stdexcept>
#include <utility>
#include <vector>

namespace photonstack {
namespace {

void validate(const ImageBuffer& image) {
    if (image.empty() || image.channels != 4 || image.format != PixelFormat::Float32RGBA ||
        image.pixels.size() != image.sampleCount() || image.colorEncoding != ColorEncoding::SRGB)
        throw std::invalid_argument("Expected a display RGBA layer or mask");
    detail::parallelRanges(image.sampleCount(), 131072, [&](std::size_t first, std::size_t last) {
        for (auto i = first; i < last; ++i)
            if (!(image.pixels[i] >= 0 && image.pixels[i] <= 1))
                throw std::invalid_argument("Display samples and mask weights must be finite and in [0, 1]");
    });
}

double blend(LayerBlend mode, double back, double front) {
    switch (mode) {
    case LayerBlend::Normal: return front;
    case LayerBlend::Lighten: return std::max(back, front);
    case LayerBlend::Multiply: return back * front;
    case LayerBlend::Screen: return std::fma(1 - back, front, back);
    case LayerBlend::Overlay: return back <= .5 ? 2 * back * front : std::fma(-2 * (1 - back), 1 - front, 1.);
    }
    throw std::invalid_argument("Unknown layer blend mode");
}

void over(float* dst, const float* src, double alpha, LayerBlend mode) {
    if (alpha == 0) return;
    const double background = dst[3];
    const double remaining = background * (1 - alpha);
    const double total = alpha + remaining;
    for (int c = 0; c < 3; ++c) {
        const double front = src[c], back = dst[c];
        const double mixed = mode == LayerBlend::Normal ? front :
            std::fma(background, blend(mode, back, front) - front, front);
        dst[c] = static_cast<float>(std::fma(remaining, back, alpha * mixed) / total);
    }
    dst[3] = static_cast<float>(total);
}

// CIBlendWithMask samples green over opaque black, including the mask's
// own coverage. Interpolate the associated signal at layer pixel centers.
double maskValue(const ImageBuffer& mask, std::size_t x, std::size_t y, unsigned w, unsigned h) {
    auto sample = [&](std::size_t u, std::size_t v) {
        const auto* m = mask.pixels.data() + 4 * (v * mask.width + u);
        return double(m[1]) * m[3];
    };
    if (w == mask.width && h == mask.height) return sample(x, y);
    const auto coordinate = [](std::size_t i, unsigned src, unsigned dst) {
        return std::clamp((i + .5) * src / dst - .5, 0., double(src - 1));
    };
    const auto u = coordinate(x, mask.width, w), v = coordinate(y, mask.height, h);
    const auto left = std::size_t(u), top = std::size_t(v);
    const auto right = std::min(left + 1, std::size_t(mask.width - 1));
    const auto bottom = std::min(top + 1, std::size_t(mask.height - 1));
    const auto row = [&](std::size_t j) {
        const auto a = sample(left, j);
        return std::fma(u - left, sample(right, j) - a, a);
    };
    const auto a = row(top);
    return std::fma(v - top, row(bottom) - a, a);
}

// Separable Gaussian with replicated edges. Each worker writes complete
// rows. Keep the reduction order independent of the worker count.
void featherMask(std::vector<double>& mask, std::size_t w, std::size_t h, double sigma) {
    const auto radius = std::size_t(std::ceil(6 * sigma));
    std::vector<double> kernel(radius + 1, 1);
    double weight = 1;
    for (std::size_t k = 1; k <= radius; ++k) {
        const double t = k / sigma;
        kernel[k] = std::exp(-.5 * t * t);
        weight += 2 * kernel[k];
    }
    std::vector<double> temp(mask.size());
    for (const bool vertical : {false, true}) {
        detail::parallelRanges(h, 1, [&](std::size_t first, std::size_t last) {
            for (auto y = first; y < last; ++y) {
                const auto* row = mask.data() + y * w;
                auto* out = temp.data() + y * w;
                std::copy_n(row, w, out);
                for (std::size_t k = 1; k <= radius && kernel[k] > 0; ++k) {
                    if (vertical) {
                        const auto* a = row - std::min(k, y) * w;
                        const auto* b = row + std::min(k, h - 1 - y) * w;
                        for (std::size_t x = 0; x < w; ++x)
                            out[x] = std::fma(kernel[k], a[x] + b[x], out[x]);
                    } else {
                        for (std::size_t x = 0; x < w; ++x)
                            out[x] = std::fma(kernel[k], row[x - std::min(k, x)] + row[std::min(w - 1, x + k)], out[x]);
                    }
                }
                for (std::size_t x = 0; x < w; ++x) out[x] = std::clamp(out[x] / weight, 0., 1.);
            }
        });
        mask.swap(temp);
    }
}

} // namespace

void LayerCompositor::add(ImageBuffer layer, const LayerStyle& style, const ImageBuffer* mask) {
    if (!(style.opacity >= 0 && style.opacity <= 1 && style.density >= 0 && style.density <= 1 &&
          style.feather >= 0 && style.feather <= .1) || (!mask && (style.invert || style.density != 1 || style.feather != 0)))
        throw std::invalid_argument("Invalid layer opacity or mask settings");
    validate(layer);
    if (mask) validate(*mask);
    const bool first = canvas_.empty();
    if (first) canvas_ = std::move(layer);
    passthrough_ = first && !mask && style.opacity == 1;
    if (passthrough_) return;
    const auto& source = first ? canvas_ : layer;
    const auto w = std::min(source.width, canvas_.width), h = std::min(source.height, canvas_.height);
    const auto srcTop = source.height - h, dstTop = canvas_.height - h;
    auto coverage = [&](std::size_t x, std::size_t y) {
        const double value = maskValue(*mask, x, y + srcTop, source.width, source.height);
        return style.invert ? 1 - value : value;
    };
    std::vector<double> softened;
    const auto grain = std::max(1u, 16384 / w);
    if (mask && style.feather > 0 && style.density > 0) {
        // Fit before clipping. Outside a smaller foreground the mask is
        // black, or white after inversion, before the edge-clamped blur.
        softened.assign(canvas_.pixelCount(), style.invert ? 1 : 0);
        detail::parallelRanges(h, grain, [&](std::size_t begin, std::size_t end) {
            for (auto y = begin; y < end; ++y)
                for (std::size_t x = 0; x < w; ++x)
                    softened[(y + dstTop) * canvas_.width + x] = coverage(x, y);
        });
        featherMask(softened, canvas_.width, canvas_.height, std::min(source.width, source.height) * style.feather);
    }
    detail::parallelRanges(h, grain, [&](std::size_t begin, std::size_t end) {
        for (auto y = begin; y < end; ++y) {
            for (std::size_t x = 0; x < w; ++x) {
                const auto index = (y + dstTop) * canvas_.width + x;
                const auto* src = source.pixels.data() + 4 * ((y + srcTop) * source.width + x);
                auto* dst = canvas_.pixels.data() + 4 * index;
                double alpha = src[3] * style.opacity;
                if (mask && style.density > 0) {
                    const auto m = softened.empty() ? coverage(x, y) : softened[index];
                    alpha *= style.density < .9999 ? std::fma(style.density, m, 1 - style.density) : m;
                }
                if (first) dst[3] = static_cast<float>(alpha);
                else over(dst, src, alpha, style.blend);
            }
        }
    });
}

ImageBuffer LayerCompositor::finish() && {
    if (canvas_.empty()) throw std::invalid_argument("No visible layers");
    // Match Core Image's final straight-alpha conversion for nearly
    // transparent pixels. Never attenuate again between blends.
    if (!passthrough_) detail::parallelRanges(canvas_.pixelCount(), 32768, [&](std::size_t first, std::size_t last) {
        for (auto i = first; i < last; ++i) {
            auto* p = canvas_.pixels.data() + 4 * i;
            if (p[3] < 1.e-5F)
                for (int c = 0; c < 3; ++c) p[c] = static_cast<float>(p[c] * (p[3] / 1.e-5));
        }
    });
    return std::move(canvas_);
}

} // namespace photonstack
