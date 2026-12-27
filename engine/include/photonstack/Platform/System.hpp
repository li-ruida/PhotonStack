#pragma once

#include <cstdint>

namespace photonstack::platform {
// Samples are in seconds / bytes. Unsupported measurements return zero.
// Call only during profiling, never for per-pixel scheduling.
double threadCPU();
std::uint64_t residentBytes();
std::uint64_t peakResidentBytes();
} // namespace photonstack::platform
