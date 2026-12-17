#pragma once

#include "Registration/PixelSampler.hpp"
#include "photonstack/MosaicBuilder.hpp"

namespace photonstack::detail {

// A second bilinear warp spreads compact stars even in regions where a single
// panel contributes. Reconstruct strong detail at native resolution, using the
// same mix for every color. Keep the exposure fit and pyramid levels independent.
class MosaicSampling {
  public:
    MosaicSampling(const ImageBuffer& image, const MosaicOptions& options, const MosaicPlacement& placement)
        : panel_(image) {
        if (!placement.autoAligned || options.alignment != MosaicAlignment::Auto ||
            options.projection != MosaicProjection::Planar || options.fitsDecodeMode != FitsDecodeMode::Scientific ||
            image.colorEncoding != ColorEncoding::Linear ||
            (image.channels != 1 && image.channels != 3 && image.channels != 4))
            return;

        // A robust scale of adjacent differences, in the panel's own linear units.
        // The grid bounds both memory and work even for very large panels.
        std::vector<double> gradients;
        std::array<std::vector<float>, 3> levels;
        gradients.reserve(2 * 96 * 96);
        const auto stepX = std::max(1u, image.width / 96);
        const auto stepY = std::max(1u, image.height / 96);
        for (std::size_t y = 0; y + 1 < image.height; y += stepY) {
            for (std::size_t x = 0; x + 1 < image.width; x += stepX) {
                const auto* p = image.pixels.data() + (y * image.width + x) * image.channels;
                const auto* q = p + image.channels;
                const auto* r = p + std::size_t(image.width) * image.channels;
                if (image.channels == 4 && (p[3] != 1 || q[3] != 1 || r[3] != 1))
                    continue;
                if (image.channels >= 3)
                    for (unsigned c = 0; c < 3; ++c)
                        levels[c].push_back(p[c]);
                const auto l = luminance(p, image.channels);
                gradients.push_back(std::abs(l - luminance(q, image.channels)));
                gradients.push_back(std::abs(l - luminance(r, image.channels)));
            }
        }
        if (gradients.size() < 128)
            return;
        const auto middle = gradients.begin() + gradients.size() / 2;
        std::nth_element(gradients.begin(), middle, gradients.end());
        sigma_ = *middle * 1.4826;
        if (image.channels >= 3)
            for (unsigned c = 0; c < 3; ++c) {
                auto& values = levels[c];
                auto mid = values.begin() + values.size() / 2;
                std::nth_element(values.begin(), mid, values.end());
                sky_[c] = *mid;
            }
    }

    // Return false to retain straight-alpha bilinear sampling through partial
    // coverage and at the canvas border (including subpixel edge support).
    bool sample(float x, float y, std::array<float, 4>& out) const {
        const auto& image = panel_;
        if (sigma_ < 0 || !(x >= 1 && y >= 1 && x < image.width - 2.F && y < image.height - 2.F))
            return false;
        const auto step = image.channels;
        const auto row = std::size_t(image.width) * step;
        const auto* p = image.pixels.data() + std::size_t(y) * row + std::size_t(x) * step;
        if (step == 4 && (p[3] != 1 || p[step + 3] != 1 || p[row + 3] != 1 || p[row + step + 3] != 1))
            return false;
        const auto [lo, hi] = std::minmax(
            {luminance(p, step), luminance(p + step, step), luminance(p + row, step), luminance(p + row + step, step)});
        const auto bilinear = [&] {
            sampleBilinearPixel(image, x, y, false, out.data());
            return true;
        };
        if (hi - lo <= 1.5 * sigma_)
            return bilinear();

        // Use the whole 4 x 4 footprint for the confidence estimate. Looking
        // only at the central slope would brighten cores but miss their wings.
        // Reject isolated hot pixels without a second supporting sample.
        const auto* origin = p - row - step;
        double minimum = hi, maximum = lo, second = lo;
        for (unsigned j = 0; j < 4; ++j) {
            for (unsigned i = 0; i < 4; ++i) {
                const auto* q = origin + j * row + i * step;
                if (step == 4 && q[3] != 1)
                    return false;
                const auto value = luminance(q, step);
                minimum = std::min(minimum, value);
                second = std::max(second, std::min(maximum, value));
                maximum = std::max(maximum, value);
            }
        }
        const auto span = maximum - minimum;
        if (span <= 5 * sigma_ || second - minimum < 0.2 * span)
            return bilinear();
        registration::sampleRegisteredPixel(image, x, y, RegistrationInterpolation::Bicubic, out.data());
        // Fade in from five to ten typical adjacent differences. A channel
        // trough opposite a bright wing can turn into a false saturated rim
        // after stretching. Fade back to bilinear for all channels together.
        // The panel medians only guide interpolation, never offset or clip RGB.
        double mix = span < 10 * sigma_ ? span / (5 * sigma_) - 1 : 1;
        if (step >= 3 && sigma_ > 0) {
            const auto [low, high] = std::minmax({out[0] - sky_[0], out[1] - sky_[1], out[2] - sky_[2]});
            if (low < 0) {
                const double trough = std::min(1., -low / (2 * sigma_));
                const double bright = std::clamp((high / sigma_ - 8.) / 4., 0., 1.);
                mix *= 1 - trough * bright;
            }
        }
        if (mix < 1) {
            std::array<float, 4> linear{};
            sampleBilinearPixel(image, x, y, false, linear.data());
            for (unsigned c = 0; c < std::min<unsigned>(step, 3); ++c)
                out[c] = std::lerp(double(linear[c]), double(out[c]), mix);
        }
        return true;
    }

  private:
    static double luminance(const float* p, unsigned channels) {
        return channels == 1 ? p[0] : .25 * p[0] + .5 * p[1] + .25 * p[2];
    }
    const ImageBuffer& panel_;
    std::array<double, 3> sky_{};
    double sigma_ = -1;
};

} // namespace photonstack::detail
