#include "../../engine/src/WeightedQuantile.hpp"
#include "photonstack/Platform/ExclusiveRename.hpp"
#include "photonstack/GeneralizedStretch.hpp"
#include "photonstack/Histogram.hpp"
#include "photonstack/NoiseReducer.hpp"
#include "photonstack/Platform/System.hpp"
#include "photonstack/ProcessingTask.h"
#include "photonstack/Storage/FrameTileReader.hpp"
#include "photonstack/WorkerPool.hpp"
#include "photonstack/WorkingMemory.hpp"
#include <array>
#include <chrono>
#include <cmath>
#include <fstream>
#include <stdexcept>
#include <vector>

using namespace photonstack;
namespace fs = std::filesystem;
void require(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

int main() {
    require(detail::workerTopology().logical >= 1, "CPU topology");
    require(platform::threadCPU() >= 0, "CPU time");
    (void)platform::residentBytes();
    (void)platform::peakResidentBytes();
    (void)detail::workingMemoryBudget();
    (void)photonstack_optional_memory_bytes_v1();
    constexpr uint64_t gib = 1ULL << 30;
    const auto serial = photonstack_image_admission_v1(0, 0, 6, 0);
    require(serial.admitted && !serial.optionalBytes, "serial fallback");
    require(!photonstack_image_admission_v1(gib, 0, 6, 1).admitted, "pressure blocks second image");
    require(!photonstack_image_admission_v1(2 * gib, 3 * gib, 6, 1).admitted, "shrinking live budget");
    require(!photonstack_image_admission_v1(UINT64_MAX, 0, 0, 0).admitted, "no slots");
    uint64_t reserved = 0;
    for (unsigned active = 0; active < 4; ++active) {
        auto grant = photonstack_image_admission_v1(8 * gib, reserved, 4, active);
        require(grant.admitted && grant.optionalBytes == 2 * gib, "fair share");
        reserved += grant.optionalBytes;
    }
    require(!photonstack_image_admission_v1(16 * gib, reserved, 4, 4).admitted, "core limit");

    PhotonStackTaskOptions options{};
    auto task = photonstack_describe_task_v1("deep-sky", options);
    require(task.output == PHOTONSTACK_WORKFLOW_OWNED && task.work == PHOTONSTACK_INTERACTIVE &&
            !task.pauseAtCheckpoints, "schema query");
    options.recipe = options.outputDirectory = 1;
    task = photonstack_describe_task_v1("deep-sky", options);
    require(task.work == PHOTONSTACK_SEQUENCE && task.pauseAtCheckpoints, "deep sky task");
    require(photonstack_describe_task_v1("review-preview", {}).output == PHOTONSTACK_CREATE_ONLY, "preview policy");

    ImageBuffer image;
    image.width = image.height = 32;
    image.pixels.resize(image.sampleCount(), .25f);
    for (std::size_t i = 3; i < image.sampleCount(); i += 4) image.pixels[i] = 1;
    const auto filtered = NoiseReducer{}.reduce(image);
    require(filtered.ok, "denoise");
    const auto histogram = Histogram{}.luminance(filtered.image);
    require(histogram.ok && std::abs(histogram.mean - .25f) < 1e-6f, "constant image");
    GeneralizedStretchOptions stretch;
    stretch.logStretch = 0;
    require(GeneralizedStretchCurve(stretch).evaluate(.25) == .25, "identity stretch");

    // With two samples the weighted median is (a + 65535*b) / 65536.
    // Rounding the interpolation product separately loses the entire residual.
    struct Sample { float value, weight; };
    std::vector<Sample> weighted{{-0x1.fffdfeP-1F, 1.F}, {0x1.fffffeP-17F, 65535.F}};
    require(detail::weightedSampleQuantile(weighted, .5) == 0x1p-56F, "weighted median cancellation");

    const auto root = fs::temp_directory_path() /
        ("photonstack-portable-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    require(fs::create_directory(root), "temporary directory");
    struct Cleanup {
        fs::path root;
        ~Cleanup() { std::error_code ec; fs::remove_all(root, ec); }
    } cleanup{root};
    const auto staging = root / "temporary";
    const auto product = root / "product";
    require(fs::create_directory(staging), "staging directory");
    platform::renameExclusive(staging, product, "first publish");
    require(fs::create_directory(staging), "second staging directory");
    bool rejected = false;
    try { platform::renameExclusive(staging, product, "second publish"); }
    catch (const std::system_error&) { rejected = true; }
    require(rejected && fs::is_directory(staging) && fs::is_directory(product), "no overwrite");
    const auto path = root / fs::path(u8"frame \u661f.bin");
    constexpr std::array<float, 6> samples{0, 2, -1, 3, 5, 6};
    std::ofstream stream(path, std::ios::binary);
    stream.write(reinterpret_cast<const char*>(samples.data()), sizeof(samples));
    stream.close();
    require(bool(stream), "write sample file");
    storage::FrameTileReader reader({{path, {}}}, samples.size(), 2, 128);
    std::array<float, 2> tile{};
    require(reader.read(0, 3, tile) && tile[0] == 3 && tile[1] == 5, "offset read");
    require(reader.read(0, 1, tile) && tile[0] == 2 && tile[1] == -1, "backward read");
}
