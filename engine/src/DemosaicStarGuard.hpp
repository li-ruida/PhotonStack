#pragma once

#include "photonstack/ImageCodec.hpp"
#include <array>
#include <cstddef>
#include <filesystem>
#include <optional>
#include <span>
#include <string>
#include <utility>
#include <vector>

namespace photonstack { struct CalibrationOptions; }
namespace photonstack::detail {
// Only supplied for dense, uncalibrated 16-bit planes. A zero offset means
// this decode cannot be reproduced directly from physical FITS samples.
struct DenseCFA {
    std::size_t offset = 0;
    std::array<int, 4> colors{};
    bool unsignedSamples = false;
    enum class Reconstruction { Malvar, Bilinear, Mono } reconstruction = Reconstruction::Malvar;
};

struct GuardAperture {
    float x, y;
    double radius;
    std::array<double, 3> sky, noise;
};

// Request-local, bounded replay for one input. A zero limit disables capture.
class GuardReplay {
  public:
    explicit GuardReplay(std::size_t maxApertures) : limit_(maxApertures) {}
    GuardReplay(GuardReplay&& other) noexcept
        : limit_(other.limit_), identity_(std::exchange(other.identity_, std::nullopt)),
          apertures_(std::move(other.apertures_)), use_(std::exchange(other.use_, Use::unused)) {}
    bool ready() const { return identity_.has_value(); }
    std::size_t apertureCount() const { return apertures_.size(); }
    bool replayedLastRead() const { return use_ == Use::replayed; }

  private:
    struct Identity {
        std::array<unsigned char, 32> mosaicSHA256;
        std::uint32_t width, height;
        std::array<int, 4> colors;
        std::array<float, 3> gains;
        bool maskNonFinite;
        // Nonempty only for a verified, uncalibrated, dense integer HDU.
        std::string sourceSHA256;
        bool operator==(const Identity&) const = default;
    };
    enum class Use { unused, captured, replayed };
    std::size_t limit_;
    std::optional<Identity> identity_;
    std::vector<GuardAperture> apertures_;
    Use use_ = Use::unused;
    void discard();
    bool append(const GuardAperture& aperture);
    friend ImageReadResult readAnalysisFits(const std::filesystem::path&, const FitsDecodeOptions&, GuardReplay&, DenseCFA*);
    friend bool guardDemosaicStars(ImageBuffer&, std::span<const float>, const std::array<int, 4>&,
                                   const std::array<float, 3>&, GuardReplay*, bool, bool, const std::string&);
};

ImageReadResult readAnalysisFits(const std::filesystem::path& path, const FitsDecodeOptions& options, GuardReplay& replay,
                                 DenseCFA* layout = nullptr);
ImageReadResult readRegistrationFits(const std::filesystem::path& path, const FitsDecodeOptions& options, DenseCFA& layout);

// First measurement only. The digest includes the entire source, even if the
// image HDU is followed by padding, extra HDUs, or a rejected frame.
ImageReadResult measureFitsWithDigest(const std::filesystem::path& path, const FitsDecodeOptions& options,
                                      const CalibrationOptions* calibration, GuardReplay* capture, std::string& digest,
                                      DenseCFA* layout = nullptr);

// Native CFA samples and the integrated RGB of each repaired aperture are
// preserved. False requests a fresh decode after an unsuccessful replay.
bool guardDemosaicStars(ImageBuffer& image, std::span<const float> mosaic,
                        const std::array<int, 4>& colors, const std::array<float, 3>& gains,
                        GuardReplay* replay, bool maskNonFinite, bool dense16,
                        const std::string& sourceSHA256 = {});
}
