#pragma once
#include "photonstack/PixelStorage.hpp"
#include "photonstack/Storage/PackedFrame.hpp"
#include "photonstack/Storage/AccessPlan.hpp"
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
// Packed region prefixes have a single consumer. Read them in ascending,
// contiguous strips from offset zero. Completed regions release their leases.
class FrameTileReader {
public:
    FrameTileReader(std::vector<FrameSource> frames, std::size_t frameSamples,
                    std::size_t stripSamples, std::size_t readAheadBudget,
                    AccessPlan access = AccessPlan::forMedium(Medium::Local));
    ~FrameTileReader();
    FrameTileReader(const FrameTileReader&) = delete;
    FrameTileReader& operator=(const FrameTileReader&) = delete;

    // A worker owns one scratch pair across all its strips and frames.
    // No memory is retained per frame or by the global worker pool.
    struct Scratch {
        std::unique_ptr<char[]> encoded;
        std::unique_ptr<float[]> decoded;
    };
    bool read(std::size_t frame, std::size_t firstSample, std::span<float> destination, Scratch& scratch);
    bool read(std::size_t frame, std::size_t firstSample, std::span<float> destination) {
        Scratch scratch;
        return read(frame, firstSample, destination, scratch);
    }
    // Initial admission and actual allocation. Query actual allocation
    // between strips or after all reader workers have joined.
    std::size_t initialWindowBytes() const;
    std::size_t bufferedBytes() const;
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace photonstack::storage
