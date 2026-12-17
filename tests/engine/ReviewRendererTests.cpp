#include "../../engine/src/Preview/PreviewApertures.hpp"
#include "../../engine/src/Preview/PreviewTone.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/ReviewRenderer.hpp"
#include <algorithm>
#include <cmath>
#include <random>
#include <stdexcept>
#include <string>
#include <utility>

namespace {
using namespace photonstack;

void require(bool condition, const char* message) {
    if (!condition)
        throw std::runtime_error(message);
}

void testRangesAndMasks() {
    ImageBuffer source;
    source.width = 769;
    source.height = 641;
    source.pixels.resize(source.sampleCount());
    std::mt19937 rng(42);
    const auto noise = [&] { return float(rng() % 1001) / 1000.F - .5F; };
    for (unsigned y = 0; y < source.height; ++y)
        for (unsigned x = 0; x < source.width; ++x) {
            auto* p = source.pixels.data() + (size_t(y) * source.width + x) * 4;
            const float dx = int(x % 26) - 13, dy = int(y % 26) - 13;
            // Include close pairs at stripe boundaries and subpixel colour shifts.
            for (int c = 0; c < 3; ++c) {
                const float u = dx + .19F * (c - 1);
                const float star =
                    260 * std::exp(-(u * u + dy * dy) / 3) + 100 * std::exp(-((u - 10) * (u - 10) + dy * dy) / 3);
                p[c] = 1200 + .04F * x + 4 * noise() + (1 + .14F * c) * star;
            }
            if (x >= 310 && x <= 333)
                p[0] += 35;
            p[3] = (x < 9 || y < 7 || (y > 218 && y < 284 && x > 383 && x < 549)) ? 0 : x > 738 ? .55F : 1;
        }
    const auto normal = ReviewRenderer().render(source, ReviewMode::Neutral);
    require(normal.ok && normal.diagnostics.corrected > 500 && normal.diagnostics.references > 100,
            "Insufficient stars");
    require(normal.diagnostics.appliedMode == ReviewMode::Neutral && normal.diagnostics.shiftX[0] != 0,
            "Missing shift");
    require(normal.image.colorEncoding == ColorEncoding::SRGB, "Display encoding");
    require(normal.hasIncompleteCoverage && !normal.coverageCrop, "Partial preview unexpectedly cropped");
    // The same field has enough references to trigger the neutral corrections.
    // Explicit spectral review must not re-fit or realign any of those stars.
    const auto spectral = ReviewRenderer().render(source, ReviewMode::Spectral);
    const auto& d = spectral.diagnostics;
    require(spectral.ok && spectral.hasIncompleteCoverage && d.stretched && d.appliedMode == ReviewMode::Spectral &&
                d.skyCells > 0 && !d.references && !d.corrected && !d.confidence &&
                d.gain == std::array<float, 3>{1, 1, 1} && d.shiftX == std::array<float, 3>{} &&
                d.shiftY == std::array<float, 3>{},
            "A second calibration was applied to spectral RGB");
    for (size_t i = 0; i < source.pixelCount(); ++i) {
        const auto* p = spectral.image.pixels.data() + 4 * i;
        require(p[3] == source.pixels[4 * i + 3], "Spectral coverage changed");
        if (p[3] > 0)
            for (int c = 0; c < 3; ++c)
                require(p[c] >= 0 && p[c] <= 1, "Invalid spectral display code");
    }
    const auto contrast = ReviewRenderer().render(source, ReviewMode::SpectralStructure);
    const auto& c = contrast.diagnostics;
    require(contrast.ok && c.appliedMode == ReviewMode::SpectralStructure && c.corrected > 0 &&
                !c.confidence && !c.references && c.gain == std::array<float, 3>{1, 1, 1} &&
                c.shiftX == std::array<float, 3>{} && c.shiftY == std::array<float, 3>{},
            "Structure stretch must not perform a new stellar balance or alignment");
    for (size_t i = 0; i < source.pixelCount(); ++i) {
        const auto* p = contrast.image.pixels.data() + 4 * i;
        require(p[3] == source.pixels[4 * i + 3], "Structure stretch changed coverage");
        if (p[3] > 0)
            for (int channel = 0; channel < 3; ++channel)
                require(p[channel] >= 0 && p[channel] <= 1, "Invalid structure display code");
    }
    const auto trimmed = ReviewRenderer().render(source, ReviewMode::Neutral, ReviewCoverage::TrimFull);
    require(trimmed.ok && trimmed.hasIncompleteCoverage && trimmed.coverageCrop, "Missing full-coverage trim");
    // The widest rectangle below the internal gap wins over the taller left strip.
    const auto area = *trimmed.coverageCrop;
    require(area.x == 9 && area.y == 284 && area.width == 730 && area.height == 357, "Wrong covered region");
    require(trimmed.image.width == area.width && trimmed.image.height == area.height &&
                trimmed.image.colorEncoding == normal.image.colorEncoding &&
                trimmed.image.sourceBitsPerChannel == normal.image.sourceBitsPerChannel &&
                trimmed.image.pixels.size() == trimmed.image.sampleCount(),
            "Crop changed display metadata");
    require(trimmed.diagnostics.references == normal.diagnostics.references &&
                trimmed.diagnostics.gain == normal.diagnostics.gain,
            "Crop changed full-field photometry");
    for (size_t y = 0; y < area.height; ++y) {
        const auto* expected = normal.image.pixels.data() + ((y + area.y) * source.width + area.x) * 4;
        const auto* actual = trimmed.image.pixels.data() + y * area.width * 4;
        require(std::equal(actual, actual + area.width * 4, expected), "Crop changed display samples");
    }
    for (size_t i = 0; i < source.pixelCount(); ++i) {
        const auto* p = normal.image.pixels.data() + 4 * i;
        require(p[3] == source.pixels[4 * i + 3], "Changed coverage");
        if (p[3] == 0) {
            for (int c = 0; c < 3; ++c)
                source.pixels[4 * i + c] = -1.e9F;
        } else {
            for (int c = 0; c < 3; ++c)
                require(p[c] > 0 && p[c] < 1, "Clipped a covered sample");
        }
    }
    const detail::ScopedRangeWorkerLimit single(1);
    const auto singleContrast = ReviewRenderer().render(source, ReviewMode::Structure);
    require(singleContrast.ok && singleContrast.diagnostics.appliedMode == ReviewMode::Structure,
            "Linear RGB was labelled as calibrated");
    for (size_t i = 0; i < source.pixelCount(); ++i)
        if (source.pixels[4 * i + 3] > 0)
            for (int c = 0; c < 3; ++c)
                require(singleContrast.image.pixels[4 * i + c] == contrast.image.pixels[4 * i + c],
                        "Structure stretch depended on thread count, hidden RGB or source label");
    const auto serial = ReviewRenderer().render(source, ReviewMode::Neutral);
    require(serial.ok && serial.diagnostics.gain == normal.diagnostics.gain, "Unstable reference selection");
    for (size_t i = 0; i < source.pixelCount(); ++i)
        if (source.pixels[4 * i + 3] > 0)
            for (int c = 0; c < 3; ++c)
                require(serial.image.pixels[4 * i + c] == normal.image.pixels[4 * i + c],
                        "Worker order or hidden RGB leaked into display");
}

void testCoverageTolerance() {
    ImageBuffer image;
    image.width = 21;
    image.height = 16;
    image.colorEncoding = ColorEncoding::SRGB;
    image.pixels.assign(image.sampleCount(), .35F);
    constexpr float limit = 1.F - 1.e-6F;
    for (size_t i = 3; i < image.pixels.size(); i += 4)
        image.pixels[i] = std::nextafter(1.F, 0.F);
    image.pixels[3] = limit;
    const auto original = ReviewRenderer().render(image, ReviewMode::Saved);
    require(original.ok && !original.hasIncompleteCoverage && original.image.pixels == image.pixels,
            "Rounding error was treated as lost coverage");
    const auto opaque = ReviewRenderer().render(image, ReviewMode::Saved, ReviewCoverage::TrimFull);
    require(opaque.ok && !opaque.hasIncompleteCoverage && opaque.coverageCrop && opaque.coverageCrop->width == 21 &&
                opaque.coverageCrop->height == 16,
            "Full-size crop failed");
    for (size_t i = 3; i < image.pixels.size(); i += 4)
        require(opaque.image.pixels[i] == 1.F, "Near-unit alpha was not normalized");
    for (size_t y = 0; y < image.height; ++y) {
        auto* row = image.pixels.data() + y * image.width * 4;
        row[3] = std::nextafter(limit, 0.F);
        row[7] = NAN;
        row[8] = INFINITY;
    }
    const auto partial = ReviewRenderer().render(image, ReviewMode::Saved, ReviewCoverage::TrimFull);
    require(partial.ok && partial.hasIncompleteCoverage && partial.coverageCrop && partial.coverageCrop->x == 3 &&
                partial.coverageCrop->width == 18,
            "Invalid coverage or color retained");
    for (size_t y = 0; y < image.height; ++y)
        image.pixels[(y * image.width + 5) * 4 + 3] = 0.F;
    const auto narrow = ReviewRenderer().render(image, ReviewMode::Saved, ReviewCoverage::TrimFull);
    require(!narrow.ok && narrow.errorCode == "CoverageInsufficient" && !narrow.coverageCrop,
            "Too-small rectangle passed coverage trim");
}

void testNoiseAndFilaments() {
    ImageBuffer image;
    image.width = 191;
    image.height = 177;
    image.channels = 3;
    image.pixels.resize(image.sampleCount());
    const preview::Field field{0, 0, image.width, image.height};
    std::mt19937 rng(321);
    std::normal_distribution<float> distribution(0, 1);
    std::vector<uint8_t> mask(image.pixelCount());
    // Components at this stage are Y, R-G, B-G. Protect one star and leave
    // a narrow red filament and low-contrast diffuse patch unmasked.
    for (size_t i = 0; i < image.pixelCount(); ++i) {
        const auto x = i % image.width, y = i / image.width;
        const bool patch = x > 55 && x < 100 && y > 60 && y < 125;
        image.pixels[i * 3] = 200 + distribution(rng) + (patch ? 2 : 0);
        image.pixels[i * 3 + 1] = distribution(rng) + (x == 135 ? 16 : 0);
        image.pixels[i * 3 + 2] = distribution(rng);
    }
    const size_t star = image.width * 128 + 94;
    mask[star] = 255;
    image.pixels[star * 3] = 400;
    ImageBuffer checker = image;
    for (size_t i = 0; i < checker.pixelCount(); ++i) {
        checker.pixels[3 * i] = 200;
        checker.pixels[3 * i + 1] = i % 2 ? -1 : 1;
        checker.pixels[3 * i + 2] = 0;
    }
    const auto colourNoise = preview::ReviewNoise::estimate(checker, field);
    require(colourNoise.measured && colourNoise.sigma[0] == 0 && colourNoise.sigma[1] > 0, "Missed chromatic pattern");
    auto initial = image;
    const auto noise = preview::ReviewNoise::estimate(image, field);
    for (auto value : noise.sigma)
        require(std::abs(value - 1) < .08F, "Unexpected noise estimate");
    noise.apply(image, field, mask, 2.8F, .9F);
    double variance = 0, patch = 0, line = 0;
    for (size_t y = 70; y < 120; ++y) {
        for (size_t x = 15; x < 40; ++x) {
            const auto i = (y * image.width + x) * 3;
            variance += std::pow(image.pixels[i] - 200, 2);
            patch += image.pixels[i + 50 * 3] - 200;
        }
        line += image.pixels[(y * image.width + 135) * 3 + 1];
    }
    require(variance / 1250 < .28, "Background noise unchanged");
    require(std::abs(patch / 1250 - 2) < .15, "Diffuse signal lost");
    require(line / 50 > 15.5, "Filament attenuated");
    for (int c = 0; c < 3; ++c)
        require(image.pixels[star * 3 + c] == initial.pixels[star * 3 + c], "Protected star changed");
}

void testStellarApertureOnGradient() {
    ImageBuffer input;
    input.width = input.height = 41;
    input.channels = 3;
    input.pixels.resize(input.sampleCount());
    using Stars = preview::StellarPreview;
    Stars field;
    field.supportConfidence = 1;
    field.owner.resize(input.pixelCount());
    Stars::Star s{20, 20};
    s.sky = {.33F, .26F, .28F};
    s.flux = {.6F, .5F, .48F};
    s.extent = 7;
    for (int y = -20; y <= 20; ++y)
        for (int x = -20; x <= 20; ++x) {
            const auto index = Stars::index(input, 20 + x, 20 + y);
            if (x * x + y * y < 49)
                field.owner[index / 3] = Stars::offset(x, y);
            for (int c = 0; c < 3; ++c)
                input.pixels[index + c] =
                    s.sky[c] + (.012F - .003F * c) * x + .004F * y + (x * x + y * y < 4 ? s.flux[c] : 0.F);
        }
    // A compact contaminant on one chord cannot bias the other six.
    input.pixels[Stars::index(input, 27, 20)] += .3F;
    Stars::measureSlope(input, s, .001F);
    require(std::abs(s.slopeX[0] - .012F) < 1e-6F && std::abs(s.slopeY[0] - .004F) < 1e-6F,
            "Biased stellar background slope");
    const auto original = input.pixels;
    field.stars.push_back(s);
    preview::Sky sky;
    sky.noise = .001F;
    field.prepare(input, sky, {0, 0, 41, 41});
    require(field.starMask[20 * 41 + 20] > 100, "Missing star");
    for (int y = -6; y <= 6; ++y)
        for (int x = -6; x <= 6; ++x) {
            if (x * x + y * y < 4)
                continue;
            const auto index = Stars::index(input, 20 + x, 20 + y);
            require(field.starMask[index / 3] == 0, "Stellar suppression leaked onto diffuse gradient");
            for (int c = 0; c < 3; ++c)
                require(std::abs(input.pixels[index + c] - original[index + c]) < 1e-6F, "Stellar colour halo");
        }
}

void testClarityProfiles() {
    // Use neutral RGB and deterministic detector noise. Compare against the
    // spectral display curve on the same grid, not against linear peak widths.
    const auto field = [](auto signal) {
        ImageBuffer image;
        image.width = image.height = 192;
        image.channels = 3;
        image.pixels.resize(image.sampleCount());
        std::mt19937 random(117);
        for (int y = 0; y < 192; ++y)
            for (int x = 0; x < 192; ++x) {
                const float noise = float(random() % 201) * .01F - 1;
                const auto i = preview::StellarPreview::index(image, x, y);
                std::fill_n(&image.pixels[i], 3, 100 + noise + signal(x, y));
            }
        return image;
    };
    const auto sample = [](const ImageBuffer& image, int x, int y) {
        return image.pixels[preview::StellarPreview::index(image, x, y) + 1];
    };
    const auto stars = field([](int x, int y) {
        constexpr float peak[] = {24, 90, 340};
        const int dx = x % 32 - 16, dy = y % 32 - 16;
        return peak[x / 32 % 3] * std::exp(-(dx * dx + dy * dy) / 3.F);
    });
    const auto reference = ReviewRenderer().render(stars, ReviewMode::Spectral);
    const auto current = ReviewRenderer().render(stars, ReviewMode::SpectralStructure);
    require(reference.ok && reference.diagnostics.version == 2 && current.ok && current.diagnostics.version == 4 &&
                current.diagnostics.corrected == 36,
            "Unexpected display transfer or missing synthetic stars");
    // A change in the bright quartile can disappear in one all-star median.
    // Measure each brightness class separately, with its own local sky.
    const auto profile = [&](const ImageBuffer& image, int group) {
        std::array<double, 10> radial{};
        for (int y = 16; y < 192; y += 32)
            for (int x = 16 + group * 32; x < 192; x += 96)
                for (int r = 0; r < 10; ++r)
                    radial[r] += sample(image, x - r, y) + sample(image, x + r, y) + sample(image, x, y - r) +
                                 sample(image, x, y + r);
        const auto peak = radial.front() - radial.back();
        const auto half = radial.back() + peak / 2;
        for (size_t i = 1; i < radial.size(); ++i)
            if (radial[i] < half) {
                const auto radius = i - 1 + (radial[i - 1] - half) / (radial[i - 1] - radial[i]);
                return std::pair{peak, 2 * radius};
            }
        throw std::runtime_error("Could not measure a stellar half-maximum crossing");
    };
    for (int group = 0; group < 3; ++group) {
        const auto [peak, width] = profile(reference.image, group);
        const auto [newPeak, newWidth] = profile(current.image, group);
        require(peak > 0 && std::abs(newPeak / peak - 1) < .03, "Star core was suppressed or artificially boosted");
        require(std::abs(newWidth / width - 1) < .03, "Star wings changed the displayed half-maximum width");
    }

    // A faint four-pixel pattern under noise exercises the second filter
    // scale. Sample only the known crests and troughs, away from the edges.
    const auto patch = field([](int x, int y) {
        constexpr float pattern[] = {.5F, 0, -.5F, 0};
        return x >= 48 && x < 144 && y >= 48 && y < 144 ? 4 + pattern[x % 4] : 0.F;
    });
    const auto plain = ReviewRenderer().render(patch, ReviewMode::Spectral);
    const auto detail = ReviewRenderer().render(patch, ReviewMode::Structure);
    require(plain.ok && detail.ok && detail.diagnostics.version == 4, "Missing linear structure transfer");
    const auto contrast = [&](const ImageBuffer& image) {
        double crests = 0, troughs = 0;
        for (int y = 64; y < 128; ++y)
            for (int x = 64; x < 128; x += 4) {
                crests += sample(image, x, y);
                troughs += sample(image, x + 2, y);
            }
        return (crests - troughs) / (crests + troughs);
    };
    const auto base = contrast(plain.image);
    require(base > .01 && contrast(detail.image) > .85 * base, "Diffuse lift obscured low-contrast fine structure");
    // Retaining a known pattern must not be achieved by lifting the noise
    // floor. Compare squared pixel differences in the nearby empty sky.
    const auto skyPower = [&](const ImageBuffer& image) {
        double power = 0;
        for (int y = 12; y < 36; ++y)
            for (int x = 32; x < 160; ++x) {
                const double delta = sample(image, x, y) - sample(image, x - 1, y);
                power += delta * delta;
            }
        return power;
    };
    require(skyPower(detail.image) < skyPower(plain.image), "Fine structure came at the cost of noisy sky");
}

void testStructureTransfer() {
    // Bounds on the local-contrast correction come from the two-scale
    // median grid. For any fixed neighbourhood a brighter source must
    // remain brighter, including the shoulder of an isolated star.
    for (const auto gamma : {.18F, .50F, .95F}) {
        const preview::ReviewTone tone{.5F, .01F, gamma};
        for (const auto version :
             {StructureTransfer::Legacy, StructureTransfer::Aperture, StructureTransfer::Clarity}) {
            const auto map = [&](float base, float local, float detail) {
                return tone.diffuseTone(base, local, detail, 0.F, version);
            };
            for (const float detail : {-.037F, 0.F, .037F})
                for (int i = 0; i <= 100; ++i) {
                    const float local = i / 100.F;
                    float previous = 0;
                    for (int j = 0; j <= 1000; ++j) {
                        const float value = map(j / 1000.F, local, detail);
                        require(std::isfinite(value) && value >= previous && value < 1, "Structure tone reversal");
                        previous = value;
                    }
                }
            require(map(.31F, .28F, .012F) > .31F && map(.89F, .8F, .01F) == .89F,
                    "Unexpected diffuse or nucleus transfer");
            if (version == StructureTransfer::Clarity)
                require(std::abs(map(.83F, .12F, 0) - .83F) < .002F, "Clarity compressed an isolated core");
            else
                require(map(.83F, .12F, 0) < .80F, "Historical compact-source shoulder changed");
            require(map(.83F, .28F, 0) >= .83F && map(.83F, .28F, 0) > map(.83F, .17F, 0),
                    "A star over bright nebulosity received the isolated-star shoulder");
        }
    }
    // Independent colour widths, equal integrated flux. Averaging pixel
    // ratios or measuring the green core alone would return a tinted star.
    ImageBuffer image;
    image.width = image.height = 129;
    image.channels = 3;
    image.pixels.assign(image.sampleCount(), .01F);
    using Stars = preview::StellarPreview;
    const std::array<float, 3> sigma{1.55F, 1.05F, 1.72F};
    for (int y = -12; y <= 12; ++y)
        for (int x = -12; x <= 12; ++x)
            for (int c = 0; c < 3; ++c) {
                const float variance = sigma[c] * sigma[c];
                const float star = .30F * std::exp(-.5F * (x * x + y * y) / variance) / variance;
                image.pixels[Stars::index(image, 64 + x, 64 + y) + c] += star;
            }
    preview::Sky sky;
    sky.enabled = true;
    sky.level = sky.coefficients[0][0] = .01F;
    sky.noise = 1.e-5F;
    const preview::Field bounds{0, 0, 129, 129};
    Stars field;
    field.analyze(image, sky, bounds, true);
    require(field.stars.size() == 1 && !field.references, "Single bright source did not use aperture colour");
    const auto before = image.pixels;
    field.prepare(image, sky, bounds, true);
    for (size_t i = 0; i < image.pixelCount(); ++i) {
        const auto light = [i](const auto& p) { return .2126F * p[3*i] + .7152F * p[3*i+1] + .0722F * p[3*i+2]; };
        require(std::abs(light(before) - light(image.pixels)) < 1.e-6F, "Stellar luminance changed");
    }
    for (int i : {0, 2, 3}) {
        const auto k = Stars::index(image, 64 + i, 64);
        require(std::abs(image.pixels[k] - image.pixels[k+1]) < 1.e-4F &&
                    std::abs(image.pixels[k+2] - image.pixels[k+1]) < 1.e-4F,
                "Aperture colour failed on a star with different channel widths");
    }
    // A nonlinear stretch can reintroduce a green wing over an unequal
    // RGB pedestal. Check the post-transfer correction independently.
    ImageBuffer display = image;
    display.colorEncoding = ColorEncoding::SRGB;
    const std::array<double,3> skyLinear{.033, .012, .018};
    for (size_t i = 0; i < display.pixelCount(); ++i)
        for (int c = 0; c < 3; ++c)
            display.pixels[3*i+c] = float(detail::encodeSRGB(skyLinear[c]));
    const auto k = Stars::index(display, 66, 64);
    const auto channel = [&](int c) { return detail::decodeSRGB(display.pixels[k+c]); };
    const auto light = [&] { return .2126 * channel(0) + .7152 * channel(1) + .0722 * channel(2); };
    for (int c = 0; c < 3; ++c)
        display.pixels[k+c] = float(detail::encodeSRGB(skyLinear[c] + (c == 1 ? .35 : .25)));
    const double l0 = light();
    const auto uncorrected = display.pixels;
    preview::protectStellarColor(display, field);
    require(std::abs(light() - l0) < 1e-6, "Post-transfer aperture correction changed luminance");
    require(std::abs(channel(1) - skyLinear[1] - channel(0) + skyLinear[0]) < .025,
            "Aperture correction failed to remove a green fringe");
    for (size_t i = 0; i < display.sampleCount(); ++i)
        if (i < k || i >= k + 3)
            require(std::abs(display.pixels[i] - uncorrected[i]) < 1e-6F, "Local sky or neighbour changed");
    display.pixels = uncorrected;
    field.stars.front().reference = false;
    preview::protectStellarColor(display, field);
    require(display.pixels == uncorrected, "Unreliable photometry must not alter display colours");
}

void testSpectralColour() {
    // The sky pedestal has already acquired the SPCC channel gains. Subtract
    // it once in its own units and preserve the linear source ratios.
    preview::Sky sky;
    sky.level = .5F;
    sky.coefficients[0] = {.5F, .12F, -.09F};
    const float greenSky = sky.level - .2126F * .12F + .0722F * .09F;
    float sample[] = {greenSky + .12F + .024F, greenSky + .020F, greenSky - .09F + .017F};
    sky.correct(sample, 0, 0, {1, 1, 1});
    const preview::ReviewTone tone{.5F, .01F, .55F};
    const float brightness = tone.map(1 + (sample[0] - tone.center) / tone.span);
    tone.apply(sample, 0, {}, 0, true);
    const double r = detail::decodeSRGB(sample[0]);
    const double g = detail::decodeSRGB(sample[1]);
    const double b = detail::decodeSRGB(sample[2]);
    require(std::abs(r / g - 1.2) < 1e-5 && std::abs(b / g - .85) < 1e-5, "Spectral colour ratio changed");
    require(std::abs(.2126 * r + .7152 * g + .0722 * b - detail::decodeSRGB(brightness)) < 1e-6,
            "Spectral luminance transfer changed");

    ImageBuffer image;
    image.width = image.height = 48;
    image.channels = 1;
    image.pixels.assign(image.sampleCount(), .25F);
    require(!ReviewRenderer().render(image, ReviewMode::Spectral).ok, "Monochrome spectral input accepted");
    image.channels = 4;
    image.pixels.assign(image.sampleCount(), .25F);
    for (size_t i = 3; i < image.pixels.size(); i += 4)
        image.pixels[i] = 1;
    image.colorEncoding = ColorEncoding::SRGB;
    require(!ReviewRenderer().render(image, ReviewMode::Spectral).ok, "Display RGB treated as calibrated linear RGB");
    image.colorEncoding = ColorEncoding::Linear;
    const auto flat = ReviewRenderer().render(image, ReviewMode::Spectral);
    require(flat.ok && flat.diagnostics.appliedMode == ReviewMode::Spectral, "Unexpected automatic colour fallback");
    ImageBuffer masked = image;
    for (size_t i = 3; i < masked.pixels.size(); i += 4)
        masked.pixels[i] = 0;
    const auto unsupported = ReviewRenderer().render(masked, ReviewMode::Spectral);
    require(!unsupported.ok && unsupported.errorCode == "CoverageInsufficient", "Unsupported spectral sky accepted");
    image.pixels[0] = NAN;
    require(!ReviewRenderer().render(image, ReviewMode::Spectral).ok, "Invalid covered spectral pixel accepted");
}

void testToneAndModes() {
    for (float gamma : {.18F, .4F, .7F, .95F}) {
        preview::ReviewTone tone{.5F, .01F, gamma};
        float previous = 0;
        for (int i = -400; i < 2000; ++i) {
            const float value = tone.map(i * .01F);
            require(value > previous && value < 1, "Nonmonotone tone transfer");
            previous = value;
        }
    }
    ImageBuffer image;
    image.width = 7;
    image.height = 9;
    image.channels = 3;
    image.pixels.assign(image.sampleCount(), .25F);
    const auto fallback = ReviewRenderer().render(image, ReviewMode::Neutral);
    require(fallback.ok && fallback.diagnostics.appliedMode == ReviewMode::Auto && !fallback.hasIncompleteCoverage,
            "Missing neutral fallback or unexpected coverage on RGB");
    for (float invalid : {NAN, INFINITY, -INFINITY}) {
        image.pixels.front() = invalid;
        const auto bad = ReviewRenderer().render(image, ReviewMode::Neutral);
        require(!bad.ok && bad.errorCode == "ImageBufferInvalid", "Invalid data in covered pixels");
    }
    image.pixels.front() = .25F;
    image.colorEncoding = ColorEncoding::SRGB;
    const auto saved = ReviewRenderer().render(image, ReviewMode::Neutral);
    require(saved.ok && saved.diagnostics.appliedMode == ReviewMode::Saved && !saved.diagnostics.stretched &&
                saved.image.pixels == image.pixels,
            "Saved data stretched again");
}
} // namespace
int main() {
    testRangesAndMasks();
    testCoverageTolerance();
    testStellarApertureOnGradient();
    testNoiseAndFilaments();
    testSpectralColour();
    testClarityProfiles();
    testStructureTransfer();
    testToneAndModes();
}
