#include "photonstack/Core/TileLayout.hpp"
#include "photonstack/Runtime/ComputePolicy.hpp"
#include "../../engine/src/Compute/KernelSet.hpp"
#include "../../engine/src/DeepSkyAnalysisScheduling.hpp"
#include "../../engine/src/RawReviewCache.hpp"
#include "photonstack/Runtime/FrameResources.hpp"
#include "photonstack/Runtime/ResourcePlan.hpp"
#include "photonstack/Runtime/TilePipeline.hpp"
#include "photonstack/Storage/FrameTileReader.hpp"
#include "photonstack/Storage/CompactLight.hpp"
#include "photonstack/StageProfile.hpp"
#include <atomic>
#include <bit>
#include <cstring>
#include <random>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <limits>
#include <stdexcept>
#include <thread>

using namespace photonstack;
namespace fs = std::filesystem;
namespace {
void require(bool value) {
    if (!value) throw std::runtime_error("runtime invariant");
}

void computeDispatch() {
    using Policy = runtime::ComputePolicy;
    static_assert(!Policy::image(65535) && Policy::image(65536) && !Policy::image(1ULL << 32));
    static_assert(!Policy::automaticRegistration(63) && Policy::automaticRegistration(64));
    static_assert(Policy::automaticRegistration(240) && !Policy::automaticRegistration(241));
    static_assert(!Policy::robustTile(255, 8, 4) && Policy::robustTile(256, 8, 4));
    static_assert(!Policy::reduction(8, 4, true) && !Policy::reduction(7, 4, false));
    static_assert(!Policy::indexableTile(UINT32_MAX, 2) && !Policy::indexableTile(1, 1u << 21));
    static_assert(Policy::indexableTile(4096, 711) && !Policy::indexableTile(4, 0));
    constexpr runtime::DeviceLimits device{12288, 65536, true};
    static_assert(device.admits(8192, 8192, 0, 4) && !device.admits(1, 1, 1, 8193));
    static_assert(!device.sharedLength(1, 8192, 4096, true));
    static_assert(!device.sharedLength(4096, 4097, 4096, false));
    static_assert(device.sharedLength(4096, 4097, 4096, true) == 8192);
    static_assert(!device.sharedLength(4096, SIZE_MAX, 4096, true));
    static_assert(!runtime::DeviceLimits{8192, 65536, false}.sharedLength(4096, 4096, 4096, true));
    static_assert(device.reuse(8192, 8191) && !device.reuse(64U << 20, 16));
    compute::KernelSet kernels{};
    PixelStorage mask{12.F};
    require(!kernels.available() && !kernels.peakMask({}, 1.F, mask) && mask.front() == 12.F);
    kernels.peakMask.invoke = [](compute::KernelSet::Samples data, float level, PixelStorage& result) {
        if (data.empty()) return false;
        result.assign(1, data.front() - level);
        return true;
    };
    const std::array<float, 1> sample{3.F};
    require(!kernels.peakMask({}, 1.F, mask) && mask.front() == 12.F);
    require(kernels.peakMask(sample, 1.F, mask) && mask.front() == 2.F);
}

void geometry() {
    for (auto edge : {3U, 256U, 512U, 1024U}) {
        image::TileLayout tiles(1027, 521, edge, edge, 4);
        std::vector<int> covered(1027 * 521);
        for (std::size_t i = 0; i < tiles.count(); ++i) {
            auto [o, s] = tiles[i];
            require(s.x <= o.x && s.y <= o.y && s.x + s.width <= 1027 && s.y + s.height <= 521);
            require(o.x - s.x == std::min(4U, o.x) && o.y - s.y == std::min(4U, o.y));
            require(s.x + s.width == std::min(1027U, o.x + o.width + 4));
            require(s.y + s.height == std::min(521U, o.y + o.height + 4));
            for (unsigned y = o.y; y < o.y + o.height; ++y)
                for (unsigned x = o.x; x < o.x + o.width; ++x) require(++covered[y * 1027 + x] == 1);
        }
        for (int n : covered) require(n == 1);
    }
    require(image::TileLayout(UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX)[0].input.width == UINT32_MAX);
    require(!image::StripLayout::fit(SIZE_MAX, 2, 1, 1, SIZE_MAX).pixels);
    require(!image::StripLayout::fit(3, 4, 4, SIZE_MAX, 100).pixels);
    for (std::size_t budget = 0; budget < 20000; budget += 19) {
        const auto strips = image::StripLayout::fit(31, 13, 4, 11, budget);
        std::size_t done = 0;
        for (std::size_t i = 0; i < strips.count(); ++i) {
            const auto strip = strips[i];
            require(strip.first == done && strip.pixels * 16 * 11 <= budget);
            done += strip.pixels;
        }
        require(done == (budget >= 16 * 11 ? 31 * 13 : 0));
    }
}
void accounting() {
    memory::ResourceBudget::Lease lease;
    {
        memory::ResourceBudget account(UINT64_MAX);
        lease = account.tryReserve(UINT64_MAX);
        require(lease && !account.tryReserve(1) && account.peak() == UINT64_MAX);
    }
    lease.reset();
    runtime::FrameResources frames(24, 4096, true, true);
    require(frames.transientBytes() == 3072);
    require(frames.retainDecoded(0, 512) && !frames.retainDecoded(1, 1));
    require(frames.retainRegistered(1, 512) && !frames.retainRegistered(2, 1));
    frames.releaseDecoded(0);
    frames.releaseRegistered(1);
    std::atomic<unsigned> held{0};
    detail::runWorkers(12, [&](std::size_t i) {
        if (frames.retainRegistered(i, 256)) ++held;
    });
    require(held == 4 && frames.peakBytes() == 1024 && frames.retainedBytes() == 1024);
    for (unsigned i = 0; i < 12; ++i) frames.releaseRegistered(i);
    require(frames.retainedBytes() == 0);
    runtime::FrameResources pressure(2, 0, true, true);
    require(!pressure.retainDecoded(0, 1) && !pressure.retainRegistered(1, 1));

    constexpr auto sequential = runtime::FrameResources::Use::measurementBeforeRegistration;
    require(!pressure.canRetainDecoded(1, sequential));
    require(frames.registrationWorkers(18, 100) == 18);
    require(frames.canRetainDecoded(640, sequential) && frames.retainDecoded(0, 640, sequential));
    require(!frames.canRetainDecoded(385, sequential) && !frames.retainRegistered(1, 385));
    require(frames.retainDecoded(1, 384, sequential));
    require(frames.registrationWorkers(18, 1) == 16 && frames.registrationWorkers(18, 100) == 9);
    require(frames.registrationWorkers(1, 100) == 1 && frames.registrationWorkers(18, 0) == 18);
    frames.beginRegistration(2560, [](auto i) { require(i == 1); });
    frames.releaseDecoded(0);
    require(frames.retainRegistered(0, 640) && !frames.retainRegistered(1, 1));
    frames.releaseRegistered(0);
    require(frames.retainedBytes() == 0);

    runtime::FrameResources shrinking(5, 4096, true, true);
    for (unsigned i = 0; i < 4; ++i) require(shrinking.retainDecoded(i, 128));
    shrinking.beginRegistration(4096, [](auto) { require(false); });
    std::vector<std::size_t> dropped;
    shrinking.beginRegistration(1024, [&](auto i) { dropped.push_back(i); });
    require(dropped == std::vector<std::size_t>({3, 2}));
    require(shrinking.retainedLimit() == 256 && shrinking.transientBytes() == 768);
    require(shrinking.peakBytes() == 512 && shrinking.retainedBytes() == 256);
    require(!shrinking.retainRegistered(4, 1));
    shrinking.releaseDecoded(0);
    require(shrinking.retainRegistered(4, 128));
    shrinking.beginRegistration(0, [&](auto i) { require(i == 1); });
    require(!shrinking.transientBytes() && !shrinking.retainedLimit() && shrinking.retainedBytes() == 128);
    require(!shrinking.retainRegistered(3, 1));
    shrinking.releaseRegistered(4);
    require(shrinking.retainedBytes() == 0 && !shrinking.retainRegistered(3, 1));

    constexpr auto gib = 1ULL << 30;
    runtime::FrameResources bands(3, 12 * gib, true, true);
    const auto ceiling = 3 * gib + gib / 4;
    bands.rebalanceForSpill(11 * gib, gib / 2, 96, true, ceiling);
    require(bands.retainedLimit() == 3 * gib);
    bands.rebalanceForSpill(12 * gib, gib / 2, 96, true, ceiling);
    require(bands.retainedLimit() == ceiling && bands.transientBytes() == 12 * gib - ceiling);
    require(bands.retainRegistered(0, ceiling) && !bands.retainRegistered(1, 1));
    runtime::FrameResources spill(3, 12 * gib, true, true);
    require(spill.retainDecoded(0, 3 * gib, sequential));
    require(!spill.retainRegistered(1, 1));
    spill.rebalanceForSpill(12 * gib, gib / 8, 711);
    require(spill.retainedLimit() == 3 * gib);
    spill.rebalanceForSpill(10 * gib, gib / 8, 64);
    require(spill.retainedLimit() == 3 * gib);
    spill.rebalanceForSpill(10 * gib, gib / 8, 96, true);
    require(spill.retainedLimit() == 3 * gib);
    spill.rebalanceForSpill(12 * gib, gib / 8, 96, true);
    require(spill.retainedLimit() == 9 * gib / 2 && spill.transientBytes() + spill.retainedLimit() == 12 * gib);
    spill.rebalanceForSpill(12 * gib, gib / 8, 64);
    require(spill.retainedLimit() > 5 * gib && spill.transientBytes() + spill.retainedLimit() == 12 * gib);
    require(spill.retainRegistered(1, spill.retainedLimit() - 3 * gib));
    require(!spill.retainRegistered(2, 1));
    spill.beginRegistration(4 * gib, [](auto index) { require(index == 0); });
    require(!spill.retainRegistered(2, 1) && spill.transientBytes() + spill.retainedBytes() == 4 * gib);
}

void compactLights() {
    ImageBuffer image;
    image.width = 256;
    image.height = 128;
    image.pixels.resize(image.sampleCount());
    for (std::size_t i = 0; i < image.pixelCount(); ++i) {
        for (unsigned c = 0; c < 3; ++c)
            image.pixels[4 * i + c] = 1450.F + c * 6000.F + float((i * 7) % 18001) / 16;
        image.pixels[4 * i + 3] = 1;
    }
    image.pixels[3] = 0;
    image.pixels[7] = .25F;
    image.pixels[8] = -0.F;
    image.pixels[12] = std::bit_cast<float>(0x7fc01234U);
    image.pixels[16] = -125.43F;
    image.pixels[20] = 65535.F;
    image.pixels.back() = std::nextafter(1.F, 2.F);
    auto packed = storage::CompactLight::encode(image);
    require(packed.bytes() >= storage::CompactLight::minimumBytes(image.pixelCount()));
    require(packed.bytes() < image.pixelCount() * 7);
    PixelStorage restored;
    for (int i = 0; i < 2; ++i) {
        require(packed.decode(restored) && restored.size() == image.pixels.size());
        require(!std::memcmp(restored.data(), image.pixels.data(), restored.size() * sizeof(float)));
    }
    std::fill(image.pixels.begin(), image.pixels.end(), .12345F);
    auto declined = storage::CompactLight::encode(image);
    require(!declined.bytes() && !declined.decode(restored));
    image.channels = 3;
    require(!storage::CompactLight::encode(image).bytes());
}

void resourcePlanning() {
    using namespace runtime;
    require(!StackMemoryPlan::compactFrames(0, 128, 500));
    require(!StackMemoryPlan::compactFrames(4096, 128, 33));
    require(StackMemoryPlan::compactFrames(4096, 128, 64));
    constexpr auto frameBytes = 2160ULL * 3840 * 16;
    const auto fileLimit = StackMemoryPlan::fileCacheLimit(12ULL << 30, 2160 * 3840);
    require(fileLimit == (3ULL << 30));
    require(!StackMemoryPlan::fileCacheLimit(0, 2160 * 3840));
    require(StackMemoryPlan::rawCacheLimit(0, 16, 40) == 0);
    require(StackMemoryPlan::rawCacheLimit(24, 16, 40) == 24);
    require(StackMemoryPlan::rawCacheLimit(256, 16, 32) == 256);
    require(StackMemoryPlan::rawCacheLimit(256, 16, 33) == 244);
    require(StackMemoryPlan::rawCacheLimit(48, 16, 24) == 40);
    require(StackMemoryPlan::rawCacheLimit(256, 16, 40, 7) == 240);
    require(StackMemoryPlan::rawCacheLimit(256, 16, 40, 6) == 256);
    constexpr auto GiB = 1ULL << 30;
    static_assert(StackMemoryPlan::rawReviewLimit(4 * GiB - 1, 400'000'000) == 0);
    static_assert(StackMemoryPlan::rawReviewLimit(4 * GiB, 400'000'000) == GiB / 4);
    static_assert(StackMemoryPlan::rawReviewLimit(12 * GiB, 4ULL << 20) <
                  StackMemoryPlan::rawReviewLimit(12 * GiB, 400'000'000));
    static_assert(StackMemoryPlan::rawReviewLimit(12 * GiB, UINT64_MAX) == GiB);
    static_assert(StackMemoryPlan::rawReviewLimit(UINT64_MAX, UINT64_MAX) == GiB);
    static_assert(StackMemoryPlan::rawReviewWorkers(1024 * 1024) == 8);
    static_assert(StackMemoryPlan::rawReviewWorkers(1536 * 1536) == 5);
    static_assert(StackMemoryPlan::rawReviewWorkers(2048 * 2048) == 3);
    static_assert(StackMemoryPlan::rawReviewWorkers(3840 * 2160) == 3);
    static_assert(StackMemoryPlan::rawReviewWorkers(6048 * 4032) == 3);
    require(!StackMemoryPlan::fileCacheLimit(1ULL << 30, 2160 * 3840));
    require(StackMemoryPlan::windowedFileStack(12ULL << 30, fileLimit, frameBytes, 2160, 48));
    require(!StackMemoryPlan::windowedFileStack(12ULL << 30, fileLimit, frameBytes, 2160, 6));
    require(!StackMemoryPlan::windowedFileStack(12ULL << 30, 0, frameBytes, 2160, 48));
    require(StackMemoryPlan::windowedRegistration(12ULL << 30, fileLimit, frameBytes, 2160, 72));
    require(StackMemoryPlan::windowedRegistration(12ULL << 30, 3ULL << 30, frameBytes, 2160, 711));
    require(!StackMemoryPlan::windowedRegistration(12ULL << 30, 3ULL << 30, frameBytes, 2160, 64));
    require(!StackMemoryPlan::windowedRegistration(12ULL << 30, 3ULL << 30, frameBytes, 2160, 10000));
    require(!StackMemoryPlan::windowedRegistration(0, 3ULL << 30, frameBytes, 2160, 711));
    require(!StackMemoryPlan::windowedRegistration(12ULL << 30, 3ULL << 30, frameBytes, 2160, 0));
    using storage::PackedFrame;
    require(PackedFrame::blockSamplesFor(64U << 20, 711, 0) == 5120);
    require(PackedFrame::blockSamplesFor(64U << 20, 711, 4ULL << 30) == PackedFrame::samplesPerBlock);
    require(PackedFrame::blockSamplesFor(1, SIZE_MAX, 0) == 4096);
    for (auto frames : {84U, 96U})
        require(PackedFrame::registeredBlockSamples(6048, 64U << 20, frames, 12 * GiB) == 6048 * 4 * 4);
    require(PackedFrame::registeredBlockSamples(6048, 64U << 20, 711, 0) == 5120);
    require(PackedFrame::registeredBlockSamples(UINT32_MAX, SIZE_MAX, 1, 0) == PackedFrame::samplesPerBlock);
    require(remainingBytes(8, 9) == 0 && remainingBytes(UINT64_MAX, 1) == UINT64_MAX - 1);
    const auto capped = AnalysisMemoryPlan::make(UINT64_MAX, true, true);
    require(capped.decoded == (2ULL << 30) && capped.retained == (4ULL << 30));
    require(capped.transient == UINT64_MAX - capped.retained);
    require(analysisFrameCapacity(2, 0, 1, 1, UINT64_MAX, 8, UINT64_MAX, 2) == 1);
    require(analysisFrameCapacity(2, 0, 1, 1, UINT64_MAX, 8, 1, UINT64_MAX - 1) == 1);
    require(analysisFrameCapacity(2, 0, SIZE_MAX, 512, 1ULL << 30, 8) == 1);
    constexpr auto pixels = 6048ULL * 4032;
    constexpr auto match = 128ULL << 20;
    constexpr auto shared = (64ULL << 20) + 16 * pixels + 96 * 192 * 192 * 8;
    constexpr auto regionalBudget = shared + 3 * match + (128 * 2 + 80) * pixels;
    require(extraRawBandWorkerFits(6048, 4032, 96, 192, regionalBudget, 3, match));
    require(!extraRawBandWorkerFits(6048, 4032, 96, 192, regionalBudget - 1, 8, match));
    require(!extraRawBandWorkerFits(6048, 4032, 96, 192, regionalBudget, 2, match));
    require(!extraRawBandWorkerFits(6048, 4032, 96, 192, UINT64_MAX, 8, match));
    require(!extraRawBandWorkerFits(6048, 4032, 96, 192, regionalBudget, 8, UINT64_MAX));
    require(!extraRawBandWorkerFits(12096, 2016, 96, 192, regionalBudget, 8, match));
    require(!extraRawBandWorkerFits(UINT32_MAX, UINT32_MAX, 96, 192, regionalBudget, 8, match));
    detail::DenseRegistrationSlots slots;
    std::atomic<unsigned> active{0};
    detail::runWorkers(12, [&](std::size_t) {
        const std::lock_guard hold(slots);
        require(++active <= 2);
        std::this_thread::yield();
        --active;
    });
    require(active == 0);

    const auto full = StackMemoryPlan::make(1024, 64, 64, 128, true, 8, 16);
    require(full.readers == 8 && full.prefetch && full.readAhead == 512);
    const auto partial = StackMemoryPlan::make(1024, 512, 128, 256, true, 8, 48);
    require(partial.readers == 2 && !partial.prefetch && partial.readAhead == 32);
    const auto required = StackMemoryPlan::make(0, 8, 64, 128, true, 8, 16);
    require(required.readers == 1 && !required.prefetch && !required.readAhead);
    const auto raw = StackMemoryPlan::make(256, 128, 64, 48, false, 4, 0);
    require(raw.readers == 4 && !raw.prefetch && raw.readAhead == 16);
    for (std::uint64_t budget = 0; budget <= 2048; ++budget) {
        const auto plan = StackMemoryPlan::make(budget, 32, 128, 256, true, 8, 48);
        require(plan.readers >= 1 && plan.readers <= 8 && plan.readAhead <= budget / 2);
        const auto used = 32 + 128 + 256 * (1 + plan.prefetch) + 48 * plan.readers + plan.readAhead;
        require(used <= std::max<std::uint64_t>(budget, 32 + 128 + 256 + 48));
    }
}

void storageWindows() {
    const auto dir = fs::temp_directory_path() /
        ("photon-tiles-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    require(fs::create_directory(dir));
    struct Cleanup { fs::path dir; ~Cleanup() { std::error_code ec; fs::remove_all(dir, ec); } } cleanup{dir};
    auto samples = std::make_shared<PixelStorage>(509);
    for (unsigned i = 0; i < samples->size(); ++i) (*samples)[i] = float(i) - 256.25F;
    const auto file = dir / "plane";
    std::ofstream(file, std::ios::binary).write(reinterpret_cast<char*>(samples->data()), samples->size() * 4);
    for (auto allowance : {0U, 64U, 1000U}) {
        storage::FrameTileReader reader({{file, {}}, {{}, samples}}, samples->size(), 8, allowance);
        require(reader.bufferedBytes() <= allowance);
        detail::runWorkers(2, [&](std::size_t frame) {
            for (auto first : {8, 111, 500, 4, 0, 508, 13}) {
                PixelStorage values(std::min<std::size_t>(8, samples->size() - first));
                require(reader.read(frame, first, values));
                require(std::equal(values.begin(), values.end(), samples->begin() + first));
                require(!reader.read(frame, SIZE_MAX, values));
            }
        });
    }
    fs::resize_file(file, 7);
    storage::FrameTileReader truncated({{file, {}}}, 509, 8, 64);
    PixelStorage values(8);
    require(!truncated.read(0, 0, values) && !truncated.read(0, 1, values));
}

void rawReviewHandoff() {
    using Cache = detail::RawReviewCache;
    struct Memory final : RawReviewMemory {
        std::vector<unsigned char> data;
        std::span<unsigned char> map(std::size_t limit, bool writing) override {
            if (writing) data.resize(limit);
            if (data.size() > limit) return {};
            return data;
        }
        void release() override { data.clear(); }
    };
    auto memory = std::make_shared<Memory>();
    struct Slot { std::shared_ptr<const storage::PackedFrame> raw; };
    std::vector<DeepSkyFrameReport> frames(3);
    std::vector<Slot> slots(frames.size());
    using Frame = storage::PackedFrame;
    storage::SpillWriter writer(Frame::samplesPerBlock, true);
    const auto packed = writer.packForReuse(PixelStorage(Frame::samplesPerBlock, 1.F), 1U << 20);
    require(packed && !packed->resident.empty());
    for (std::size_t i = 0; i < frames.size(); ++i) {
        frames[i].native.ok = true;
        frames[i].native.width = frames[i].native.height = 256;
        frames[i].assessment.selected = i != 1;
        slots[i].raw = packed;
    }
    const std::string fingerprint(64, 'a');
    const auto bytes = Cache::prefix + Cache::digestSize +
        (3 + packed->offsets.size()) * sizeof(std::size_t) + packed->resident.size();
    unsigned released = 0;
    const auto used = Cache::publish(*memory, bytes + 100, fingerprint, frames, slots, [&](auto i) {
        require(!slots[i].raw);
        ++released;
    });
    require(used == bytes && memory->data.size() == bytes && released == 3);
    unsigned hits = 0;
    const auto restore = [&](auto i, auto view) {
        require(i == 0);
        PixelStorage out(Frame::samplesPerBlock);
        require(view->index.restore(out, view->encoded));
        require(view->index.restoreRows(view->encoded, 256, 256, 0, [&](const ImageBuffer& band) {
            return band.pixels == out;
        }));
        require(std::all_of(out.begin(), out.end(), [](float v) { return v == 1.F; }));
        ++hits;
    };
    require(Cache::load(memory, bytes, fingerprint, frames, restore) == bytes && hits == 1);
    require(!Cache::load(memory, bytes - 1, fingerprint, frames, restore));
    require(!Cache::load(memory, bytes, std::string(64, 'b'), frames, restore));
    memory->data.back() ^= 1;
    require(!Cache::load(memory, bytes, fingerprint, frames, restore) && hits == 1);

    std::vector<unsigned char> multiple((16U << 20) + 1, 7);
    const auto before = Cache::payloadDigest(multiple);
    multiple.back() ^= 1;
    require(Cache::payloadDigest(multiple) != before);
}

void rawPatches() {
    using storage::PackedFrame;
    PixelStorage frame(256 * 4), restored(frame.size());
    std::vector<char> encoded(frame.size() * sizeof(float));
    const auto roundTrip = [&] {
        const auto length = PackedFrame::encode(frame, encoded, true);
        require(length > 0 && length < encoded.size());
        require(PackedFrame::decode({encoded.data(), length}, restored));
        require(!std::memcmp(frame.data(), restored.data(), encoded.size()));
        require(!PackedFrame::decode({encoded.data(), length - 1}, restored));
        return length;
    };
    // Constant patches carry one exact tuple, even for hidden colours.
    for (unsigned i = 0; i < 256; ++i) {
        frame[i*4] = -0.F;
        frame[i*4+1] = std::bit_cast<float>(0x7fc0abcdU);
    }
    require(roundTrip() == 20);
    std::fill(frame.begin(), frame.end(), 0.F);
    require(roundTrip() == 20);
    for (unsigned left = 0; left < 8; ++left) {
        for (unsigned right = 0; left + right < 8; ++right) {
            std::fill(frame.begin(), frame.end(), 0.F);
            for (unsigned j = 32 * left; j < 256 - 32 * right; ++j) {
                const auto value = std::bit_cast<float>(0x3d800000u + j * 137);
                std::fill_n(frame.data() + j*4, 3, value);
                frame[j*4+3] = 1.F;
            }
            const auto length = roundTrip();
            require(length <= (8 - left - right) * 32 * 8 + 16);
            if (!left && !right) require(length < 256 * 8);
            // An invalid combination would trim away the entire patch.
            encoded[0] = 0x44;
            require(!PackedFrame::decode({encoded.data(), length}, restored));
        }
    }
    // Isolated nonzero bits in the margins must prevent trimming.
    frame[0] = -0.F;
    frame[125] = std::bit_cast<float>(0x7fc07891U);
    frame.back() = std::bit_cast<float>(1U);
    roundTrip();
}

void rawArchive(const fs::path& root) {
    rawReviewHandoff();
    rawPatches();
    using namespace storage;
    using Result = SpillWriter::BandResult;
    constexpr std::size_t block = 4096;
    PixelStorage frame(17 * block + 76);
    // Correlated channels, all short tags, transparent runs, and escapes
    // on either side of a patch boundary. Preserve arbitrary IEEE bits.
    std::uint32_t g = 0x3d800000, r = 0, b = 0;
    for (std::size_t i = 0; i < frame.size(); i += 4) {
        auto tag = unsigned((i / 4) % 256);
        if (tag >= 216) tag = 13 * 8 + 6;
        const auto delta = tag / 8;
        g += ((delta / 9 - 1) << 22) + 133;
        r += ((delta / 3 % 3 - 1) << 20) - 25;
        b += ((delta % 3 - 1) << 20) + 37;
        frame[i] = std::bit_cast<float>(g + r);
        frame[i+1] = std::bit_cast<float>(g);
        frame[i+2] = std::bit_cast<float>(g + b);
        frame[i+3] = std::bit_cast<float>(0x3f800000u - 6 + tag % 8);
    }
    // Excursions handled by the two-byte tag, including each extreme.
    frame[4 * 219] = std::bit_cast<float>(std::bit_cast<std::uint32_t>(frame[4 * 219]) + (5u << 20));
    frame[4 * 221 + 2] = std::bit_cast<float>(std::bit_cast<std::uint32_t>(frame[4 * 221 + 2]) - (5u << 20));
    std::fill_n(frame.begin() + 900, 24, 0.F);
    frame[1020] = -0.F;
    frame[1021] = std::bit_cast<float>(0xffc0abcdU);
    frame[1023] = std::bit_cast<float>(0x80000001U);
    frame[1024] = std::numeric_limits<float>::infinity();
    SpillWriter writer(block, true);
    const auto baseline = writer.packForReuse(PixelStorage(frame), frame.size() * sizeof(float));
    require(baseline && baseline->resident.size() < frame.size() / 4 * 9);
    PixelStorage actual(frame.size());
    require(baseline->restore(actual) && !std::memcmp(actual.data(), frame.data(), frame.size() * sizeof(float)));
    require(!baseline->restore({actual.data(), block}));
    auto malformed = *baseline;
    malformed.offsets[1] = SIZE_MAX;
    require(!malformed.restore(actual));
    malformed = *baseline;
    // The narrow layout also has a pad, bitmap and first high byte.
    const bool narrow = static_cast<unsigned char>(malformed.resident[3]) == 252;
    const auto escape = narrow ? 4 + 7 * 256 + 1 + 32 + 1 : 4 + 8 * 256;
    malformed.resident[escape] = char(254);
    malformed.resident[escape + 1] = char(255); // invalid wide escape
    require(!malformed.restore(actual));
    std::shared_ptr<const PackedFrame> packed;
    const auto file = root / "bands";
    const auto exact = baseline->resident.size();
    for (unsigned tail = 32; tail < 256; tail += 32) {
        PixelStorage part(8192 + 4 * tail, 1.F);
        part[8193] = -0.F;
        part.back() = std::bit_cast<float>(0xffc0abcdU);
        std::vector<char> encoded(part.size() * sizeof(float));
        const auto end = PackedFrame::encode(part, encoded, true);
        require(end && end < 8 * 20 + 16 * tail);
        auto out = std::span<float>(actual).first(part.size());
        require(PackedFrame::decode({encoded.data(), end}, out));
        require(!std::memcmp(part.data(), out.data(), out.size_bytes()));
        require(!PackedFrame::decode({encoded.data(), end - 1}, out));
        require(!PackedFrame::decode({encoded.data(), end + 1}, out));
        encoded[8 * 20] = char(0xff);
        require(!PackedFrame::decode({encoded.data(), end}, out));
    }
    for (const bool available : {false, true}) {
        fs::remove(file);
        unsigned calls = 0;
        const auto result = writer.writeBands(file, frame.size(), exact, packed,
            [&](const auto& append) { return append(frame); },
            [&](auto n) { ++calls; require(n == exact); return available; });
        require(result == Result::Stored && packed && calls == 1 && fs::exists(file) != available);
        require(packed->resident.empty() != available);
        FrameTileReader reader({{file, {}, packed}}, frame.size(), 2 * block, 8U << 20);
        FrameTileReader::Scratch scratch;
        require(!reader.bufferedBytes() && reader.read(0, 0, actual, scratch) && !scratch.decoded);
        require(!std::memcmp(actual.data(), frame.data(), frame.size() * sizeof(float)));
        auto slice = std::span<float>(actual).first(block + 19);
        require(reader.read(0, 37, slice, scratch) && scratch.decoded);
        require(!std::memcmp(slice.data(), frame.data() + 37, slice.size_bytes()));
    }
    for (auto limit : {exact, exact - 1, std::size_t(0)}) {
        for (std::size_t step : {12, 4096, 4204, 65536}) {
            fs::remove(file);
            auto result = writer.writeBands(file, frame.size(), limit, packed, [&](const auto& append) {
                for (std::size_t i = 0; i < frame.size(); i += step)
                    if (!append({frame.data() + i, std::min(step, frame.size() - i)})) return false;
                return true;
            });
            require(result == Result::Stored && packed && packed->offsets == baseline->offsets);
            if (limit == exact) require(!fs::exists(file) && packed->resident == baseline->resident);
            else require(fs::file_size(file) == exact && packed->resident.empty());
            FrameTileReader reader({{file, {}, packed}}, frame.size(), block, 0);
            std::fill(actual.begin(), actual.end(), -42.F);
            require(reader.read(0, 0, actual));
            require(!std::memcmp(actual.data(), frame.data(), frame.size() * sizeof(float)));
        }
    }
    fs::remove(file);
    for (bool completed : {false, true}) {
        const auto result = writer.writeBands(file, frame.size(), 0, packed, [&](const auto& append) {
            require(append({frame.data(), block + 5}));
            return completed;
        });
        require(result == Result::Declined && !packed && !fs::exists(file));
    }
    require(writer.writeBands(root / "absent" / "bad", frame.size(), 0, packed,
        [&](const auto& append) { return append(frame); }) == Result::WriteFailed && !packed);
}

void nativeRows() {
    using namespace storage;
    for (const unsigned width : {17U, 527U}) {
        // One block can span several callbacks. A row can also span
        // multiple blocks. Neither geometry has a full final window.
        const auto height = width == 17 ? 4611U : 1031U;
        const std::size_t stride = width * 4;
        PixelStorage source(stride * height);
        for (std::size_t i = 0; i < source.size(); ++i)
            source[i] = i % 4 == 3 ? 1.F : float(i % 229 + i % 7) * .00031F;
        source[0] = -0.F;
        source[512 * stride - 1] = std::bit_cast<float>(0x7fc01234u);
        source.back() = std::numeric_limits<float>::infinity();
        SpillWriter writer(width == 17 ? PackedFrame::samplesPerBlock : 2048, true);
        auto index = writer.packForReuse(PixelStorage(source), source.size() * sizeof(float));
        require(bool(index));
        // Review storage is mapped separately from its block index.
        auto imported = *index;
        auto encoded = std::move(imported.resident);
        for (unsigned overlap : {0U, 33U, 512U}) {
            unsigned y = 0;
            require(imported.restoreRows(encoded, width, height, overlap, [&](const ImageBuffer& rows) {
                const auto leading = std::min(y, overlap);
                require(rows.width == width && rows.height == leading + std::min(512U, height - y));
                require(!std::memcmp(rows.pixels.data(), source.data() + (y - leading) * stride,
                                     rows.sampleCount() * sizeof(float)));
                y += rows.height - leading;
                return true;
            }));
            require(y == height);
        }
        const auto accept = [](const ImageBuffer&) { return true; };
        require(!imported.restoreRows(encoded, width, height, 513, accept));
        require(!imported.restoreRows(encoded, width, height, 0, [](const auto&) { return false; }));
        PixelStorage all(source.size());
        require(imported.restore(all, encoded) && !std::memcmp(all.data(), source.data(), all.size() * sizeof(float)));
        require(!imported.restoreRows(std::span(encoded).first(encoded.size() - 1), width, height, 0, accept));
        imported.offsets[1] = SIZE_MAX;
        require(!imported.restoreRows(encoded, width, height, 0, accept));
    }
}

void sharedWindow(const fs::path& root) {
    using namespace storage;
    constexpr auto local = AccessPlan::forMedium(Medium::Local);
    constexpr auto hdd = AccessPlan::forMedium(Medium::Rotating);
    constexpr auto mib = 1U << 20;
    require(local.registrationCredit(372 * mib, 96, 3ULL << 30, 384U << 10) == 64 * mib);
    require(!local.registrationCredit(372 * mib, 15, 3ULL << 30, 384U << 10));
    require(!hdd.registrationCredit(372 * mib, 96, 3ULL << 30, 384U << 10));
    constexpr auto block = 32768;
    PixelStorage source(48 * block);
    std::mt19937 random(105);
    for (auto& f : source) f = std::bit_cast<float>(std::uint32_t(random()));
    const auto file = root / "prefix";
    SpillWriter writer(block, true);
    memory::ResourceBudget account(2 * mib);
    std::shared_ptr<const PackedFrame> index;
    require(writer.writeBands(file, source.size(), 0, index, [&](const auto& append) {
        // Force a prefix independent of host-dependent batch parallelism.
        return append(std::span(source).first(12 * block)) && append(std::span(source).subspan(12 * block));
    }, {}, [&](auto bytes) { return account.tryReserve(bytes); }) == SpillWriter::BandResult::Stored);
    const auto charged = account.used();
    require(charged >= mib && index->spillBytes());
    FrameTileReader reader({{file, {}, index}}, source.size(), block, 4 * mib);
    const auto initial = reader.initialWindowBytes();
    require(initial == mib / 2);
    FrameTileReader::Scratch scratch;
    PixelStorage tile(block);
    for (std::size_t pos = 0; pos < source.size(); pos += block) {
        require(reader.read(0, pos, tile, scratch));
        require(!std::memcmp(tile.data(), source.data() + pos, block * sizeof(float)));
        require(reader.bufferedBytes() + account.used() <= initial + charged);
    }
    require(!account.used() && reader.bufferedBytes() > initial && reader.bufferedBytes() <= 4 * mib);
}

void regionCache(const fs::path& root) {
    using Writer = storage::SpillWriter;
    using Result = Writer::BandResult;
    constexpr std::size_t block = 4096;
    PixelStorage source(9 * block + 37);
    for (std::size_t i = 0; i < source.size(); ++i)
        source[i] = i % 4 == 3 ? 1.F : float(i % 719 + i % 13) * .00021F;
    source[0] = -0.F;
    source[3 * block - 3] = std::bit_cast<float>(0x7fc01234u);
    Writer writer(block, true);
    memory::ResourceBudget account(1U << 20);
    const auto file = root / "regional";
    std::shared_ptr<const storage::PackedFrame> index;
    for (const auto budget : {0U, 1U << 20}) {
        for (unsigned keep : {0U, 3U, 10U}) {
            fs::remove(file);
            unsigned requested = 0;
            const auto store = [&](bool finish) {
                return writer.writeBands(file, source.size(), 0, index, [&](const auto& append) {
                    return append({source.data(), block + 17}) &&
                        append({source.data() + block + 17, source.size() - block - 17}) && finish;
                }, {}, [&](std::size_t n) { return account.tryReserve(++requested <= keep ? n : 0); });
            };
            require(store(false) == Result::Declined && !index && !account.used() && !fs::exists(file));
            requested = 0;
            require(store(true) == Result::Stored && index && index->regions);
            require(index->regions->prefix.size() == keep && account.used() == index->residentBytes());
            require(index->residentBytes() + index->spillBytes() == index->offsets.back());
            require(keep == 10 ? !fs::exists(file) : fs::file_size(file) == index->spillBytes());
            constexpr auto strip = 2071;
            detail::StageProfile profile;
            detail::StageScope scope({&profile, detail::Stage::Other});
            storage::FrameTileReader reader({{file, {}, index}}, source.size(), strip, budget);
            require(reader.bufferedBytes() <= budget);
            storage::FrameTileReader::Scratch scratch;
            PixelStorage restored(source.size());
            const auto before = account.used();
            for (std::size_t i = 0; i < source.size(); i += strip) {
                const auto size = std::min<std::size_t>(strip, source.size() - i);
                require(reader.read(0, i, {restored.data() + i, size}, scratch));
                if (keep && i == 2 * strip) require(account.used() < before);
            }
            require(!account.used() && !std::memcmp(source.data(), restored.data(), source.size() * sizeof(float)));
            require(profile.io.releasedRegionBytes == before);
            if (budget) {
                // The entire on-disk suffix fits in one encoded read. Its
                // offset is independent of the number of retained blocks.
                require(profile.io.readCalls == (keep == 10 ? 0U : 1U));
                require(profile.io.readBytes == index->spillBytes());
            }
        }
    }
}

void archive() {
    using storage::PackedFrame;
    constexpr auto block = PackedFrame::samplesPerBlock;
    const auto root = fs::temp_directory_path() /
        ("photon-archive-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    require(fs::create_directory(root));
    struct Cleanup { fs::path dir; ~Cleanup() { std::error_code ec; fs::remove_all(dir, ec); } } cleanup{root};
    rawArchive(root);
    nativeRows();
    sharedWindow(root);
    regionCache(root);
    std::mt19937 random(10101);
    PixelStorage data(block * 3 + 1500);
    for (std::size_t i = 0; i < data.size(); ++i) {
        std::uint32_t bits = random();
        if (i < block || i >= 2 * block) {
            if ((i & 3) == 3) bits = std::array<std::uint32_t, 4>{0, 0x3f7fffff, 0x3f800000, 0x3f800001}[(i/4+1) % 4];
            else bits = (i/4+1) % 4 ? (0x44000000 | (bits & 0xffffff)) : 0;
        }
        data[i] = std::bit_cast<float>(bits);
    }
    // Exercise patches with all exceptional lanes, an exceptional reference
    // color, hidden pixels, signed zero and alpha not representable in 2 bits.
    data[0] = -0.F;
    data[1] = std::bit_cast<float>(0x7fc01234u);
    data[3] = .3F;
    std::copy_n(data.data() + block, 1024, data.data() + 4096);
    data[128*4] = 200000.F;
    std::vector<char> encoded(block * sizeof(float));
    PixelStorage actual(block);
    for (unsigned length : {1, 17, 1023, 1024, 1025, 4096, 8191, int(block)}) {
        for (bool raw : {false, true}) for (unsigned start : {0U, unsigned(block)}) {
            const auto n = PackedFrame::encode({data.data()+start, length}, encoded, raw);
            require(n && n <= length * sizeof(float));
            require(PackedFrame::decode({encoded.data(), n}, {actual.data(), length}));
            require(std::memcmp(data.data()+start, actual.data(), length * sizeof(float)) == 0);
            if (n != length * sizeof(float)) {
                require(!PackedFrame::decode({encoded.data(), n-1}, {actual.data(), length}));
                require(!PackedFrame::decode({encoded.data(), n+1}, {actual.data(), length}));
            }
        }
    }
    std::shared_ptr<const PackedFrame> index;
    storage::SpillWriter writer;
    // Camera-like coverage around one, changing exponents, hidden colors,
    // signed zero, and an arbitrary NaN payload. The second patch exercises
    // compact tags, as well as the literal and transparent escapes.
    PixelStorage camera(block);
    for (unsigned j = 0; j < block / 4; ++j) {
        unsigned tag = j % 256;
        if (tag == 32 || tag == 128 || tag == 224) tag = 13 * 8 + 6;
        for (unsigned c = 0, d = tag / 8; c < 3; ++c, d /= 3)
            camera[j*4+c] = std::bit_cast<float>(std::uint32_t(((59 + d % 3) << 24) | (random() & 0xffffff)));
        camera[j*4+3] = std::bit_cast<float>(0x3f800000u - 6 + (tag % 8));
    }
    const std::size_t last = 2 * 1024 - 4;
    std::fill_n(camera.data() + last - 4, 4, 0.F);
    camera[last] = -0.F;
    camera[last+3] = std::bit_cast<float>(0x7fc0abcdU);
    const auto used = PackedFrame::encode(camera, encoded);
    require(used < camera.size() / 4 * 11);
    require(PackedFrame::decode({encoded.data(), used}, actual));
    require(!std::memcmp(camera.data(), actual.data(), camera.size() * sizeof(float)));
    require(!PackedFrame::decode({encoded.data(), used - 1}, actual));
    auto copy = camera;
    require(!writer.packForReuse(std::move(copy), used - 1) && copy.empty());
    copy = camera;
    const auto reuse = writer.packForReuse(std::move(copy), used);
    require(copy.empty() && reuse && reuse->resident.size() == used);
    storage::FrameTileReader readCamera({{{}, {}, reuse}}, block, block, 0);
    require(readCamera.read(0, 0, actual));
    require(!std::memcmp(camera.data(), actual.data(), camera.size() * sizeof(float)));
    require(writer.write(root/"pixels", PixelStorage(data), index));
    require(index && index->offsets.size() == 5 && index->offsets.back() == fs::file_size(root/"pixels"));
    using namespace storage;
    std::shared_ptr<const PackedFrame> ram, small;
    std::size_t charged = 0;
    require(writer.write(root/"memory", PixelStorage(data), ram, [&](std::size_t bytes) {
        charged = bytes;
        return true;
    }));
    require(ram && !fs::exists(root/"memory") && charged == ram->resident.size() && charged == index->offsets.back());
    require(SpillWriter(4096).write(root/"small", PixelStorage(data), small, [](auto) { return false; }));
    require(small && small->resident.empty() && small->blockSamples == 4096);
    const std::vector<FrameSource> planes = {{root/"small", {}, small}, {root/"pixels", {}, index}, {{}, {}, ram}};
    FrameTileReader::Scratch scratch;
    for (auto budget : {0U, 6U << 20, 16U << 20}) {
        FrameTileReader mixed(planes, data.size(), 512, budget, AccessPlan::forMedium(Medium::Network));
        require(mixed.bufferedBytes() <= budget);
        for (std::size_t start : {block - 7, block * 2 + 33, block / 2, std::size_t(0)}) {
            for (std::size_t frame = 0; frame < planes.size(); ++frame) {
                require(mixed.read(frame, start, actual, scratch));
                require(!std::memcmp(actual.data(), data.data() + start, actual.size() * sizeof(float)));
            }
        }
    }
    auto invalid = std::make_shared<PackedFrame>(*ram);
    invalid->resident.pop_back();
    FrameTileReader malformed({{{}, {}, invalid}}, data.size(), 128, 0);
    require(!malformed.read(0, 0, actual));
    invalid->blockSamples = 0;
    require(!malformed.read(0, 0, actual));
    for (auto medium : {Medium::Local, Medium::Network, Medium::Rotating}) {
        detail::StageProfile profile;
        detail::StageScope scope({&profile, detail::Stage::Other});
        FrameTileReader reader({planes[1]}, data.size(), block, 8U << 20, AccessPlan::forMedium(medium));
        require(reader.bufferedBytes() <= 8U << 20);
        for (std::size_t first = 0; first < data.size(); first += block) {
            const auto n = std::min(data.size() - first, block);
            require(reader.read(0, first, {actual.data(), n}, scratch));
            require(!std::memcmp(actual.data(), data.data() + first, n * sizeof(float)));
        }
        require(profile.io.readBytes == charged);
        require(medium == Medium::Local ? profile.io.readCalls == 4 : profile.io.readCalls < 4);
    }
    for (auto budget : {0U, 65536U, 4U << 20}) {
        storage::FrameTileReader reader({{root/"pixels", {}, index}}, data.size(), 128, budget);
        require(reader.bufferedBytes() <= budget);
        if (budget < block * sizeof(float)) require(!reader.bufferedBytes());
        for (std::size_t i = 0; i < 128; ++i) {
            const auto start = std::size_t(random() % data.size());
            const auto size = std::min<std::size_t>(1 + random() % (2 * block), data.size() - start);
            actual.resize(size);
            require(reader.read(0, start, actual));
            require(!std::memcmp(actual.data(), data.data() + start, size * sizeof(float)));
        }
    }
    fs::resize_file(root/"pixels", index->offsets.back()-1);
    storage::FrameTileReader broken({{root/"pixels", {}, index}}, data.size(), 128, 4U << 20);
    require(!broken.read(0, data.size()-1, {actual.data(), 1}));
}

void pipeline() {
    const auto caller = std::this_thread::get_id();
    for (bool overlap : {false, true}) for (unsigned failure : {0, 1, 2, 3}) {
        runtime::TilePlan plan{{37, 8}, 1, overlap};
        std::size_t next = 0;
        std::atomic<int> active{0};
        try {
            const bool ok = runtime::runTiles(plan,
                [&](image::Strip strip, PixelStorage& data) {
                    ++active;
                    data.assign(strip.pixels, float(strip.first));
                    --active;
                    if (failure == 3 && strip.first == 16) throw 3;
                    return !(failure == 1 && strip.first == 16);
                },
                [&](image::Strip strip, const PixelStorage& values) {
                    require(caller == std::this_thread::get_id() && values.size() == strip.pixels);
                    require(strip.first == next && values.front() == float(strip.first));
                },
                [&](image::Strip strip) {
                    require(active == 0 && caller == std::this_thread::get_id());
                    if (failure == 2 && strip.first == 8) throw 2;
                    next += strip.pixels;
                });
            require((failure == 0 && ok && next == 37) || (failure == 1 && !ok && next == 16));
        } catch (int reason) { require(unsigned(reason) == failure && reason >= 2 && active == 0); }
    }
    for (auto cap : {1U, 2U, 8U}) {
        const auto plan = runtime::TilePlan::make(1000, 500, 4, 19, 16U << 20, cap, true);
        require(plan.strips.pixels * 19 * 16 * (plan.prefetch ? 2 : 1) <= (16U << 20));
        require(plan.readers + unsigned(plan.prefetch) <= cap);
    }
}
} // namespace
int main() { computeDispatch(); geometry(); accounting(); compactLights(); resourcePlanning(); storageWindows(); archive(); pipeline(); }
