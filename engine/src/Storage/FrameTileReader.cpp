#include "photonstack/Storage/FrameTileReader.hpp"
#include <algorithm>
#include "photonstack/StageProfile.hpp"
#include <atomic>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <utility>
#include "../Platform/TileFile.hpp"

namespace photonstack::storage {
namespace {
// Avoid the full stage profiler's mutex and CPU sampling in the inner
// block loop. Only benchmark runs pay for a clock read or atomic increment.
struct File : platform::TileFile {
    using Clock = std::chrono::steady_clock;
    static std::uint64_t nanos(Clock::time_point start) {
        return std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - start).count();
    }
    bool read(std::size_t offset, char* to, std::size_t bytes) {
        auto* profile = detail::currentStage.profile;
        if (!profile) return transfer(offset, to, bytes);
        const auto start = Clock::now();
        const auto ok = transfer(offset, to, bytes);
        profile->io.readNanos += nanos(start);
        ++profile->io.readCalls;
        if (ok) profile->io.readBytes += bytes;
        return ok;
    }
};
} // namespace

struct FrameTileReader::Impl {
    struct Window {
        std::unique_ptr<File> file;
        std::size_t region = 0;
        std::size_t first = 0, bytes = 0;
        char* data = nullptr;
        char* encoded = nullptr;
        std::unique_ptr<char[]> owned;
        std::size_t capacity = 0;
        std::size_t encodedFirst = 0, encodedBytes = 0;

        // Called only between complete reads, never while a block is in
        // use. Leave no two generations of a window alive during growth.
        void grow(std::size_t grant, std::size_t maximum) {
            if (grant <= capacity || (grant < maximum && grant < capacity * 2)) return;
            owned.reset();
            encodedBytes = capacity = 0;
            owned.reset(new (std::nothrow) char[grant]);
            encoded = owned.get();
            if (encoded) capacity = grant;
        }

        template <class Read>
        const char* encodedBlock(const std::vector<std::size_t>& offsets, std::size_t index,
                                 Read& read) {
            const auto begin = offsets[index];
            if (begin >= encodedFirst && offsets[index + 1] - encodedFirst <= encodedBytes) {
                if (auto* p = detail::currentStage.profile) ++p->io.windowHits;
            } else {
                // Fetch whole adjacent blocks only, so a sequential pass
                // never has to repeat a partial transfer at the boundary.
                auto end = index + 1;
                while (end + 1 < offsets.size() && offsets[end + 1] > offsets[end] &&
                       offsets[end + 1] <= offsets.back() && offsets[end + 1] - begin <= capacity)
                    ++end;
                encodedBytes = 0;
                if (!read(begin, encoded, offsets[end] - begin)) return nullptr;
                encodedFirst = begin;
                encodedBytes = offsets[end] - begin;
            }
            return encoded + (begin - encodedFirst);
        }
    };
    std::vector<FrameSource> sources;
    std::size_t samples, windowBytes = 0, allocated = 0;
    std::unique_ptr<float[]> buffer;
    std::size_t readAhead = 0;
    std::size_t initial = 0, sharedFiles = 0;
    std::atomic<std::uint64_t> returned{0};
    std::unique_ptr<char[]> ahead;
    std::vector<Window> windows;

    Impl(std::vector<FrameSource> frames, std::size_t length, std::size_t strip, std::size_t budget,
         AccessPlan access)
        : sources(std::move(frames)), samples(length), windows(sources.size()) {
        if (!samples || !strip || strip > samples || samples > std::numeric_limits<std::size_t>::max() / sizeof(float)
            || samples > std::numeric_limits<std::int64_t>::max() / sizeof(float))
            throw std::invalid_argument("Invalid frame geometry");
        const auto needsWindow = [strip](const FrameSource& f) {
            if (f.resident) return false;
            return !f.packed || !f.packed->blockSamples || strip % f.packed->blockSamples;
        };
        const auto windowCount = std::count_if(sources.begin(), sources.end(), needsWindow);
        const auto bytes = strip * sizeof(float);
        // Read adjacent strips together on long sequences, and avoid one
        // system call per pixel on very small tiles. Never grow past budget.
        std::size_t blockSize = 0, diskPacked = 0, regionalFiles = 0;
        bool consumable = false;
        for (const auto& source : sources) {
            if (source.resident || !source.packed) continue;
            const auto block = source.packed->blockSamples;
            if (block && block <= PackedFrame::samplesPerBlock)
                blockSize = std::max(blockSize, block * sizeof(float));
            consumable |= source.packed->regions && source.packed->residentBytes();
            if (source.packed->spillBytes()) {
                ++diskPacked;
                if (source.packed->regions) ++regionalFiles;
            }
        }
        if (windowCount && (blockSize || access.readAhead || bytes < 16384 || sources.size() >= 64)) {
            const std::size_t limit = bytes < 16384 ? 256U << 10 : 2U << 20;
            const auto capacity = std::min({limit, budget / windowCount, samples * sizeof(float)});
            if (blockSize && budget / windowCount >= blockSize) windowBytes = blockSize;
            // A packed frame cannot use a partial block as a window.
            else if (!blockSize && capacity / bytes >= 2) windowBytes = capacity / bytes * bytes;
            if (windowBytes) {
                allocated = windowBytes * windowCount;
                try { buffer = std::make_unique_for_overwrite<float[]>(allocated / sizeof(float)); }
                catch (const std::bad_alloc&) { allocated = windowBytes = 0; }
            }
        }
        // Short row-aligned blocks otherwise require one seek per input
        // per strip. Fetch adjacent compressed blocks as a single region.
        // Keep the existing larger HDD/network policy and shared budget.
        const bool share = regionalFiles && consumable && !access.readAhead;
        if (regionalFiles && !access.readAhead) access.readAhead = share ? 4U << 20 : 2U << 20;
        readAhead = access.encodedWindow(diskPacked, budget - allocated, blockSize);
        if (share && readAhead > AccessPlan::initialRegionWindow(blockSize)) {
            // All files get an equal share of the bytes actually returned
            // by consumed regions. No race for the first few hot windows.
            sharedFiles = diskPacked;
            initial = AccessPlan::initialRegionWindow(blockSize);
        } else if (readAhead) {
            try {
                ahead = std::make_unique_for_overwrite<char[]>(readAhead * diskPacked);
                allocated += readAhead * diskPacked;
            } catch (const std::bad_alloc&) { readAhead = 0; }
        }
        auto remaining = platform::tileOpenLimit();
        std::size_t slot = 0, encodedSlot = 0;
        for (std::size_t i = 0; i < sources.size(); ++i) {
            if (sources[i].resident) continue;
            auto& window = windows[i];
            if (windowBytes && needsWindow(sources[i]))
                window.data = reinterpret_cast<char*>(buffer.get()) + slot++ * windowBytes;
            if (sources[i].packed && !sources[i].packed->spillBytes()) continue;
            if (ahead && sources[i].packed) {
                window.encoded = ahead.get() + encodedSlot++ * readAhead;
                window.capacity = readAhead;
            }
            if (remaining) {
                auto file = std::make_unique<File>();
                if (file->open(sources[i].path, sources.size() >= 64)) {
                    window.file = std::move(file);
                    --remaining;
                }
            }
        }
    }
};

FrameTileReader::FrameTileReader(std::vector<FrameSource> frames, std::size_t samples,
                                 std::size_t stripSamples, std::size_t budget, AccessPlan access)
    : impl_(std::make_unique<Impl>(std::move(frames), samples, stripSamples, budget, access)) {}
FrameTileReader::~FrameTileReader() = default;
std::size_t FrameTileReader::initialWindowBytes() const {
    return impl_->allocated + impl_->initial * impl_->sharedFiles;
}
std::size_t FrameTileReader::bufferedBytes() const {
    auto bytes = impl_->allocated;
    if (impl_->sharedFiles)
        for (const auto& window : impl_->windows) bytes += window.capacity;
    return bytes;
}

bool FrameTileReader::read(std::size_t frame, std::size_t first, std::span<float> destination, Scratch& scratch) {
    auto& state = *impl_;
    if (frame >= state.sources.size() || first > state.samples || destination.size() > state.samples - first)
        return false;
    if (destination.empty()) return true;
    const auto& source = state.sources[frame];
    if (source.resident) {
        if (source.resident->size() != state.samples) return false;
        std::memcpy(destination.data(), source.resident->data() + first, destination.size_bytes());
        return true;
    }
    auto& window = state.windows[frame];
    const auto offset = first * sizeof(float), bytes = destination.size_bytes();
    const auto inWindow = offset - window.first;
    if (offset >= window.first && inWindow < window.bytes && bytes <= window.bytes - inWindow) {
        if (auto* p = detail::currentStage.profile) ++p->io.windowHits;
        std::memcpy(destination.data(), window.data + inWindow, bytes);
        return true;
    }
    const bool inMemory = source.packed && !source.packed->resident.empty();
    auto* regions = source.packed ? source.packed->regions.get() : nullptr;
    const auto prefix = regions ? regions->bytes() : 0;
    File temporary;
    auto* file = window.file.get();
    const auto read = [&](std::size_t start, char* data, std::size_t count) {
        if (start < prefix) return false;
        if (!file) {
            if (!temporary.open(source.path, state.sources.size() >= 64)) return false;
            file = &temporary;
            if (auto* p = detail::currentStage.profile) ++p->io.reopenedFiles;
        }
        return file->read(start - prefix, data, count);
    };
    if (source.packed) {
        const auto& offsets = source.packed->offsets;
        const auto block = source.packed->blockSamples;
        if (!block || block > PackedFrame::samplesPerBlock ||
            offsets.size() != 2 + (state.samples - 1) / block || offsets.front() != 0 ||
            offsets.back() > state.samples * sizeof(float) || prefix > offsets.back() ||
            (regions && inMemory)) return false;
        // The retained window is optional. Under pressure the reader can
        // still serve a strip with one transient block per active worker.
        const bool buffered = window.data && state.windowBytes >= block * sizeof(float);
        float* decoded = nullptr;
        if (buffered) decoded = reinterpret_cast<float*>(window.data);
        auto& encoded = scratch.encoded;
        while (!destination.empty()) {
            const auto index = first / block;
            const auto start = index * block;
            const auto samples = std::min(block, state.samples - start);
            if (window.first != start * sizeof(float) || !window.bytes) {
                window.bytes = 0;
                if (offsets[index + 1] <= offsets[index] || offsets[index + 1] > offsets.back())
                    return false;
                const auto length = offsets[index + 1] - offsets[index];
                if (length > samples * sizeof(float)) return false;
                const char* input;
                if (offsets[index] < prefix) {
                    if (window.region >= regions->prefix.size()) return false;
                    const auto& part = regions->prefix[window.region];
                    if (offsets[index] < part.begin || offsets[index + 1] > part.end ||
                        part.end - part.begin != part.data.size()) return false;
                    input = part.data.data() + (offsets[index] - part.begin);
                } else if (inMemory) {
                    if (offsets.back() != source.packed->resident.size()) return false;
                    input = source.packed->resident.data() + offsets[index];
                } else {
                    if (state.sharedFiles && window.capacity < state.readAhead &&
                        (offsets[index] < window.encodedFirst ||
                         offsets[index + 1] - window.encodedFirst > window.encodedBytes)) {
                        const auto credit = state.returned.load(std::memory_order_relaxed) / state.sharedFiles;
                        window.grow(state.initial + std::min<std::uint64_t>(credit, state.readAhead - state.initial),
                                    state.readAhead);
                    }
                    if (window.encoded) {
                        input = window.encodedBlock(offsets, index, read);
                        if (!input) return false;
                    } else {
                        if (!encoded) encoded = std::make_unique_for_overwrite<char[]>(PackedFrame::samplesPerBlock * sizeof(float));
                        if (!read(offsets[index], encoded.get(), length)) return false;
                        input = encoded.get();
                    }
                }
                auto* profile = detail::currentStage.profile;
                const auto startDecode = profile ? File::Clock::now() : File::Clock::time_point{};
                // A whole block is already the reducer's private strip.
                // Keep only a boundary block for the next read.
                const bool direct = first == start && destination.size() >= samples;
                if (!direct && !decoded) {
                    if (!scratch.decoded)
                        scratch.decoded = std::make_unique_for_overwrite<float[]>(PackedFrame::samplesPerBlock);
                    decoded = scratch.decoded.get();
                }
                if (!PackedFrame::decode({input, length}, {direct ? destination.data() : decoded, samples})) return false;
                if (profile) {
                    profile->io.unpackNanos += File::nanos(startDecode);
                    if (direct) ++profile->io.directBlocks;
                }
                if (offsets[index] < prefix && (buffered || destination.size() >= samples - first % block)) {
                    // Once the last block is in a tile or retained window,
                    // no later strip needs this allocation. With zero window
                    // budget the next strip may still need a boundary block.
                    auto& part = regions->prefix[window.region];
                    if (offsets[index + 1] == part.end) {
                        const auto released = part.lease.bytes();
                        if (profile) profile->io.releasedRegionBytes += released;
                        platform::RegionStorage{}.swap(part.data);
                        part.lease.reset();
                        if (state.sharedFiles) state.returned.fetch_add(released, std::memory_order_relaxed);
                        ++window.region;
                    }
                }
                if (direct) {
                    destination = destination.subspan(samples);
                    first += samples;
                    continue;
                }
                if (buffered) {
                    window.first = start * sizeof(float);
                    window.bytes = samples * sizeof(float);
                }
            }
            const auto count = std::min(samples - first % block, destination.size());
            std::copy_n(decoded + first % block, count, destination.data());
            destination = destination.subspan(count);
            first += count;
        }
        return true;
    }
    if (bytes >= state.windowBytes)
        return read(offset, reinterpret_cast<char*>(destination.data()), bytes);
    window.bytes = 0;
    const auto length = std::min(state.windowBytes, state.samples * sizeof(float) - offset);
    if (!read(offset, window.data, length)) return false;
    window.first = offset;
    window.bytes = length;
    std::memcpy(destination.data(), window.data, bytes);
    return true;
}

} // namespace photonstack::storage
