#pragma once
#include <csignal>
#include <cstdlib>
#include <filesystem>
#include <system_error>
#ifdef _WIN32
#include "Platform/SourceFile.hpp"
#include <io.h>
#else
#include <unistd.h>
#endif

namespace photonstack::cli {
inline std::filesystem::path stagingDirectory(const std::filesystem::path& parent, const char* pattern) {
#ifdef _WIN32
    (void)pattern;
    std::error_code error;
    auto path = platform::createCacheDirectory(parent, platform::CacheKind::Staging, error);
    if (error)
        throw std::system_error(error, "Cannot create staging directory");
    return path;
#else
    auto path = (parent / pattern).string();
    if (!mkdtemp(path.data()))
        throw std::system_error(errno, std::generic_category(), "Cannot create staging directory");
    return path;
#endif
}

class JobSignals {
#ifdef _WIN32
    using Handler = void (*)(int);
    Handler oldInt, oldTerm;
#else
    struct sigaction oldInt{}, oldTerm{};
#endif
  public:
    JobSignals(volatile std::sig_atomic_t& flag, void (*stop)(int)) {
        flag = 0;
#ifdef _WIN32
        oldInt = std::signal(SIGINT, stop);
        oldTerm = std::signal(SIGTERM, stop);
#else
        struct sigaction action{};
        action.sa_handler = stop;
        sigemptyset(&action.sa_mask);
        sigaction(SIGINT, &action, &oldInt);
        sigaction(SIGTERM, &action, &oldTerm);
#endif
    }
    JobSignals(const JobSignals&) = delete;
    ~JobSignals() {
#ifdef _WIN32
        if (oldInt != SIG_ERR)
            std::signal(SIGINT, oldInt);
        if (oldTerm != SIG_ERR)
            std::signal(SIGTERM, oldTerm);
#else
        sigaction(SIGINT, &oldInt, nullptr);
        sigaction(SIGTERM, &oldTerm, nullptr);
#endif
    }
};
} // namespace photonstack::cli
