#pragma once

#include <array>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <map>
#include <string>

namespace photonstack::detail {

enum class Stage : unsigned {
    Other,
    FitsDecode,
    RawDecode,
    Demosaic,
    Stars,
    Quality,
    Reference,
    Matching,
    Solve,
    Warp,
    Normalize,
    Combine,
    Background,
    Channels,
    Develop,
    Write,
    Calibration,
    InputHash,
    CachePack,
    CacheWait,
    CacheWrite,
    Count
};
constexpr std::array<const char*, unsigned(Stage::Count)> stageNames{"workflow",
                                                                     "fits-decode",
                                                                     "raw-decode",
                                                                     "demosaic",
                                                                     "star-detection",
                                                                     "quality",
                                                                     "reference-selection",
                                                                     "star-matching",
                                                                     "transform-solve",
                                                                     "registration-resample",
                                                                     "background-normalization",
                                                                     "robust-stack",
                                                                     "background-model",
                                                                     "channel-alignment",
                                                                     "stretch-and-finish",
                                                                     "file-write", "calibration",
                                                                     "input-hash", "cache-pack", "cache-write-wait",
                                                                     "cache-write"};

struct StageMetrics {
    unsigned active = 0, peakWorkers = 0;
    std::uint64_t peakResidentBytes = 0, visits = 0;
    double wall = 0, cpu = 0, gpu = 0;
    std::chrono::steady_clock::time_point started;
    const char* backend = "cpu";
    bool backendReported = false;
    std::map<std::string, std::uint64_t> metalOperations;
    const char* fallback = "";
};

// Logical traffic at the application boundary, not physical SSD writes.
// Cumulative read durations are per-worker and may overlap.
struct WorkflowIO {
    const char* sourceStorage = "unused";
    const char* workStorage = "unused";
    std::atomic<std::uint64_t> catalogHits{}, catalogRejects{}, fusedRawFrames{}, reviewBytes{}, reviewHits{};
    std::atomic<std::uint64_t> rawRegionFrames{}, regionFallbacks{}, partialFrames{}, releasedRegionBytes{};
    std::atomic<std::uint64_t> cacheRegionFrames{}, reviewRegionFrames{}, cacheRegionFallbacks{};
    std::atomic<std::uint64_t> lightReads{}, repeatReads{}, decodedHits{}, guardHits{}, hashedBytes{}, fusedHashBytes{},
        residentFrames{}, packedResidentFrames{}, packedResidentBytes{}, spillFrames{}, spillSourceBytes{}, spillBytes{}, readCalls{}, readBytes{},
        readNanos{}, unpackNanos{}, peakRetainedBytes{}, deferredFrames{}, bandedFrames{}, directBlocks{}, sourceWindowBytes{}, unselectedSpillBytes{}, windowHits{}, reopenedFiles{};
};

struct StageProfile {
    WorkflowIO io;
    // Submitted buffer traffic, excluding the on-device center intermediate.
    // Shared bytes are borrowed until the synchronous command completes.
    struct {
        std::atomic<std::uint64_t> sharedInput{}, sharedOutput{}, copiedInput{}, copiedOutput{};
        std::atomic<std::uint64_t> allocations{}, reuses{}, declined{};
    } transfers;
    // Stage-level decisions, separate from measured RSS and cumulative I/O.
    struct {
        std::uint64_t analysisBudget{}, analysisReserved{}, retainedLimit{}, transientBytes{};
        std::uint64_t registrationBudget{}, evictedBytes{};
        std::uint64_t stackBudget{}, residentAtCombine{}, readAheadLimit{}, bufferedBytes{};
        std::uint64_t regionCredit{}, initialWindowBytes{}, recycledWindowBytes{};
        std::size_t readers{};
    } resources;
    void sampleResidentMemory();
    std::mutex mutex;
    std::array<StageMetrics, unsigned(Stage::Count)> stages{};
    unsigned activeFrames = 0, analysisPeak = 0;
    const char* admissionReason = "";
};

struct StageContext {
    StageProfile* profile = nullptr;
    Stage stage = Stage::Other;
    bool preferMetal = false;
};
extern thread_local StageContext currentStage;

// Exclusive stages on each thread. Concurrent visits to the same stage share
// wall time, while their thread CPU times are additive. Backend preference
// changes within the same stage do not add visits or reset its accounting.
class StageScope {
  public:
    explicit StageScope(StageContext next);
    explicit StageScope(Stage next) : StageScope({currentStage.profile, next, currentStage.preferMetal}) {}
    ~StageScope();
    StageScope(const StageScope&) = delete;

  private:
    StageContext previous;
    bool switched;
};

class FrameActivity {
    StageProfile* profile = currentStage.profile;

  public:
    FrameActivity();
    ~FrameActivity();
};

void recordBackend(const char* backend, const char* reason, double gpuSeconds = 0, const char* operation = nullptr);
} // namespace photonstack::detail
