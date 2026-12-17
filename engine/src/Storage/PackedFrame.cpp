#include "photonstack/Storage/PackedFrame.hpp"
#include "photonstack/StageProfile.hpp"
#include <algorithm>
#include <bit>
#include <cstring>
#include <fstream>
#include <limits>

namespace photonstack::storage {
namespace {
// Within a patch most colors have the same top byte as a nearby sample.
// Store the remaining 24 bits per channel verbatim. Two bits distinguish
// zero and the three representable coverages around one. A side table
// replaces the high bytes and the entire alpha for every other case.
constexpr std::size_t pixels = 256;
constexpr std::size_t samples = pixels * 4;
constexpr std::size_t rawBytes = samples * sizeof(float);
constexpr std::size_t header = 4, colors = 9 * pixels, masks = pixels / 4;
constexpr std::size_t payload = header + colors + masks;
constexpr unsigned maxExceptions = (rawBytes - payload - 1) / 8;
constexpr std::uint32_t firstAlpha = 0x3f7fffff;
static_assert(std::numeric_limits<float>::is_iec559 && sizeof(float) == 4);
static_assert(maxExceptions < 255);

template<class T> void store(char* p, T x) { std::memcpy(p, &x, sizeof(T)); }
template<class T> T load(const char* p) {
    T x;
    std::memcpy(&x, p, sizeof(T));
    return x;
}
std::uint32_t high(std::uint32_t r, std::uint32_t g, std::uint32_t b) {
    return (r >> 24) | ((g >> 16) & 0xff00u) | ((b >> 8) & 0xff0000u);
}

std::size_t encodePatch(const float* src, char* dst) {
    const auto key = [&](unsigned pixel) {
        const auto* value = src + 4 * pixel;
        return high(std::bit_cast<std::uint32_t>(value[0]), std::bit_cast<std::uint32_t>(value[1]),
                    std::bit_cast<std::uint32_t>(value[2]));
    };
    const auto left = key(32), middle = key(128), right = key(224);
    const auto top = left == right ? left : middle;
    unsigned exceptions = 0;
    for (unsigned i = 0; i < pixels; i += 16) {
        std::uint32_t coverage = 0;
        for (unsigned j = i; j < i + 16; ++j) {
            const auto r = std::bit_cast<std::uint32_t>(src[4*j]);
            const auto g = std::bit_cast<std::uint32_t>(src[4*j+1]);
            const auto b = std::bit_cast<std::uint32_t>(src[4*j+2]);
            const auto a = std::bit_cast<std::uint32_t>(src[4*j+3]);
            const auto word = std::uint64_t(r & 0xffffffu) | (std::uint64_t(g & 0xffffffu) << 24) |
                              (std::uint64_t(b) << 48);
            store(dst + header + 9*j, word);
            store(dst + header + 9*j + 8, std::uint8_t(b >> 16));
            const auto rgb = high(r,g,b);
            const auto code = a == 0 ? 3u : a - firstAlpha;
            coverage |= (code & 3) << (2 * (j - i));
            if (rgb != (a == 0 ? 0 : top) || (a && code > 2)) {
                if (exceptions == maxExceptions) return 0;
                auto* entry = dst + payload + 8 * exceptions++;
                store(entry, rgb | (j << 24));
                store(entry + 4, a);
            }
        }
        store(dst + header + colors + i/4, coverage);
    }
    store(dst, top | (exceptions << 24));
    return payload + exceptions * 8;
}

void unpack(float* dst, std::uint32_t top, std::uint32_t a, std::uint64_t rgb, std::uint8_t blue) {
    dst[0] = std::bit_cast<float>((top << 24) | (std::uint32_t(rgb) & 0xffffffu));
    dst[1] = std::bit_cast<float>(((top & 0xff00u) << 16) | (std::uint32_t(rgb >> 24) & 0xffffffu));
    dst[2] = std::bit_cast<float>(((top & 0xff0000u) << 8) | (std::uint32_t(blue) << 16) | std::uint32_t(rgb >> 48));
    dst[3] = std::bit_cast<float>(a);
}
} // namespace

std::size_t PackedFrame::encode(std::span<const float> input, std::span<char> output) {
    const auto size = input.size_bytes();
    if (input.size() > samplesPerBlock || size > output.size() || !size) return 0;
    std::size_t offset = 0, i = 0;
    for (; i + samples <= input.size(); i += samples) {
        if (size - offset < rawBytes) break;
        const auto encoded = encodePatch(input.data() + i, output.data() + offset);
        if (encoded) {
            offset += encoded;
        } else {
            if (size - offset < rawBytes + header) break;
            store(output.data() + offset, UINT32_MAX);
            std::memcpy(output.data() + offset + header, input.data() + i, rawBytes);
            offset += rawBytes + header;
        }
    }
    if (i + samples <= input.size() || offset >= i * sizeof(float)) {
        // High-entropy blocks bypass packing, with no header or expansion.
        std::memcpy(output.data(), input.data(), size);
        return size;
    }
    const auto tail = input.subspan(i);
    if (!tail.empty()) std::memcpy(output.data() + offset, tail.data(), tail.size_bytes());
    return offset + tail.size_bytes();
}

bool PackedFrame::decode(std::span<const char> input, std::span<float> output) {
    if (output.empty() || output.size() > samplesPerBlock || input.size() > output.size_bytes()) return false;
    if (input.size() == output.size_bytes()) {
        std::memcpy(output.data(), input.data(), input.size());
        return true;
    }
    while (output.size() >= samples) {
        if (input.size() < payload) return false;
        const auto* src = input.data();
        const auto top = load<std::uint32_t>(src);
        if (top == UINT32_MAX) {
            if (input.size() < rawBytes + header) return false;
            std::memcpy(output.data(), src + header, rawBytes);
            input = input.subspan(rawBytes + header);
            output = output.subspan(samples);
            continue;
        }
        const auto count = top >> 24;
        if (count > maxExceptions || input.size() < payload + count * 8) return false;
        const auto emit = [&](unsigned j, std::uint32_t rgb, std::uint32_t alpha) {
            const auto* part = src + header + j * 9;
            unpack(output.data() + j * 4, rgb, alpha, load<std::uint64_t>(part), load<std::uint8_t>(part + 8));
        };
        for (unsigned i = 0; i < pixels; i += 16) {
            auto mask = load<std::uint32_t>(src + header + colors + i/4);
            for (unsigned j = i; j < i + 16; ++j, mask >>= 2) {
                const auto code = mask & 3;
                emit(j, code == 3 ? 0 : top, code == 3 ? 0 : code + firstAlpha);
            }
        }
        for (unsigned j = 0; j < count; ++j) {
            const auto* entry = src + payload + 8*j;
            const auto tag = load<std::uint32_t>(entry);
            emit(tag >> 24, tag, load<std::uint32_t>(entry + 4));
        }
        input = input.subspan(payload + count * 8);
        output = output.subspan(samples);
    }
    if (input.size() != output.size_bytes()) return false;
    if (!input.empty()) std::memcpy(output.data(), input.data(), input.size());
    return true;
}

bool SpillWriter::write(const std::filesystem::path& path, PixelStorage&& pixels,
                        std::shared_ptr<const PackedFrame>& index) {
    const detail::StageScope pack(detail::Stage::CachePack);
    index.reset();
    const auto block = PackedFrame::samplesPerBlock;
    if (pixels.size() < block) return writeRaw(path, pixels);
    std::unique_ptr<char[]> scratch;
    std::shared_ptr<PackedFrame> table;
    // Allocate everything before consuming the first pixel. A packed block
    // never expands, so the write cursor cannot reach the next unread block.
    try {
        scratch = std::make_unique_for_overwrite<char[]>(block * sizeof(float));
        table = std::make_shared<PackedFrame>();
        table->offsets.reserve(2 + (pixels.size() - 1) / block);
    } catch (const std::bad_alloc&) {
        return writeRaw(path, pixels);
    }
    table->offsets.push_back(0);
    auto pending = std::span<const float>(pixels);
    auto* bytes = reinterpret_cast<char*>(pixels.data());
    while (!pending.empty()) {
        const auto n = std::min(pending.size(), block);
        const auto offset = table->offsets.back();
        const auto used = PackedFrame::encode(pending.first(n), {scratch.get(), block * sizeof(float)});
        if (!used) return false;
        std::memcpy(bytes + offset, scratch.get(), used);
        table->offsets.push_back(offset + used);
        pending = pending.subspan(n);
    }
    const auto length = table->offsets.back();
    if (!writeBytes(path, bytes, length)) return false;
    if (length < pixels.size() * sizeof(float)) index = std::move(table);
    return true;
}

bool SpillWriter::writeRaw(const std::filesystem::path& path, std::span<const float> pixels) {
    return writeBytes(path, reinterpret_cast<const char*>(pixels.data()), pixels.size_bytes());
}

bool SpillWriter::writeBytes(const std::filesystem::path& path, const char* bytes, std::size_t length) {
    std::unique_lock lock(mutex_, std::defer_lock);
    {
        const detail::StageScope waiting(detail::Stage::CacheWait);
        lock.lock();
    }
    const detail::StageScope writing(detail::Stage::CacheWrite);
    std::ofstream file(path, std::ios::binary | std::ios::trunc);
    if (!file) return false;
    constexpr std::size_t chunk = 8U << 20;
    for (std::size_t pos = 0; pos < length; pos += chunk)
        if (!file.write(bytes + pos, std::streamsize(std::min(chunk, length - pos)))) return false;
    file.close();
    return bool(file);
}
} // namespace photonstack::storage
