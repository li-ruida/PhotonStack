#include "Paths.hpp"
#include <memory>
#include <atomic>
#include <chrono>
#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <sddl.h>
#include <fcntl.h>
#include <io.h>
#include <sys/stat.h>
#else
#include <cerrno>
#include <sys/stat.h>
#endif

namespace photonstack::platform {
std::FILE* createExclusive(const std::filesystem::path& path) {
#ifdef _WIN32
    const int fd = _wopen(path.c_str(), _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY | _O_NOINHERIT,
                          _S_IREAD | _S_IWRITE);
    if (fd < 0) return nullptr;
    if (auto* stream = _fdopen(fd, "wb")) return stream;
    _close(fd);
    return nullptr;
#else
    return std::fopen(path.c_str(), "wbx");
#endif
}

std::filesystem::path createCacheDirectory(const std::filesystem::path& root, CacheKind kind, std::error_code& error) {
    static std::atomic<std::uint64_t> sequence = 0;
    const auto timestamp = std::chrono::high_resolution_clock::now().time_since_epoch().count();
    const auto prefix = kind == CacheKind::Staging ? ".photonstack-stage-" :
                        kind == CacheKind::Sensor ? "photonstack-sensor-" :
                        kind == CacheKind::Stack ? "photonstack-stack-cache-" : "photonstack-image-row-cache-";
    error.clear();
#ifdef _WIN32
    // Bind permissions to the process user even if a group owns new files.
    HANDLE handle = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &handle)) {
        error = {static_cast<int>(GetLastError()), std::system_category()};
        return {};
    }
    std::unique_ptr<void, decltype(&CloseHandle)> token(handle, CloseHandle);
    alignas(TOKEN_USER) unsigned char user[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
    DWORD size = 0;
    LPWSTR sid = nullptr;
    if (!GetTokenInformation(token.get(), TokenUser, user, sizeof(user), &size) ||
        !ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(user)->User.Sid, &sid)) {
        error = {static_cast<int>(GetLastError()), std::system_category()};
        return {};
    }
    std::unique_ptr<void, decltype(&LocalFree)> releaseSid(sid, LocalFree);
    // Protected at creation, inherited by files and subdirectories, no fallback.
    const auto acl = std::wstring(L"D:P(A;OICI;FA;;;") + sid + L")(A;OICI;FA;;;SY)";
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            acl.c_str(), SDDL_REVISION_1, &descriptor, nullptr)) {
        error = {static_cast<int>(GetLastError()), std::system_category()};
        return {};
    }
    std::unique_ptr<void, decltype(&LocalFree)> release(descriptor, LocalFree);
    SECURITY_ATTRIBUTES attributes{sizeof(SECURITY_ATTRIBUTES), descriptor, FALSE};
#endif
    for (unsigned attempt = 0; attempt < 64; ++attempt) {
        const auto id = sequence.fetch_add(1, std::memory_order_relaxed);
        const auto candidate = root / (prefix + std::to_string(timestamp) + "-" + std::to_string(id));
#ifdef _WIN32
        if (CreateDirectoryW(candidate.c_str(), &attributes)) return candidate;
        const auto status = GetLastError();
        if (status == ERROR_ALREADY_EXISTS || status == ERROR_FILE_EXISTS) continue;
        error = {static_cast<int>(status), std::system_category()};
#else
        if (::mkdir(candidate.c_str(), 0700) == 0) return candidate;
        if (errno == EEXIST) continue;
        error = {errno, std::generic_category()};
#endif
        return {};
    }
    error = std::make_error_code(std::errc::file_exists);
    return {};
}
} // namespace photonstack::platform
