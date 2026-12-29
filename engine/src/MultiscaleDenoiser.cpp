#include "photonstack/ParallelRanges.hpp"
#include "photonstack/MultiscaleDenoiser.hpp"
#include <algorithm>
#include <cmath>
#include <vector>

namespace photonstack {
namespace {
int reflect(int x, int size) {
    if (size == 1) return 0;
    const int period = 2 * (size - 1);
    x %= period; if (x < 0) x += period;
    return x < size ? x : period - x;
}
double median(std::vector<float>& values) {
    auto middle = values.begin() + values.size() / 2;
    std::nth_element(values.begin(), middle, values.end()); return *middle;
}
// At most 6 levels with radius 2..64. Each horizontal window contains
// at most 129 hits, and each 2-D window at most 16,641. Count in integers
// so the order of the two passes cannot change the support weights.
std::vector<float> structureSupport(const std::vector<float>& current, const std::vector<float>& next,
                                    unsigned w, unsigned h, double threshold, unsigned radius) {
    std::vector<std::uint8_t> rows(current.size());
    detail::parallelRanges(h, std::max(1u, 32768 / w), [&](std::size_t first, std::size_t last) {
        std::vector<unsigned> prefix(std::size_t(w) + 1);
        for (auto y = first; y < last; ++y) {
            const auto offset = y * w;
            for (unsigned x = 0; x < w; ++x) {
                const float value = current[offset + x] - next[offset + x];
                prefix[x + 1] = prefix[x] + (std::abs(value) > threshold);
            }
            for (unsigned x = 0; x < w; ++x) {
                const auto left = x > radius ? x - radius : 0;
                const auto right = std::min(w, x + radius + 1);
                rows[offset + x] = std::uint8_t(prefix[right] - prefix[left]);
            }
        }
    });
    std::vector<float> support(current.size());
    // Adjacent columns share cache lines. Each worker owns its column range
    // throughout the vertical sliding sum, including the two clipped edges.
    detail::parallelRanges(w, std::max(32u, 32768 / h), [&](std::size_t first, std::size_t last) {
        std::vector<unsigned> counts(last - first);
        unsigned bottom = 0;
        for (unsigned y = 0; y < h; ++y) {
            const auto top = y > radius ? y - radius : 0;
            if (top > 0)
                for (auto x = first; x < last; ++x)
                    counts[x - first] -= rows[std::size_t(top - 1) * w + x];
            while (bottom < std::min(h, y + radius + 1)) {
                for (auto x = first; x < last; ++x)
                    counts[x - first] += rows[std::size_t(bottom) * w + x];
                ++bottom;
            }
            for (auto x = first; x < last; ++x) {
                const auto left = x > radius ? x - radius : 0;
                const auto right = std::min<std::size_t>(w, x + radius + 1);
                const auto area = (right - left) * (bottom - top);
                support[std::size_t(y) * w + x] = float(std::min(1., 8. * counts[x - first] / area));
            }
        }
    });
    return support;
}

void smooth(const std::vector<float>& input, unsigned w, unsigned h, int step,
            std::vector<float>& temporary, std::vector<float>& output) {
    constexpr float k[5] = {1.f/16, 4.f/16, 6.f/16, 4.f/16, 1.f/16};
    detail::parallelRows(w, h, [&](int y) noexcept {
        const auto base = std::size_t(y) * w;
        for (unsigned x = 0; x < w; ++x) {
            double sum = 0;
            if (x >= unsigned(2 * step) && x + 2 * step < w) {
                for (int i = -2; i <= 2; ++i) sum += k[i+2] * input[base + x + i*step];
            } else {
                for (int i = -2; i <= 2; ++i) sum += k[i+2] * input[base + reflect(int(x) + i*step, w)];
            }
            temporary[base + x] = float(sum);
        }
    });
    detail::parallelRows(w, h, [&](int y) noexcept {
        const float* row[5];
        for (int i = -2; i <= 2; ++i)
            row[i + 2] = temporary.data() + std::size_t(reflect(y + i*step, h)) * w;
        for (unsigned x = 0; x < w; ++x) {
            double sum = 0;
            for (int i = 0; i < 5; ++i) sum += k[i] * row[i][x];
            output[std::size_t(y) * w + x] = float(sum);
        }
    });
}

}
NonlocalDenoiseResult MultiscaleDenoiser::apply(const ImageBuffer& image, const ImageBuffer& blend,
                                               const MultiscaleDenoiseOptions& options,
                                               const ImageBuffer* noiseReference) const {
    const auto fail=[](const char* message) { NonlocalDenoiseResult r; r.errorCode="ArgumentInvalid"; r.message=message; return r; };
    if (image.colorEncoding!=ColorEncoding::Linear || image.empty() || (image.channels!=3 && image.channels!=4) || image.pixels.size()!=image.sampleCount() ||
        blend.width!=image.width || blend.height!=image.height || blend.channels!=1 || blend.pixels.size()!=image.pixelCount())
        return fail("Multiscale denoising requires RGB and a matching grayscale blend map");
    if (!std::isfinite(options.luminance) || !std::isfinite(options.chroma) || options.luminance<0 || options.luminance>1 ||
        options.chroma<0 || options.chroma>1 || options.scales<1 || options.scales>6 ||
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
    std::vector<std::vector<float>> luminanceSupport(options.scales);
    std::vector<float> scratch(count), next(count), noiseNext;
    const auto pixels = [&](auto body) {
        detail::parallelRanges(count, 32768, [&](std::size_t first, std::size_t last) {
            for (auto p = first; p < last; ++p) body(p);
        });
    };
    for(unsigned component=0;component<3;++component) {
        const double amount=component==0?options.luminance:options.chroma;
        if(amount==0 && component!=0) continue;
        const bool useReference = noiseReference && (component==0 ||
            options.noiseReferenceScope==MultiscaleNoiseReferenceScope::AllComponents);
        const bool preserveSceneSupport = component==0 && noiseReference && options.chroma>0 &&
            options.noiseReferenceScope==MultiscaleNoiseReferenceScope::LuminanceOnly;
        std::vector<float> current(count), removed(count,0), noiseCurrent;
        if (useReference) {
            noiseCurrent.resize(count);
            noiseNext.resize(count);
        }
        pixels([&](std::size_t p) {
            const auto i=p*image.channels;
            current[p]=component==0 ? float(.2126*image.pixels[i]+.7152*image.pixels[i+1]+.0722*image.pixels[i+2]) :
                image.pixels[i+(component==1?0:2)]-image.pixels[i+1];
            if(useReference) {
                const auto j=p*noiseReference->channels;
                const auto& samples=noiseReference->pixels;
                noiseCurrent[p]=component==0 ? float(.2126*samples[j]+.7152*samples[j+1]+.0722*samples[j+2]) :
                    samples[j+(component==1?0:2)]-samples[j+1];
            }
        });
        for(unsigned scale=0;scale<options.scales;++scale) {
            smooth(current, image.width, image.height, 1 << scale, scratch, next);
            if (useReference) smooth(noiseCurrent, image.width, image.height, 1 << scale, scratch, noiseNext);
            std::vector<float> samples; const auto stride=std::max<std::size_t>(1,count/200000);
            for(std::size_t p=0;p<count;p+=stride) if(blend.pixels[p]>.5F)
                samples.push_back(useReference ? noiseCurrent[p]-noiseNext[p] : current[p]-next[p]);
            if(samples.size()<32) break;
            const double center=median(samples);
            for(auto& value:samples) value=float(std::abs(value-center));
            const double sigma=1.4826*median(samples);
            if(preserveSceneSupport) {
                // Color protection must not change just because the luminance
                // threshold uses an independent noise estimate. This also runs
                // for a zero-noise reference, where luminance is a bypass.
                samples.clear();
                for(std::size_t p=0;p<count;p+=stride) if(blend.pixels[p]>.5F)
                    samples.push_back(current[p] - next[p]);
                const double sceneCenter=median(samples);
                for(auto& value:samples) value=float(std::abs(value-sceneCenter));
                const double sceneSigma=1.4826*median(samples);
                if(sceneSigma>1.e-10)
                    luminanceSupport[scale]=structureSupport(current, next, image.width, image.height, 4*sceneSigma,2U<<scale);
            }
            if(sigma>1.e-10) {
                const double threshold=(component==0?2.0:2.8)*sigma;
                auto support=structureSupport(current, next, image.width, image.height, 2*threshold,2U<<scale);
                const auto& luma = luminanceSupport[scale];
                pixels([&](std::size_t p) {
                    const float protectedWeight = component && !luma.empty() ? std::max(support[p], luma[p]) : support[p];
                    const double detail=double(current[p])-next[p];
                    // Firm threshold: strong detail is unchanged, weak detail is
                    // suppressed continuously; coarse structure is never removed.
                    const double keep = std::clamp((std::abs(detail)-threshold)/threshold,0.0,1.0);
                    removed[p] += float(detail * (1 - keep) * (1 - protectedWeight));
                });
                if (component == 0 && !preserveSceneSupport && options.chroma > 0)
                    luminanceSupport[scale] = std::move(support);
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
