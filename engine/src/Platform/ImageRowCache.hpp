#pragma once
#include "RasterBackend.hpp"

namespace photonstack::raster {
struct TemporaryImageRowCache {
    std::filesystem::path directory;

    TemporaryImageRowCache() = default;
    TemporaryImageRowCache(const TemporaryImageRowCache&) = delete;
    TemporaryImageRowCache& operator=(const TemporaryImageRowCache&) = delete;

    ~TemporaryImageRowCache() {
        if (directory.empty()) {
            return;
        }
        std::error_code error;
        std::filesystem::remove_all(directory, error);
    }

    [[nodiscard]] std::filesystem::path pixelPath() const { return directory / "pixels.rgba"; }
};

inline ImageWriteResult createTemporaryImageRowCache(TemporaryImageRowCache& cache, std::uintmax_t requiredBytes) {
    std::error_code error;
    const auto root = std::filesystem::temp_directory_path(error);
    if (error) {
        return writeError("TemporaryStorageUnavailable", "Unable to find the temporary directory: " + error.message());
    }

    const auto space = std::filesystem::space(root, error);
    if (error) {
        return writeError("TemporaryStorageUnavailable", "Unable to inspect temporary storage: " + error.message());
    }
    constexpr std::uintmax_t minimumReserve = 64ULL * 1024ULL * 1024ULL;
    if (space.available < requiredBytes || space.available - requiredBytes < minimumReserve) {
        return writeError("TemporaryStorageInsufficient",
                          "Image row cache requires " + std::to_string(requiredBytes) +
                              " temporary bytes, but only " + std::to_string(space.available) + " are available");
    }

    cache.directory = platform::createCacheDirectory(root, platform::CacheKind::ImageRows, error);
    if (error) return writeError("TemporaryStorageUnavailable", "Unable to create the image row cache: " + error.message());
    ImageWriteResult result;
    result.ok = true;
    return result;
}

} // namespace photonstack::raster
