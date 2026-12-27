#pragma once
#include <filesystem>
#include <cstdio>
#include <cstdlib>
#include <system_error>
#include <vector>
#include "JobPlatform.hpp"
#include "photonstack/Platform/ExclusiveRename.hpp"

namespace photonstack::cli {
class NewProductDirectory {
    std::filesystem::path destination_;
public:
    std::filesystem::path stage;
    explicit NewProductDirectory(const std::filesystem::path& destination): destination_(std::filesystem::absolute(destination).lexically_normal()) {
        if (std::filesystem::exists(destination_) || std::filesystem::is_symlink(destination_) ||
            !std::filesystem::is_directory(destination_.parent_path())) throw std::invalid_argument("Choose a new directory with an existing parent");
        stage = stagingDirectory(destination_.parent_path(), ".photonstack-product-XXXXXX");
    }
    NewProductDirectory(const NewProductDirectory&) = delete;
    ~NewProductDirectory() { std::error_code error; std::filesystem::remove_all(stage, error); }
    void publish() {
        photonstack::platform::renameExclusive(stage, destination_, "Cannot publish product directory");
    }
};
}
