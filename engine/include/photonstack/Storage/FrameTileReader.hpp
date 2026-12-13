#pragma once
#include "photonstack/PixelStorage.hpp"
#include "photonstack/Storage/PackedFrame.hpp"
#include <filesystem>
#include <memory>
#include <span>
#include <vector>

namespace photonstack::storage {

struct FrameSource {
    std::filesystem::path path;
    std::shared_ptr<const PixelStorage> resident;
    std::shared_ptr<const PackedFrame> packed{};
};

// Raw, run-owned interleaved float planes. Different frames may be read
// concurrently. Each frame has one reader, including its read-ahead window.
class FrameTileReader {
public:
    FrameTileReader(std::vector<FrameSource> frames, std::size_t frameSamples,
                    std::size_t stripSamples, std::size_t readAheadBudget);
    ~FrameTileReader();
    FrameTileReader(const FrameTileReader&) = delete;
    FrameTileReader& operator=(const FrameTileReader&) = delete;

    bool read(std::size_t frame, std::size_t firstSample, std::span<float> destination);
    std::size_t bufferedBytes() const;
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace photonstack::storage
