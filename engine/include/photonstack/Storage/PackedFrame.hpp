#pragma once
#include "photonstack/ImageBuffer.hpp"
#include "photonstack/Platform/CacheStorage.hpp"
#include "photonstack/Memory/ResourceBudget.hpp"
#include <algorithm>
#include <bit>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <mutex>
#include <span>
#include <vector>

namespace photonstack::storage {

// Private to a single forward reduction. Each allocation covers complete
// consecutive blocks. A file, if present, starts at the first uncached block.
struct PackedRegions {
    struct Region {
        std::size_t begin, end;
        memory::ResourceBudget::Lease lease;
        platform::RegionStorage data;
    };
    std::vector<Region> prefix;
    std::size_t bytes() const { return prefix.empty() ? 0 : prefix.back().end; }
};

// Run-local metadata, never read from a project file. Each block is independently
// decodable. Exact IEEE bit patterns, including alpha, signed zero and NaN, survive.
struct PackedFrame {
    static constexpr std::size_t samplesPerBlock = 65536 * 4;
    // With no room for one decoded block per frame, each strip must
    // re-read its boundary blocks. Keep those small on long sequences.
    static constexpr std::size_t blockSamplesFor(std::size_t tileBytes, std::size_t frames, std::uint64_t budget) {
        if (!frames || budget / frames >= 2 * samplesPerBlock * sizeof(float)) return samplesPerBlock;
        const auto quarterStrip = tileBytes / frames / sizeof(float) / 4;
        return std::clamp<std::size_t>(quarterStrip / 1024 * 1024, 4096, samplesPerBlock);
    }
    // Use whole rows in power-of-two groups where possible. Selection
    // can still change the final strip height, so reads also support slices.
    static constexpr std::size_t registeredBlockSamples(std::uint32_t width, std::size_t tileBytes,
                                                         std::size_t frames, std::uint64_t budget) {
        const auto limit = blockSamplesFor(tileBytes, frames, budget);
        if (!width || !frames || width > limit / 4) return limit;
        const auto row = std::size_t(width) * 4;
        const auto strip = tileBytes / frames / sizeof(float) / row;
        if (!strip || row < 1024) return limit;
        // Device reduction may prefetch a second half-sized strip.
        return row * std::min(std::bit_floor(limit / row), std::bit_ceil(std::max<std::size_t>(1, strip / 2)));
    }
    std::size_t blockSamples = samplesPerBlock;
    std::vector<std::size_t> offsets;
    // Empty for a spill file. Both backing stores use the exact same index.
    platform::CacheStorage resident;
    // Used only for registered rows. Native RAW and review caches keep
    // their immutable, independently restorable representation.
    std::shared_ptr<PackedRegions> regions;
    std::size_t residentBytes() const { return regions ? regions->bytes() : resident.size(); }
    std::size_t spillBytes() const {
        return offsets.empty() ? 0 : offsets.back() - std::min(offsets.back(), residentBytes());
    }
    static std::size_t encode(std::span<const float> input, std::span<char> output, bool raw = false);
    bool restore(std::span<float> output) const { return restore(output, resident); }
    bool restore(std::span<float> output, std::span<const char> encoded) const;
    // Native linear RGBA only. Decode each block once in order, carrying
    // any fractional row and the requested interpolation support in RAM.
    // The consumer borrows the window until it returns. Failure leaves the
    // immutable cache available for the ordinary full-frame path.
    bool restoreRows(std::span<const char> encoded, unsigned width, unsigned height, unsigned overlap,
                     const std::function<bool(const ImageBuffer&)>& consume) const;
    static bool decode(std::span<const char> input, std::span<float> output);
private:
    bool restoreBlocks(std::span<float> output, std::span<const char> encoded, std::size_t firstBlock) const;
};

class SpillWriter {
public:
    using Reserve = std::function<bool(std::size_t)>;
    using RegionLease = std::function<memory::ResourceBudget::Lease(std::size_t)>;
    explicit SpillWriter(std::size_t samples = PackedFrame::samplesPerBlock, bool raw = false)
        : block_(std::clamp<std::size_t>(samples, 1, PackedFrame::samplesPerBlock)), raw_(raw) {}
    // Callers encode in parallel. Only the sequential writes share a lock.
    bool write(const std::filesystem::path& path, PixelStorage&& pixels,
               std::shared_ptr<const PackedFrame>& index, const Reserve& reserve = {});
    // No frame is published until the producer has completed and all
    // bytes have been committed. A declined producer can use full-frame I/O.
    using BandSink = std::function<bool(std::span<const float>)>;
    using BandProducer = std::function<bool(const BandSink&)>;
    enum class BandResult { Stored, Declined, WriteFailed };
    BandResult writeBands(const std::filesystem::path& path, std::size_t samples, std::size_t limit,
                          std::shared_ptr<const PackedFrame>& index, const BandProducer& produce,
                          const Reserve& reserve = {}, const RegionLease& lease = {});
    bool writeRaw(const std::filesystem::path& path, std::span<const float> pixels);
    // Optional native decode cache. Consumes the input even on failure and
    // never opens a file. The caller can always decode the original again.
    std::shared_ptr<const PackedFrame> packForReuse(PixelStorage&& pixels, std::size_t limit);
private:
    bool storePlane(const std::filesystem::path* path, PixelStorage& pixels,
                    std::shared_ptr<const PackedFrame>& index, const Reserve& reserve);
    bool writeBytes(const std::filesystem::path& path, const char* bytes, std::size_t length,
                    std::span<char> buffer = {});
    std::size_t block_;
    bool raw_;
    std::mutex mutex_;
};

} // namespace photonstack::storage
