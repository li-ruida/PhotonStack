#pragma once

#include <cerrno>
#include <cstdlib>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <system_error>
#include "JobPlatform.hpp"
#include "photonstack/Platform/ExclusiveRename.hpp"

namespace photonstack::cli {

inline void requireNewOutputPath(const std::filesystem::path& path) {
    const auto parent = path.has_parent_path() ? path.parent_path() : std::filesystem::path(".");
    if (path.empty() || std::filesystem::symlink_status(path).type() != std::filesystem::file_type::not_found ||
        !std::filesystem::is_directory(parent)) {
        throw std::invalid_argument("Choose a new output path with an existing parent directory: " + path.string());
    }
}

// The encoder can reopen its own file and select a codec by extension. Only
// the completed file is published, with exclusive destination semantics.
class NewOutputFile {
  public:
    explicit NewOutputFile(const std::filesystem::path& destination) {
        requireNewOutputPath(destination);
        // Anchor temporary files and publication to the same physical parent.
        // A redirected user alias must never redirect cleanup to another tree.
        parent_ = destination.has_parent_path() ? destination.parent_path() : std::filesystem::path(".");
        destination_ = std::filesystem::canonical(parent_) / destination.filename();
        const auto name = "result" + destination_.extension().string();
        directory_ = stagingDirectory(destination_.parent_path(), ".photonstack-output-XXXXXX");
        file_ = directory_ / name;
    }
    NewOutputFile(const NewOutputFile&) = delete;
    NewOutputFile& operator=(const NewOutputFile&) = delete;
    ~NewOutputFile() {
        std::error_code ignored;
        if (std::filesystem::is_directory(std::filesystem::symlink_status(directory_, ignored)))
            std::filesystem::remove(file(), ignored);
        std::filesystem::remove(directory_, ignored);
    }
    const std::filesystem::path& file() const { return file_; }
    void publish() const {
        if (!std::filesystem::equivalent(parent_, destination_.parent_path()))
            throw std::runtime_error("Output directory changed while writing");
#if defined(__APPLE__) || defined(_WIN32)
        photonstack::platform::renameExclusive(file(), destination_, "Cannot publish new output file");
#else
        std::filesystem::create_hard_link(file(), destination_);
#endif
    }

  private:
    std::filesystem::path parent_;
    std::filesystem::path destination_;
    std::filesystem::path directory_, file_;
};
} // namespace photonstack::cli
