#include "photonstack/Core/TileLayout.hpp"
#include "photonstack/Runtime/FrameResources.hpp"
#include "photonstack/Runtime/TilePipeline.hpp"
#include "photonstack/Storage/FrameTileReader.hpp"
#include <atomic>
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
int main() { geometry(); accounting(); storageWindows(); pipeline(); }
