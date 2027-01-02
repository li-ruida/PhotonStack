#include "ImageResizer.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/ImageResizer.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <new>
#include <stdexcept>
#include <string>

#include "StraightAlphaSampling.hpp"

namespace photonstack {
namespace {

ResizeResult resizeError(std::string code, std::string message) {
    ResizeResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

} // namespace

ResizeResult ImageResizer::resizeToWidth(const ImageBuffer& input, std::uint32_t targetWidth) const {
    if (input.empty() || input.channels != 4 || input.pixels.size() != input.sampleCount() ||
        !std::all_of(input.pixels.begin(), input.pixels.end(), [](float value) {
            return std::isfinite(value);
        })) {
        return resizeError("ImageBufferInvalid", "Input image must be non-empty finite Float32 RGBA");
    }
    if (targetWidth == 0) {
        return resizeError("ArgumentInvalid", "Target width must be greater than zero");
    }

    const double targetHeightValue = detail::scaledHeight(input.width, input.height, targetWidth);
    if (!std::isfinite(targetHeightValue) || targetHeightValue > std::numeric_limits<std::uint32_t>::max()) {
        return resizeError("ImageDimensionsInvalid", "Resized image dimensions exceed the supported limit");
    }
    const auto targetHeight = std::max<std::uint32_t>(1, static_cast<std::uint32_t>(targetHeightValue));
    const auto pixelCount = static_cast<std::size_t>(targetWidth) * targetHeight;
    if (pixelCount > std::numeric_limits<std::size_t>::max() / input.channels) {
        return resizeError("ImageDimensionsInvalid", "Resized image sample count exceeds the supported limit");
    }

    ImageBuffer output;
    output.width = targetWidth;
    output.height = targetHeight;
    output.channels = input.channels;
    output.format = input.format;
    output.colorEncoding = input.colorEncoding;
    output.sourceBitsPerChannel = input.sourceBitsPerChannel;
    std::vector<float> columns;
    try {
        columns = detail::sourceColumns(input.width, targetWidth);
        output.pixels.assign(pixelCount * input.channels, 0.0F);
    } catch (const std::bad_alloc&) {
        return resizeError("MemoryAllocationFailed", "Unable to allocate the resized image");
    } catch (const std::length_error&) {
        return resizeError("MemoryAllocationFailed", "Unable to allocate the resized image");
    }

    const float scaleY = static_cast<float>(input.height) / static_cast<float>(targetHeight);

    detail::parallelRows(targetWidth, targetHeight, [&](int y) noexcept {
        const float sourceY = detail::sourcePosition(y, scaleY);
        for (std::uint32_t x = 0; x < targetWidth; ++x) {
            const auto outputOffset = (static_cast<std::size_t>(y) * targetWidth + x) * output.channels;
            detail::sampleBilinearPixel(input, columns[x], sourceY, true, output.pixels.data() + outputOffset);
        }
    });

    ResizeResult result;
    result.ok = true;
    result.image = std::move(output);
    return result;
}

} // namespace photonstack
