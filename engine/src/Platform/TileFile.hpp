#pragma once
#include <algorithm>
#include <cstddef>
#include <filesystem>
#include <fstream>
#if defined(__unix__) || defined(__APPLE__)
#include <cerrno>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>
#endif

namespace photonstack::platform {
// One handle per active frame. Keep the transfer inline on the strip read path.
class TileFile {
public:
    TileFile() = default;
    TileFile(const TileFile&) = delete;
    TileFile& operator=(const TileFile&) = delete;
#if defined(__unix__) || defined(__APPLE__)
    int handle = -1;
    ~TileFile() { if (handle >= 0) ::close(handle); }
    bool open(const std::filesystem::path& path, bool many) {
        handle = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
#ifdef __APPLE__
        if (handle >= 0 && many) ::fcntl(handle, F_RDAHEAD, 0);
#else
        (void)many;
#endif
        return handle >= 0;
    }
    bool transfer(std::size_t offset, char* to, std::size_t bytes) {
        std::size_t done = 0;
        while (done < bytes) {
            const auto n = ::pread(handle, to + done, std::min<std::size_t>(bytes - done, 1U << 30),
                                   static_cast<off_t>(offset + done));
            if (n > 0) done += std::size_t(n);
            else if (n != -1 || errno != EINTR) return false;
        }
        return true;
    }
#else
    std::ifstream stream;
    bool open(const std::filesystem::path& path, bool) {
        stream.open(path, std::ios::binary);
        return bool(stream);
    }
    bool transfer(std::size_t offset, char* to, std::size_t bytes) {
        return bool(stream.seekg(std::streamoff(offset)).read(to, std::streamsize(bytes)));
    }
#endif
};

inline std::size_t tileOpenLimit() {
#if defined(__unix__) || defined(__APPLE__)
    struct rlimit limit{};
    if (getrlimit(RLIMIT_NOFILE, &limit) == 0)
        return limit.rlim_cur > 64 ? limit.rlim_cur - 64 : limit.rlim_cur / 2;
#endif
    return 128;
}
} // namespace photonstack::platform
