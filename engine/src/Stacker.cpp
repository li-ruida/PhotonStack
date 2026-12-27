#include "Platform/Accelerator.hpp"
#include "Platform/Paths.hpp"
#include "Platform/RasterBackend.hpp"
#include "Platform/StorageProfile.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/RawCodec.hpp"
#include "FrameReadAhead.hpp"
#include "Integration/RobustTile.hpp"
#include "RegisteredStackCache.hpp"
#include "photonstack/WorkingMemory.hpp"
#include "photonstack/Runtime/ResourcePlan.hpp"
#include "photonstack/Runtime/TilePipeline.hpp"
#include "photonstack/Storage/FrameTileReader.hpp"
#include "photonstack/WorkerPool.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/Stacker.hpp"

#include <algorithm>
#include <type_traits>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <exception>
#include <fstream>
#include <limits>
#include <numeric>
#include <set>
#include <span>
#include <string>
#include <system_error>
#include <thread>
#include <utility>
#include <vector>


#include "photonstack/FrameQualityAnalyzer.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/Registration.hpp"

#include "StreamingStackAccumulator.hpp"

namespace photonstack {
namespace {

StackResult stackError(std::string code, std::string message) {
    StackResult result;
    result.ok = false;
    result.errorCode = std::move(code);
    result.message = std::move(message);
    return result;
}

StackResult notifyInputConsumed(const StackOptions& options, std::size_t inputIndex) {
    try {
        if (options.inputConsumed) options.inputConsumed(inputIndex);
    } catch (const std::exception& error) {
        return stackError("InputReleaseFailed", "Unable to release consumed input " +
            std::to_string(inputIndex) + ": " + error.what());
    } catch (...) {
        return stackError("InputReleaseFailed", "Unable to release consumed input " + std::to_string(inputIndex));
    }
    StackResult result;
    result.ok = true;
    return result;
}

ImageBuffer createOutputLike(const ImageBuffer& image) {
    ImageBuffer output;
    output.width = image.width;
    output.height = image.height;
    output.channels = image.channels;
    output.format = image.format;
    output.colorEncoding = image.colorEncoding;
    output.sourceBitsPerChannel = image.sourceBitsPerChannel;
    output.pixels.assign(image.sampleCount(), 0.0F);
    return output;
}

using integration::hasAlpha;
using integration::rowPixelCoverage;
using integration::processRobustTile;

float pixelCoverage(const ImageBuffer& image, std::size_t pixel) {
    return rowPixelCoverage(image.pixels.data(), image.channels, pixel * image.channels);
}

unsigned backgroundStride(const ImageBuffer& image) {
    // Alternate CFA phases even if the dimensions give an even stride.
    return std::max(1U, static_cast<unsigned>(std::sqrt(image.pixelCount() / 65536.0))) | 1U;
}

std::array<float, 3> sampledBackground(const ImageBuffer& image, const detail::RegisteredFits* frame = nullptr,
                                       bool sampledGrid = false) {
    const detail::StageScope timer(detail::Stage::Normalize);
    std::array<std::vector<float>, 3> values;
    const auto stride = sampledGrid ? 1U : backgroundStride(image);
    const auto channels = std::min<std::uint16_t>(3, image.channels);
    auto sample = [&](unsigned step, float minimum) {
        float maximum = 0;
        for (std::uint32_t y = 0; y < image.height; y += step)
            for (std::uint32_t x = 0; x < image.width; x += step) {
                const auto pixel = static_cast<std::size_t>(y) * image.width + x;
                float registered[4];
                if (frame) frame->sample(image, x, y, registered);
                const float* samples = frame ? registered : image.pixels.data() + pixel * image.channels;
                const float coverage = rowPixelCoverage(samples, image.channels, 0);
                maximum = std::max(maximum, coverage);
                if (coverage <= 0 || coverage < minimum) continue;
                for (std::uint16_t c = 0; c < channels; ++c)
                    values[c].push_back(samples[c]);
            }
        return maximum;
    };
    auto step = stride;
    auto maximum = sample(step, .99F);
    // A cropped panel may have no full-weight pixels. Use its best
    // supported samples. Missing coverage is not a zero-valued sky.
    if (values[0].empty()) {
        if (maximum <= 0 && stride > 1) {
            step = 1;
            maximum = sample(step, .99F);
        }
        if (maximum <= 0) return {std::numeric_limits<float>::quiet_NaN(), 0, 0};
        if (values[0].empty()) sample(step, maximum * .95F);
    }
    std::array<float, 3> result{};
    for (std::uint16_t c = 0; c < channels; ++c) {
        if (values[c].empty())
            continue;
        auto middle = values[c].begin() + values[c].size() / 2;
        std::nth_element(values[c].begin(), middle, values[c].end());
        result[c] = *middle;
    }
    return result;
}

// Weights here are exposure weights, never per-pixel rejection weights.
// The common pedestal must not vary across an overlap or a rejection mask.
struct EnsembleSky {
    std::array<double, 3> sum{};
    double total = 0;

    void add(const std::array<float, 3>& sky, double weight) {
        if (!std::isfinite(sky[0])) return;
        total += weight;
        for (unsigned c = 0; c < 3; ++c) sum[c] += weight * sky[c];
    }

    std::array<float, 3> mean() const {
        std::array<float, 3> sky{};
        if (total > 0)
            for (unsigned c = 0; c < 3; ++c) sky[c] = static_cast<float>(sum[c] / total);
        return sky;
    }
};

void shiftBackground(ImageBuffer& image, const std::array<float, 3>& background,
                     const std::array<float, 3>& reference) {
    if (!std::isfinite(background[0]) || !std::isfinite(reference[0])) return;
    const detail::StageScope timer(detail::Stage::Normalize);
    const auto channels = std::min<std::uint16_t>(3, image.channels);
    for (std::size_t pixel = 0; pixel < image.pixelCount(); ++pixel) {
        if (pixelCoverage(image, pixel) <= 0.0F)
            continue;
        for (std::uint16_t c = 0; c < channels; ++c) {
            image.pixels[pixel * image.channels + c] += reference[c] - background[c];
        }
    }
}

class StackProgressReporter {
  public:
    StackProgressReporter(const StackOptions& options, std::size_t frameCount)
        : options_(options), frameCount_(frameCount) {}

    void report(StackProgressStage stage, double progress, std::size_t frame = 0,
                std::uint32_t row = 0, std::uint32_t rowCount = 0) {
        if (!options_.progress) {
            return;
        }
        lastProgress_ = std::max(lastProgress_, std::clamp(progress, 0.0, 1.0));
        options_.progress({
            .stage = stage,
            .progress = lastProgress_,
            .frame = frame,
            .frameCount = frameCount_,
            .row = row,
            .rowCount = rowCount,
        });
    }

    void reportRow(StackProgressStage stage, std::uint32_t row, std::uint32_t rowCount,
                   double start, double end, std::size_t frame = 0) {
        const auto completed = row + 1;
        const auto interval = std::max<std::uint32_t>(1, rowCount / 100);
        if (completed != rowCount && completed % interval != 0) {
            return;
        }
        const double fraction = rowCount == 0 ? 1.0 : static_cast<double>(completed) / rowCount;
        report(stage, start + (end - start) * fraction, frame, completed, rowCount);
    }

  private:
    const StackOptions& options_;
    std::size_t frameCount_ = 0;
    double lastProgress_ = 0.0;
};

StackResult normalizeSingleFrameCoverage(ImageBuffer image, StackProgressReporter& progress,
                                         double start, double end) {
    progress.report(StackProgressStage::Finalizing, start, 0, 0, image.height);
    if (hasAlpha(image)) {
        for (std::uint32_t y = 0; y < image.height; ++y) {
            for (std::uint32_t x = 0; x < image.width; ++x) {
                const auto pixel = static_cast<std::size_t>(y) * image.width + x;
                const auto offset = pixel * image.channels;
                const float coverage = pixelCoverage(image, pixel);
                if (coverage > 1.0e-6F) {
                    image.pixels[offset + 3] = coverage;
                    continue;
                }
                for (std::uint16_t channel = 0; channel < image.channels; ++channel) {
                    image.pixels[offset + channel] = 0.0F;
                }
            }
            progress.reportRow(StackProgressStage::Finalizing, y, image.height, start, end);
        }
    } else {
        progress.report(StackProgressStage::Finalizing, end);
    }
    StackResult result;
    result.ok = true;
    result.image = std::move(image);
    return result;
}

StackResult validateStackFrame(std::uint32_t referenceWidth, std::uint32_t referenceHeight,
                               std::uint16_t referenceChannels, ColorEncoding referenceColorEncoding,
                               const ImageBuffer& frame,
                               const std::filesystem::path& input) {
    if (frame.empty()) {
        return stackError("ImageBufferInvalid", "Decoded image is empty: " + input.string());
    }
    if (frame.width != referenceWidth || frame.height != referenceHeight || frame.channels != referenceChannels) {
        return stackError("ImageDimensionsMismatch",
                          "All input images must have the same dimensions and channel count");
    }
    if (frame.colorEncoding != referenceColorEncoding) {
        return stackError("ImageColorEncodingMismatch",
                          "All input images must use the same color encoding before stacking");
    }
    StackResult result;
    result.ok = true;
    return result;
}

enum class AlignmentKind {
    None,
    Translation,
    Similarity,
    Affine,
    Distortion,
};

struct AlignmentPlan {
    RegistrationInterpolation interpolation = RegistrationInterpolation::Bilinear;
    AlignmentKind kind = AlignmentKind::None;
    Translation translation;
    SimilarityTransform similarity;
    AffineTransform affine;
    DistortionTransform distortion;
};

StackResult estimateStreamingAlignment(const PreparedRegistrationReference& reference, const ImageBuffer& moving,
                                       const StackOptions& options, std::size_t frameIndex, AlignmentPlan& plan) {
    plan.interpolation = options.interpolation;
    const Registration registration;
    StackResult result;
    result.ok = true;
    if (options.alignDistortion) {
        const auto registrationResult =
            registration.estimateDistortion(reference, moving, plan.distortion);
        if (!registrationResult.ok) {
            return stackError(registrationResult.errorCode, "Failed to align frame " + std::to_string(frameIndex) +
                                                                ": " + registrationResult.message);
        }
        plan.kind = AlignmentKind::Distortion;
        result.alignmentFallbacks = registrationResult.usedFallback ? 1 : 0;
        result.minimumAlignmentMatches = registrationResult.matches;
    } else if (options.alignAffine) {
        const auto registrationResult = registration.estimateAffine(reference, moving);
        if (!registrationResult.ok) {
            return stackError(registrationResult.errorCode, "Failed to align frame " + std::to_string(frameIndex) +
                                                                ": " + registrationResult.message);
        }
        plan.kind = AlignmentKind::Affine;
        plan.affine = registrationResult.affine;
        result.alignmentFallbacks = registrationResult.usedFallback ? 1 : 0;
        result.centroidRefinedFrames = registrationResult.usedCentroidRefinement ? 1 : 0;
        result.centroidRefinementFallbacks = options.registration.refineSimilarityCentroids &&
                                            !registrationResult.usedCentroidRefinement ? 1 : 0;
        result.centroidAffineFrames = registrationResult.usedCentroidAffine ? 1 : 0;
        result.centroidSimilarityRetainedFrames = registrationResult.usedCentroidRefinement &&
                                                 !registrationResult.usedCentroidAffine ? 1 : 0;
        result.minimumAlignmentMatches = registrationResult.matches;
    } else if (options.alignSimilarity) {
        const auto registrationResult = registration.estimateSimilarity(reference, moving);
        if (!registrationResult.ok) {
            return stackError(registrationResult.errorCode, "Failed to align frame " + std::to_string(frameIndex) +
                                                                ": " + registrationResult.message);
        }
        plan.kind = AlignmentKind::Similarity;
        plan.similarity = registrationResult.transform;
        result.alignmentFallbacks = registrationResult.usedFallback ? 1 : 0;
        result.centroidRefinedFrames = registrationResult.usedCentroidRefinement ? 1 : 0;
        result.centroidRefinementFallbacks = options.registration.refineSimilarityCentroids &&
                                            !registrationResult.usedCentroidRefinement ? 1 : 0;
        result.minimumAlignmentMatches = registrationResult.matches;
    } else if (options.alignTranslation) {
        const auto registrationResult = registration.estimateTranslation(reference, moving);
        if (!registrationResult.ok) {
            return stackError(registrationResult.errorCode, "Failed to align frame " + std::to_string(frameIndex) +
                                                                ": " + registrationResult.message);
        }
        plan.kind = AlignmentKind::Translation;
        plan.translation = registrationResult.translation;
        result.minimumAlignmentMatches = registrationResult.matches;
    } else {
        return result;
    }
    result.alignedFrames = 1;
    return result;
}

bool renderAlignmentRows(const ImageBuffer& image, const AlignmentPlan& plan, const RegistrationRowConsumer& consumer) {
    const Registration registration(plan.interpolation);
    switch (plan.kind) {
    case AlignmentKind::Translation:
        return registration.renderTranslationRows(image, plan.translation, consumer);
    case AlignmentKind::Similarity:
        return registration.renderSimilarityRows(image, plan.similarity, consumer);
    case AlignmentKind::Affine:
        return registration.renderAffineRows(image, plan.affine, consumer);
    case AlignmentKind::Distortion:
        return registration.renderDistortionRows(image, plan.distortion, consumer);
    case AlignmentKind::None:
        break;
    }
    return false;
}

bool isExtremaMethod(StackMethod method) {
    return method == StackMethod::Maximum || method == StackMethod::Minimum;
}

using detail::StreamingStackAccumulator;

void accumulateStreamingFrame(StreamingStackAccumulator& accumulator, const ImageBuffer& frame, double weight,
                              StackProgressReporter& progress, std::size_t frameNumber,
                              double start, double end) {
    progress.report(StackProgressStage::Accumulating, start, frameNumber, 0, accumulator.height());
    constexpr std::uint32_t batch = 128;
    for (std::uint32_t first = 0; first < accumulator.height(); first += batch) {
        const auto count = std::min(batch, accumulator.height() - first);
        detail::parallelRanges(count, std::max<std::size_t>(1, 16384 / accumulator.width()), [&](std::size_t begin, std::size_t finish) {
            for (auto row = begin; row < finish; ++row) {
                const auto y = first + row;
                accumulator.addRow(y, frame.pixels.data() + y * accumulator.rowSamples(), accumulator.rowSamples(), weight);
            }
        });
        progress.reportRow(StackProgressStage::Accumulating, first + count - 1, accumulator.height(), start, end, frameNumber);
    }
}

void finalizeStreamingAccumulator(StreamingStackAccumulator& accumulator, double totalWeight,
                                  StackProgressReporter& progress, double start, double end) {
    accumulator.beginFinalization();
    progress.report(StackProgressStage::Finalizing, start, 0, 0, accumulator.height());
    detail::parallelRanges(accumulator.height(), std::max<std::size_t>(1, 16384 / accumulator.width()), [&](std::size_t begin, std::size_t finish) {
        for (auto y = begin; y < finish; ++y) accumulator.finalizeRow(y, totalWeight);
    });
    progress.report(StackProgressStage::Finalizing, end, 0, accumulator.height(), accumulator.height());
}

struct TemporaryFrameCache {
    std::filesystem::path directory;

    TemporaryFrameCache() = default;
    TemporaryFrameCache(const TemporaryFrameCache&) = delete;
    TemporaryFrameCache& operator=(const TemporaryFrameCache&) = delete;

    ~TemporaryFrameCache() {
        if (directory.empty()) {
            return;
        }
        std::error_code error;
        std::filesystem::remove_all(directory, error);
    }

    [[nodiscard]] std::filesystem::path framePath(std::size_t index) const {
        return directory / ("frame-" + std::to_string(index) + ".f32");
    }
};

StackResult createTemporaryFrameCache(TemporaryFrameCache& cache, const std::filesystem::path& parent);
StackResult validateTemporaryStorage(const std::filesystem::path& directory, std::size_t frameBytes,
                                     std::size_t frameCount);
StackResult writeCachedAlignedFrame(const std::filesystem::path& path, const ImageBuffer& frame,
                                    const AlignmentPlan& alignment, std::vector<float>* luminance = nullptr,
                                    StackProgressReporter* progress = nullptr, std::size_t frameNumber = 0,
                                    double start = 0.0, double end = 0.0, PixelStorage* resident = nullptr);
StackResult accumulateCachedFrame(const std::filesystem::path& path, StreamingStackAccumulator& accumulator, double weight,
                                  StackProgressReporter* progress = nullptr, std::size_t frameNumber = 0,
                                  double start = 0.0, double end = 0.0);

StackResult streamAverageFiles(const std::vector<std::filesystem::path>& inputs, const StackOptions& options,
                               bool weighted) {
    if (inputs.empty()) {
        return stackError("InputMissing", "At least one input image is required");
    }

    StackProgressReporter progress(options, inputs.size());
    constexpr double framePhaseEnd = 0.82;
    const double frameSpan = framePhaseEnd / static_cast<double>(inputs.size());
    const std::size_t referenceIndex = options.alignDistortion && inputs.size() > 2 ? inputs.size() / 2 : 0;
    const bool externalReference = !options.alignmentReference.empty();
    const auto& referencePath = externalReference ? options.alignmentReference : inputs[referenceIndex];
    const ImageCodec codec;
    ImageReadOptions readOptions;
    readOptions.raw = options.raw;
    readOptions.fits.mode = options.fitsDecodeMode;
    readOptions.fits.maskNonFinitePixels = true;
    readOptions.fits.debayer = options.debayerFits;
    readOptions.fits.demosaic = options.fitsDemosaic;
    readOptions.fits.cfaInterpolationGains = options.cfaInterpolationGains;
    const auto readFrame = [&](const std::filesystem::path& path) {
        return options.readFrame ? options.readFrame(path) : codec.read(path, readOptions);
    };
    progress.report(StackProgressStage::Reading, 0.0, 1);
    auto referenceResult = readFrame(referencePath);
    if (!referenceResult.ok) {
        return stackError(referenceResult.errorCode,
                          "Failed to read " + referencePath.string() + ": " + referenceResult.message);
    }
    if (referenceResult.image.empty()) {
        return stackError("ImageBufferInvalid", "Decoded image is empty: " + referencePath.string());
    }
    const double referenceReadEnd = externalReference ? 0.0 : frameSpan * 0.08;
    progress.report(StackProgressStage::Reading, referenceReadEnd, 1);
    if (inputs.size() == 1 && !externalReference) {
        auto result = normalizeSingleFrameCoverage(std::move(referenceResult.image), progress, referenceReadEnd, 1.0);
        if (result.ok) {
            const auto released = notifyInputConsumed(options, 0);
            if (!released.ok) return released;
        }
        return result;
    }

    const bool requiresAlignment =
        options.alignDistortion || options.alignAffine || options.alignSimilarity || options.alignTranslation;
    ImageBuffer reference = std::move(referenceResult.image);
    const auto referenceBackground =
        options.normalizeBackground ? sampledBackground(reference) : std::array<float, 3>{};
    const auto referenceWidth = reference.width;
    const auto referenceHeight = reference.height;
    const auto referenceChannels = reference.channels;
    const auto referenceColorEncoding = reference.colorEncoding;
    StreamingStackAccumulator accumulator(reference, options.method);
    TemporaryFrameCache weightedAlignmentCache;
    PixelStorage weightedResident;
    if (requiresAlignment && weighted && reference.sampleCount() <= detail::optionalMemoryBudget() / (4 * sizeof(float))) {
        try { weightedResident.resize(reference.sampleCount()); } catch (const std::bad_alloc&) {}
    }
    if (weighted && requiresAlignment && weightedResident.empty()) {
        const auto cacheResult = createTemporaryFrameCache(weightedAlignmentCache, options.temporaryDirectory);
        if (!cacheResult.ok) {
            return cacheResult;
        }
        const auto storageResult = validateTemporaryStorage(weightedAlignmentCache.directory,
                                                            reference.sampleCount() * sizeof(float), 1);
        if (!storageResult.ok) {
            return storageResult;
        }
    }
    const FrameQualityAnalyzer analyzer;
    const auto frameWeight = [&](const ImageBuffer& frame, std::size_t index) {
        const double explicitWeight = options.frameWeights.empty() ? 1.0F : options.frameWeights[index];
        if (!weighted) {
            return explicitWeight;
        }
        const auto quality = analyzer.analyze(frame);
        return explicitWeight * (quality.ok ? std::max(0.01F, quality.score) : 1.0F);
    };

    const bool ensemble = options.normalizeBackground && options.ensembleBackground && !externalReference;
    // If the first frame is empty, accumulate around zero until the
    // exposure-weighted sky can be restored at the end.
    const auto pivot = ensemble && !std::isfinite(referenceBackground[0])
        ? std::array<float, 3>{} : referenceBackground;
    EnsembleSky sky;
    double totalWeight = 0;
    if (!externalReference) {
        totalWeight = frameWeight(reference, referenceIndex);
        if (ensemble) sky.add(referenceBackground, totalWeight);
        accumulateStreamingFrame(accumulator, reference, totalWeight, progress, 1, referenceReadEnd, frameSpan);
        const auto released = notifyInputConsumed(options, referenceIndex);
        if (!released.ok) return released;
    }
    std::optional<PreparedRegistrationReference> prepared;
    if (requiresAlignment && (externalReference || inputs.size() > 1))
        prepared.emplace(Registration().prepareReference(std::move(reference), options.registration, options.alignDistortion));
    else
        PixelStorage().swap(reference.pixels);
    StackResult metrics;
    metrics.ok = true;
    std::size_t processedFrames = externalReference ? 0 : 1;

    detail::FrameReadAhead ahead(referenceWidth, referenceHeight, !options.readFrame && !options.inputConsumed,
                                 weightedResident.size() * sizeof(float));
    for (std::size_t index = 0; index < inputs.size(); ++index) {
        if (!externalReference && index == referenceIndex) {
            continue;
        }
        ++processedFrames;
        const double frameStart = frameSpan * static_cast<double>(processedFrames - 1);
        const double frameEnd = frameStart + frameSpan;
        const double readEnd = frameStart + frameSpan * 0.08;
        const double alignmentEnd = frameStart + frameSpan * 0.45;
        progress.report(StackProgressStage::Reading, frameStart, processedFrames);
        auto readResult = ahead.read(inputs[index], readFrame);
        auto next = index + 1;
        if (!externalReference && next == referenceIndex) ++next;
        if (readResult.ok && next < inputs.size()) ahead.schedule(inputs[next], readFrame);
        if (!readResult.ok) {
            return stackError(readResult.errorCode,
                              "Failed to read " + inputs[index].string() + ": " + readResult.message);
        }
        const auto validation = validateStackFrame(referenceWidth, referenceHeight, referenceChannels,
                                                   referenceColorEncoding, readResult.image, inputs[index]);
        if (!validation.ok) {
            return validation;
        }
        progress.report(StackProgressStage::Reading, readEnd, processedFrames);
        std::array<float, 3> frameSky{};
        if (options.normalizeBackground) {
            frameSky = sampledBackground(readResult.image);
            shiftBackground(readResult.image, frameSky, pivot);
        }

        AlignmentPlan alignmentPlan;
        StackResult alignment;
        alignment.ok = true;
        if (requiresAlignment) {
            progress.report(StackProgressStage::Aligning, readEnd, processedFrames);
            alignment = estimateStreamingAlignment(*prepared, readResult.image, options, index, alignmentPlan);
            progress.report(StackProgressStage::Aligning, alignmentEnd, processedFrames);
        }
        if (!alignment.ok) {
            return alignment;
        }

        if (requiresAlignment && !weighted) {
            const float weight = options.frameWeights.empty() ? 1.0F : options.frameWeights[index];
            progress.report(StackProgressStage::Accumulating, alignmentEnd, processedFrames, 0,
                            readResult.image.height);
            const bool rendered = renderAlignmentRows(
                readResult.image, alignmentPlan, [&](std::uint32_t row, const float* samples, std::size_t sampleCount) {
                    const bool accumulated = accumulator.addRow(row, samples, sampleCount, weight);
                    if (accumulated) {
                        progress.reportRow(StackProgressStage::Accumulating, row, readResult.image.height,
                                           alignmentEnd, frameEnd, processedFrames);
                    }
                    return accumulated;
                });
            if (!rendered) {
                return stackError("ImageBufferInvalid",
                                  "Alignment row rendering failed for frame " + std::to_string(index));
            }
            if (ensemble) sky.add(frameSky, weight);
            totalWeight += weight;
        } else if (requiresAlignment) {
            std::vector<float> luminance;
            const auto cachePath = weightedAlignmentCache.framePath(0);
            const double cacheEnd = frameStart + frameSpan * 0.68;
            const double accumulationStart = frameStart + frameSpan * 0.74;
            const auto writeResult = writeCachedAlignedFrame(cachePath, readResult.image, alignmentPlan, &luminance,
                                                             &progress, processedFrames, alignmentEnd, cacheEnd,
                                                             weightedResident.empty() ? nullptr : &weightedResident);
            if (!writeResult.ok) {
                return writeResult;
            }
            const auto quality = analyzer.analyzeLuminance(referenceWidth, referenceHeight, luminance);
            const double weight = static_cast<double>(quality.ok ? std::max(0.01F, quality.score) : 1.0F) *
                                 (options.frameWeights.empty() ? 1.0F : options.frameWeights[index]);
            std::vector<float>().swap(luminance);
            if (!weightedResident.empty()) {
                ImageBuffer aligned;
                aligned.width = referenceWidth; aligned.height = referenceHeight; aligned.channels = referenceChannels;
                aligned.pixels.swap(weightedResident);
                accumulateStreamingFrame(accumulator, aligned, weight, progress, processedFrames, accumulationStart, frameEnd);
                aligned.pixels.swap(weightedResident);
            } else {
                const auto accumulationResult = accumulateCachedFrame(cachePath, accumulator, weight, &progress,
                                                                      processedFrames, accumulationStart, frameEnd);
                if (!accumulationResult.ok) return accumulationResult;
            }
            if (ensemble) sky.add(frameSky, weight);
            totalWeight += weight;
        } else {
            const double weight = frameWeight(readResult.image, index);
            if (ensemble) sky.add(frameSky, weight);
            totalWeight += weight;
            accumulateStreamingFrame(accumulator, readResult.image, weight, progress, processedFrames,
                                     readEnd, frameEnd);
        }
        const auto released = notifyInputConsumed(options, index);
        if (!released.ok) return released;
        metrics.alignedFrames += alignment.alignedFrames;
        metrics.alignmentFallbacks += alignment.alignmentFallbacks;
        metrics.centroidRefinedFrames += alignment.centroidRefinedFrames;
        metrics.centroidRefinementFallbacks += alignment.centroidRefinementFallbacks;
        metrics.centroidAffineFrames += alignment.centroidAffineFrames;
        metrics.centroidSimilarityRetainedFrames += alignment.centroidSimilarityRetainedFrames;
        if (alignment.minimumAlignmentMatches > 0) {
            metrics.minimumAlignmentMatches =
                metrics.minimumAlignmentMatches == 0
                    ? alignment.minimumAlignmentMatches
                    : std::min(metrics.minimumAlignmentMatches, alignment.minimumAlignmentMatches);
        }
    }

    if (totalWeight <= 0.0F) {
        return stackError("StackWeightInvalid", "Average produced zero total weight");
    }
    // Alignment no longer needs its reference. Release it before allocating
    // the Float32 output alongside the double-precision accumulator.
    prepared.reset();
    PixelStorage().swap(weightedResident);
    finalizeStreamingAccumulator(accumulator, totalWeight, progress, framePhaseEnd, 1.0);
    metrics.image = accumulator.takeImage();
    // Streaming cannot know the final sky until the last frame. A constant
    // offset commutes with the mean and extrema, including partial coverage.
    if (ensemble) shiftBackground(metrics.image, pivot, sky.mean());
    return metrics;
}

StackResult createTemporaryFrameCache(TemporaryFrameCache& cache, const std::filesystem::path& parent) {
    std::error_code error;
    const auto root = parent.empty() ? std::filesystem::temp_directory_path(error) : parent;
    if (error) {
        return stackError("TemporaryStorageUnavailable", "Unable to find the temporary directory: " + error.message());
    }

    cache.directory = platform::createCacheDirectory(root, platform::CacheKind::Stack, error);
    if (error) return stackError("TemporaryStorageUnavailable", "Unable to create the stack cache: " + error.message());
    StackResult result;
    result.ok = true;
    return result;
}

StackResult validateTemporaryStorage(const std::filesystem::path& directory, std::size_t frameBytes,
                                     std::size_t frameCount) {
    if (frameCount > 0 && frameBytes > std::numeric_limits<std::uintmax_t>::max() / frameCount) {
        return stackError("TemporaryStorageInsufficient", "Stack cache size exceeds the supported limit");
    }
    const auto requiredBytes = static_cast<std::uintmax_t>(frameBytes) * frameCount;
    std::error_code error;
    const auto space = std::filesystem::space(directory, error);
    if (error) {
        return stackError("TemporaryStorageUnavailable", "Unable to inspect temporary storage: " + error.message());
    }
    constexpr std::uintmax_t minimumReserve = 64ULL * 1024ULL * 1024ULL;
    if (space.available < requiredBytes || space.available - requiredBytes < minimumReserve) {
        return stackError("TemporaryStorageInsufficient",
                          "Stack requires " + std::to_string(requiredBytes) + " temporary bytes, but only " +
                              std::to_string(space.available) + " are available");
    }
    StackResult result;
    result.ok = true;
    return result;
}

StackResult writeCachedFrame(const std::filesystem::path& path, const ImageBuffer& frame,
                             StackProgressReporter* progress = nullptr, std::size_t frameNumber = 0,
                             double start = 0.0, double end = 0.0) {
    const detail::StageScope timer(detail::Stage::Write);
    std::ofstream output(path, std::ios::binary | std::ios::trunc);
    if (!output) {
        return stackError("TemporaryStorageWriteFailed", "Unable to open stack cache file: " + path.string());
    }
    if (progress != nullptr) {
        progress->report(StackProgressStage::Caching, start, frameNumber, 0, frame.height);
    }
    const auto rowSamples = static_cast<std::size_t>(frame.width) * frame.channels;
    const auto rowsPerChunk = std::max<std::uint32_t>(1, frame.height / 100);
    for (std::uint32_t startRow = 0; startRow < frame.height; startRow += rowsPerChunk) {
        const auto rowCount = std::min(rowsPerChunk, frame.height - startRow);
        const auto sampleOffset = static_cast<std::size_t>(startRow) * rowSamples;
        const auto sampleCount = static_cast<std::size_t>(rowCount) * rowSamples;
        output.write(reinterpret_cast<const char*>(frame.pixels.data() + sampleOffset),
                     static_cast<std::streamsize>(sampleCount * sizeof(float)));
        if (!output) {
            break;
        }
        if (progress != nullptr) {
            progress->reportRow(StackProgressStage::Caching, startRow + rowCount - 1, frame.height,
                                start, end, frameNumber);
        }
    }
    output.close();
    if (!output) {
        return stackError("TemporaryStorageWriteFailed", "Unable to write stack cache file: " + path.string());
    }
    StackResult result;
    result.ok = true;
    return result;
}

StackResult writeCachedAlignedFrame(const std::filesystem::path& path, const ImageBuffer& frame,
                                    const AlignmentPlan& alignment, std::vector<float>* luminance,
                                    StackProgressReporter* progress, std::size_t frameNumber,
                                    double start, double end, PixelStorage* resident) {
    std::ofstream output;
    if (!resident) output.open(path, std::ios::binary | std::ios::trunc);
    if (!resident && !output) {
        return stackError("TemporaryStorageWriteFailed", "Unable to open stack cache file: " + path.string());
    }
    if (luminance != nullptr) {
        luminance->assign(frame.pixelCount(), 0.0F);
    }
    if (progress != nullptr) {
        progress->report(StackProgressStage::Caching, start, frameNumber, 0, frame.height);
    }
    const bool rendered =
        renderAlignmentRows(frame, alignment, [&](std::uint32_t row, const float* samples, std::size_t sampleCount) {
            if (resident) std::copy_n(samples, sampleCount, resident->data() + std::size_t(row) * frame.width * frame.channels);
            else output.write(reinterpret_cast<const char*>(samples),
                              static_cast<std::streamsize>(sampleCount * sizeof(float)));
            if (luminance != nullptr) {
                const auto rowOffset = static_cast<std::size_t>(row) * frame.width;
                for (std::uint32_t x = 0; x < frame.width; ++x) {
                    const auto sampleOffset = static_cast<std::size_t>(x) * frame.channels;
                    bool valid = true;
                    const auto colorChannels = std::min<std::uint16_t>(3, frame.channels);
                    for (std::uint16_t channel = 0; channel < colorChannels; ++channel) {
                        valid = valid && std::isfinite(samples[sampleOffset + channel]);
                    }
                    if (frame.channels == 4) {
                        valid = valid && std::isfinite(samples[sampleOffset + 3]) &&
                                samples[sampleOffset + 3] > 1.0e-6F;
                    }
                    (*luminance)[rowOffset + x] =
                        !valid
                            ? std::numeric_limits<float>::quiet_NaN()
                            : (frame.channels >= 3
                                   ? samples[sampleOffset] * 0.2126F + samples[sampleOffset + 1] * 0.7152F +
                                         samples[sampleOffset + 2] * 0.0722F
                                   : samples[sampleOffset]);
                }
            }
            const bool written = resident || static_cast<bool>(output);
            if (written && progress != nullptr) {
                progress->reportRow(StackProgressStage::Caching, row, frame.height, start, end, frameNumber);
            }
            return written;
        });
    if (!resident) output.close();
    if (!rendered || (!resident && !output)) {
        return stackError("TemporaryStorageWriteFailed", "Unable to write aligned stack cache file: " + path.string());
    }
    StackResult result;
    result.ok = true;
    return result;
}

StackResult accumulateCachedFrame(const std::filesystem::path& path, StreamingStackAccumulator& accumulator, double weight,
                                  StackProgressReporter* progress, std::size_t frameNumber,
                                  double start, double end) {
    std::ifstream input(path, std::ios::binary);
    if (!input) {
        return stackError("TemporaryStorageReadFailed", "Unable to open stack cache file: " + path.string());
    }
    const auto rowSamples = accumulator.rowSamples();
    const auto rowBytes = rowSamples * sizeof(float);
    std::vector<float> row(rowSamples, 0.0F);
    if (progress != nullptr) {
        progress->report(StackProgressStage::Accumulating, start, frameNumber, 0, accumulator.height());
    }
    for (std::uint32_t y = 0; y < accumulator.height(); ++y) {
        input.read(reinterpret_cast<char*>(row.data()), static_cast<std::streamsize>(rowBytes));
        if (input.gcount() != static_cast<std::streamsize>(rowBytes)) {
            return stackError("TemporaryStorageReadFailed", "Unable to read stack cache file: " + path.string());
        }
        if (!accumulator.addRow(y, row.data(), row.size(), weight)) {
            return stackError("ImageBufferInvalid", "Cached alignment row does not match the output image");
        }
        if (progress != nullptr) {
            progress->reportRow(StackProgressStage::Accumulating, y, accumulator.height(), start, end, frameNumber);
        }
    }
    StackResult result;
    result.ok = true;
    return result;
}

StackResult validateRobustOptions(const StackOptions& options) {
    if (options.sigma.iterations < 1 || options.sigma.iterations > 10) {
        return stackError("ArgumentInvalid", "Sigma rejection iterations must be between 1 and 10");
    }
    if ((options.method == StackMethod::SigmaClip || options.method == StackMethod::WinsorizedSigmaClip) &&
        ((options.method == StackMethod::SigmaClip &&
          (!std::isfinite(options.sigma.sigmaLow) || !std::isfinite(options.sigma.sigmaHigh) ||
           options.sigma.sigmaLow <= 0.0F || options.sigma.sigmaHigh <= 0.0F)) ||
         (options.method == StackMethod::WinsorizedSigmaClip &&
          (!std::isfinite(options.winsorizedSigma.sigmaLow) ||
           !std::isfinite(options.winsorizedSigma.sigmaHigh) ||
           options.winsorizedSigma.sigmaLow <= 0.0F || options.winsorizedSigma.sigmaHigh <= 0.0F)))) {
        return stackError("ArgumentInvalid", "Sigma thresholds must be greater than zero");
    }
    if (options.method == StackMethod::PercentileClip &&
        (!std::isfinite(options.percentile.low) || !std::isfinite(options.percentile.high) ||
         options.percentile.low < 0.0F || options.percentile.high > 1.0F ||
         options.percentile.low >= options.percentile.high)) {
        return stackError("ArgumentInvalid", "Percentile clip bounds must satisfy 0 <= low < high <= 1");
    }
    StackResult result;
    result.ok = true;
    return result;
}

StackResult stackCachedRobustFrames(const std::vector<std::filesystem::path>& paths,
                                    const std::vector<detail::RegisteredFrame>& registered,
                                    const StackOptions& options, const std::vector<std::size_t>& inputOrder,
                                    ImageBuffer output, StackResult metrics,
                                    StackProgressReporter& progress, double start, double end) {
    const detail::StageScope timer(detail::Stage::Combine);
    const auto frameCount = paths.size();
    bool deviceReduction = false;
    if constexpr (detail::accelerator.winsorReduce.invoke != nullptr) {
        deviceReduction = options.preferMetalCombine && options.method == StackMethod::WinsorizedSigmaClip &&
            runtime::ComputePolicy::reduction(frameCount, output.channels, options.collectNoiseDiagnostic ||
                !options.acceptedGroups.empty() || options.collectAcceptedWeights);
    }
    auto plan = runtime::TilePlan::make(output.width, output.height, output.channels, frameCount,
                                        options.combineTileBytes, options.combineWorkers, deviceReduction);
    if (!plan.strips.pixels)
        return stackError("StackTileBudgetInsufficient", "Robust tile budget must hold at least one pixel from every frame");
    std::vector<storage::FrameSource> sources;
    sources.reserve(frameCount);
    std::vector<std::size_t> sourceIndex(frameCount);
    std::size_t deferred = 0;
    bool deviceWarp = false;
    std::uint64_t resident = 0;
    bool packed = false;
    bool onDisk = false;
    for (std::size_t i = 0; i < frameCount; ++i) {
        if (!registered.empty() && registered[i].deferred) {
            resident += registered[i].residentBytes();
            deviceWarp |= registered[i].deferred->usesMetal();
            ++deferred;
            continue;
        }
        sourceIndex[i] = sources.size();
        sources.push_back({paths[i], registered.empty() ? nullptr : registered[i].resident,
                           registered.empty() ? nullptr : registered[i].packed});
        if (!registered.empty()) resident += registered[i].residentBytes();
        if (registered.empty() || registered[i].spillBytes()) onDisk = true;
        if (sources.back().packed) packed = true;
    }
    // Count only the selected frames still held here, after rejected frames
    // and analysis scratch have been released. Sample pressure once per pass.
    const auto budget = detail::optionalMemoryBudget();
    const auto planes = 1 + 2 * options.collectRejectionMaps + options.collectAcceptedWeights;
    const auto rgbaPlanes = 4 * !options.acceptedGroups.empty() + options.collectNoiseDiagnostic;
    const auto coverage = !options.fieldWeights.empty() && output.channels == 4 ? plan.strips.pixels : 0;
    const auto outputs = (output.sampleCount() * planes + output.pixelCount() * 4 * rgbaPlanes + coverage) * sizeof(float);
    const auto tile = plan.strips.pixels * output.channels * frameCount * sizeof(float);
    constexpr auto decoder = 2 * storage::PackedFrame::samplesPerBlock * sizeof(float);
    const auto access = onDisk ? platform::storageProfile(paths.front().parent_path(), "PHOTONSTACK_WORK_STORAGE")
                               : storage::AccessPlan::forMedium(storage::Medium::Local);
    const auto workers = std::min(detail::rangeWorkerLimit,
        options.combineWorkers ? options.combineWorkers : detail::hardwareWorkerLimit());
    const auto rowBytes = std::size_t(output.width) * 4 * sizeof(float);
    using Window = detail::RegisteredFits::Window;
    const auto band = deferred ? std::min<std::size_t>(budget / 3 / deferred / rowBytes,
        deviceWarp ? Window::maximumDeviceRows : Window::maximumRows) : 0;
    const auto scratchBytes = deferred ? Window::scratchBytes(output.width, band) : 0;
    // A source window also performs registration. Use frame parallelism
    // unless the same pass needs a slow work volume for other frames.
    const auto readers = deferred && !access.readAhead ? std::max<std::size_t>(1, workers - plan.prefetch) :
        std::min(plan.readers, access.tileReaders);
    const auto memory = runtime::StackMemoryPlan::make(budget, resident, outputs, tile, plan.prefetch, readers,
        (packed ? decoder : 0) + scratchBytes);
    plan.prefetch = memory.prefetch;
    plan.readers = memory.readers;
    const auto rows = deferred ? std::min<std::size_t>(memory.readAhead / deferred / rowBytes, band) : 0;
    // Admission may change after measurement. A row-by-row device dispatch
    // under pressure can cost more than restarting with the full-frame cache.
    if (deviceWarp && rows < 8)
        return stackError("AcceleratorReplayUnavailable", "Insufficient memory for Metal registration windows");
    const auto windows = rows * deferred * rowBytes;
    storage::FrameTileReader reader(std::move(sources), output.sampleCount(), plan.strips.pixels * output.channels,
                                    runtime::remainingBytes(memory.readAhead, windows), access);
    if (auto* profile = detail::currentStage.profile) {
        profile->io.workStorage = onDisk ? access.name : deferred ? "source" : "memory";
        auto& r = profile->resources;
        r.stackBudget = budget;
        r.residentAtCombine = resident;
        r.readAheadLimit = memory.readAhead;
        r.initialWindowBytes = reader.initialWindowBytes() + windows;
        r.bufferedBytes = reader.bufferedBytes() + windows;
        r.readers = plan.readers;
    }
    const auto readerCount = plan.readers;
    std::vector<storage::FrameTileReader::Scratch> scratch(readerCount);
    std::vector<Window> bands(deferred ? frameCount : 0);
    std::vector<detail::RegisteredFits::Scratch> rowScratch(deferred ? readerCount : 0);
    if (options.collectAcceptedWeights) metrics.acceptedWeights = output;
    if (!options.acceptedGroups.empty()) {
        if (output.colorEncoding != ColorEncoding::Linear || (output.channels != 3 && output.channels != 4))
            return stackError("ArgumentInvalid", "Accepted groups require linear RGB inputs");
        for (unsigned group = 0; group < 2; ++group) {
            auto image = createOutputLike(output);
            image.channels = 4;
            image.format = PixelFormat::Float32RGBA;
            image.pixels.assign(image.sampleCount(), 0);
            metrics.acceptedGroupImages[group] = image;
            metrics.acceptedGroupWeights[group] = std::move(image);
        }
    }
    if (options.collectNoiseDiagnostic) {
        if (output.colorEncoding != ColorEncoding::Linear || (output.channels != 3 && output.channels != 4))
            return stackError("ArgumentInvalid", "Noise diagnostics require linear RGB inputs");
        metrics.noiseDiagnostic = createOutputLike(output);
        metrics.noiseDiagnostic.channels = 4;
        metrics.noiseDiagnostic.format = PixelFormat::Float32RGBA;
        metrics.noiseDiagnostic.pixels.assign(metrics.noiseDiagnostic.sampleCount(), 0);
    }
    // For forward-only RAW regions, reserve the final addresses now but
    // touch result pages only after the inputs for those rows were consumed.
    const bool growing = output.pixels.empty();
    if (growing) output.pixels.reserve(output.sampleCount());
    if (options.collectRejectionMaps) {
        metrics.rejectionLow = output;
        metrics.rejectionHigh = output;
        if (growing) {
            metrics.rejectionLow.pixels.reserve(output.sampleCount());
            metrics.rejectionHigh.pixels.reserve(output.sampleCount());
        }
        metrics.rejectedLowSamples.assign(frameCount, 0);
        metrics.rejectedHighSamples.assign(frameCount, 0);
        metrics.comparedSamples.assign(frameCount, 0);
    }
    progress.report(StackProgressStage::Combining, start, 0, 0, output.height);

    const bool normalizeTiles = options.normalizeBackground && !registered.empty();
    std::array<float, 3> targetSky{};
    if (normalizeTiles) {
        targetSky = registered.front().background;
        if (options.ensembleBackground && options.alignmentReference.empty()) {
            EnsembleSky sky;
            for (std::size_t i = 0; i < frameCount; ++i)
                sky.add(registered[i].background, options.frameWeights.empty() ? 1.0 : options.frameWeights[i]);
            targetSky = sky.mean();
        }
    }
    std::size_t failed = frameCount;
    const auto load = [&](image::Strip strip, PixelStorage& tileData) {
        const auto tileSamples = strip.pixels * output.channels;
        tileData.resize(tileSamples * frameCount);
        std::array<std::size_t, 32> errors;
        errors.fill(frameCount);
        std::atomic<std::size_t> next{};
        detail::runWorkers(readerCount, [&](std::size_t worker) {
            const auto take = [&] { return next.fetch_add(1, std::memory_order_relaxed); };
            const auto stop = deferred ? frameCount : frameCount * (worker + 1) / readerCount;
            for (auto frame = deferred ? take() : frameCount * worker / readerCount;
                 frame < stop; frame = deferred ? take() : frame + 1) {
                auto* samples = tileData.data() + frame * tileSamples;
                const bool ok = deferred && registered[frame].deferred
                    ? bands[frame].read(*registered[frame].deferred, strip.first, {samples, tileSamples},
                                        unsigned(rows), rowScratch[worker])
                    : reader.read(sourceIndex[frame], strip.first * output.channels, {samples, tileSamples}, scratch[worker]);
                if (!ok) {
                    errors[worker] = frame;
                    break;
                }
                if (normalizeTiles && std::isfinite(targetSky[0]) && std::isfinite(registered[frame].background[0]) &&
                    registered[frame].background != targetSky) {
                    std::array<float, 3> delta{};
                    for (unsigned c = 0; c < 3; ++c) delta[c] = targetSky[c] - registered[frame].background[c];
                    for (std::size_t offset = 0; offset < tileSamples; offset += output.channels) {
                        if (rowPixelCoverage(samples, output.channels, offset) <= 0) continue;
                        for (unsigned c = 0; c < std::min<unsigned>(3, output.channels); ++c) samples[offset + c] += delta[c];
                    }
                }
            }
        });
        failed = *std::min_element(errors.begin(), errors.end());
        return failed == frameCount;
    };
    const auto reduce = [&](image::Strip strip, PixelStorage& tileData) {
        if (growing) {
            const auto endSample = (strip.first + strip.pixels) * output.channels;
            output.pixels.resize(endSample);
            if (options.collectRejectionMaps) {
                metrics.rejectionLow.pixels.resize(endSample);
                metrics.rejectionHigh.pixels.resize(endSample);
            }
        }
        // Pack local weights into the disposable tile for both CPU and Metal.
        // Preserve physical coverage separately so downweighting never crops the field.
        std::vector<float> coverage;
        if (!options.fieldWeights.empty() && output.channels == 4) {
            coverage.resize(strip.pixels);
            const double total = options.frameWeights.empty() ? double(frameCount)
                : std::accumulate(options.frameWeights.begin(), options.frameWeights.end(), 0.);
            detail::parallelRanges(strip.pixels, 1024, [&](std::size_t begin, std::size_t end) {
                constexpr int w = FieldConfidence::columns, h = FieldConfidence::rows;
                for (auto i = begin; i < end; ++i) {
                    const auto pixel = strip.first + i;
                    const float x = std::clamp((float(pixel % output.width) + .5F) * w / output.width - .5F, 0.F, float(w - 1));
                    const float y = std::clamp((float(pixel / output.width) + .5F) * h / output.height - .5F, 0.F, float(h - 1));
                    const int l = int(x), r = std::min(l + 1, w - 1);
                    const int t = int(y) * w, b = std::min(t + w, (h - 1) * w);
                    double sum = 0;
                    for (std::size_t f = 0; f < frameCount; ++f) {
                        const auto& a = options.fieldWeights[inputOrder[f]].values;
                        const float top = a[t+l] + (a[t+r] - a[t+l]) * (x-l);
                        const float bottom = a[b+l] + (a[b+r] - a[b+l]) * (x-l);
                        auto* p = tileData.data() + 4 * (f * strip.pixels + i);
                        const float alpha = rowPixelCoverage(p, 4, 0);
                        sum += alpha * (options.frameWeights.empty() ? 1.F : options.frameWeights[f]);
                        p[3] = alpha * (top + (bottom - top) * (y - int(y)));
                    }
                    coverage[i] = float(sum / total);
                }
            });
        }
        processRobustTile(tileData, frameCount, strip.pixels, output.channels,
                          strip.first, options, inputOrder, output,
                          options.collectRejectionMaps ? &metrics : nullptr,
                          options.collectNoiseDiagnostic ? &metrics.noiseDiagnostic : nullptr,
                          options.acceptedGroups.empty() ? nullptr : &metrics,
                          options.collectAcceptedWeights ? &metrics.acceptedWeights : nullptr);
        for (std::size_t i = 0; i < coverage.size(); ++i) {
            integration::setCoverageAlpha(output, strip.first + i, coverage[i]);
            if (options.collectAcceptedWeights) integration::setCoverageAlpha(metrics.acceptedWeights, strip.first + i, coverage[i]);
        }
    };
    const auto publish = [&](image::Strip strip) {
        const auto completedRows = static_cast<std::uint32_t>((strip.first + strip.pixels) / output.width);
        const auto previousRows = static_cast<std::uint32_t>(strip.first / output.width);
        const auto interval = std::max<std::uint32_t>(1, output.height / 100);
        if (completedRows == output.height || completedRows / interval != previousRows / interval) {
            const double fraction = static_cast<double>(completedRows) / output.height;
            progress.report(StackProgressStage::Combining, start + (end - start) * fraction,
                            0, completedRows, output.height);
        }
    };
    const bool combined = runtime::runTiles(plan, load, reduce, publish);
    if (auto* profile = detail::currentStage.profile) {
        auto& r = profile->resources;
        r.bufferedBytes = reader.bufferedBytes() + windows;
        r.recycledWindowBytes = runtime::remainingBytes(r.bufferedBytes, r.initialWindowBytes);
    }
    if (!combined) {
        if (std::any_of(rowScratch.begin(), rowScratch.end(), [](const auto& s) { return s.acceleratorDeclined; }))
            return stackError("AcceleratorReplayUnavailable", "Unable to reproduce the Metal registration window");
        if (deferred && registered.at(failed).deferred)
            return stackError("InputReadFailed", "Unable to read the original FITS samples for registration");
        return stackError("TemporaryStorageReadFailed", "Unable to read stack cache file: " + paths.at(failed).string());
    }

    progress.report(StackProgressStage::Finalizing, end);
    metrics.image = std::move(output);
    metrics.ok = true;
    return metrics;
}

// A caller may delete an input as soon as inputConsumed fires. Preserve
// the closed, full-plane cache contract for those callers. Other file stacks
// can share the robust reducer's in-memory and packed storage formats.
class RobustFileCache {
    TemporaryFrameCache& files_;
    const std::size_t frameBytes_;
    const std::uint64_t budget_, limit_;
    std::uint64_t retained_ = 0;
    const bool compact_, windowed_;
    bool checkSpill_ = false;
    storage::SpillWriter writer_;
    struct Source {
        std::filesystem::path path;
        detail::DenseCFA layout;
        std::optional<FileVersion> version;
    };
    std::vector<Source> sources_;

public:
    std::vector<detail::RegisteredFrame> frames;
    RobustFileCache(TemporaryFrameCache& files, const ImageBuffer& reference, const StackOptions& options,
                    std::size_t count, bool shiftBeforeAlignment, bool raw)
        : files_(files), frameBytes_(reference.pixels.size() * sizeof(float)),
          budget_(options.inputConsumed ? 0 : detail::optionalMemoryBudget()),
          limit_([&] {
              const auto limit = runtime::StackMemoryPlan::fileCacheLimit(budget_, reference.pixelCount());
              return raw ? runtime::StackMemoryPlan::rawCacheLimit(limit, frameBytes_, count) : limit;
          }()),
          compact_(reference.channels == 4 && frameBytes_ >= (1U << 20) &&
                   (runtime::StackMemoryPlan::compactFrames(limit_, frameBytes_, count) ||
                    (raw && !limit_ && count >= 4 && !options.alignDistortion && !options.alignAffine &&
                     !options.alignTranslation && !options.alignSimilarity))),
          windowed_(!options.readFrame && !shiftBeforeAlignment && !options.alignDistortion &&
                    options.fitsDecodeMode == FitsDecodeMode::Scientific && detail::rangeWorkerLimit >= 4 &&
                    runtime::StackMemoryPlan::windowedFileStack(budget_, limit_, frameBytes_, reference.width, count)),
          writer_([&] {
              const auto block = storage::PackedFrame::blockSamplesFor(options.combineTileBytes, count, budget_);
              // With no retention workspace, use at most 64 KiB of
              // encoder scratch per worker and compact the input in place.
              return raw && !limit_ ? std::min<std::size_t>(block, 16384) : block;
          }(), raw),
          sources_(windowed_ ? count : 0), frames(count) {}

    std::uint64_t limit() const { return limit_; }

    StackResult checkSpace(bool consumesInputs) {
        auto status = validateTemporaryStorage(files_.directory, frameBytes_, consumesInputs ? 1 : frames.size());
        // An expanded copy of every frame is only an upper bound. If it
        // would not fit, check headroom before each potential file instead.
        if (status.errorCode == "TemporaryStorageInsufficient" && (limit_ || compact_)) {
            checkSpill_ = true;
            status = {};
            status.ok = true;
        }
        return status;
    }

    // The prefetch worker owns this one slot until its future is consumed.
    template<class Reader>
    auto reader(std::size_t position, const FitsDecodeOptions& options, Reader fallback) {
        return [this, position, options, fallback](const std::filesystem::path& path) {
            if (!windowed_ || !isFitsPath(path)) return fallback(path);
            auto& source = sources_[position];
            std::error_code error;
            source.path = std::filesystem::canonical(path, error);
            if (error || !platform::supportsWindowedReads(source.path.parent_path())) return fallback(path);
            source.version = regularFileVersion(source.path);
            if (!source.version) return fallback(path);
            auto image = detail::readRegistrationFits(source.path, options, source.layout);
            if (source.layout.offset && source.version != regularFileVersion(source.path)) source.layout = {};
            return image;
        };
    }

    std::optional<StackResult> storeRawBands(std::size_t index, const std::filesystem::path& input,
                                            const ImageReadOptions& options, const ImageBuffer& reference) {
        // The reference decode may still occupy the allocator's free list.
        // Do not add a band pair when the working budget has no headroom.
        if (!limit_ || !compact_ || frameBytes_ < (16U << 20) || reference.channels != 4 ||
            reference.colorEncoding != (options.raw.linearOutput ? ColorEncoding::Linear : ColorEncoding::SRGB))
            return {};
        const auto free = runtime::remainingBytes(limit_, retained_);
        if (checkSpill_ && free < frameBytes_) {
            const auto space = validateTemporaryStorage(files_.directory, frameBytes_, 1);
            if (!space.ok) return space;
        }
        const auto file = files_.framePath(index);
        auto& frame = frames[index];
        using Writer = storage::SpillWriter;
        const auto result = writer_.writeBands(file, frameBytes_ / sizeof(float), free, frame.packed,
            [&](const Writer::BandSink& append) {
                return raster::tryReadRawBands(input, options, {reference.width, reference.height,
                    [&](const ImageBuffer& band) { return append(band.pixels); }});
            });
        if (result == Writer::BandResult::Declined) return {};
        if (result == Writer::BandResult::WriteFailed)
            return stackError("TemporaryStorageWriteFailed", "Unable to write stack cache file: " + file.string());
        retained_ += frame.residentBytes();
        StackResult status;
        status.ok = true;
        return status;
    }

    StackResult store(std::size_t index, ImageBuffer& image,
                      const AlignmentPlan& alignment, bool keepReference, StackProgressReporter& progress,
                      double start, double end) {
        const auto file = files_.framePath(index);
        const auto number = index + 1;
        const auto free = runtime::remainingBytes(limit_, retained_);
        const bool warp = alignment.kind != AlignmentKind::None;
        auto& frame = frames[index];
        if (windowed_ && sources_[index].layout.offset) {
            const auto& source = sources_[index];
            detail::RegisteredFits::Transform transform;
            if (alignment.kind == AlignmentKind::Translation) transform = alignment.translation;
            if (alignment.kind == AlignmentKind::Similarity) transform = alignment.similarity;
            if (alignment.kind == AlignmentKind::Affine) transform = alignment.affine;
            frame.deferred = detail::RegisteredFits::make(source.path, *source.version, source.layout, image, transform,
                alignment.interpolation, std::min<std::uint64_t>(free, 16U << 20));
        }
        if (frame.deferred) {
            progress.report(StackProgressStage::Caching, start, number, 0, image.height);
        } else {
            // A warp normally streams rows. Allocate its destination only
            // when there is a workspace for it, otherwise keep streaming.
            std::shared_ptr<PixelStorage> destination;
            if (frameBytes_ <= free || compact_) {
                try {
                    destination = std::make_shared<PixelStorage>();
                    if (warp) destination->resize(image.sampleCount());
                    else if (keepReference || (!compact_ && image.pixels.capacity() > free / sizeof(float)))
                        *destination = image.pixels;
                    else *destination = std::move(image.pixels);
                } catch (const std::bad_alloc&) { destination.reset(); }
            }
            if (checkSpill_ && (!destination || (compact_ && free < frameBytes_))) {
                const auto space = validateTemporaryStorage(files_.directory, frameBytes_, 1);
                if (!space.ok) return space;
            }
            if (!destination) {
                if (warp) return writeCachedAlignedFrame(file, image, alignment, nullptr, &progress, number, start, end);
                return writeCachedFrame(file, image, &progress, number, start, end);
            }
            if (warp) {
                const auto result = writeCachedAlignedFrame(file, image, alignment, nullptr, &progress, number,
                                                            start, end, destination.get());
                if (!result.ok) return result;
            } else progress.report(StackProgressStage::Caching, start, number, 0, image.height);
            if (compact_) {
                if (!writer_.write(file, std::move(*destination), frame.packed, [free](std::size_t n) { return n <= free; }))
                    return stackError("TemporaryStorageWriteFailed", "Unable to write stack cache file: " + file.string());
            } else frame.resident = std::move(destination);
        }
        retained_ += frame.residentBytes();
        if (!warp || frame.deferred) progress.report(StackProgressStage::Caching, end, number, image.height, image.height);
        StackResult result;
        result.ok = true;
        return result;
    }
};

StackResult streamRobustFiles(const std::vector<std::filesystem::path>& inputs, const StackOptions& options) {
    if (inputs.empty()) {
        return stackError("InputMissing", "At least one input image is required");
    }
    const auto optionValidation = validateRobustOptions(options);
    if (!optionValidation.ok) {
        return optionValidation;
    }

    StackProgressReporter progress(options, inputs.size());
    constexpr double framePhaseEnd = 0.82;
    const double frameSpan = framePhaseEnd / static_cast<double>(inputs.size());
    std::vector<std::size_t> inputOrder(inputs.size());
    std::iota(inputOrder.begin(), inputOrder.end(), 0);
    const bool externalReference = !options.alignmentReference.empty();
    if (!externalReference && options.alignDistortion && inputOrder.size() > 2) {
        std::swap(inputOrder.front(), inputOrder[inputOrder.size() / 2]);
    }

    const ImageCodec codec;
    ImageReadOptions readOptions;
    readOptions.raw = options.raw;
    readOptions.fits.mode = options.fitsDecodeMode;
    readOptions.fits.maskNonFinitePixels = true;
    readOptions.fits.debayer = options.debayerFits;
    readOptions.fits.demosaic = options.fitsDemosaic;
    readOptions.fits.cfaInterpolationGains = options.cfaInterpolationGains;
    const auto readFrame = [&](const std::filesystem::path& path) {
        return options.readFrame ? options.readFrame(path) : codec.read(path, readOptions);
    };
    const auto referenceInputIndex = inputOrder.front();
    const auto& referencePath = externalReference ? options.alignmentReference : inputs[referenceInputIndex];
    progress.report(StackProgressStage::Reading, 0.0, 1);
    auto referenceResult = readFrame(referencePath);
    if (!referenceResult.ok) {
        return stackError(referenceResult.errorCode,
                          "Failed to read " + referencePath.string() + ": " + referenceResult.message);
    }
    if (referenceResult.image.empty()) {
        return stackError("ImageBufferInvalid", "Decoded image is empty: " + referencePath.string());
    }
    const double referenceReadEnd = externalReference ? 0.0 : frameSpan * 0.08;
    progress.report(StackProgressStage::Reading, referenceReadEnd, 1);
    if (inputs.size() == 1 && !externalReference) {
        auto result = normalizeSingleFrameCoverage(std::move(referenceResult.image), progress, referenceReadEnd, 1.0);
        if (result.ok) {
            const auto released = notifyInputConsumed(options, 0);
            if (!released.ok) return released;
        }
        return result;
    }

    if (!image::StripLayout::fit(referenceResult.image.width, referenceResult.image.height,
                                referenceResult.image.channels, inputs.size(), options.combineTileBytes).pixels)
        return stackError("StackTileBudgetInsufficient", "Robust tile budget must hold at least one pixel from every frame");

    TemporaryFrameCache cache;
    const auto cacheResult = createTemporaryFrameCache(cache, options.temporaryDirectory);
    if (!cacheResult.ok) {
        return cacheResult;
    }

    const bool requiresAlignment = options.alignDistortion || options.alignAffine || options.alignSimilarity ||
                                   options.alignTranslation;
    ImageBuffer reference = std::move(referenceResult.image);
    const auto referenceBackground =
        options.normalizeBackground ? sampledBackground(reference) : std::array<float, 3>{};
    const auto referenceWidth = reference.width;
    const auto referenceHeight = reference.height;
    const auto referenceChannels = reference.channels;
    const auto referenceColorEncoding = reference.colorEncoding;
    const bool ensemble = options.normalizeBackground && options.ensembleBackground && !externalReference;
    const bool rawStack = !options.readFrame && !options.inputConsumed &&
                          std::all_of(inputs.begin(), inputs.end(), isRawPath);
    const bool directRaw = rawStack && referenceResult.backend == ImageReadBackend::AppleRaw &&
                           !requiresAlignment && !options.normalizeBackground;
    RobustFileCache storage(cache, reference, options, inputs.size(), options.normalizeBackground && !ensemble, rawStack);
    if (ensemble) storage.frames.front().background = referenceBackground;
    const auto frameBytes = reference.pixels.size() * sizeof(float);
    const auto storageResult = storage.checkSpace(bool(options.inputConsumed));
    if (!storageResult.ok) {
        return storageResult;
    }
    if (!externalReference) {
        const auto referenceWrite =
            storage.store(0, reference, {}, requiresAlignment, progress, referenceReadEnd, frameSpan);
        if (!referenceWrite.ok) {
            return referenceWrite;
        }
        const auto released = notifyInputConsumed(options, referenceInputIndex);
        if (!released.ok) return released;
    }

    StackResult metrics;
    metrics.ok = true;
    std::optional<PreparedRegistrationReference> prepared;
    if (requiresAlignment && (externalReference || inputs.size() > 1))
        prepared.emplace(Registration().prepareReference(std::move(reference), options.registration, options.alignDistortion));
    else
        PixelStorage().swap(reference.pixels);

    detail::FrameReadAhead ahead(referenceWidth, referenceHeight, !options.readFrame && !options.inputConsumed,
                                 storage.limit());
    for (std::size_t position = externalReference ? 0 : 1; position < inputOrder.size(); ++position) {
        const auto inputIndex = inputOrder[position];
        const auto frameNumber = position + 1;
        const double frameStart = frameSpan * static_cast<double>(position);
        const double frameEnd = frameStart + frameSpan;
        const double readEnd = frameStart + frameSpan * 0.08;
        const double alignmentEnd = frameStart + frameSpan * 0.45;
        progress.report(StackProgressStage::Reading, frameStart, frameNumber);
        if (directRaw) {
            if (const auto stored = storage.storeRawBands(position, inputs[inputIndex], readOptions, reference)) {
                if (!stored->ok) return *stored;
                progress.report(StackProgressStage::Reading, readEnd, frameNumber);
                progress.report(StackProgressStage::Caching, readEnd, frameNumber, 0, referenceHeight);
                progress.report(StackProgressStage::Caching, frameEnd, frameNumber, referenceHeight, referenceHeight);
                continue;
            }
        }
        auto readResult = ahead.read(inputs[inputIndex], storage.reader(position, readOptions.fits, readFrame));
        if (readResult.ok && position + 1 < inputOrder.size())
            ahead.schedule(inputs[inputOrder[position + 1]], storage.reader(position + 1, readOptions.fits, readFrame));
        if (!readResult.ok) {
            return stackError(readResult.errorCode,
                              "Failed to read " + inputs[inputIndex].string() + ": " + readResult.message);
        }
        const auto validation = validateStackFrame(referenceWidth, referenceHeight, referenceChannels,
                                                   referenceColorEncoding, readResult.image, inputs[inputIndex]);
        if (!validation.ok) {
            return validation;
        }
        progress.report(StackProgressStage::Reading, readEnd, frameNumber);
        if (ensemble)
            storage.frames[position].background = sampledBackground(readResult.image);
        else if (options.normalizeBackground)
            shiftBackground(readResult.image, sampledBackground(readResult.image), referenceBackground);

        AlignmentPlan alignmentPlan;
        StackResult alignment;
        alignment.ok = true;
        if (requiresAlignment) {
            progress.report(StackProgressStage::Aligning, readEnd, frameNumber);
            alignment = estimateStreamingAlignment(*prepared, readResult.image, options, position, alignmentPlan);
            progress.report(StackProgressStage::Aligning, alignmentEnd, frameNumber);
        }
        if (!alignment.ok) {
            return alignment;
        }
        const double cacheStart = requiresAlignment ? alignmentEnd : readEnd;
        if (options.inputConsumed) {
            const auto storage = validateTemporaryStorage(cache.directory, frameBytes, 1);
            if (!storage.ok) return storage;
        }
        const auto writeResult = storage.store(position, readResult.image, alignmentPlan,
                                               false, progress, cacheStart, frameEnd);
        if (!writeResult.ok) {
            return writeResult;
        }

        const auto released = notifyInputConsumed(options, inputIndex);
        if (!released.ok) return released;

        metrics.alignedFrames += alignment.alignedFrames;
        metrics.alignmentFallbacks += alignment.alignmentFallbacks;
        metrics.centroidRefinedFrames += alignment.centroidRefinedFrames;
        metrics.centroidRefinementFallbacks += alignment.centroidRefinementFallbacks;
        metrics.centroidAffineFrames += alignment.centroidAffineFrames;
        metrics.centroidSimilarityRetainedFrames += alignment.centroidSimilarityRetainedFrames;
        if (alignment.minimumAlignmentMatches > 0) {
            metrics.minimumAlignmentMatches =
                metrics.minimumAlignmentMatches == 0
                    ? alignment.minimumAlignmentMatches
                    : std::min(metrics.minimumAlignmentMatches, alignment.minimumAlignmentMatches);
        }
    }

    prepared.reset();
    ImageBuffer output;
    output.width = referenceWidth;
    output.height = referenceHeight;
    output.channels = referenceChannels;
    output.format = reference.format;
    output.colorEncoding = reference.colorEncoding;
    output.sourceBitsPerChannel = reference.sourceBitsPerChannel;
    output.pixels.assign(output.sampleCount(), 0.0F);
    StackOptions combineOptions = options;
    combineOptions.normalizeBackground = ensemble; // Other sky shifts already ran before the warp.
    if (!options.frameWeights.empty())
        for (std::size_t position=0;position<inputOrder.size();++position)
            combineOptions.frameWeights[position] = options.frameWeights[inputOrder[position]];
    if (options.collectNoiseDiagnostic)
        for (std::size_t position=0;position<inputOrder.size();++position)
            combineOptions.frameNoiseVariances[position] = options.frameNoiseVariances[inputOrder[position]];
    std::vector<std::filesystem::path> paths;
    for (std::size_t i = 0; i < inputs.size(); ++i) paths.push_back(cache.framePath(i));
    auto result = stackCachedRobustFrames(paths, storage.frames, combineOptions, inputOrder, std::move(output),
                                          std::move(metrics), progress, framePhaseEnd, 1.0);
    if (result.ok && options.collectRejectionMaps) {
        const auto low = result.rejectedLowSamples, high = result.rejectedHighSamples, count = result.comparedSamples;
        for (std::size_t position = 0; position < inputOrder.size(); ++position) {
            result.rejectedLowSamples[inputOrder[position]] = low[position];
            result.rejectedHighSamples[inputOrder[position]] = high[position];
            result.comparedSamples[inputOrder[position]] = count[position];
        }
    }
    return result;
}

} // namespace

static StackResult stackInputs(const std::vector<std::filesystem::path>& inputs, const StackOptions& requestedOptions,
                               const std::vector<detail::RegisteredFrame>& registered) {
    StackOptions options = requestedOptions;
    if (options.collectAcceptedWeights && (inputs.size() < 2 || options.method != StackMethod::SigmaClip ||
                                          options.fitsDecodeMode != FitsDecodeMode::Scientific))
        return stackError("ArgumentInvalid", "Accepted weights require scientific Sigma stacking");
    if (!options.acceptedGroups.empty()) {
        if (options.method != StackMethod::SigmaClip || options.fitsDecodeMode != FitsDecodeMode::Scientific ||
            options.acceptedGroups.size() != inputs.size() ||
            std::any_of(options.acceptedGroups.begin(), options.acceptedGroups.end(), [](auto g) { return g > 1; }) ||
            std::find(options.acceptedGroups.begin(), options.acceptedGroups.end(), 0) == options.acceptedGroups.end() ||
            std::find(options.acceptedGroups.begin(), options.acceptedGroups.end(), 1) == options.acceptedGroups.end())
            return stackError("ArgumentInvalid", "Accepted groups require scientific Sigma stacking and original-input labels containing both 0 and 1");
        std::set<std::filesystem::path> distinct;
        for (const auto& path : inputs) {
            std::error_code error;
            const auto canonical = std::filesystem::weakly_canonical(path, error);
            if (error || !distinct.insert(canonical).second)
                return stackError("ArgumentInvalid", "Accepted groups require distinct input paths");
        }
    }
    if (options.inputConsumed) {
        std::set<std::filesystem::path> distinct;
        for (const auto& path : inputs) {
            std::error_code error;
            const auto canonical = std::filesystem::weakly_canonical(path, error);
            if (error || !distinct.insert(canonical).second)
                return stackError("ArgumentInvalid", "Input consumption notifications require distinct input paths");
        }
    }
    if (options.collectNoiseDiagnostic) {
        if (inputs.size() < 6 || options.method != StackMethod::SigmaClip ||
            options.fitsDecodeMode != FitsDecodeMode::Scientific ||
            options.frameNoiseVariances.size() != inputs.size() ||
            std::any_of(options.frameNoiseVariances.begin(), options.frameNoiseVariances.end(),
                [](double v) { return !std::isfinite(v) || v <= 0; }))
            return stackError("ArgumentInvalid", "Noise diagnostics require sigma stacking, six inputs, scientific decoding and one positive variance per input");
        std::set<std::filesystem::path> distinct;
        for (const auto& path : inputs) {
            std::error_code error;
            const auto canonical = std::filesystem::weakly_canonical(path, error);
            if (error || !distinct.insert(canonical).second)
                return stackError("ArgumentInvalid", "Noise diagnostics require distinct input paths");
        }
        const double maximum = *std::max_element(options.frameNoiseVariances.begin(), options.frameNoiseVariances.end());
        for (auto& v : options.frameNoiseVariances) {
            v /= maximum;
            if (v == 0) return stackError("ArgumentInvalid", "Noise variance dynamic range is too large");
        }
    } else if (!options.frameNoiseVariances.empty()) {
        return stackError("ArgumentInvalid", "Frame noise variances require noise diagnostics");
    }
    if (options.collectRejectionMaps && (inputs.size() < 2 ||
        options.method == StackMethod::Average || options.method == StackMethod::WeightedAverage ||
        isExtremaMethod(options.method))) {
        return stackError("ArgumentInvalid", "Rejection maps require at least two inputs and a robust stack method");
    }
    if (options.sigma.medianMad && options.method != StackMethod::SigmaClip) {
        return stackError("ArgumentInvalid", "Median-MAD rejection requires the sigma stack method");
    }
    if (options.registration.refineSimilarityCentroids &&
        (options.alignDistortion || !(options.alignSimilarity || options.alignAffine))) {
        return stackError("ArgumentInvalid", "Centroid refinement requires similarity or affine alignment");
    }
    if (!options.alignmentReference.empty() &&
        !(options.alignTranslation || options.alignSimilarity || options.alignAffine || options.alignDistortion)) {
        return stackError("ArgumentInvalid", "An external alignment reference requires alignment");
    }
    if (!options.fieldWeights.empty()) {
        if (options.method != StackMethod::WinsorizedSigmaClip || options.fieldWeights.size() != inputs.size())
            return stackError("ArgumentInvalid", "Spatial weighting requires one grid per Winsorized input");
        for (const auto& grid : options.fieldWeights)
            for (float v : grid.values) if (!(v > 0 && v <= 1))
                return stackError("ArgumentInvalid", "Local weights must be in (0, 1]");
    }
    if (!options.frameWeights.empty()) {
        if (isExtremaMethod(options.method))
            return stackError("ArgumentInvalid", "Maximum/minimum stacking does not accept frame weights");
        if (options.frameWeights.size() != inputs.size() ||
            std::any_of(options.frameWeights.begin(),options.frameWeights.end(),[](float w){return !std::isfinite(w) || w<=0;}))
            return stackError("ArgumentInvalid", "Frame weights must contain one finite positive value per input");
        const float maximum = *std::max_element(options.frameWeights.begin(),options.frameWeights.end());
        for (auto& w : options.frameWeights) {
            w /= maximum;
            if (w == 0) return stackError("ArgumentInvalid", "Frame weight dynamic range is too large");
        }
    }
    if (!isValidRawDecodeOptions(options.raw)) {
        return stackError("ArgumentInvalid", "Unsupported RAW decode options");
    }
    if (options.fitsDecodeMode != FitsDecodeMode::DisplayNormalized &&
        options.fitsDecodeMode != FitsDecodeMode::Scientific) {
        return stackError("ArgumentInvalid", "Unsupported FITS decode mode");
    }
    if (!registered.empty()) {
        if (registered.size() != inputs.size()) return stackError("TemporaryStorageInvalid", "Missing registered frame metadata");
        auto validation = validateRobustOptions(options);
        if (!validation.ok) return validation;
        const auto& shape = registered.front();
        ImageBuffer output;
        output.width = shape.width; output.height = shape.height; output.channels = 4;
        output.format = PixelFormat::Float32RGBA; output.colorEncoding = ColorEncoding::Linear;
        output.sourceBitsPerChannel = 32;
        for (const auto& frame : registered)
            if (frame.width != shape.width || frame.height != shape.height)
                return stackError("ImageSizeMismatch", "Registered frames have different geometry");
        const bool forward = inputs.size() > 1 && !options.collectAcceptedWeights &&
            options.acceptedGroups.empty() && !options.collectNoiseDiagnostic &&
            std::any_of(registered.begin(), registered.end(), [](const auto& frame) {
                return frame.packed && frame.packed->regions && frame.packed->residentBytes();
            });
        if (!forward) output.pixels.resize(output.sampleCount());
        if (inputs.size() == 1) {
            if (shape.deferred) {
                detail::RegisteredFits::Scratch scratch;
                detail::RegisteredFits::Window window;
                if (!window.read(*shape.deferred, 0, output.pixels, 0, scratch))
                    return stackError("InputReadFailed", "Unable to read the original FITS samples for registration");
                StackProgressReporter progress(options, inputs.size());
                return normalizeSingleFrameCoverage(std::move(output), progress, 0, 1);
            }
            if (shape.resident) {
                if (shape.resident->size() != output.sampleCount())
                    return stackError("TemporaryStorageInvalid", "Resident frame has invalid size");
                output.pixels = *shape.resident;
                StackProgressReporter progress(options, inputs.size());
                return normalizeSingleFrameCoverage(std::move(output), progress, 0, 1);
            }
            storage::FrameTileReader reader({{inputs.front(), {}, shape.packed}}, output.sampleCount(),
                                              output.sampleCount(), 0);
            if (!reader.read(0, 0, output.pixels))
                return stackError("TemporaryStorageReadFailed", "Unable to read the registered frame");
            StackProgressReporter progress(options, inputs.size());
            return normalizeSingleFrameCoverage(std::move(output), progress, 0, 1);
        }
        std::vector<std::size_t> order(inputs.size());
        std::iota(order.begin(), order.end(), 0);
        StackProgressReporter progress(options, inputs.size());
        return stackCachedRobustFrames(inputs, registered, options, order, std::move(output), {}, progress, 0, 1);
    }
    switch (options.method) {
    case StackMethod::Average:
    case StackMethod::Maximum:
    case StackMethod::Minimum:
        return streamAverageFiles(inputs, options, false);
    case StackMethod::WeightedAverage:
        return streamAverageFiles(inputs, options, true);
    case StackMethod::Median:
    case StackMethod::SigmaClip:
    case StackMethod::WinsorizedSigmaClip:
    case StackMethod::PercentileClip:
        return streamRobustFiles(inputs, options);
    }
    return stackError("StackMethodInvalid", "Unsupported stack method");
}

StackResult Stacker::stack(const std::vector<std::filesystem::path>& inputs, const StackOptions& options) const {
    return stackInputs(inputs, options, {});
}

std::array<float, 3> detail::registeredBackground(const ImageBuffer& image, const RegisteredFits& frame) {
    if (frame.usesMetal()) {
        const auto stride = backgroundStride(image);
        RegistrationPixelGrid grid;
        for (unsigned x = 0; x < image.width; x += stride) grid.columns.push_back(x);
        for (unsigned y = 0; y < image.height; y += stride) grid.rows.push_back(y);
        const auto samples = frame.measure(image, grid);
        // No coverage at this stride requires the original dense scan.
        if (samples.empty()) return {std::numeric_limits<float>::quiet_NaN(), 0, 0};
        return sampledBackground(samples, nullptr, true);
    }
    return sampledBackground(image, &frame);
}

storage::SpillWriter::BandResult detail::writeRegisteredBands(const std::filesystem::path& path,
        unsigned width, unsigned height, bool normalize, RegisteredFrame& metadata, storage::SpillWriter& writer,
        std::size_t free, const storage::SpillWriter::Reserve& reserve, const storage::SpillWriter::BandProducer& render,
        const RegistrationPixelGrid* grid, ImageBuffer* samples, const storage::SpillWriter::RegionLease& lease) {
    using Writer = storage::SpillWriter;
    ImageBuffer source;
    source.width = width;
    source.height = height;
    if (!render || !width || !height || bool(grid) != bool(samples))
        return Writer::BandResult::Declined;
    RegisteredFrame frame;
    frame.width = source.width;
    frame.height = source.height;
    ImageBuffer sampled;
    const auto result = writer.writeBands(path, source.sampleCount(), free, frame.packed,
        [&](const Writer::BandSink& append) {
            const auto prepare = [](ImageBuffer& target, unsigned width, unsigned height) {
                target.width = width;
                target.height = height;
                target.channels = 4;
                target.colorEncoding = ColorEncoding::Linear;
                target.pixels.resize(target.sampleCount());
            };
            if (grid) {
                const auto valid = [](const auto& axis, unsigned length) {
                    return !axis.empty() && axis.size() <= length && axis.back() < length &&
                        std::is_sorted(axis.begin(), axis.end()) &&
                        std::adjacent_find(axis.begin(), axis.end()) == axis.end();
                };
                if (!valid(grid->columns, source.width) || !valid(grid->rows, source.height)) return false;
                prepare(sampled, unsigned(grid->columns.size()), unsigned(grid->rows.size()));
            }
            ImageBuffer sky;
            const auto step = backgroundStride(source);
            if (normalize) prepare(sky, 1 + (source.width - 1) / step, 1 + (source.height - 1) / step);
            const auto stride = std::size_t(source.width) * 4;
            std::size_t y = 0, next = 0;
            // Both grids use global coordinates, including Haar neighbours
            // on opposite sides of a band. Never restart the sky stride.
            const bool complete = render([&](std::span<const float> band) {
                if (band.empty() || band.size() % stride || band.size() / stride > source.height - y) return false;
                for (std::size_t offset = 0; offset < band.size(); offset += stride, ++y) {
                    const float* row = band.data() + offset;
                    if (grid && next < grid->rows.size() && y == grid->rows[next]) {
                        float* out = sampled.pixels.data() + next++ * sampled.width * 4;
                        for (const auto x : grid->columns) out = std::copy_n(row + 4ULL * x, 4, out);
                    }
                    if (normalize && y % step == 0) {
                        float* out = sky.pixels.data() + y / step * sky.width * 4;
                        for (std::size_t x = 0; x < source.width; x += step) out = std::copy_n(row + 4 * x, 4, out);
                    }
                }
                return append(band);
            });
            if (!complete || y != source.height) return false;
            if (normalize) {
                frame.background = sampledBackground(sky, nullptr, true);
                // A grid with no coverage needs the dense fallback scan.
                if (!std::isfinite(frame.background[0])) return false;
            }
            return true;
        }, reserve, lease);
    if (result == Writer::BandResult::Stored) {
        metadata = std::move(frame);
        if (samples) *samples = std::move(sampled);
    }
    return result;
}

template<class Image>
static StackResult storeRegisteredFrame(const std::filesystem::path& path, Image&& image,
                                        bool normalize, detail::RegisteredFrame& metadata, bool retainInMemory,
                                         storage::SpillWriter* writer, const storage::SpillWriter::Reserve& reserve) {
    if (image.channels != 4 || image.colorEncoding != ColorEncoding::Linear || image.pixels.size() != image.sampleCount())
        return stackError("TemporaryStorageInvalid", "Expected registered linear RGBA samples");
    metadata = {image.width, image.height, normalize ? sampledBackground(image) : std::array<float,3>{}, {}};
    if (retainInMemory) {
        try {
            metadata.resident = std::make_shared<const PixelStorage>(std::forward<Image>(image).pixels);
            StackResult result; result.ok = true;
            return result;
        } catch (const std::bad_alloc&) {
            // Retention is optional; spill to the existing exact disk format.
        }
    }
    if (writer) {
        const detail::StageScope timer(detail::Stage::Write);
        bool saved;
        if constexpr (std::is_lvalue_reference_v<Image>)
            saved = writer->writeRaw(path, image.pixels);
        else
            saved = writer->write(path, std::move(image.pixels), metadata.packed, reserve);
        if (!saved)
            return stackError("TemporaryStorageWriteFailed", "Unable to write registered frame: " + path.string());
        StackResult result;
        result.ok = true;
        return result;
    }
    return writeCachedFrame(path, image);
}

StackResult detail::writeRegisteredFrame(const std::filesystem::path& path, const ImageBuffer& image,
                                         bool normalize, RegisteredFrame& metadata, bool retainInMemory,
                                         storage::SpillWriter* writer, const storage::SpillWriter::Reserve& reserve) {
    return storeRegisteredFrame(path, image, normalize, metadata, retainInMemory, writer, reserve);
}

StackResult detail::writeRegisteredFrame(const std::filesystem::path& path, ImageBuffer&& image,
                                         bool normalize, RegisteredFrame& metadata, bool retainInMemory,
                                         storage::SpillWriter* writer, const storage::SpillWriter::Reserve& reserve) {
    return storeRegisteredFrame(path, std::move(image), normalize, metadata, retainInMemory, writer, reserve);
}

StackResult detail::combineRegisteredFrames(const std::vector<std::filesystem::path>& inputs,
                                             const std::vector<RegisteredFrame>& frames, const StackOptions& options) {
    return stackInputs(inputs, options, frames);
}

StackResult Stacker::average(const std::vector<std::filesystem::path>& inputs) const {
    return stack(inputs, {.method = StackMethod::Average});
}

StackResult Stacker::weightedAverage(const std::vector<std::filesystem::path>& inputs) const {
    return stack(inputs, {.method = StackMethod::WeightedAverage});
}

StackResult Stacker::median(const std::vector<std::filesystem::path>& inputs) const {
    return stack(inputs, {.method = StackMethod::Median});
}

StackResult Stacker::sigmaClip(const std::vector<std::filesystem::path>& inputs,
                               const SigmaClipOptions& options) const {
    return stack(inputs, {.method = StackMethod::SigmaClip, .sigma = options});
}

StackResult Stacker::winsorizedSigmaClip(const std::vector<std::filesystem::path>& inputs,
                                         const WinsorizedSigmaClipOptions& options) const {
    StackOptions stackOptions;
    stackOptions.method = StackMethod::WinsorizedSigmaClip;
    stackOptions.winsorizedSigma = options;
    return stack(inputs, stackOptions);
}

StackResult Stacker::percentileClip(const std::vector<std::filesystem::path>& inputs,
                                    const PercentileClipOptions& options) const {
    StackOptions stackOptions;
    stackOptions.method = StackMethod::PercentileClip;
    stackOptions.percentile = options;
    return stack(inputs, stackOptions);
}

} // namespace photonstack
