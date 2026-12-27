#pragma once
#include "photonstack/Calibrator.hpp"
#include "photonstack/Registration.hpp"
#include <functional>
#include <span>
#include <variant>

namespace photonstack::compute {

// Both transforms operate in full-image coordinates. A physical input can
// contain just the rows needed by the current output band.
using BandConsumer = std::function<bool(std::span<const float>)>;
struct WarpBand {
    std::variant<SimilarityTransform, AffineTransform> transform;
    RegistrationInterpolation interpolation;
    unsigned height, origin, first, count;
    // Optional Cartesian product of target coordinates for measurement.
    const RegistrationPixelGrid* grid = nullptr;
};

// A provider can implement a subset. An absent operation and a declined
// dispatch both leave the algorithm responsible for the scalar result.
// Constant bindings allow the compiler to inline the check and direct call.
template<class... Args>
struct Kernel {
    bool (*invoke)(Args...) = nullptr;
    constexpr bool operator()(Args... args) const { return invoke && invoke(args...); }
};

struct KernelSet {
    using Samples = std::span<const float>;
    using Mosaic = const PixelStorage&;
    using Colors = const std::array<int, 4>&;
    using Gains = const std::array<float, 3>&;

    Kernel<> available;
    Kernel<const ImageBuffer&, SimilarityTransform, RegistrationInterpolation, ImageBuffer&> warp;
    Kernel<const ImageBuffer&, AffineTransform, RegistrationInterpolation, ImageBuffer&> affine;
    Kernel<const ImageBuffer&, Samples, RegistrationInterpolation, ImageBuffer&> mappedWarp;
    Kernel<const ImageBuffer&, const WarpBand&, PixelStorage&> warpBand;
    Kernel<const ImageBuffer&, const WarpBand&, const BandConsumer&> warpBands;
    Kernel<Mosaic, unsigned, unsigned, Colors, Gains, PixelStorage&> scientificCFA;
    Kernel<const ImageBuffer&, Gains, PixelStorage&> guardLuminance;
    Kernel<Samples, unsigned, Colors, Samples, std::vector<float>&> guardSky;
    Kernel<Samples, float, PixelStorage&> peakMask;
    Kernel<const ImageBuffer&, Samples, unsigned, bool, ImageBuffer&> curveLUT;
    Kernel<const ImageBuffer&, const CalibrationOptions&, bool, bool, const std::vector<double>&, ImageBuffer&> calibrate;
    Kernel<Mosaic, Colors, ImageBuffer&, bool> demosaic;
    Kernel<const PixelStorage&, std::size_t, std::size_t, Samples, PixelStorage&> winsorCenters;
    Kernel<const PixelStorage&, std::size_t, std::size_t, Samples, float, float, bool, PixelStorage&> winsorReduce;
};
} // namespace photonstack::compute
