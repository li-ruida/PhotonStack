#include "photonstack/StageProfile.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "AppleRawDecoder.hpp"
#include "Platform/RasterBackend.hpp"

#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <limits>
#include <new>
#include <string>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace photonstack {
namespace {

ImageReadResult rawDecodeError(std::string code, std::string message) {
    ImageReadResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

std::string exceptionMessage(NSException* exception) {
    if (exception.reason == nil) {
        return "Core Image raised an exception while decoding RAW";
    }
    const char* text = exception.reason.UTF8String;
    return text == nullptr ? "Core Image raised an exception while decoding RAW" : std::string(text);
}

struct RawRenderContext {
    CIContext* context;
    bool metal;
};

RawRenderContext makeRawContext(bool useGPU) {
    CIContext* context = nil;
    bool explicitMetal = false;
    NSDictionary<CIContextOption, id>* contextOptions = @{
        kCIContextWorkingFormat : @(kCIFormatRGBAf),
        kCIContextCacheIntermediates : @NO,
        kCIContextOutputPremultiplied : @NO,
    };
    id<MTLDevice> metalDevice = useGPU ? MTLCreateSystemDefaultDevice() : nil;
    explicitMetal = metalDevice != nil;
    if (!useGPU) {
        NSDictionary<CIContextOption, id>* softwareOptions = @{
            kCIContextWorkingFormat : @(kCIFormatRGBAf),
            kCIContextCacheIntermediates : @NO,
            kCIContextOutputPremultiplied : @NO,
            kCIContextUseSoftwareRenderer : @YES,
        };
        context = [CIContext contextWithOptions:softwareOptions];
    } else {
        context = metalDevice == nil
            ? [CIContext contextWithOptions:contextOptions]
            : [CIContext contextWithMTLDevice:metalDevice options:contextOptions];
    }
    if (context == nil && metalDevice != nil) {
        NSDictionary<CIContextOption, id>* compatibleMetalOptions = @{
            kCIContextCacheIntermediates : @NO,
            kCIContextOutputPremultiplied : @NO,
        };
        context = [CIContext contextWithMTLDevice:metalDevice options:compatibleMetalOptions];
    }
    if (context == nil && useGPU) {
        NSDictionary<CIContextOption, id>* compatibleCPUOptions = @{
            kCIContextCacheIntermediates : @NO,
            kCIContextOutputPremultiplied : @NO,
        };
        explicitMetal = false;
        context = [CIContext contextWithOptions:compatibleCPUOptions];
    }
    return {context, explicitMetal};
}

const RawRenderContext& sharedRawContext(bool useGPU) {
    if (useGPU) {
        static const auto accelerated = makeRawContext(true);
        return accelerated;
    }
    static const auto software = makeRawContext(false);
    return software;
}

#if defined(__aarch64__)
// Four RGBA pixels can stay untouched when every colour is nonnegative
// and finite and coverage is in (0, 1]. Unsigned order rejects negative
// zero, infinities and NaNs as well. Leave those to the scalar path.
bool unchangedCameraPixels(const float* pixels) {
    const auto values = vld4q_f32(pixels);
    const auto rg = vmaxq_u32(vreinterpretq_u32_f32(values.val[0]), vreinterpretq_u32_f32(values.val[1]));
    const auto rgb = vmaxq_u32(rg, vreinterpretq_u32_f32(values.val[2]));
    const auto alpha = vsubq_u32(vreinterpretq_u32_f32(values.val[3]), vdupq_n_u32(1));
    const auto invalid = vorrq_u32(vcgeq_u32(rgb, vdupq_n_u32(0x7f800000)),
                                   vcgeq_u32(alpha, vdupq_n_u32(0x3f800000)));
    return vmaxvq_u32(invalid) == 0;
}
#endif

// Exposure and non-automatic white balance are already applied by
// CIRAWFilter. For linear camera black there is only the alpha-zero rule
// left, which can run in the same pass as finite checks and clamping.
const char* finishPixels(ImageBuffer& image, RawDecodeOptions options, unsigned leadingRows = 0) {
    options.exposureBias = 0.F;
    if (options.whiteBalanceMode == RawWhiteBalanceMode::Daylight ||
        options.whiteBalanceMode == RawWhiteBalanceMode::Manual)
        options.whiteBalanceMode = RawWhiteBalanceMode::Camera;
    const bool cameraLinear = options.linearOutput && options.blackLevelMode == RawBlackLevelMode::Camera &&
                              options.whiteBalanceMode == RawWhiteBalanceMode::Camera;
    if (leadingRows && (!cameraLinear || leadingRows >= image.height)) return "Invalid RAW overlap";
    const auto leading = std::size_t(leadingRows) * image.width;
    std::atomic<std::size_t> firstInvalid{image.sampleCount()};
    detail::parallelRanges(image.pixelCount() - leading, 65536, [&](std::size_t first, std::size_t last) noexcept {
        first += leading;
        last += leading;
        auto invalid = image.sampleCount();
        for (auto pixel = first; pixel < last; ++pixel) {
            const auto offset = pixel * image.channels;
#if defined(__aarch64__)
            if (cameraLinear && image.channels == 4 && last - pixel >= 4 &&
                unchangedCameraPixels(image.pixels.data() + offset)) {
                pixel += 3;
                continue;
            }
#endif
            for (std::size_t channel = 0; channel < 3; ++channel) {
                float& value = image.pixels[offset + channel];
                if (!std::isfinite(value)) invalid = std::min(invalid, offset + channel);
                value = options.linearOutput ? std::max(0.0F, value) : std::clamp(value, 0.0F, 1.0F);
            }
            float& alpha = image.pixels[offset + 3];
            if (!std::isfinite(alpha)) invalid = std::min(invalid, offset + 3);
            alpha = std::clamp(alpha, 0.0F, 1.0F);
            if (cameraLinear && alpha == 0) std::fill_n(image.pixels.data() + offset, 3, 0.F);
        }
        auto previous = firstInvalid.load(std::memory_order_relaxed);
        while (invalid < previous && !firstInvalid.compare_exchange_weak(previous, invalid, std::memory_order_relaxed)) {}
    });
    if (const auto invalid = firstInvalid.load(); invalid < image.sampleCount())
        return invalid % 4 == 3 ?
            "Core Image RAW decoder produced a non-finite alpha channel" :
            "Core Image RAW decoder produced non-finite color data";

    if (!cameraLinear) applyRawDecodeOptions(image, options);
    return nullptr;
}

} // namespace

ImageReadResult decodeAppleRawFloat(const std::filesystem::path& path, const RawDecodeOptions& options,
                                    const raster::RawBands* bands) {
    const detail::StageScope timer(detail::Stage::RawDecode);
    @autoreleasepool {
        @try {
            const auto pathString = path.string();
            NSString* filePath = [[NSString alloc] initWithBytes:pathString.data()
                                                          length:pathString.size()
                                                        encoding:NSUTF8StringEncoding];
            if (filePath == nil) {
                return rawDecodeError("InputPathInvalid", "Could not convert RAW path to an Apple file URL");
            }

            CIRAWFilter* rawFilter = [CIRAWFilter filterWithImageURL:[NSURL fileURLWithPath:filePath]];
            if (rawFilter == nil) {
                return rawDecodeError("RawDecodeUnavailable", "Core Image could not create a RAW decoder");
            }

            rawFilter.draftModeEnabled = options.demosaicQuality == RawDemosaicQuality::Fast;
            rawFilter.scaleFactor = 1.0F;
            rawFilter.exposure = options.exposureBias;
            if (options.whiteBalanceMode == RawWhiteBalanceMode::Daylight) {
                rawFilter.neutralTemperature = 5500.0F;
                rawFilter.neutralTint = 0.0F;
            } else if (options.whiteBalanceMode == RawWhiteBalanceMode::Manual) {
                rawFilter.neutralTemperature = options.manualWhiteBalanceTemperature;
                rawFilter.neutralTint = options.manualWhiteBalanceTint;
            }
            if (options.linearOutput) {
                rawFilter.boostAmount = 0.0F;
                // RAW edge enhancement creates a dark undershoot around
                // bright stars which persists through subpixel registration.
                if (options.suppressSharpening && rawFilter.sharpnessSupported)
                    rawFilter.sharpnessAmount = 0.0F;
                if (rawFilter.localToneMapSupported) {
                    rawFilter.localToneMapAmount = 0.0F;
                }
                rawFilter.extendedDynamicRangeAmount = 0.0F;
            }

            CIImage* outputImage = rawFilter.outputImage;
            if (outputImage == nil) {
                return rawDecodeError("RawDecodeFailed", "Core Image RAW decoder produced no image");
            }

            const CGRect extent = CGRectIntegral(outputImage.extent);
            if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent) || !std::isfinite(extent.size.width) ||
                !std::isfinite(extent.size.height) || extent.size.width > std::numeric_limits<std::uint32_t>::max() ||
                extent.size.height > std::numeric_limits<std::uint32_t>::max()) {
                return rawDecodeError("RawDecodeFailed", "Core Image RAW decoder produced invalid dimensions");
            }

            const auto width = static_cast<std::uint32_t>(extent.size.width);
            const auto height = static_cast<std::uint32_t>(extent.size.height);
            if (width == 0 || height == 0 ||
                static_cast<std::size_t>(width) > std::numeric_limits<std::size_t>::max() / height / 4U) {
                return rawDecodeError("RawDecodeFailed",
                                      "Core Image RAW dimensions exceed the addressable buffer size");
            }

            if (bands && (width != bands->width || height != bands->height))
                return rawDecodeError("ImageDimensionsMismatch", "Unexpected RAW cache geometry");
            constexpr std::uint32_t renderRows = 512;
            const auto history = bands ? bands->overlap : 0;
            if (history > renderRows) return rawDecodeError("RawDecodeFailed", "RAW overlap exceeds one band");
            ImageReadResult result;
            result.backend = ImageReadBackend::AppleRaw;
            result.image.width = width;
            result.image.height = bands ? std::min(height, renderRows) : height;
            result.image.channels = 4;
            result.image.format = PixelFormat::Float32RGBA;
            result.image.colorEncoding = options.linearOutput ? ColorEncoding::Linear : ColorEncoding::SRGB;
            result.image.sourceBitsPerChannel = 16;
            try {
                if (history) result.image.pixels.reserve(std::size_t(renderRows + history) * width * 4);
                result.image.pixels.resize(result.image.sampleCount());
            } catch (const std::bad_alloc&) {
                return rawDecodeError("ImageAllocationFailed", "Could not allocate the Float32 RAW image buffer");
            }

            CGColorSpaceRef outputColorSpace =
                CGColorSpaceCreateWithName(options.linearOutput ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceSRGB);
            if (outputColorSpace == nullptr) {
                return rawDecodeError("RawDecodeFailed", "Could not create the RAW output color space");
            }

            CIContext* context = nil;
            @try {
                const auto& renderer = sharedRawContext(options.useGPU);
                context = renderer.context;
                const bool explicitMetal = renderer.metal;
                if (context == nil) {
                    return rawDecodeError("RawDecodeFailed", "Could not create the Core Image RAW rendering context");
                }

                detail::recordBackend(explicitMetal ? "metal" : options.useGPU ? "core-image-auto" : "cpu",
                                      options.useGPU && !explicitMetal ? "explicit Metal context unavailable" : "");
                const auto rowBytes = static_cast<ptrdiff_t>(width) * 4 * static_cast<ptrdiff_t>(sizeof(float));
                // At most one previous band can be in flight. Join before
                // reusing its pixels or returning from the decoder.
                const bool overlap = bands && options.useGPU && detail::rangeWorkerLimit >= 4 && height > renderRows;
                ImageBuffer previous;
                previous.width = width;
                previous.height = renderRows;
                previous.colorEncoding = result.image.colorEncoding;
                PixelStorage tail;
                const auto consume = [&](ImageBuffer& band) {
                    const auto leading = tail.empty() ? 0 : history;
                    if (finishPixels(band, options, leading)) return false;
                    if (leading) std::copy(tail.begin(), tail.end(), band.pixels.begin());
                    if (!bands->consume(band)) return false;
                    if (history && band.height >= history) {
                        const auto n = std::size_t(history) * width * 4;
                        tail.assign(band.pixels.end() - n, band.pixels.end());
                    }
                    return true;
                };
                for (std::uint32_t outputRow = 0; outputRow < height;) {
                    const auto rows = std::min(renderRows, height - outputRow);
                    const auto leading = outputRow ? history : 0;
                    if (bands) {
                        result.image.height = rows + leading;
                        if (history) result.image.pixels.reserve(std::size_t(renderRows + history) * width * 4);
                        result.image.pixels.resize(result.image.sampleCount());
                    }
                    const CGRect bounds = CGRectMake(
                        extent.origin.x,
                        CGRectGetMaxY(extent) - static_cast<CGFloat>(outputRow + rows),
                        extent.size.width,
                        static_cast<CGFloat>(rows)
                    );
                    const auto render = [&] {
                        [context render:outputImage
                               toBitmap:result.image.pixels.data() + std::size_t(bands ? leading : outputRow) * width * 4U
                               rowBytes:rowBytes
                                 bounds:bounds
                                 format:kCIFormatRGBAf
                             colorSpace:outputColorSpace];
                    };
                    bool ok = true;
                    if (overlap && outputRow) {
                        // Keep Objective-C exceptions within their originating
                        // thread. Always join the cache worker before fallback.
                        NSException* __strong renderError = nil;
                        detail::runWorkers(2, [&](std::size_t worker) {
                            if (worker) {
                                const detail::ScopedRangeWorkerLimit budget(detail::rangeWorkerLimit - 1);
                                ok = consume(previous);
                            } else {
                                @try { render(); }
                                @catch (NSException* error) { renderError = error; }
                            }
                        });
                        if (renderError) return rawDecodeError("RawDecodeFailed", exceptionMessage(renderError));
                    } else render();
                    outputRow += rows;
                    if (overlap && outputRow < height) {
                        previous.height = result.image.height;
                        previous.pixels.swap(result.image.pixels);
                    } else if (ok && bands) ok = consume(result.image);
                    if (!ok) return rawDecodeError("RawDecodeFailed", "RAW cache declined a band");
                }
            } @finally {
                CGColorSpaceRelease(outputColorSpace);
            }

            if (!bands) {
                if (const auto* error = finishPixels(result.image, options))
                    return rawDecodeError("RawDecodeFailed", error);
            } else {
                result.image.height = height;
                PixelStorage{}.swap(result.image.pixels);
            }
            result.ok = true;
            return result;
        } @catch (NSException* exception) {
            return rawDecodeError("RawDecodeFailed", exceptionMessage(exception));
        }
    }
}

} // namespace photonstack
