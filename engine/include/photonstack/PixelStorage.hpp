#pragma once
#include <vector>
#ifdef __APPLE__
#include "Platform/ApplePixelAllocator.hpp"
#endif

namespace photonstack {
#ifdef __APPLE__
using PixelStorage = std::vector<float, detail::PixelAllocator<float>>;
#else
using PixelStorage = std::vector<float>;
#endif

} // namespace photonstack
