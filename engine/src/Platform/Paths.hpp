#pragma once
#include <cstdio>
#include <filesystem>
#include <string>
#include <string_view>

namespace photonstack::platform {
// Engine report and project paths are UTF-8. Preserve native paths for all I/O.
inline std::string utf8Path(const std::filesystem::path& path) {
#ifdef _WIN32
    const auto value = path.u8string();
    return {reinterpret_cast<const char*>(value.data()), value.size()};
#else
    return path.native();
#endif
}

inline std::filesystem::path nativePath(std::string_view text) {
#ifdef _WIN32
    return std::filesystem::path(std::u8string_view(reinterpret_cast<const char8_t*>(text.data()), text.size()));
#else
    return std::filesystem::path(text);
#endif
}

// Preserve create-only semantics for scientific outputs, including wide paths.
std::FILE* createExclusive(const std::filesystem::path& path);
enum class CacheKind { Stack, ImageRows, Sensor, Staging };
// Only return a newly created private directory. The existing cache object
// owns its lifetime, including cleanup after a failed or cancelled operation.
std::filesystem::path createCacheDirectory(const std::filesystem::path& root, CacheKind kind, std::error_code& error);
} // namespace photonstack::platform
