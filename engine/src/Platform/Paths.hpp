#pragma once
#include "photonstack/Platform/PathEncoding.hpp"
#include <cstdio>
#include <filesystem>

namespace photonstack::platform {
// Preserve create-only semantics for scientific outputs, including wide paths.
std::FILE* createExclusive(const std::filesystem::path& path);
enum class CacheKind { Stack, ImageRows, Sensor, Staging };
// Only return a newly created private directory. The existing cache object
// owns its lifetime, including cleanup after a failed or cancelled operation.
std::filesystem::path createCacheDirectory(const std::filesystem::path& root, CacheKind kind, std::error_code& error);
} // namespace photonstack::platform
