#pragma once
#include <filesystem>
#include <stdexcept>
#include <vector>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#elif defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

namespace photonstack::platform {
// Hosts without a build-time engine fingerprint bind disposable analysis
// caches to the running binary. Never substitute a working-directory path.
inline std::filesystem::path executablePath() {
#ifdef __APPLE__
    std::uint32_t count = 0;
    _NSGetExecutablePath(nullptr, &count);
    if (count == 0 || count >= (1U << 20)) throw std::runtime_error("Invalid analysis cache");
    std::vector<char> path(count);
    if (_NSGetExecutablePath(path.data(), &count) != 0) throw std::runtime_error("Invalid analysis cache");
    return std::filesystem::canonical(path.data());
#elif defined(_WIN32)
    std::vector<wchar_t> path(32768);
    const auto length = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (!length || length >= path.size()) throw std::runtime_error("Invalid analysis cache");
    return std::filesystem::canonical(path.data());
#else
    return std::filesystem::canonical("/proc/self/exe");
#endif
}
} // namespace photonstack::platform
