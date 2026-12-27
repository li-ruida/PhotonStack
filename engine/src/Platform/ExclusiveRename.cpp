#include "photonstack/Platform/ExclusiveRename.hpp"
#include <cerrno>
#include <system_error>
#ifdef __APPLE__
#include <stdio.h>
#elif defined(__linux__)
#include <fcntl.h>
#include <linux/fs.h>
#include <sys/syscall.h>
#include <unistd.h>
#elif defined(_WIN32)
#define NOMINMAX
#include <windows.h>
#endif

namespace photonstack::platform {
void renameExclusive(const std::filesystem::path& source, const std::filesystem::path& destination,
                     const char* failure) {
#ifdef __APPLE__
    if (renamex_np(source.c_str(), destination.c_str(), RENAME_EXCL) != 0)
        throw std::system_error(errno, std::generic_category(), failure);
#elif defined(__linux__)
    if (syscall(SYS_renameat2, AT_FDCWD, source.c_str(), AT_FDCWD, destination.c_str(), RENAME_NOREPLACE) != 0)
        throw std::system_error(errno, std::generic_category(), failure);
#elif defined(_WIN32)
    if (!MoveFileExW(source.c_str(), destination.c_str(), 0))
        throw std::system_error(static_cast<int>(GetLastError()), std::system_category(), failure);
#else
    throw std::system_error(std::make_error_code(std::errc::operation_not_supported), failure);
#endif
}
} // namespace photonstack::platform
