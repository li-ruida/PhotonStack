#pragma once
#include "../Compute/KernelSet.hpp"
#include "photonstack/Runtime/ComputePolicy.hpp"

#if defined(__APPLE__) && !defined(PHOTONSTACK_CPU_ONLY)
#include "../MetalCompute.hpp"
namespace photonstack::detail {
inline constexpr compute::KernelSet accelerator{
    .available = {metalDeviceAvailable},
    .warp = {metalWarp}, .affine = {metalAffine}, .mappedWarp = {metalMappedWarp},
    .warpBand = {metalWarpBand}, .warpBands = {metalWarpBands},
    .scientificCFA = {metalScientificCFA}, .guardLuminance = {metalGuardLuminance},
    .guardSky = {metalGuardSky}, .peakMask = {metalPeakMask}, .curveLUT = {metalCurveLUT},
    .calibrate = {metalCalibrate}, .demosaic = {metalDemosaic},
    .winsorCenters = {metalWinsorCenters}, .winsorReduce = {metalWinsorReduce}
};
} // namespace photonstack::detail
#else
namespace photonstack::detail {
inline constexpr compute::KernelSet accelerator{};
} // namespace photonstack::detail
#endif
