#pragma once
#include "../DisplayGamut.hpp"
#include "PreviewNoise.hpp"
#include "PreviewStructure.hpp"
#include "photonstack/ReviewRenderer.hpp"

namespace photonstack::preview {
struct ReviewTone {
    float center, span, gamma;
    // Fix the global transfer before denoising. Otherwise a smoother sky
    // increases the stretch and brings the noise right back up.
    static ReviewTone estimate(const ImageBuffer& image, const Field& field) {
        std::vector<float> samples;
        const size_t step = size_t(std::sqrt(field.width * field.height / 240000.0)) | 1;
        for (size_t y = field.y + step / 2; y < field.y + field.height; y += step)
            for (size_t x = field.x + step / 2; x < field.x + field.width; x += step) {
                const auto* p = image.pixels.data() + (y * image.width + x) * image.channels;
                if (image.channels == 4 && !(p[3] > .85F))
                    continue;
                if (std::isfinite(p[0]))
                    samples.push_back(p[0]);
            }
        if (samples.empty())
            return {0, 1, 1};
        const float center = median(samples);
        auto high = samples.begin() + samples.size() * 999 / 1000;
        std::nth_element(samples.begin(), high, samples.end());
        const float white = *high;
        for (auto& x : samples)
            x = std::abs(x - center);
        const float span = std::max(1e-7F, 2.8F * 1.4826F * median(samples));
        const float gamma =
            std::clamp(std::log(.99F / .18F) / std::log(std::max(1.01F, 1 + (white - center) / span)), .18F, .95F);
        return {center, span, gamma};
    }

    float map(float signal) const {
        // A continuous toe retains negative sky residuals. A soft
        // shoulder keeps sparse fields with a few very bright stars in gamut.
        constexpr float sky = .12F, slope = .293F, knee = .46F, headroom = .532F;
        const float pedestal = .55F * smoothStep((gamma - .55F) / .4F);
        if (signal <= 1)
            return sky / (1 + (1 - signal) * gamma * slope * (1 - pedestal) / sky);
        const float base = slope * (std::pow(signal, gamma) - 1);
        float mapped = sky + base * (1 - pedestal / (1 + 60 * base * base)) / (1 + .205F * base);
        if (mapped > knee) {
            const float rolloff = 1 + (mapped - knee) / (3 * headroom);
            mapped = knee + headroom * (1 - 1 / (rolloff * rolloff * rolloff));
        }
        return mapped;
    }

    float diffuseTone(float base, float local, float structure, float star = 0,
                      StructureTransfer transfer = currentStructureTransfer) const {
        constexpr float sky = .12F;
        const float glow = std::max(0.F, local - sky);
        const float object = smoothStep(glow / .05F);
        const float quiet = (.15F + .22F * gamma) * (1 - object);
        const float low = base - sky;
        const float damp = quiet * low / (1 + 400 * low * low);
        const bool clarity = transfer == StructureTransfer::Clarity;
        const float lift = (clarity ? .28F * object : .72F) * glow / (1 + 14.F * glow * glow);
        const float detail = lift + (1.F + .58F * object) * structure;
        const float accent = detail * smoothStep(low / std::max(.11F, glow)) * smoothStep((.92F - base) / .45F);
        // Keep broad, bright nuclei on the original monotone transfer.
        const float amount = smoothStep((.73F - local) / .23F);
        // Keep sky damping, but do not compress a point peak or lift its
        // wings independently. Both would broaden its displayed profile.
        if (clarity)
            return std::clamp(base + amount * (accent - damp), .001F, .993F);

        // Saved v2/v3 branches retain the original point transfer.
        const float excess = std::max(0.F, base - local);
        const float compact = .57F * excess * excess * smoothStep(excess / .43F) /
                              ((excess + .08F) * (1 + 4.F * excess * excess));
        // Raising the surrounding nebulosity already reduces point contrast.
        // Fade the isolated-star shoulder there to avoid suppressing a star twice.
        const float isolated = 1 - smoothStep(glow / .115F);
        // Keep the v2 evaluation order, including multiply-add rounding.
        if (transfer == StructureTransfer::Legacy)
            return std::clamp(base + amount * (accent - compact * isolated - damp), .001F, .993F);
        // Keep a measured, unsaturated point distinguishable from its
        // surroundings. Never boost an unconfirmed peak in the noise floor.
        const float small = star * smoothStep((.85F - base) / .3F);
        const float faint = small * smoothStep(excess / .08F);
        const float embedded = .28F * small * object * excess / (1 + 135 * excess * excess);
        return std::clamp(base + amount * (accent + embedded - (compact * isolated + damp) * (1 - .85F * faint)), .001F, .993F);
    }

    void apply(float* p, float star, const ReviewNoise& noise, float structure, bool spectral = false,
               float local = -1, StructureTransfer transfer = currentStructureTransfer) const {
        const float signal = 1 + (p[0] - center) / span;
        const float red = p[1], blue = p[2];
        const float grey = .2126F * red + .0722F * blue;
        const float peak = std::max({red, 0.F, blue}) - grey;
        const float low = grey - std::min({red, 0.F, blue});
        // Use spatially supported colour even where luminance is weak.
        // Both colour differences share one taper, including at the gamut limit.
        float support = 1;
        if (noise.measured) {
            const float strength = std::max({(p[0] - center) / std::max(noise.sigma[0], 1e-8F),
                                             std::abs(red) / std::max(noise.sigma[1], 1e-8F),
                                             std::abs(blue) / std::max(noise.sigma[2], 1e-8F)});
            support = .18F + .82F * smoothStep(strength / 3.5F);
        }
        // Red and blue have relatively little luminance. Give supported
        // diffuse emission some of its peak-channel visibility, without
        // promoting isolated colourful noise or a stellar fringe.
        const float emission = spectral ? 0.F :
            .19F * (1 - star) * support * smoothStep(signal) * std::min(std::max(0.F, signal - 1), peak / span);
        // Coherent high-chroma nebular signal can have little luminance.
        // Only its brightness is lifted. Leave compact sources and noise alone.
        const float resolved = local < 0 ? 0.F : smoothStep((local - .109F) / .055F);
        const float feature = .30F * (1 - star) * resolved * support *
                              std::min(std::max(0.F, signal - 1), peak / span);
        const float base = local >= 0 ? map(signal + feature)
                                      : map(signal + emission - .47F * star * std::max(0.F, signal - 1));
        const float mapped = local >= 0 ?
            diffuseTone(base, local, structure * (transfer == StructureTransfer::Legacy ? 1.F : 1.20F), star, transfer) :
            base + structure * smoothStep((base - .08F) / .11F) * smoothStep((.89F - base) / .20F) * (1 - star);
        if (spectral) {
            // Reconstruct in linear light. For resolved positive signal the
            // common slope maps all three sky-subtracted channels by the
            // same factor. Fade chroma near the sky and compress both
            // differences together only as the display gamut runs out.
            const double light = detail::decodeSRGB(mapped);
            if (local >= 0 && noise.measured)
                support *= .75F + .25F * std::max({resolved, star, smoothStep((signal - 1) / .85F)});
            double scale = light * support / std::max(span, p[0] - center);
            const double demand = std::max(peak * scale / (1 - light), low * scale / light);
            if (demand > .8)
                scale *= detail::softGamutScale(1 / demand);
            p[0] = float(detail::encodeSRGB(light + (red - grey) * scale));
            p[1] = float(detail::encodeSRGB(light - grey * scale));
            p[2] = float(detail::encodeSRGB(light + (blue - grey) * scale));
            return;
        }
        const float chroma =
            (1.02F - .68F * smoothStep((mapped - .22F) / .43F)) * support * (.35F + .65F * smoothStep(signal));
        const float displayChroma = chroma + star * (.33F - chroma);
        float scale = displayChroma * mapped / (span * std::max(signal, .85F));
        const float demand = std::max(peak * scale / (1 - mapped), low * scale / mapped);
        if (demand > .56F)
            scale *= (.56F + .23F * (demand - .56F) / (demand - .33F)) / demand;
        p[0] = mapped + (red - grey) * scale;
        p[1] = mapped - grey * scale;
        p[2] = mapped + (blue - grey) * scale;
    }
};

inline StretchResult renderTone(ImageBuffer&& image, const std::vector<uint8_t>& starMask, const Field& field,
                                bool spectral, bool separate, StructureTransfer transfer) {
    const auto tone = ReviewTone::estimate(image, field);
    const auto noise = ReviewNoise::estimate(image, field);
    noise.apply(image, field, starMask, tone.span, tone.gamma, separate && transfer == StructureTransfer::Aperture);
    DiffuseStructure structure;
    structure.measure(image, field, starMask, tone, separate);
    detail::parallelRanges(image.pixelCount(), 65536, [&](size_t begin, size_t end) noexcept {
        for (size_t i = begin; i < end; ++i) {
            auto p = image.pixels.data() + i * image.channels;
            if (image.channels == 4 && !(p[3] > 0))
                continue;
            float local = -1;
            const float detail = structure.at(i % image.width - field.x, i / image.width - field.y, &local);
            tone.apply(p, starMask.empty() ? 0.F : starMask[i] / 255.F, noise, detail, spectral, local, transfer);
        }
    });
    image.colorEncoding = ColorEncoding::SRGB;
    StretchResult result;
    result.ok = true;
    result.image = std::move(image);
    return result;
}
} // namespace photonstack::preview
