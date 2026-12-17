#include "photonstack/Storage/FrameTileReader.hpp"
#include <algorithm>
#include "photonstack/StageProfile.hpp"
#include <cstring>
#include <fstream>
#include <limits>
#include <stdexcept>
#include <utility>
#if defined(__unix__) || defined(__APPLE__)
#include <cerrno>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>
#endif

namespace photonstack::storage {
namespace {
// Avoid the full stage profiler's mutex and CPU sampling in the inner
// block loop. Only benchmark runs pay for a clock read or atomic increment.
struct File {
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
#if defined(__unix__) || defined(__APPLE__)
    int handle = -1;
    ~File() { if (handle >= 0) ::close(handle); }
    bool open(const std::filesystem::path& path, bool many) {
        handle = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
#ifdef __APPLE__
        if (handle >= 0 && many) ::fcntl(handle, F_RDAHEAD, 0);
#else
        (void)many;
#endif
        return handle >= 0;
    }
    bool transfer(std::size_t offset, char* to, std::size_t bytes) {
        std::size_t done = 0;
        while (done < bytes) {
            const auto n = ::pread(handle, to + done, std::min<std::size_t>(bytes - done, 1U << 30),
                                   static_cast<off_t>(offset + done));
            if (n > 0) done += std::size_t(n);
            else if (n != -1 || errno != EINTR) return false;
        }
        return true;
    }
#else
    std::ifstream stream;
    bool open(const std::filesystem::path& path, bool) {
        stream.open(path, std::ios::binary);
        return bool(stream);
    }
    bool transfer(std::size_t offset, char* to, std::size_t bytes) {
        return bool(stream.seekg(std::streamoff(offset)).read(to, std::streamsize(bytes)));
    }
#endif
};

std::size_t openLimit() {
#if defined(__unix__) || defined(__APPLE__)
    struct rlimit limit{};
    if (getrlimit(RLIMIT_NOFILE, &limit) == 0)
        return limit.rlim_cur > 64 ? limit.rlim_cur - 64 : limit.rlim_cur / 2;
#endif
    return 128;
}
} // namespace

struct FrameTileReader::Impl {
    struct Window {
        std::unique_ptr<File> file;
        std::size_t first = 0, bytes = 0;
        char* data = nullptr;
    };
    std::vector<FrameSource> sources;
    std::size_t samples, windowBytes = 0, allocated = 0;
    std::unique_ptr<float[]> buffer;
    std::vector<Window> windows;

    Impl(std::vector<FrameSource> frames, std::size_t length, std::size_t strip, std::size_t budget)
        : sources(std::move(frames)), samples(length), windows(sources.size()) {
        if (!samples || !strip || strip > samples || samples > std::numeric_limits<std::size_t>::max() / sizeof(float)
            || samples > std::numeric_limits<std::int64_t>::max() / sizeof(float))
            throw std::invalid_argument("Invalid frame geometry");
        const auto diskCount = std::count_if(sources.begin(), sources.end(), [](auto& f) { return !f.resident; });
        if (!diskCount) return;
        const auto bytes = strip * sizeof(float);
        // Read adjacent strips together on long sequences, and avoid one
        // system call per pixel on very small tiles. Never grow past budget.
        const bool packed = std::any_of(sources.begin(), sources.end(), [](auto& f) { return bool(f.packed); });
        constexpr auto blockSize = PackedFrame::samplesPerBlock * sizeof(float);
        if (packed || bytes < 16384 || sources.size() >= 64) {
            const std::size_t limit = bytes < 16384 ? 256U << 10 : 2U << 20;
            const auto capacity = std::min({limit, budget / diskCount, samples * sizeof(float)});
            if (packed && budget / diskCount >= blockSize) windowBytes = blockSize;
            else if (capacity / bytes >= 2) windowBytes = capacity / bytes * bytes;
            if (windowBytes) {
                allocated = windowBytes * diskCount;
                try { buffer = std::make_unique_for_overwrite<float[]>(allocated / sizeof(float)); }
                catch (const std::bad_alloc&) { allocated = windowBytes = 0; }
            }
        }
        auto remaining = openLimit();
        std::size_t slot = 0;
        for (std::size_t i = 0; i < sources.size(); ++i) {
            if (sources[i].resident) continue;
            auto& window = windows[i];
            if (windowBytes) window.data = reinterpret_cast<char*>(buffer.get()) + slot++ * windowBytes;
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
                                 std::size_t stripSamples, std::size_t budget)
    : impl_(std::make_unique<Impl>(std::move(frames), samples, stripSamples, budget)) {}
FrameTileReader::~FrameTileReader() = default;
std::size_t FrameTileReader::bufferedBytes() const { return impl_->allocated; }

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
    File temporary;
    if (!window.file) {
        if (!temporary.open(source.path, state.sources.size() >= 64)) return false;
        if (auto* p = detail::currentStage.profile) ++p->io.reopenedFiles;
    }
    auto& file = window.file ? *window.file : temporary;
    if (source.packed) {
        const auto& offsets = source.packed->offsets;
        constexpr auto block = PackedFrame::samplesPerBlock;
        if (offsets.size() != 2 + (state.samples - 1) / block || offsets.front() != 0) return false;
        // The retained window is optional. Under pressure the reader can
        // still serve a strip with one transient block per active worker.
        const bool buffered = state.windowBytes >= block * sizeof(float);
        float* decoded = nullptr;
        if (buffered) decoded = reinterpret_cast<float*>(window.data);
        else {
            if (!scratch.decoded) scratch.decoded = std::make_unique_for_overwrite<float[]>(block);
            decoded = scratch.decoded.get();
        }
        auto& encoded = scratch.encoded;
        while (!destination.empty()) {
            const auto index = first / block;
            const auto start = index * block;
            const auto samples = std::min(block, state.samples - start);
            if (window.first != start * sizeof(float) || !window.bytes) {
                window.bytes = 0;
                if (offsets[index + 1] <= offsets[index] || offsets[index + 1] > state.samples * sizeof(float))
                    return false;
                const auto length = offsets[index + 1] - offsets[index];
                if (length > samples * sizeof(float)) return false;
                if (!encoded) encoded = std::make_unique_for_overwrite<char[]>(block * sizeof(float));
                if (!file.read(offsets[index], encoded.get(), length)) return false;
                auto* profile = detail::currentStage.profile;
                const auto startDecode = profile ? File::Clock::now() : File::Clock::time_point{};
                if (!PackedFrame::decode({encoded.get(), length}, {decoded, samples})) return false;
                if (profile) profile->io.unpackNanos += File::nanos(startDecode);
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
        return file.read(offset, reinterpret_cast<char*>(destination.data()), bytes);
    window.bytes = 0;
    const auto length = std::min(state.windowBytes, state.samples * sizeof(float) - offset);
    if (!file.read(offset, window.data, length)) return false;
    window.first = offset;
    window.bytes = length;
    std::memcpy(destination.data(), window.data, bytes);
    return true;
}

} // namespace photonstack::storage
