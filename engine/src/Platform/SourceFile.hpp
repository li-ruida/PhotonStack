#pragma once
#include "Paths.hpp"
#include "photonstack/FileDigest.hpp"
#include <algorithm>
#include <stdexcept>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace photonstack::platform {
// The digest reader verifies both the open handle and the current pathname.
// The named lookup must use the same symlink policy as the initial open.
class SourceFile {
#ifdef _WIN32
    HANDLE handle = INVALID_HANDLE_VALUE;
#else
    int handle = -1;
    static std::optional<FileVersion> versionOf(const struct stat& s) {
        if (!S_ISREG(s.st_mode) || s.st_size < 0) return {};
#ifdef __APPLE__
        const auto m = s.st_mtimespec, c = s.st_ctimespec;
#else
        const auto m = s.st_mtim, c = s.st_ctim;
#endif
        return FileVersion{std::uint64_t(s.st_dev), std::uint64_t(s.st_ino), std::uint64_t(s.st_size),
                           m.tv_sec, m.tv_nsec, c.tv_sec, c.tv_nsec};
    }
#endif
public:
    SourceFile(const SourceFile&) = delete;
    SourceFile& operator=(const SourceFile&) = delete;
    SourceFile(const std::filesystem::path& path, bool follow, bool metadataOnly = false) {
#ifdef _WIN32
        handle = CreateFileW(path.c_str(), metadataOnly ? FILE_READ_ATTRIBUTES : GENERIC_READ,
                             FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                             follow ? FILE_ATTRIBUTE_NORMAL : FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
#else
        (void)metadataOnly;
        handle = ::open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | (follow ? 0 : O_NOFOLLOW));
#endif
    }
    ~SourceFile() {
#ifdef _WIN32
        if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle);
#else
        if (handle >= 0) ::close(handle);
#endif
    }
    std::optional<FileVersion> version() const {
#ifdef _WIN32
        BY_HANDLE_FILE_INFORMATION info{};
        FILE_BASIC_INFO basic{};
        if (handle == INVALID_HANDLE_VALUE || GetFileType(handle) != FILE_TYPE_DISK ||
            !GetFileInformationByHandle(handle, &info) ||
            (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
            !GetFileInformationByHandleEx(handle, FileBasicInfo, &basic, sizeof(basic))) return {};
        const auto combine = [](DWORD high, DWORD low) { return (std::uint64_t(high) << 32) | low; };
        const auto m = basic.LastWriteTime.QuadPart, c = basic.ChangeTime.QuadPart;
        constexpr std::int64_t epoch = 11644473600LL;
        return FileVersion{info.dwVolumeSerialNumber, combine(info.nFileIndexHigh, info.nFileIndexLow),
                           combine(info.nFileSizeHigh, info.nFileSizeLow),
                           m / 10000000 - epoch, (m % 10000000) * 100,
                           c / 10000000 - epoch, (c % 10000000) * 100};
#else
        struct stat s{};
        if (handle < 0 || ::fstat(handle, &s)) return {};
        return versionOf(s);
#endif
    }
    static std::optional<FileVersion> named(const std::filesystem::path& path, bool follow) {
#ifdef _WIN32
        return SourceFile(path, follow, true).version();
#else
        struct stat s{};
        if (follow ? ::stat(path.c_str(), &s) : ::lstat(path.c_str(), &s)) return {};
        return versionOf(s);
#endif
    }
    bool readExact(std::uint64_t offset, std::span<unsigned char> bytes) const {
        while (!bytes.empty()) {
            const auto count = std::min<std::size_t>(bytes.size(), 4U << 20);
#ifdef _WIN32
            OVERLAPPED position{};
            position.Offset = static_cast<DWORD>(offset);
            position.OffsetHigh = static_cast<DWORD>(offset >> 32);
            DWORD n = 0;
            if (!ReadFile(handle, bytes.data(), static_cast<DWORD>(count), &n, &position) || !n) return false;
#else
            const auto n = ::pread(handle, bytes.data(), count, offset);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
#endif
            offset += static_cast<std::size_t>(n);
            bytes = bytes.subspan(static_cast<std::size_t>(n));
        }
        return true;
    }
};
} // namespace photonstack::platform
