#pragma once
#include "photonstack/PixelStorage.hpp"
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <span>
#include <vector>

namespace photonstack::storage {

// Run-local metadata, never read from a project file. Each block is independently
// decodable. Exact IEEE bit patterns, including alpha, signed zero and NaN, survive.
struct PackedFrame {
    static constexpr std::size_t samplesPerBlock = 65536 * 4;
    std::vector<std::size_t> offsets;
    static std::size_t encode(std::span<const float> input, std::span<char> output);
    static bool decode(std::span<const char> input, std::span<float> output);
};

class SpillWriter {
public:
    // Callers encode in parallel. Only the sequential writes share a lock.
    bool write(const std::filesystem::path& path, PixelStorage&& pixels,
               std::shared_ptr<const PackedFrame>& index);
    bool writeRaw(const std::filesystem::path& path, std::span<const float> pixels);
private:
    bool writeBytes(const std::filesystem::path& path, const char* bytes, std::size_t length);
    std::mutex mutex_;
};

} // namespace photonstack::storage
