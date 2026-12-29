#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>

namespace photonstack::runtime {

// Pure policies for a single stage. A shortage disables optional work first.
// The caller still validates required output dimensions and algorithm limits.
constexpr std::uint64_t remainingBytes(std::uint64_t budget, std::uint64_t used) {
    return budget - std::min(budget, used);
}

struct AnalysisMemoryPlan {
    std::uint64_t decoded, retained, transient;

    static AnalysisMemoryPlan make(std::uint64_t available, bool decode, bool registered) {
        const auto share = std::min<std::uint64_t>(available / 8, 2ULL << 30);
        const auto decoded = decode ? share : 0;
        const auto retained = decoded + (registered ? share : 0);
        return {decoded, retained, available - retained};
    }
};

inline constexpr std::size_t maximumAnalysisFrameWorkers = 32;
inline constexpr std::uint64_t analysisScratchBytesPerPixel = 64;

inline std::size_t analysisFrameCapacity(std::uint64_t pixels, std::uint64_t referencePixels,
                                         std::size_t frames, std::uint32_t sampleSide,
                                         std::uint64_t memoryBudget, std::size_t cpuLimit,
                                         std::uint64_t pixelBytes = analysisScratchBytesPerPixel,
                                         std::uint64_t matchingBytes = 128ULL << 20) {
    constexpr std::uint64_t mib = 1024 * 1024;
    if (!pixels || pixels > (1ULL << 32) || referencePixels > (1ULL << 32) ||
        !frames || sampleSide > 512 || !pixelBytes) return 1;
    // Keep room for all retained temporal grids and the shared float RGBA reference.
    // Per worker allow decoded pixels, Bayer/stellar scratch and matching bins.
    const auto gridBytes = std::uint64_t(sampleSide) * sampleSide * 8;
    const auto referenceBytes = 64 * mib + referencePixels * 16;
    if (referenceBytes >= memoryBudget ||
        (gridBytes && frames > (memoryBudget - referenceBytes) / gridBytes)) return 1;
    const auto shared = referenceBytes + frames * gridBytes;
    // Projected star matching builds indexes on the reference canvas, even
    // when an individual light has different dimensions.
    const auto extent = std::max(pixels, referencePixels);
    if (pixelBytes > (UINT64_MAX - matchingBytes) / extent) return 1;
    const auto perFrame = matchingBytes + extent * pixelBytes;
    const auto byMemory = memoryBudget > shared ? (memoryBudget - shared) / perFrame : 0;
    return std::max<std::size_t>(1, std::min<std::size_t>({maximumAnalysisFrameWorkers, cpuLimit, byMemory}));
}

// Same-size RAW lights with precomputed star catalogs can register directly
// from strips. Budget two full 128-byte workspaces for simultaneous dense
// retries, plus one decoder (64) and one RGBA plane (16) for the strips.
// Two 512-row inputs with up to 266 rows of overlap, a saved tail and a
// 512-row CPU warp fit within that extra plane on tall frames.
inline bool extraRawBandWorkerFits(std::uint32_t width, std::uint32_t height, std::size_t frames,
                                   std::uint32_t sampleSide, std::uint64_t budget, std::size_t workers,
                                   std::uint64_t matchingBytes) {
    const auto pixels = std::uint64_t(width) * height;
    if (workers < 3 || width < 16 || height < 3072 || pixels > (1ULL << 32)) return false;
    constexpr auto dense = analysisScratchBytesPerPixel + 64;
    constexpr auto bands = analysisScratchBytesPerPixel + 16;
    const auto remaining = remainingBytes(budget, 2 * (dense - bands) * pixels);
    return analysisFrameCapacity(pixels, pixels, frames, sampleSide, budget, 3, dense, matchingBytes) == 2 &&
           analysisFrameCapacity(pixels, pixels, frames, sampleSide, remaining, 3, bands, matchingBytes) == 3;
}

struct StackMemoryPlan {
    // Standalone stacks can have one decode in flight beside the reference,
    // the current decode and a warp. Leave both workspaces available.
    static std::uint64_t fileCacheLimit(std::uint64_t budget, std::uint64_t pixels) {
        if (!pixels || pixels > (1ULL << 32)) return 0;
        const auto free = remainingBytes(budget, (256ULL << 20) + pixels * 192);
        return std::min<std::uint64_t>({free, budget / 4, 3ULL << 30});
    }

    // Keep the original review share on small machines. With headroom,
    // extend by at most one typical packed plane for this resolution.
    // This is only an admission limit. Actual encoded bytes decide the fit.
    static constexpr std::uint64_t rawReviewLimit(std::uint64_t available, std::uint64_t frameBytes) {
        if (available < (4ULL << 30)) return 0;
        const auto base = std::min<std::uint64_t>(available / 16, 768ULL << 20);
        const auto extra = available >= (8ULL << 30) ? frameBytes / 2 : 0;
        // Darwin reports the page-rounded size when importing the mapping.
        return std::min<std::uint64_t>({base + extra, available / 12, 1ULL << 30}) / 65536 * 65536;
    }

    // Small frames can otherwise launch a full pool of simultaneous RAW
    // restorations while the shared cache is mapped. The main admission
    // calculation can always impose a lower limit.
    static constexpr std::size_t rawReviewWorkers(std::uint64_t pixels) {
        if (!pixels) return 1;
        return std::clamp<std::uint64_t>((12ULL << 20) / pixels, 3, 8);
    }

    // When half-size RAW planes cannot all fit, leave
    // room for a packed plane plus the two bands rendered and encoded
    // concurrently. Skip the reserve if the observed size fits the batch.
    // Take at most 1/6 of the retention allowance.
    static std::uint64_t rawCacheLimit(std::uint64_t limit, std::uint64_t frameBytes, std::size_t count,
                                       std::uint64_t encodedBytes = 0) {
        const auto typical = frameBytes / 2;
        if (count < 16 || !typical || limit / typical < 6 || count <= limit / typical) return limit;
        if (encodedBytes && encodedBytes <= limit / count) return limit;
        // During full-frame RAW registration a decode and a warp overlap.
        // The standalone band writer needs less scratch.
        const auto scratch = encodedBytes ? frameBytes : typical + frameBytes / 4;
        return limit - std::min(limit / 6, scratch);
    }

    static bool windowedFileStack(std::uint64_t budget, std::uint64_t limit, std::uint64_t frameBytes,
                                  std::uint32_t width, std::size_t count) {
        return count >= 16 && width && budget >= (2ULL << 30) && limit && frameBytes >= (16ULL << 20) &&
            frameBytes > limit / count / 2 && budget / count / 2 >= std::uint64_t(width) * 16 * 32;
    }

    // Revisit a dense local CFA only for long sequences that would spill
    // heavily even at three eighths of RGBA size. Keep room for at least 32
    // registered rows per input within half the live allowance. Recheck
    // actual strip buffers and scratch when selection has completed.
    static bool windowedRegistration(std::uint64_t budget, std::uint64_t retained, std::uint64_t frameBytes,
                                     std::uint32_t width, std::size_t count) {
        return count >= 64 && width && budget >= (2ULL << 30) && retained && frameBytes >= (16ULL << 20) &&
            frameBytes / 8 * 3 > retained / count && budget / count / 2 >= std::uint64_t(width) * 16 * 32;
    }

    // Leave the move-only, zero-copy path alone for sequences that fit or
    // fall just short. Only pay to encode memory-backed planes when enough
    // inputs would otherwise spill. The reservation uses the true byte count.
    static bool compactFrames(std::uint64_t limit, std::uint64_t frameBytes, std::size_t count) {
        if (!frameBytes || !limit) return false;
        const auto fit = limit / frameBytes;
        return count > fit && count - fit > std::max<std::uint64_t>(2, fit / 10);
    }

    std::size_t readers;
    bool prefetch;
    std::uint64_t readAhead;

    // The first tile, result planes and one decoder are required. Charge the
    // second tile and each additional decoder before allowing file windows.
    // Keep the same strip geometry even if lookahead is disabled.
    static StackMemoryPlan make(std::uint64_t budget, std::uint64_t resident, std::uint64_t output,
                                std::uint64_t tile, bool prefetch, std::size_t readers,
                                std::uint64_t decoderBytes) {
        auto left = remainingBytes(remainingBytes(remainingBytes(budget, resident), output), tile);
        const bool overlap = prefetch && tile <= remainingBytes(left, decoderBytes);
        if (overlap) left -= tile;
        readers = std::max<std::size_t>(1, readers);
        if (decoderBytes) {
            readers = std::clamp<std::uint64_t>(left / decoderBytes, 1, readers);
            left = remainingBytes(left, decoderBytes * readers);
        }
        return {readers, overlap, std::min(left, budget / 2)};
    }
};

} // namespace photonstack::runtime
