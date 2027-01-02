#include "Denoise.hpp"
#include "photonstack/BackgroundDenoiser.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

namespace photonstack {
namespace {
using detail::denoise::median;
using detail::denoise::medianDeviation;

// One footprint for all maxima, including clipped footprints at the border.
const auto& peakWeights() {
    static const auto weights = [] {
        std::array<std::array<float, 21>, 21> table{};
        for (int y = -10; y <= 10; ++y) {
            for (int x = -10; x <= 10; ++x) {
                const auto t = std::clamp((std::hypot(double(x), double(y)) - 6) / 4, 0., 1.);
                table[y + 10][x + 10] = float(t * t * (3 - 2 * t));
            }
        }
        return table;
    }();
    return weights;
}

PixelStorage protectPeaks(const ImageBuffer& image, const ImageBuffer& blend) {
    const auto w=image.width,h=image.height;
    // The wider box uses integral rows y-6 through y+7. Retain exactly
    // that history without changing the row or column summation order.
    const auto pitch = std::size_t(w) + 1;
    std::vector<double> integral(std::min<std::size_t>(14, std::size_t(h) + 1) * pitch);
    const auto line = [&](unsigned y) { return integral.data() + (y % 14) * pitch; };
    std::vector<float> detail(image.pixelCount()), samples;
    unsigned built = 0;
    for (unsigned y = 0; y < h; ++y) {
        while (built < std::min(h, y + 7)) {
            const auto* src = image.pixels.data() + std::size_t(built) * w * image.channels;
            const auto* above = line(built);
            auto* dst = line(++built);
            double row = 0;
            for (unsigned x = 0; x < w; ++x, src += image.channels) {
                row += .2126 * src[0] + .7152 * src[1] + .0722 * src[2];
                dst[x+1] = row + above[x+1];
            }
        }
        const auto mean = [&](unsigned x, unsigned r) {
            const auto x0 = x - std::min(x, r), y0 = y - std::min(y, r);
            const auto x1 = std::min(w, x + r + 1), y1 = std::min(h, y + r + 1);
            const auto* upper = line(y0);
            const auto* lower = line(y1);
            return (lower[x1] + upper[x0] - lower[x0] - upper[x1]) / ((x1-x0)*(y1-y0));
        };
        for (unsigned x = 0; x < w; ++x)
            detail[std::size_t(y) * w + x] = float(mean(x, 1) - mean(x, 6));
    }
    // Measure noise in this band to account for correlation.
    const auto stride=std::max<std::size_t>(1,image.pixelCount()/200000);
    for (std::size_t p = 0; p < detail.size(); p += stride)
        if (blend.pixels[p] > .5F) samples.push_back(detail[p]);
    auto mask=blend.pixels;
    if(samples.size()<32)return mask;
    const auto center=median(samples);
    const auto& footprint = peakWeights();
    const auto threshold=center+5*1.4826*medianDeviation(samples, center);
    for(unsigned y=1;y+1<h;++y)for(unsigned x=1;x+1<w;++x) {
        const auto p=std::size_t(y)*w+x;
        if(detail[p]<=threshold)continue;
        bool peak=true;
        for(int dy=-1;dy<=1 && peak;++dy)for(int dx=-1;dx<=1;++dx) {
            if(dx==0 && dy==0)continue;
            if(detail[std::size_t(int(y)+dy)*w+int(x)+dx]>=detail[p]){peak=false;break;}
        }
        if(!peak)continue;
        for(unsigned yy=y>10?y-10:0;yy<std::min(h,y+11);++yy)
            for(unsigned xx=x>10?x-10:0;xx<std::min(w,x+11);++xx) {
                auto& weight = mask[std::size_t(yy)*w+xx];
                weight = std::min(weight, footprint[yy + 10 - y][xx + 10 - x]);
            }
    }
    return mask;
}
}
NonlocalDenoiseResult BackgroundDenoiser::apply(const ImageBuffer& image, const ImageBuffer& blend,
                                               double strength) const {
    const auto fail=[](const char* message){NonlocalDenoiseResult r;r.errorCode="ArgumentInvalid";r.message=message;return r;};
    if(image.empty() || image.colorEncoding!=ColorEncoding::Linear || (image.channels!=3 && image.channels!=4) ||
       image.pixels.size()!=image.sampleCount() || blend.width!=image.width || blend.height!=image.height ||
       blend.channels!=1 || blend.pixels.size()!=image.pixelCount() || !std::isfinite(strength) || strength<0 || strength>1)
        return fail("Background denoising requires linear RGB, a matching blend map and strength in [0,1]");
    for(std::size_t p=0;p<image.pixelCount();++p) {
        if(!std::isfinite(blend.pixels[p]) || blend.pixels[p]<0 || blend.pixels[p]>1)return fail("Invalid blend weight");
        for(unsigned c=0;c<image.channels;++c)if(!std::isfinite(image.pixels[p*image.channels+c]))return fail("Nonfinite image sample");
        if(image.channels==4 && image.pixels[p*4+3]!=1)return fail("Full coverage is required");
    }
    NonlocalDenoiseResult out;out.ok=true;out.image=image;
    if(strength==0)return out;
    const auto n=image.pixelCount();
    const auto mask=protectPeaks(image,blend);
    std::vector<float> scratch(n);
    const auto smooth = [&](std::span<float> values) {
        for (int step : {1, 2, 4, 8})
            detail::denoise::smooth<double>(values, image.width, image.height, step, scratch, values);
    };
    auto weights=mask;
    smooth(weights);
    std::vector<float> residual(n*3), guide(n);
    // Estimate a background-only guide. Bright sources excluded by the map
    // cannot be smeared into their surroundings by the convolution.
    for(unsigned c=0;c<3;++c) {
        detail::parallelRanges(n, 32768, [&](std::size_t first, std::size_t last) {
            for (auto p = first; p < last; ++p)
                guide[p] = image.pixels[p * image.channels + c] * mask[p];
        });
        smooth(guide);
        detail::parallelRanges(n, 32768, [&](std::size_t first, std::size_t last) {
            for (auto p = first; p < last; ++p)
                residual[p * 3 + c] = weights[p] > .05F ? image.pixels[p * image.channels + c] - guide[p] / weights[p] : 0;
        });
    }
    for(float v:residual)if(!std::isfinite(v))return fail("Background residual exceeds finite Float32 range");
    auto& keep = scratch;
    std::fill(keep.begin(), keep.end(), 0.F);
    // Shared luminance/chroma significance protects colored structures without
    // independently thresholding channels, which would change their ratios.
    for(unsigned component=0;component<3;++component) {
        const auto value=[&](std::size_t p) {
            const auto i=p*3;
            return component==0 ? .2126*residual[i]+.7152*residual[i+1]+.0722*residual[i+2] :
                double(residual[i+(component==1?0:2)])-residual[i+1];
        };
        std::vector<float> samples;
        const auto stride=std::max<std::size_t>(1,n/200000);
        for(std::size_t p=0;p<n;p+=stride)if(mask[p]>.95F && weights[p]>.5F)samples.push_back(float(value(p)));
        if(samples.size()<32)return out;
        const auto center=median(samples);
        const auto sigma=1.4826*medianDeviation(samples, center);
        detail::parallelRanges(n, 32768, [&](std::size_t first, std::size_t last) noexcept {
            if (sigma <= 1.e-12) {
                for (auto p = first; p < last; ++p)
                    if (std::abs(value(p)) > 1.e-10) keep[p] = 1;
            } else {
                for (auto p = first; p < last; ++p)
                    keep[p] = std::max(keep[p], float(std::clamp((std::abs(value(p)) - 2*sigma) / (2*sigma), 0., 1.)));
            }
        });
    }
    detail::parallelRanges(n, 32768, [&](std::size_t first, std::size_t last) noexcept {
        for(auto p=first;p<last;++p) {
            if(mask[p]==0 || weights[p]<=.05F)continue;
            const auto amount=strength*mask[p]*(1-keep[p]);
            for(unsigned c=0;c<3;++c)out.image.pixels[p*image.channels+c]-=float(amount*residual[p*3+c]);
        }
    });
    for(float v:out.image.pixels)if(!std::isfinite(v))return fail("Output exceeds finite Float32 range");
    return out;
}
}
