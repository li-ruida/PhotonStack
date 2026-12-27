#pragma once
#include "DemosaicStarGuard.hpp"
#include "Compute/KernelSet.hpp"
#include "Registration/TransformGeometry.hpp"
#include "photonstack/FileDigest.hpp"
#include <memory>
#include <variant>

namespace photonstack::detail {

// Run-local alternative to a packed registered plane. The source is read-only
// and is deliberately separate from the work directory and its cleanup paths.
class RegisteredFits {
    struct Patch {
        std::uint32_t pixel;
        std::array<float, 3> rgb;
    };
    std::filesystem::path path_;
    FileVersion version_;
    DenseCFA layout_;
    std::uint32_t width_, height_;
    using Map = std::variant<registration::RoundedTranslation, registration::InverseSimilarity, registration::InverseAffine>;
    Map map_;
    std::optional<compute::WarpBand> metal_;
    RegistrationInterpolation interpolation_;
    std::vector<Patch> patches_;

    RegisteredFits(const std::filesystem::path&, FileVersion, DenseCFA, const ImageBuffer&, Map,
                   RegistrationInterpolation);
    std::pair<int, int> reconstructRow(const float* row, float* out, unsigned y) const;
    bool capture(const ImageBuffer&, std::size_t limit);

public:
    // A native frame (monostate) must bypass interpolation, even for bicubic recipes.
    using Transform = std::variant<std::monostate, Translation, SimilarityTransform, AffineTransform>;
    static std::shared_ptr<const RegisteredFits> make(const std::filesystem::path& path, FileVersion version,
        DenseCFA layout, const ImageBuffer& image, Transform transform, RegistrationInterpolation interpolation,
        std::size_t limit, bool metal = false, const RegisteredFits* native = nullptr);
    bool restoreNative(ImageBuffer& image) const;
    std::size_t bytes() const { return sizeof(*this) + patches_.capacity() * sizeof(Patch); }
    void sample(const ImageBuffer& image, unsigned x, unsigned y, float* out) const;

    // Per-worker scratch, never retained in a global pool.
    struct Scratch {
        std::vector<unsigned char> raw;
        PixelStorage mosaic, fallback;
        ImageBuffer rows;
        bool acceleratorDeclined = false;
    };
    bool render(unsigned first, unsigned count, PixelStorage& output, Scratch& scratch) const;
    bool usesMetal() const { return metal_.has_value(); }
    ImageBuffer measure(const ImageBuffer&, const RegistrationPixelGrid&) const;
    struct Window {
        std::size_t first = 0, length = 0;
        PixelStorage data;
        static constexpr std::size_t maximumRows = 96;
        static constexpr std::size_t maximumDeviceRows = 192;
        static std::size_t scratchBytes(std::size_t width, std::size_t rows) {
            // Worst admitted scale/rotation, both stencils, and one uncached output row.
            return (rows * 2 + 80) * width * (2 + 5 * sizeof(float)) + 4 * width * sizeof(float);
        }
        bool read(const RegisteredFits& frame, std::size_t pixel, std::span<float> destination,
                  unsigned capacity, Scratch& scratch);
    };
};
} // namespace photonstack::detail
