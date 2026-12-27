#pragma once
#include "Compute/KernelSet.hpp"
#include "photonstack/Calibrator.hpp"
#include "photonstack/Registration.hpp"
#include <span>
namespace photonstack::detail {
bool metalDeviceAvailable();
// Full-frame, finite, linear RGBA similarity registration.
bool metalWarp(const ImageBuffer& image, SimilarityTransform transform, RegistrationInterpolation interpolation,
               ImageBuffer& output);
bool metalAffine(const ImageBuffer&, AffineTransform, RegistrationInterpolation, ImageBuffer&);
bool metalWarpBand(const ImageBuffer&, const compute::WarpBand&, PixelStorage&);
bool metalWarpBands(const ImageBuffer&, const compute::WarpBand&, const compute::BandConsumer&);
bool metalMappedWarp(const ImageBuffer&, std::span<const float>, RegistrationInterpolation, ImageBuffer&);
bool metalScientificCFA(const PixelStorage& mosaic, unsigned width, unsigned height,
                        const std::array<int,4>& colors, const std::array<float,3>& gains,
                        PixelStorage& samples);
bool metalGuardLuminance(const ImageBuffer&, const std::array<float, 3>& gains, PixelStorage& luminance);
bool metalGuardSky(std::span<const float> mosaic, unsigned width, const std::array<int, 4>& colors,
                   std::span<const float> apertures, std::vector<float>& sky);
bool metalPeakMask(std::span<const float> luminance, float threshold, PixelStorage& mask);
bool metalCurveLUT(const ImageBuffer&, std::span<const float> lookup, unsigned channel, bool preserveAlpha,
                   ImageBuffer& result);
bool metalCalibrate(const ImageBuffer&, const CalibrationOptions&, bool lightBias, bool flatBias,
                    const std::vector<double>& means, ImageBuffer&);
bool metalDemosaic(const PixelStorage& mosaic, const std::array<int, 4>& colors, ImageBuffer& result,
                   bool guarded);
bool metalWinsorCenters(const PixelStorage& tile, std::size_t pixels, std::size_t frames,
                        std::span<const float> weights, PixelStorage& centers);
bool metalWinsorReduce(const PixelStorage& tile, std::size_t pixels, std::size_t frames,
                       std::span<const float> weights, float low, float high,
                       bool counts, PixelStorage& reduced);
} // namespace photonstack::detail
