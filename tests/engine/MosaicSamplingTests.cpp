#include "../../engine/src/MosaicSampling.hpp"

#include <cmath>
#include <iostream>
#include <stdexcept>

namespace {
using namespace photonstack;

void require(bool ok, const char* reason) {
    if (!ok)
        throw std::runtime_error(reason);
}

MosaicPlacement movingPanel() {
    MosaicPlacement placement;
    placement.autoAligned = true;
    return placement;
}

MosaicOptions autoOptions() {
    MosaicOptions options;
    options.alignment = MosaicAlignment::Auto;
    return options;
}

template <class Signal> ImageBuffer panel(unsigned channels, Signal signal) {
    ImageBuffer image;
    image.width = image.height = 64;
    image.channels = channels;
    image.pixels.resize(image.sampleCount());
    for (unsigned y = 0; y < image.height; ++y) {
        for (unsigned x = 0; x < image.width; ++x) {
            auto* p = image.pixels.data() + (y * image.width + x) * channels;
            for (unsigned c = 0; c < channels; ++c)
                p[c] = c == 3 ? 1.F : float(signal(x, y) * (c + 1));
        }
    }
    return image;
}

void testReconstruction(bool filament, unsigned channels) {
    constexpr double sky = -75;
    const auto signal = [=](double x, double y) {
        const double dx = x - 32.35 - (filament ? 4 * std::sin(.18 * y) : 0);
        const double dy = filament ? 0. : y - 31.8;
        return sky + 800 * std::exp(-.5 * (dx * dx + dy * dy));
    };
    const auto image = panel(channels, signal);
    const detail::MosaicSampling sampler(image, autoOptions(), movingPanel());
    double linearError = 0, error = 0, expectedFlux = 0, flux = 0;
    for (int j = 2; j < 62; ++j) {
        for (int i = 2; i < 62; ++i) {
            const float x = i + .37F, y = j + .41F;
            std::array<float, 4> values{};
            require(sampler.sample(x, y, values), "Missing reconstruction at fully covered pixel");
            const double truth = signal(x, y);
            const auto linear = detail::sampleBilinearStraightAlpha(image, x, y, 0, false);
            linearError += std::pow(linear - truth, 2);
            error += std::pow(values[0] - truth, 2);
            expectedFlux += truth - sky;
            flux += values[0] - sky;
            require(values[0] >= sky && values[0] <= sky + 800, "Ringing outside analytic bounds");
            if (channels >= 3) {
                require(std::abs(values[2] - 3 * values[0]) < .001F, "RGB ratios changed");
            }
        }
    }
    require(error < .4 * linearError, "Star or filament was blurred");
    require(std::abs(flux / expectedFlux - 1) < .006, "Star or filament flux changed");
}

void testFallbacks() {
    auto image = panel(4, [](int x, int y) { return (x == 22 && y == 32) ? 1000 : (x + y) % 2; });
    const auto placement = movingPanel();
    auto options = autoOptions();
    const detail::MosaicSampling sampler(image, options, placement);
    for (float y : {15.45F, 32.45F}) {
        std::array<float, 4> values{};
        require(sampler.sample(22.3F, y, values), "Missing sample");
        require(values[0] == detail::sampleBilinearStraightAlpha(image, 22.3F, y, 0, false),
                "Noise or a hot pixel was sharpened");
    }
    std::array<float, 4> values{};
    require(!sampler.sample(.5F, 10, values), "Invalid outer stencil");
    auto* p = image.pixels.data() + (32 * image.width + 22) * 4;
    p[3] = .9F;
    require(!sampler.sample(22.3F, 32.45F, values), "Partial coverage used as opaque");
    p[3] = 1.F;
    p[7] = 0.F;
    require(!sampler.sample(21.3F, 32.45F, values), "Transparent outer pixel used for reconstruction");
    const auto disabled = [&](const MosaicOptions& o, const MosaicPlacement& p) {
        return !detail::MosaicSampling(image, o, p).sample(15.4F, 15.6F, values);
    };
    require(disabled(options, {}), "Reference panel changed");
    require(disabled({}, placement), "Manual projection changed");
    options.fitsDecodeMode = FitsDecodeMode::DisplayNormalized;
    require(disabled(options, placement), "Display transfer changed");
    image.colorEncoding = ColorEncoding::SRGB;
    require(disabled(autoOptions(), placement), "sRGB transfer changed");
}

void testColoredWing() {
    auto image = panel(4, [](int x, int y) { return (x + y) % 2; });
    // A strong red wing at the same position as a green/blue trough. A
    // cubic sample alone would accentuate that trough instead of fading out.
    const float red[] = {1000, 100, 250, 400};
    const float other[] = {1000, -10, 90, 400};
    for (unsigned y = 31; y <= 34; ++y) {
        for (unsigned x = 0; x < 4; ++x) {
            auto* p = image.pixels.data() + (y * image.width + 21 + x) * 4;
            p[0] = red[x];
            p[1] = p[2] = other[x];
        }
    }
    const detail::MosaicSampling sampler(image, autoOptions(), movingPanel());
    std::array<float, 4> values{};
    require(sampler.sample(22.25F, 32.5F, values), "Missing wing sample");
    require(values[0] == 137.5F && values[1] == 15 && values[2] == 15, "Amplified chromatic trough");
}
} // namespace

int main() {
    try {
        for (unsigned channels : {1U, 3U, 4U}) {
            testReconstruction(false, channels);
            testReconstruction(true, channels);
        }
        testFallbacks();
        testColoredWing();
    } catch (const std::exception& e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
