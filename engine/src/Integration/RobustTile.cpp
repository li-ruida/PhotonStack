#include "RobustTile.hpp"
#include "../WeightedQuantile.hpp"
#include "../Platform/Accelerator.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/WorkerPool.hpp"
#include "photonstack/StageProfile.hpp"
#include <array>
#include <cmath>
#include <exception>
#include <limits>
#include <numeric>
#include <thread>
#include <vector>

namespace photonstack::integration {
namespace {

struct WeightedValue {
    float value = 0.0F;
    float weight = 0.0F;
    std::size_t frame = 0;
};

double totalValueWeight(const std::vector<WeightedValue>& values) {
    double total = 0.0;
    for (const auto& value : values) {
        total += value.weight;
    }
    return total;
}

float weightedMean(const std::vector<WeightedValue>& values) {
    double sum = 0.0;
    double total = 0.0;
    for (const auto& value : values) {
        sum += static_cast<double>(value.value) * value.weight;
        total += value.weight;
    }
    return total > 0.0 ? static_cast<float>(sum / total) : 0.0F;
}

float weightedQuantile(std::vector<WeightedValue>& values, float quantile, std::vector<std::uint32_t>& indices) {
    return detail::weightedSampleQuantile(values, quantile, indices).value();
}

// Equal unit weights are common in fully covered scientific frames. Only the
// two central order statistics are needed. Match the weighted interpolator's
// arithmetic exactly, including its float subtraction before promotion.
float unitMedian(std::vector<float>& samples) {
    auto upper = samples.begin() + samples.size() / 2;
    std::nth_element(samples.begin(), upper, samples.end());
    if (samples.size() == 1) return *upper;
    const float lower = *std::max_element(samples.begin(), upper);
    const double n = double(samples.size());
    const double before = (double(samples.size() / 2) - .5) / n;
    const double after = (double(samples.size() / 2) + .5) / n;
    return float(std::fma(double(*upper - lower), (.5 - before) / (after - before), double(lower)));
}

struct PixelRejections {
    std::size_t low = 0, high = 0;
    double lowerBound = -std::numeric_limits<double>::infinity();
    double upperBound = std::numeric_limits<double>::infinity();
    StackResult* report = nullptr;
    void count(const std::vector<WeightedValue>& values, double lower, double upper) {
        lowerBound = lower;
        upperBound = upper;
        if (!report) return;
        for (const auto& v : values) {
            low += v.value < lower;
            high += v.value > upper;
            if (report) {
                ++report->comparedSamples[v.frame];
                report->rejectedLowSamples[v.frame] += v.value < lower;
                report->rejectedHighSamples[v.frame] += v.value > upper;
            }
        }
    }
};

float robustStackValue(std::vector<WeightedValue>& values, std::vector<WeightedValue>& scratch,
                       std::vector<WeightedValue>& retained, std::vector<float>& unitSamples,
                       std::vector<std::uint32_t>& indices, const StackOptions& options, PixelRejections& rejections, const float* centers = nullptr) {
    switch (options.method) {
    case StackMethod::Median:
        rejections.count(values, -std::numeric_limits<double>::infinity(), std::numeric_limits<double>::infinity());
        return weightedQuantile(values, 0.5F, indices);
    case StackMethod::SigmaClip: {
        if (options.sigma.medianMad) {
            // A sparse contaminant must not inflate the center/scale used to
            // judge itself. Fewer than five covered samples lack enough robust
            // evidence: retain them instead of inventing a zero-MAD rejection.
            // Reuse worker-local storage across pixels/channels (and optional
            // half-stacks); neither ordering nor rejection arithmetic changes.
            retained.assign(values.begin(), values.end());
            double low = -std::numeric_limits<double>::infinity();
            double high = std::numeric_limits<double>::infinity();
            double scale = 0;
            for (std::uint32_t iteration = 0; iteration < options.sigma.iterations && retained.size() >= 5; ++iteration) {
                const bool known = iteration == 0 && centers && std::isfinite(centers[0]) && std::isfinite(centers[1]);
                if (!known) scratch = retained;
                const double center = known ? centers[0] : weightedQuantile(scratch, .5F, indices);
                if (iteration == 0) {
                    // Estimate scatter before cutting off the tails. Re-estimating
                    // it from the survivors can progressively discard ordinary
                    // noise on one side, shifting just one RGB channel. Later
                    // passes may refine the center using the original scatter.
                    if (!known) for (auto& v : scratch) v.value = float(std::abs(double(v.value) - center));
                    const double mad = known ? centers[1] : weightedQuantile(scratch, .5F, indices);
                    scale = std::max({mad * 1.4826022185,
                        std::abs(center) * double(std::numeric_limits<float>::epsilon()) * 2, 1.e-6});
                }
                const double candidateLow = std::max(low, std::fma(-double(options.sigma.sigmaLow), scale, center));
                const double candidateHigh = std::min(high, std::fma(double(options.sigma.sigmaHigh), scale, center));
                scratch.clear();
                for (const auto& v : retained)
                    if (v.value >= candidateLow && v.value <= candidateHigh) scratch.push_back(v);
                if (scratch.size() < 3) break;
                low = candidateLow; high = candidateHigh;
                if (scratch.size() == retained.size()) break;
                retained = scratch;
            }
            rejections.count(values, low, high);
            return weightedMean(retained);
        }
        const float mean = weightedMean(values);
        double variance = 0.0;
        const double total = totalValueWeight(values);
        for (const auto& value : values) {
            const double delta = static_cast<double>(value.value) - mean;
            variance = std::fma(delta * delta, double(value.weight), variance);
        }
        variance /= total;
        const float standardDeviation = static_cast<float>(std::sqrt(variance));
        // A separately rounded product can exclude a sample exactly at 3 sigma.
        const float low = std::fma(-options.sigma.sigmaLow, standardDeviation, mean);
        const float high = std::fma(options.sigma.sigmaHigh, standardDeviation, mean);
        rejections.count(values, low, high);
        double sum = 0.0;
        double acceptedWeight = 0.0;
        for (const auto& value : values) {
            if (value.value >= low && value.value <= high) {
                sum += static_cast<double>(value.value) * value.weight;
                acceptedWeight += value.weight;
            }
        }
        return acceptedWeight <= 0.0 ? mean : static_cast<float>(sum / acceptedWeight);
    }
    case StackMethod::WinsorizedSigmaClip: {
        float median, mad;
        if (centers && std::isfinite(centers[0]) && std::isfinite(centers[1])) {
            median = centers[0];
            mad = centers[1];
        } else if (std::all_of(values.begin(), values.end(), [](const auto& v) { return v.weight == 1; })) {
            unitSamples.resize(values.size());
            std::transform(values.begin(), values.end(), unitSamples.begin(), [](const auto& v) { return v.value; });
            median = unitMedian(unitSamples);
            for (auto& v : unitSamples) v = std::fabs(v - median);
            mad = unitMedian(unitSamples);
        } else {
            scratch = values;
            median = weightedQuantile(scratch, .5F, indices);
            scratch = values;
            for (auto& v : scratch) v.value = std::fabs(v.value - median);
            mad = weightedQuantile(scratch, .5F, indices);
        }
        const float sigma = std::max(1.0e-6F, mad * 1.4826F);
        // Match Metal's single rounding even on CPUs without native fused instructions.
        const float low = std::fma(-options.winsorizedSigma.sigmaLow, sigma, median);
        const float high = std::fma(options.winsorizedSigma.sigmaHigh, sigma, median);
        rejections.count(values, low, high);
        double sum = 0.0;
        const double total = totalValueWeight(values);
        for (const auto& value : values) {
            sum += static_cast<double>(std::clamp(value.value, low, high)) * value.weight;
        }
        return static_cast<float>(sum / total);
    }
    case StackMethod::PercentileClip: {
        scratch.assign(values.begin(), values.end());
        const float low = weightedQuantile(scratch, options.percentile.low, indices);
        scratch.assign(values.begin(), values.end());
        const float high = weightedQuantile(scratch, options.percentile.high, indices);
        rejections.count(values, low, high);
        double sum = 0.0;
        double acceptedWeight = 0.0;
        for (const auto& value : values) {
            if (value.value >= low && value.value <= high) {
                sum += static_cast<double>(value.value) * value.weight;
                acceptedWeight += value.weight;
            }
        }
        if (acceptedWeight > 0.0) {
            return static_cast<float>(sum / acceptedWeight);
        }
        scratch.assign(values.begin(), values.end());
        return weightedQuantile(scratch, 0.5F, indices);
    }
    case StackMethod::Average:
    case StackMethod::WeightedAverage:
    case StackMethod::Maximum:
    case StackMethod::Minimum:
        return 0.0F;
    }
    return 0.0F;
}

struct AcceptedVariance {
    double weight = 0, squaredNoiseWeight = 0;
    std::size_t count = 0;
    double variance() const { return weight > 0 ? squaredNoiseWeight / (weight * weight) : 0; }
};

AcceptedVariance acceptedVariance(const std::vector<WeightedValue>& values, const PixelRejections& bounds,
                                   const std::vector<double>& variances) {
    AcceptedVariance result;
    for (const auto& v : values) {
        if (v.value < bounds.lowerBound || v.value > bounds.upperBound) continue;
        result.weight += v.weight;
        result.squaredNoiseWeight = std::fma(double(v.weight) * v.weight, variances[v.frame], result.squaredNoiseWeight);
        ++result.count;
    }
    // The mean/std sigma implementation falls back to the full mean if every
    // sample is rejected. Mirror that behavior without changing its diagnostics.
    if (result.count == 0 && !values.empty()) return acceptedVariance(values, PixelRejections{}, variances);
    return result;
}

void recordAcceptedGroups(const std::vector<WeightedValue>& values, const PixelRejections& bounds,
                          const StackOptions& options, const std::vector<std::size_t>& inputOrder,
                          StackResult& groups, std::size_t offset) {
    // Mean/std Sigma falls back to the full mean if its bounds reject every
    // sample. Use that same decision for BOTH groups, never a per-group fallback.
    const bool anyAccepted = std::any_of(values.begin(), values.end(), [&](const auto& v) {
        return v.value >= bounds.lowerBound && v.value <= bounds.upperBound;
    });
    std::array<double, 2> sum{}, weight{};
    for (const auto& v : values) {
        if (anyAccepted && (v.value < bounds.lowerBound || v.value > bounds.upperBound)) continue;
        const auto group = options.acceptedGroups[inputOrder[v.frame]];
        sum[group] += double(v.value) * v.weight;
        weight[group] += v.weight;
    }
    for (unsigned group = 0; group < 2; ++group) {
        groups.acceptedGroupImages[group].pixels[offset] = weight[group] > 0 ? float(sum[group] / weight[group]) : 0;
        groups.acceptedGroupWeights[group].pixels[offset] = float(weight[group]);
    }
}

void processRobustRange(const PixelStorage& tileData, std::size_t frameCount, std::size_t tilePixels,
                       std::uint16_t channels, std::size_t outputPixelOffset, const StackOptions& options,
                       const std::vector<std::size_t>& inputOrder, ImageBuffer& output,
                       StackResult* report, StackResult* counters, ImageBuffer* noise, StackResult* groups, ImageBuffer* acceptedWeights,
                       std::size_t begin, std::size_t end, const float* centers,
                       std::span<const std::size_t> fallbackPixels) {
    const auto tileSamples = tilePixels * channels;
    std::vector<WeightedValue> values;
    std::vector<WeightedValue> scratch;
    std::vector<WeightedValue> retained;
    std::vector<WeightedValue> halves[2];
    if (noise) for (auto& half : halves) half.reserve((frameCount + 1) / 2);
    std::vector<float> sampleWeights(frameCount);
    std::vector<float> unitSamples;
    std::vector<std::uint32_t> indices;
    values.reserve(frameCount);
    scratch.reserve(frameCount);
    if (options.method == StackMethod::SigmaClip && options.sigma.medianMad) retained.reserve(frameCount);
    const double totalFrameWeight = options.frameWeights.empty() ? static_cast<double>(frameCount)
        : std::accumulate(options.frameWeights.begin(), options.frameWeights.end(), 0.0);

    // Read adjacent source pixels together before gathering a pixel's samples
    // across frames. The working block fits in a worker's private cache.
    const auto frameSamples = frameCount * channels;
    const auto blockSize = std::min({end - begin, std::size_t(64),
        std::max<std::size_t>(1, 32768 / frameSamples)});
    std::vector<float> transposed(blockSize * frameSamples);
    const auto pixelAt = [&](std::size_t i) { return fallbackPixels.empty() ? i : fallbackPixels[i]; };
    for (auto first = begin; first < end; first += blockSize) {
        const auto last = std::min(end, first + blockSize);
        for (std::size_t frame = 0; frame < frameCount; ++frame) {
            const auto* source = tileData.data() + frame * tileSamples;
            for (auto i = first; i < last; ++i) {
                auto* dest = transposed.data() + (i - first) * frameSamples + frame * channels;
                if (channels == 4) std::copy_n(source + pixelAt(i) * 4, 4, dest);
                else std::copy_n(source + i * channels, channels, dest);
            }
        }
        for (auto i = first; i < last; ++i) {
            const auto pixel = pixelAt(i);
            const float* pixelSamples = transposed.data() + (i - first) * frameSamples;
            bool noiseValid = noise != nullptr;
            const auto noiseOffset = (outputPixelOffset + pixel) * 4;
            double coverageSum = 0.0;
            for (std::size_t frame = 0; frame < frameCount; ++frame) {
                const auto frameOffset = frame * channels;
                const float coverage = rowPixelCoverage(pixelSamples, channels, frameOffset);
                const float weight = coverage * (options.frameWeights.empty() ? 1.0F : options.frameWeights[frame]);
                coverageSum += weight;
                // Tiny coverage still contributes to alpha, but never to RGB.
                sampleWeights[frame] = coverage > 1.0e-6F ? weight : 0.F;
            }

            const auto outputOffset = (outputPixelOffset + pixel) * channels;
            for (std::uint16_t channel = 0; channel < channels; ++channel) {
                if (channels >= 4 && channel == 3) {
                    continue;
                }
                values.clear();
                for (std::size_t frame = 0; frame < frameCount; ++frame) {
                    const auto frameOffset = frame * channels;
                    const float weight = sampleWeights[frame];
                    const float value = pixelSamples[frameOffset + channel];
                    if (weight <= 0.0F || !std::isfinite(value)) {
                        continue;
                    }
                    values.push_back({value, weight, frame});
                }
                if (!values.empty()) {
                    PixelRejections rejected;
                    rejected.report = counters;
                    output.pixels[outputOffset + channel] = robustStackValue(values, scratch, retained, unitSamples, indices, options, rejected,
                        centers ? centers + 2 * (pixel * 3 + channel) : nullptr);
                    if (groups) recordAcceptedGroups(values, rejected, options, inputOrder, *groups, noiseOffset + channel);
                    if (acceptedWeights) {
                        double kept = 0;
                        for (const auto& v : values)
                            if (v.value >= rejected.lowerBound && v.value <= rejected.upperBound) kept += v.weight;
                        if (kept == 0) for (const auto& v : values) kept += v.weight;
                        acceptedWeights->pixels[outputOffset + channel] = float(kept);
                    }
                    if (noise) {
                        halves[0].clear(); halves[1].clear();
                        for (const auto& v : values) halves[inputOrder[v.frame] % 2].push_back(v);
                        AcceptedVariance halfVariance[2];
                        double means[2] = {};
                        for (unsigned h = 0; h < 2; ++h) {
                            if (halves[h].empty()) continue;
                            PixelRejections halfBounds;
                            means[h] = robustStackValue(halves[h], scratch, retained, unitSamples, indices, options, halfBounds);
                            halfVariance[h] = acceptedVariance(halves[h], halfBounds, options.frameNoiseVariances);
                        }
                        const double fullVariance = acceptedVariance(values, rejected, options.frameNoiseVariances).variance();
                        const double differenceVariance = halfVariance[0].variance() + halfVariance[1].variance();
                        const double value = differenceVariance > 0
                            ? (means[0] - means[1]) * std::sqrt(fullVariance / differenceVariance) : 0;
                        const bool valid = halfVariance[0].count >= 3 && halfVariance[1].count >= 3 &&
                            fullVariance > 0 && differenceVariance > 0 && std::isfinite(value) &&
                            std::abs(value) <= std::numeric_limits<float>::max();
                        noiseValid &= valid;
                        noise->pixels[noiseOffset + channel] = valid ? float(value) : 0;
                    }
                    if (report) {
                        report->rejectionLow.pixels[outputOffset + channel] = float(rejected.low) / values.size();
                        report->rejectionHigh.pixels[outputOffset + channel] = float(rejected.high) / values.size();
                    }
                } else noiseValid = false;
            }
            if (noise) {
                if (!noiseValid) for (unsigned c = 0; c < 3; ++c) noise->pixels[noiseOffset + c] = 0;
                noise->pixels[noiseOffset + 3] = noiseValid ? 1 : 0;
            }
            if (groups) for (unsigned group = 0; group < 2; ++group) {
                const auto& weights = groups->acceptedGroupWeights[group].pixels;
                const bool valid = weights[noiseOffset] > 0 && weights[noiseOffset + 1] > 0 && weights[noiseOffset + 2] > 0;
                groups->acceptedGroupImages[group].pixels[noiseOffset + 3] = valid ? 1 : 0;
                groups->acceptedGroupWeights[group].pixels[noiseOffset + 3] = valid ? 1 : 0;
            }
            if (acceptedWeights) setCoverageAlpha(*acceptedWeights, outputPixelOffset + pixel,
                             static_cast<float>(coverageSum / totalFrameWeight));
            setCoverageAlpha(output, outputPixelOffset + pixel,
                             static_cast<float>(coverageSum / totalFrameWeight));
            if (report) {
                setCoverageAlpha(report->rejectionLow, outputPixelOffset + pixel, coverageSum > 0 ? 1 : 0);
                setCoverageAlpha(report->rejectionHigh, outputPixelOffset + pixel, coverageSum > 0 ? 1 : 0);
            }
        }
    }
}

} // namespace

void processRobustTile(const PixelStorage& tileData, std::size_t frameCount, std::size_t tilePixels,
                       std::uint16_t channels, std::size_t outputPixelOffset, const StackOptions& options,
                       const std::vector<std::size_t>& inputOrder, ImageBuffer& output,
                       StackResult* report, ImageBuffer* noise, StackResult* groups, ImageBuffer* acceptedWeights) {
    const auto hardware = std::max<std::size_t>(1, std::thread::hardware_concurrency());
    const auto requested = options.combineWorkers == 0
        ? std::min(hardware, detail::hardwareWorkerLimit())
        : options.combineWorkers;
    std::vector<std::size_t> fallbackPixels;
    PixelStorage centers;
    if (options.preferMetalCombine) {
        if constexpr (detail::accelerator.winsorReduce.invoke != nullptr || detail::accelerator.winsorCenters.invoke != nullptr) {
            if (options.method == StackMethod::WinsorizedSigmaClip && runtime::ComputePolicy::robustTile(tilePixels, frameCount, channels) && !noise && !groups && !acceptedWeights) {
                PixelStorage reduced;
                if (detail::accelerator.winsorReduce(tileData, tilePixels, frameCount, options.frameWeights,
                        options.winsorizedSigma.sigmaLow, options.winsorizedSigma.sigmaHigh, report != nullptr, reduced)) {
                    const auto blocks = (tilePixels + 255) / 256;
                    if (report) for (std::size_t frame = 0; frame < frameCount; ++frame)
                        for (std::size_t b = 0; b < blocks; ++b) {
                            const auto counters = reduced.data() + 4 * (3 * tilePixels + frame * blocks + b);
                            report->comparedSamples[frame] += std::uint64_t(counters[0]);
                            report->rejectedLowSamples[frame] += std::uint64_t(counters[1]);
                            report->rejectedHighSamples[frame] += std::uint64_t(counters[2]);
                        }
                    for (std::size_t pixel = 0; pixel < tilePixels; ++pixel) {
                        const auto* samples = reduced.data() + 12 * pixel;
                        if (samples[3] < 0) {
                            // Batch ambiguous weighted ties and masked pixels. Their
                            // counts were excluded by Metal. Reuse CPU scratch and
                            // split the actual fallback work, even at one edge.
                            fallbackPixels.push_back(pixel);
                            continue;
                        }
                        const auto offset = (outputPixelOffset + pixel) * 4;
                        std::copy_n(samples, 4, output.pixels.data() + offset);
                        if (report) {
                            std::copy_n(samples + 4, 4, report->rejectionLow.pixels.data() + offset);
                            std::copy_n(samples + 8, 4, report->rejectionHigh.pixels.data() + offset);
                        }
                    }
                    if (fallbackPixels.empty()) return;
                }
            }
            else if (options.method == StackMethod::SigmaClip && options.sigma.medianMad &&
                     runtime::ComputePolicy::robustTile(tilePixels, frameCount, channels)) {
                // Diagnostics use the same full-stack robust center; accumulate the
                // independent groups in double precision in their original order.
                detail::accelerator.winsorCenters(tileData, tilePixels, frameCount, options.frameWeights, centers);
                detail::recordBackend("cpu", "independent group and variance accumulation");
            } else detail::recordBackend("cpu", "Metal requires an RGBA Winsor or median/MAD Sigma tile with at least 8 frames");
        } else {
            detail::recordBackend("cpu", "Metal unavailable on this platform");
        }
    }
    const auto count = fallbackPixels.empty() ? tilePixels : fallbackPixels.size();
    const auto workers = std::max<std::size_t>(1, std::min({requested, hardware, count / 256}));
    const float* bounds = centers.empty() ? nullptr : centers.data();
    if (workers == 1) {
        processRobustRange(tileData, frameCount, tilePixels, channels, outputPixelOffset, options,
                           inputOrder, output, report, report, noise, groups, acceptedWeights, 0, count, bounds, fallbackPixels);
        return;
    }
    // Pixel ranges are disjoint; frame traversal and floating-point reduction
    // order within every pixel stay identical to serial execution. Only integer
    // rejection counters need a merge. Do not copy full diagnostic images.
    std::vector<StackResult> counters(workers);
    std::vector<std::exception_ptr> failures(workers);
    if (report) for (auto& counter : counters) {
        counter.comparedSamples.assign(frameCount, 0);
        counter.rejectedLowSamples.assign(frameCount, 0);
        counter.rejectedHighSamples.assign(frameCount, 0);
    }
    const auto run = [&, ctx = detail::currentStage](std::size_t worker) noexcept {
        const detail::StageScope scope(ctx);
        try {
            processRobustRange(tileData, frameCount, tilePixels, channels, outputPixelOffset, options,
                               inputOrder, output, report, report ? &counters[worker] : nullptr, noise, groups, acceptedWeights,
                               count * worker / workers, count * (worker + 1) / workers, bounds, fallbackPixels);
        } catch (...) {
            failures[worker] = std::current_exception();
        }
    };
    detail::runWorkers(workers, run);
    for (const auto& failure : failures) if (failure) std::rethrow_exception(failure);
    if (report) for (const auto& counter : counters) for (std::size_t frame = 0; frame < frameCount; ++frame) {
        report->comparedSamples[frame] += counter.comparedSamples[frame];
        report->rejectedLowSamples[frame] += counter.rejectedLowSamples[frame];
        report->rejectedHighSamples[frame] += counter.rejectedHighSamples[frame];
    }
}

} // namespace photonstack::integration
