#pragma once
#include "photonstack/DeepSkyWorkflow.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "photonstack/Storage/PackedFrame.hpp"
#include <algorithm>
#include <cstring>
#include <span>

namespace photonstack::detail {
// One same-build, local handoff. All entries use the original input index,
// never a path. The persisted checkpoint must have validated independently.
struct RawReviewCache {
    // The last reader releases the host's mapping. Never copy a second
    // cache generation into the worker's heap while importing an analysis.
    struct View {
        std::shared_ptr<RawReviewMemory> mapping;
        storage::PackedFrame index;
        std::span<const char> encoded;
    };
    static constexpr std::size_t digestSize = 64;
    static constexpr std::size_t prefix = digestSize + sizeof(std::size_t);
    // The temporary handoff can approach a GiB. Verify every byte in
    // parallel using fixed chunks and a digest of their ordered SHA-256s.
    // Persistent checkpoints and source fingerprints are independent.
    static std::string payloadDigest(std::span<const unsigned char> bytes) {
        constexpr std::size_t chunk = 16U << 20;
        if (bytes.size() <= chunk) return bytesSHA256(bytes);
        const auto count = 1 + (bytes.size() - 1) / chunk;
        std::vector<unsigned char> hashes(count * digestSize);
        parallelRanges(count, 1, [&](std::size_t first, std::size_t end) {
            for (auto i = first; i < end; ++i) {
                const auto offset = i * chunk;
                const auto hash = bytesSHA256(bytes.subspan(offset, std::min(chunk, bytes.size() - offset)));
                std::memcpy(hashes.data() + i * digestSize, hash.data(), digestSize);
            }
        });
        return bytesSHA256(hashes);
    }

    template<class Slots, class Release>
    static std::size_t publish(RawReviewMemory& memory, std::size_t budget, const std::string& fingerprint,
                               const std::vector<DeepSkyFrameReport>& frames, Slots& slots, Release release) {
        constexpr auto start = prefix + digestSize;
        if (fingerprint.size() != digestSize || budget <= start || frames.size() != slots.size()) return 0;
        // Include the block indices in the budget and map only complete,
        // selected frames. Do not overlap two entire cache generations.
        std::size_t size = start;
        for (std::size_t i = 0; i < frames.size(); ++i) {
            auto& packed = slots[i].raw;
            if (!packed) continue;
            const auto bytes = (3 + packed->offsets.size()) * sizeof(std::size_t) + packed->resident.size();
            if (!frames[i].assessment.selected || bytes > budget - size) {
                packed.reset();
                release(i);
            } else size += bytes;
        }
        if (size == start) return 0;
        const auto data = memory.map(size, true);
        if (data.size() != size) return 0;
        std::memcpy(data.data() + prefix, fingerprint.data(), digestSize);
        std::size_t end = start;
        for (std::size_t i = 0; i < frames.size(); ++i) {
            auto& packed = slots[i].raw;
            if (!packed) continue;
            const std::size_t header[] = {i, packed->blockSamples, packed->offsets.size()};
            const auto indexBytes = packed->offsets.size() * sizeof(std::size_t);
            const auto append = [&](const void* p, std::size_t length) {
                std::memcpy(data.data() + end, p, length);
                end += length;
            };
            append(header, sizeof header);
            append(packed->offsets.data(), indexBytes);
            append(packed->resident.data(), packed->resident.size());
            packed.reset();
            release(i);
        }
        if (end != size) return 0;
        std::memcpy(data.data() + digestSize, &end, sizeof end);
        const auto digest = payloadDigest(data.subspan(digestSize, end - digestSize));
        std::memcpy(data.data(), digest.data(), digestSize);
        return end;
    }

    template<class Accept>
    static std::size_t load(const std::shared_ptr<RawReviewMemory>& memory, std::size_t budget, const std::string& fingerprint,
                            const std::vector<DeepSkyFrameReport>& frames, Accept accept) {
        if (!budget || fingerprint.size() != digestSize) return 0;
        std::span<const unsigned char> data = memory->map(budget, false);
        if (data.size() < prefix + digestSize || data.size() > budget) return 0;
        std::size_t end;
        std::memcpy(&end, data.data() + digestSize, sizeof end);
        if (end > data.size() || end <= prefix + digestSize ||
            std::memcmp(data.data() + prefix, fingerprint.data(), digestSize)) return 0;
        const auto digest = payloadDigest(data.subspan(digestSize, end - digestSize));
        if (std::memcmp(data.data(), digest.data(), digestSize)) return 0;
        auto rest = data.first(end).subspan(prefix + digestSize);
        std::size_t next = 0;
        while (!rest.empty()) {
            std::size_t header[3];
            if (rest.size() < sizeof header) return 0;
            std::memcpy(header, rest.data(), sizeof header);
            rest = rest.subspan(sizeof header);
            const auto [i, block, count] = header;
            if (i < next || i >= frames.size() || !block || block > storage::PackedFrame::samplesPerBlock ||
                count < 2 || count > rest.size() / sizeof(std::size_t)) return 0;
            next = i + 1;
            const auto& frame = frames[i];
            const auto pixels = std::uint64_t(frame.native.width) * frame.native.height;
            if (!frame.native.ok || !pixels || pixels > (1ULL << 32) || count != 2 + (4 * pixels - 1) / block) return 0;
            const auto indexBytes = count * sizeof(std::size_t);
            std::size_t length;
            std::memcpy(&length, rest.data() + indexBytes - sizeof length, sizeof length);
            if (!length || length > rest.size() - indexBytes || length > pixels * 16) return 0;
            if (frame.assessment.selected) {
                auto view = std::make_unique<View>();
                view->mapping = memory;
                view->index.blockSamples = block;
                auto& offsets = view->index.offsets;
                offsets.resize(count);
                std::memcpy(offsets.data(), rest.data(), indexBytes);
                if (offsets.front() || !std::is_sorted(offsets.begin(), offsets.end())) return 0;
                const auto* src = reinterpret_cast<const char*>(rest.data() + indexBytes);
                view->encoded = {src, length};
                accept(i, std::move(view));
            }
            rest = rest.subspan(indexBytes + length);
        }
        return end;
    }
};
} // namespace photonstack::detail
