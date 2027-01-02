// Opt-in before/after benchmark. Build the old pair of denoisers under distinct
// class names and link them alongside the engine. See docs/architecture/engine.zh-CN.md.
#include "photonstack/BackgroundDenoiser.hpp"
#include "photonstack/MultiscaleDenoiser.hpp"
#include "photonstack/ParallelRanges.hpp"

using namespace photonstack;
using Filter = NonlocalDenoiseResult(const ImageBuffer&, const ImageBuffer&,
                                    const MultiscaleDenoiseOptions*, const ImageBuffer*);

#ifdef PHOTONSTACK_DENOISE_BASELINE
NonlocalDenoiseResult baseline(const ImageBuffer& image, const ImageBuffer& mask,
                              const MultiscaleDenoiseOptions* options, const ImageBuffer* noise) {
    if (!options) return BackgroundDenoiser().apply(image, mask, .8);
    return MultiscaleDenoiser().apply(image, mask, *options, noise);
}
#else
#include "photonstack/FitsCodec.hpp"
#include <algorithm>
#include <chrono>
#include <cstring>
#include <iostream>
#include <stdexcept>

extern Filter baseline;

namespace {
void compare(const ImageBuffer& image, const ImageBuffer& mask, unsigned trials,
             const MultiscaleDenoiseOptions* options = nullptr, const ImageBuffer* noise = nullptr) {
    using Clock = std::chrono::steady_clock;
    std::vector<double> times[2];
    // Alternate order and skip timing the first pair. A zero trial count only checks correctness.
    for (unsigned i = 0; i <= trials; ++i) {
        NonlocalDenoiseResult output[2];
        for (unsigned j = 0; j < 2; ++j) {
            const auto side = (i+j) % 2;
            auto before = Clock::now();
            if (!side) output[side] = baseline(image, mask, options, noise);
            else if (options) output[side] = MultiscaleDenoiser().apply(image, mask, *options, noise);
            else output[side] = BackgroundDenoiser().apply(image, mask, .8);
            const auto elapsed = std::chrono::duration<double, std::milli>(Clock::now()-before);
            if (i) times[side].push_back(elapsed.count());
        }
        for (auto& result : output)
            if (!result.ok || result.image.pixels.size() != image.sampleCount())
                throw std::runtime_error("unexpected output: " + result.message);
        if (std::memcmp(output[0].image.pixels.data(), output[1].image.pixels.data(),
                        image.sampleCount() * sizeof(float)))
            throw std::runtime_error("denoised pixels differ");
    }
    if (!trials) return;
    std::cout << image.width << 'x' << image.height << (options ? " multiscale" : " background");
    for (auto& samples : times) {
        std::cout << " [";
        for (double ms : samples) std::cout << ' ' << ms;
        std::sort(samples.begin(), samples.end());
        std::cout << " ] median " << samples[trials/2] << " ms";
    }
    std::cout << " speedup " << times[0][trials/2] / times[1][trials/2] << "x\n";
}

void run(unsigned w, unsigned h, unsigned channels, unsigned seed, unsigned trials, const char* fits = nullptr) {
    ImageBuffer image, mask;
    image.width = mask.width = w;
    image.height = mask.height = h;
    image.channels = channels;
    mask.channels = 1;
    image.pixels.resize(image.sampleCount());
    mask.pixels.resize(mask.pixelCount());
    auto random = [state = seed]() mutable { return (state = state*1664525u + 1013904223u) >> 8; };
    for (std::size_t p = 0; p < mask.pixelCount(); ++p) {
        const unsigned v = random();
        mask.pixels[p] = v%32 == 0 ? 0 : v%32 == 1 ? .95F : v%32 == 2 ? .5F : 1.F;
        for (unsigned c = 0; c < channels; ++c) {
            const float signal = (float(random()) / 16777216 - .5F) * 12;
            image.pixels[p*channels+c] = c == 3 ? 1.F : signal + (v%1301 == 0 ? 260.F : 0.F);
        }
    }
    if (fits) {
        image = readDevelopableFits(fits, false).image;
        if (image.width != w || image.height != h || image.channels != channels)
            throw std::runtime_error("unexpected FITS dimensions");
    }
    compare(image, mask, trials);
    if (trials) {
        const MultiscaleDenoiseOptions options{.6, .8, 4};
        compare(image, mask, trials, &options);
        return;
    }
    auto noise = image;
    for (std::size_t p = 0; p < noise.pixelCount(); ++p)
        for (unsigned c = 0; c < 3; ++c)
            noise.pixels[p*channels+c] = float(random()) / 16777216 - .5F;
    for (int ref = 0; ref < 3; ++ref) {
        for (int mode = 0; mode < 3; ++mode) {
            MultiscaleDenoiseOptions options{mode == 2 ? 0. : .6, mode == 1 ? 0. : .8, seed % 6 + 1};
            if (ref == 2) options.noiseReferenceScope = MultiscaleNoiseReferenceScope::LuminanceOnly;
            compare(image, mask, trials, &options, ref ? &noise : nullptr);
        }
    }
}
} // namespace

int main(int argc, char** argv) {
    if (argc < 2 || argc > 4) throw std::runtime_error("usage: compare workers [odd_trials [M31.fits]]");
    detail::ScopedRangeWorkerLimit workers(std::stoul(argv[1]));
    if (argc == 2) {
        for (unsigned i = 0; i < 30; ++i) run(i*37%179 + 1, i*89%157 + 1, 3 + i%2, i+1, 0);
        run(1, 650, 4, 100, 0);
        run(650, 1, 3, 101, 0);
        run(515, 521, 4, 107, 0);
        std::cout << "330 comparisons matched\n";
    } else {
        const unsigned trials = std::stoul(argv[2]);
        if (!(trials % 2)) throw std::runtime_error("trial count must be odd");
        if (argc == 4) run(2003, 3744, 4, 47, trials, argv[3]);
        else run(1537, 1027, 4, 47, trials);
    }
}
#endif
