#include "Luminance.hpp"
#include "Denoise.hpp"
#include "MultiscaleSupport.hpp"
#include "photonstack/MultiscaleDenoiser.hpp"
#include <algorithm>
#include <cmath>
#include <vector>

namespace photonstack {
using detail::denoise::structureSupport;

NonlocalDenoiseResult MultiscaleDenoiser::apply(const ImageBuffer& image, const ImageBuffer& blend,
                                               const MultiscaleDenoiseOptions& options,
                                               const ImageBuffer* noiseReference) const {
    const auto fail=[](const char* message) { NonlocalDenoiseResult r; r.errorCode="ArgumentInvalid"; r.message=message; return r; };
    if (image.colorEncoding!=ColorEncoding::Linear || image.empty() || (image.channels!=3 && image.channels!=4) || image.pixels.size()!=image.sampleCount() ||
        blend.width!=image.width || blend.height!=image.height || blend.channels!=1 || blend.pixels.size()!=image.pixelCount())
        return fail("Multiscale denoising requires RGB and a matching grayscale blend map");
    if (!std::isfinite(options.luminance) || !std::isfinite(options.chroma) || options.luminance<0 || options.luminance>1 ||
        options.chroma<0 || options.chroma>1 || options.scales<1 || options.scales>detail::denoise::maxScales ||
        (options.noiseReferenceScope != MultiscaleNoiseReferenceScope::AllComponents &&
         options.noiseReferenceScope != MultiscaleNoiseReferenceScope::LuminanceOnly))
        return fail("Invalid multiscale strength or scale count");
    for(std::size_t p=0;p<image.pixelCount();++p) {
        if (!std::isfinite(blend.pixels[p]) || blend.pixels[p]<0 || blend.pixels[p]>1) return fail("Invalid blend weight");
        for(unsigned c=0;c<image.channels;++c) if(!std::isfinite(image.pixels[p*image.channels+c])) return fail("Nonfinite image sample");
        if(image.channels==4 && image.pixels[p*4+3]!=1) return fail("Full coverage is required");
    }
    if(noiseReference) {
        const auto& n=*noiseReference;
        if(n.colorEncoding!=ColorEncoding::Linear || n.width!=image.width || n.height!=image.height ||
           (n.channels!=3 && n.channels!=4) || n.pixels.size()!=n.sampleCount())
            return fail("Noise reference requires matching linear RGB geometry");
        for(std::size_t p=0;p<n.pixelCount();++p) {
            for(unsigned c=0;c<n.channels;++c)
                if(!std::isfinite(n.pixels[p*n.channels+c])) return fail("Nonfinite noise reference sample");
            if(n.channels==4 && n.pixels[p*4+3]!=1) return fail("Noise reference requires full coverage");
        }
    }
    NonlocalDenoiseResult result; result.ok=true; result.image=image;
    if(options.luminance==0 && options.chroma==0) return result;
    const auto count=image.pixelCount();
    // Process planes separately to bound peak memory at full sensor resolution.
    std::vector<std::vector<std::uint16_t>> luminanceSupport(options.scales);
    std::vector<std::uint8_t> rows;
    std::vector<float> samples;
    std::vector<float> scratch(count), next(count), current(count), removed(count);
    std::vector<float> noiseNext, noiseCurrent;
    const auto pixels = [&](auto body) {
        detail::parallelRanges(count, 32768, [&](std::size_t first, std::size_t last) {
            for (auto p = first; p < last; ++p) body(p);
        });
    };
    const auto noise = [&](const auto& fine, const auto& coarse) {
        samples.clear();
        const auto stride = std::max<std::size_t>(1, count / 200000);
        for (std::size_t p = 0; p < count; p += stride)
            if (blend.pixels[p] > .5F) samples.push_back(fine[p] - coarse[p]);
        if (samples.size() < 32) return 0.;
        const double center = detail::denoise::median(samples);
        return 1.4826 * detail::denoise::medianDeviation(samples, center);
    };
    for(unsigned component=0;component<3;++component) {
        const double amount=component==0?options.luminance:options.chroma;
        if(amount==0 && component!=0) continue;
        const bool useReference = noiseReference && (component==0 ||
            options.noiseReferenceScope==MultiscaleNoiseReferenceScope::AllComponents);
        const bool preserveSceneSupport = component==0 && noiseReference && options.chroma>0 &&
            options.noiseReferenceScope==MultiscaleNoiseReferenceScope::LuminanceOnly;
        if (component != 0) std::fill(removed.begin(), removed.end(), 0.F);
        if (useReference) {
            noiseCurrent.resize(count);
            noiseNext.resize(count);
        }
        const auto componentAt = [component](const float* rgb) {
            if (component == 0)
                return float(detail::rec709Luminance<double>(rgb[0], rgb[1], rgb[2]));
            return rgb[component == 1 ? 0 : 2] - rgb[1];
        };
        pixels([&](std::size_t p) {
            current[p] = componentAt(image.pixels.data() + p * image.channels);
            if (useReference)
                noiseCurrent[p] = componentAt(noiseReference->pixels.data() + p * noiseReference->channels);
        });
        for(unsigned scale=0;scale<options.scales;++scale) {
            detail::denoise::smooth<float>(current, image.width, image.height, 1 << scale, scratch, next);
            if (useReference) detail::denoise::smooth<float>(noiseCurrent, image.width, image.height, 1 << scale, scratch, noiseNext);
            const unsigned radius = 2U << scale;
            auto& luma = luminanceSupport[scale];
            const double sigma = useReference ? noise(noiseCurrent, noiseNext) : noise(current, next);
            if (samples.size() < 32) break;
            if(preserveSceneSupport) {
                // Color protection must not change just because the luminance
                // threshold uses an independent noise estimate. This also runs
                // for a zero-noise reference, where luminance is a bypass.
                const double sceneSigma = noise(current, next);
                if (sceneSigma > 1.e-10) {
                    luma.resize(count);
                    structureSupport(current, next, image.width, image.height, 4 * sceneSigma, radius, rows,
                        [&](std::size_t p, std::uint16_t hits, std::size_t) { luma[p] = hits; });
                }
            }
            if (sigma > 1.e-10) {
                const double threshold = (component == 0 ? 2.0 : 2.8) * sigma;
                const bool saveLuma = component == 0 && !preserveSceneSupport && options.chroma > 0;
                if (saveLuma) luma.resize(count);
                const bool useLuma = component != 0 && !luma.empty();
                structureSupport(current, next, image.width, image.height, 2 * threshold, radius, rows,
                    [&](std::size_t p, std::uint16_t hits, std::size_t area) {
                        // Both windows have the same area. The weight increases
                        // monotonically with hits, so their maximum needs one division.
                        if (saveLuma) luma[p] = hits;
                        if (useLuma) hits = std::max(hits, luma[p]);
                        const float protectedWeight = float(std::min(1., 8. * hits / area));
                        const double detail = double(current[p]) - next[p];
                        const double keep = std::clamp((std::abs(detail)-threshold)/threshold, 0.0, 1.0);
                        removed[p] += float(detail * (1 - keep) * (1 - protectedWeight));
                    });
            }
            current.swap(next);
            if (useReference) noiseCurrent.swap(noiseNext);
        }
        pixels([&](std::size_t p) {
            if (blend.pixels[p] == 0) return;
            const double delta=amount*blend.pixels[p]*removed[p]; const auto i=p*image.channels;
            if(component==0) for(unsigned c=0;c<3;++c) result.image.pixels[i+c]-=float(delta);
            else if(component==1) {
                result.image.pixels[i]-=float(.7874*delta);
                result.image.pixels[i+1]+=float(.2126*delta); result.image.pixels[i+2]+=float(.2126*delta);
            } else {
                result.image.pixels[i]-=float(-.0722*delta);
                result.image.pixels[i+1]+=float(.0722*delta); result.image.pixels[i+2]-=float(.9278*delta);
            }
        });
    }
    for(float value:result.image.pixels) if(!std::isfinite(value)) return fail("Output exceeds finite Float32 range");
    return result;
}
}
