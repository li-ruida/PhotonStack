#pragma once

#include "photonstack/ArtifactTrailRemover.hpp"
#include <algorithm>
#include <unordered_map>

namespace photonstack::detail::artifacts {

class ArtifactTrailProgressReporter {
  public:
    explicit ArtifactTrailProgressReporter(const ArtifactTrailProgressCallback& callback) : callback_(callback) {}

    void report(ArtifactTrailProgressStage stage, double progress, std::size_t item = 0, std::size_t itemCount = 0,
                std::uint32_t row = 0, std::uint32_t rowCount = 0) {
        if (!callback_) {
            return;
        }
        const double nextProgress = std::max(lastProgress_, std::clamp(progress, 0.0, 1.0));
        const bool stageChanged = !hasLastStage_ || stage != lastStage_;
        const bool completedItemGroup = itemCount > 0 && item == itemCount;
        const bool completedRows = rowCount > 0 && row == rowCount;
        constexpr double minimumProgressDelta = 0.0025;
        if (!stageChanged && !completedItemGroup && !completedRows && nextProgress < 1.0 &&
            nextProgress - lastProgress_ < minimumProgressDelta) {
            return;
        }
        lastProgress_ = nextProgress;
        lastStage_ = stage;
        hasLastStage_ = true;
        callback_({
            .stage = stage,
            .progress = lastProgress_,
            .item = item,
            .itemCount = itemCount,
            .row = row,
            .rowCount = rowCount,
        });
    }

    void reportRow(ArtifactTrailProgressStage stage, std::uint32_t row, std::uint32_t rowCount, double start,
                   double end) {
        const auto completed = row + 1;
        const auto interval = std::max<std::uint32_t>(1, rowCount / 100);
        if (completed != rowCount && completed % interval != 0) {
            return;
        }
        const double fraction = rowCount == 0 ? 1.0 : static_cast<double>(completed) / rowCount;
        report(stage, start + (end - start) * fraction, 0, 0, completed, rowCount);
    }

  private:
    const ArtifactTrailProgressCallback& callback_;
    double lastProgress_ = 0.0;
    ArtifactTrailProgressStage lastStage_ = ArtifactTrailProgressStage::Analyzing;
    bool hasLastStage_ = false;
};

// A single operation accumulates all selected paths before sampling the
// original sky. Adjacent trails must see the same mask, including overlaps.
class TrailRepair {
  public:
    TrailRepair(const ImageBuffer& source, ImageBuffer& destination, const std::vector<float>& light)
        : image(source), output(destination), luminance(light), mask(source.pixelCount()) {}

    void addTrail(ArtifactTrail trail, float standardDeviation, std::uint32_t maskRadius);
    void apply(const ArtifactTrailOptions& options, ArtifactTrailProgressReporter& progress) const;

  private:
    static constexpr std::uint8_t ordinaryMask = 1, dottedMask = 2;
    struct TrailMaskMetadata {
        float alpha = 0.0F;
        float unitX = 1.0F;
        float unitY = 0.0F;
        float signedDistance = 0.0F;
    };

    const ImageBuffer& image;
    ImageBuffer& output;
    const std::vector<float>& luminance;
    std::vector<std::uint8_t> mask;
    std::unordered_map<std::size_t, TrailMaskMetadata> maskMetadata;
    std::vector<ArtifactTrail> horizonTrails;

    void inpaint(const ArtifactTrailOptions& options, ArtifactTrailProgressReporter& progress) const;
    void harmonize() const;
    void textureEndpoints() const;
    void matchShortCores() const;
    void matchBottomEdge() const;
    void restoreShoulders() const;
    void matchCrossSections() const;
    void diffuseCores() const;
    void rebalanceTexture() const;
};

} // namespace photonstack::detail::artifacts
