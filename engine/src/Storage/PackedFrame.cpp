#include "photonstack/Storage/PackedFrame.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/ParallelRanges.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <optional>
#include <bit>
#if defined(__aarch64__) && defined(__LITTLE_ENDIAN__)
#include <arm_neon.h>
#endif
#include <array>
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
// Demosaiced camera data often crosses a high-byte boundary or has a
// coverage a few ULPs below one. In dense patches code 3 consumes the next
// tag, without storing a pixel index. 27 RGB offsets x 8 exact alpha values
// fit in one byte. Other values carry all seven missing bytes literally.
constexpr unsigned denseMarker = 254;
constexpr std::uint32_t alphaBase = 0x3f800000 - 6;
constexpr unsigned transparent = 216, literal = 255;
static_assert(std::numeric_limits<float>::is_iec559 && sizeof(float) == 4);
static_assert(maxExceptions < denseMarker);

template<class T> void store(char* p, T x) { std::memcpy(p, &x, sizeof(T)); }
template<class T> T load(const char* p) {
    T x;
    std::memcpy(&x, p, sizeof(T));
    return x;
}
std::uint32_t high(std::uint32_t r, std::uint32_t g, std::uint32_t b) {
    return (r >> 24) | ((g >> 16) & 0xff00u) | ((b >> 8) & 0xff0000u);
}

// Demosaiced RAW has correlated colour channels. Predict the green bits
// and both colour differences from the preceding pixel. All operations
// wrap modulo 2^32, including for negative, non-finite and hidden colours.
// Store the low 20/18/18 bits in seven bytes. The next two bits of each
// delta and the two coverage bits share a byte. The bias centres zero
// inside bucket 2, so opaque, low-contrast pixels all have high byte 0xaa.
// A bitmap says which other high bytes and corrections follow.
constexpr unsigned predictedMarker = 253, narrowMarker = 252, flatMarker = 251;
constexpr unsigned greenBits = 22, colorBits = 20;
constexpr std::uint32_t greenUnit = 1u << greenBits, colorUnit = 1u << colorBits;

constexpr unsigned defaultHigh = 0xaa, group = 32;
static_assert(pixels % group == 0);
constexpr auto maskOffset(unsigned n) { return header + 7 * n + 1; }
constexpr auto predictedBytes(unsigned n) { return maskOffset(n) + n / 8; }
// A wider two-byte tag covers the shoulders of stars. The remaining
// values preserve every high bit plus the original alpha literally.
constexpr unsigned wider = transparent + 1, wideTags = 9 * 11 * 11 * 8;
static_assert(wideTags <= (literal - wider) * 256);
constexpr std::uint32_t opaqueBase = 0x3f800000u - 2;
static_assert(maxExceptions < flatMarker);

// Only bitwise positive zero is padding. Hidden colours, negative zero
// and exceptional values are signal even when coverage is zero.
bool zeroGroup(const float* src) {
    static constexpr std::array<float, 4 * group> zeros{};
    return std::memcmp(src, zeros.data(), sizeof zeros) == 0;
}

// Sample a few runs across the random-access block. On noisy exposures
// too few high bytes can be omitted to cover the bitmap. Use the original
// fixed-width predictor there. This choice never affects pixel values.
bool preferNarrow(std::span<const float> input) {
    const auto patches = input.size() / samples;
    if (!patches || std::endian::native != std::endian::little) return false;
    const auto runs = std::min<std::size_t>(8, patches);
    unsigned hits = 0;
    for (std::size_t run = 0; run < runs; ++run) {
        const auto* src = input.data() + (run * patches / runs) * samples;
        for (unsigned j = 0; j < 32; ++j, src += 4) {
            const auto delta = [&](unsigned c) {
                return std::bit_cast<std::uint32_t>(src[c+4]) - std::bit_cast<std::uint32_t>(src[c]);
            };
            const auto g = delta(1);
            const auto dg = g + greenUnit / 8;
            const auto dr = delta(0) - g + colorUnit / 8, db = delta(2) - g + colorUnit / 8;
            hits += ((dg >> 20) | ((dr | db) >> 18) |
                     (std::bit_cast<std::uint32_t>(src[7]) ^ 0x3f800000u)) == 0;
        }
    }
    return hits >= runs * 6;
}

template<bool narrow>
std::size_t encodePredicted(const float* src, char* dst, unsigned width = pixels) {
    unsigned first = 0, end = width;
    if (std::bit_cast<std::uint32_t>(src[3]) == 0)
        while (first + group < end && zeroGroup(src + first * 4)) first += group;
    if (std::bit_cast<std::uint32_t>(src[width * 4 - 1]) == 0)
        while (first + group < end && zeroGroup(src + (end - group) * 4)) end -= group;
    src += first * 4;
    const auto n = end - first;
    constexpr auto greenBias = narrow ? greenUnit * 5 / 8 : greenUnit / 2;
    constexpr auto colorBias = narrow ? colorUnit * 5 / 8 : colorUnit / 2;
    const auto bitmap = maskOffset(n);
    std::uint32_t mask = 0;
    std::size_t pos = narrow ? predictedBytes(n) : header + std::size_t(8) * n;
    std::uint32_t g = 0, r = 0, b = 0;
    for (unsigned j = 0; j < n; ++j) {
        const auto ng = std::bit_cast<std::uint32_t>(src[4*j+1]);
        const auto nr = std::bit_cast<std::uint32_t>(src[4*j]) - ng;
        const auto nb = std::bit_cast<std::uint32_t>(src[4*j+2]) - ng;
        const auto a = std::bit_cast<std::uint32_t>(src[4*j+3]);
        const auto dg = ng - g + greenBias;
        const auto dr = nr - r + colorBias, db = nb - b + colorBias;
        g = ng; r = nr; b = nb;
        const auto hg = (dg + greenUnit) >> greenBits;
        const auto hr = (dr + colorUnit) >> colorBits, hb = (db + colorUnit) >> colorBits;
        const auto code = a - opaqueBase;
        const bool common = ((dg >> greenBits) | ((dr | db) >> colorBits)) == 0 && code < 3;
        if (pos > payload - 12) return 0;
        if constexpr (narrow) {
            const auto highBits = (dg >> 20 & 3) | (dr >> 16 & 12) | (db >> 14 & 48) |
                                  ((common ? code : 3u) << 6);
            const bool extra = highBits != defaultHigh;
            mask = (mask >> 1) | (std::uint32_t(extra) << 31);
            if (j % group == group - 1) store(dst + bitmap + (j + 1 - group) / 8, mask);
            // The last overlapping store ends at a pad byte before the masks.
            store(dst + header + 7*j, (dg & 0xfffffu) | (std::uint64_t(dr & 0x3ffffu) << 20) |
                                      (std::uint64_t(db) << 38));
            store(dst + pos, std::uint8_t(highBits));
            pos += extra;
        } else {
            store(dst + header + 8*j, (dg & (greenUnit - 1)) |
                  (std::uint64_t(dr & (colorUnit - 1)) << 22) |
                  (std::uint64_t(db & (colorUnit - 1)) << 42) | (std::uint64_t(common ? code : 3) << 62));
        }
        if ((hg <= 2) & (hr <= 2) & (hb <= 2) & (a - alphaBase < 8)) {
            store(dst + pos, std::uint8_t(((hg * 3 + hr) * 3 + hb) * 8 + (a - alphaBase)));
            pos += !common;
        } else if (!a && hg == 1 && hr == 1 && hb == 1) {
            store(dst + pos++, std::uint8_t(transparent));
        } else {
            const auto x = (dg + greenUnit * 4) >> greenBits;
            const auto y = (dr + colorUnit * 5) >> colorBits, z = (db + colorUnit * 5) >> colorBits;
            if (x < 9 && y < 11 && z < 11 && a - alphaBase < 8) {
                const auto tag = ((x * 11 + y) * 11 + z) * 8 + (a - alphaBase);
                store(dst + pos++, std::uint8_t(wider + (tag >> 8)));
                store(dst + pos++, std::uint8_t(tag));
                continue;
            }
            store(dst + pos, std::uint8_t(literal));
            store(dst + pos + 1, std::uint16_t(hg));
            store(dst + pos + 3, std::uint16_t(hr));
            store(dst + pos + 5, std::uint16_t(hb));
            store(dst + pos + 7, a);
            pos += 11;
        }
    }
    if constexpr (narrow) dst[bitmap - 1] = 0;
    constexpr auto marker = narrow ? narrowMarker : predictedMarker;
    store(dst, std::uint32_t((marker << 24) | ((first / group) << 4) | ((width - end) / group)));
    return pos;
}

template<bool narrow>
std::size_t decodePredicted(std::span<const char> src, float* out, std::uint32_t layout, unsigned width = pixels) {
    static constexpr auto corrections = [] {
        std::array<std::array<std::uint32_t, 4>, transparent + 1> table{};
        for (unsigned k = 0; k < transparent; ++k) {
            const auto d = k / 8;
            table[k] = {(d / 9 - 1) * greenUnit, (d / 3 % 3 - 1) * colorUnit,
                        (d % 3 - 1) * colorUnit, alphaBase + k % 8};
        }
        return table;
    }();
    const auto first = (layout >> 4) * group, tail = (layout & 15) * group;
    if (first + tail >= width) return 0;
    const auto n = width - first - tail;
    constexpr auto greenBias = narrow ? greenUnit * 5 / 8 : greenUnit / 2;
    constexpr auto colorBias = narrow ? colorUnit * 5 / 8 : colorUnit / 2;
    const auto bitmap = maskOffset(n);
    std::size_t pos = narrow ? predictedBytes(n) : header + std::size_t(8) * n;
    if (pos > src.size()) return 0;
    if (first) std::fill_n(out, first * 4, 0.F);
    if (tail) std::fill_n(out + (width - tail) * 4, tail * 4, 0.F);
    out += first * 4;
    std::uint32_t g = 0, r = 0, b = 0, mask = 0;
    for (unsigned j = 0; j < n; ++j) {
        std::uint32_t code;
        if constexpr (narrow) {
            if (!(j % group)) mask = load<std::uint32_t>(src.data() + bitmap + j/8);
            const auto word = load<std::uint64_t>(src.data() + header + 7*j);
            const auto extra = mask & 1;
            mask >>= 1;
            pos += extra;
            if (pos > src.size()) return 0;
            // With no high byte the preceding byte is in bounds and ignored.
            const auto hi = load<std::uint8_t>(src.data() + pos - 1);
            const auto h = extra ? hi : defaultHigh;
            g += ((std::uint32_t(word) & 0xfffffu) | ((h & 3) << 20)) - greenBias;
            r += ((std::uint32_t(word >> 20) & 0x3ffffu) | ((h & 12) << 16)) - colorBias;
            b += ((std::uint32_t(word >> 38) & 0x3ffffu) | ((h & 48) << 14)) - colorBias;
            code = h >> 6;
        } else {
            const auto word = load<std::uint64_t>(src.data() + header + 8*j);
            g += (std::uint32_t(word) & (greenUnit - 1)) - greenBias;
            r += (std::uint32_t(word >> 22) & (colorUnit - 1)) - colorBias;
            b += (std::uint32_t(word >> 42) & (colorUnit - 1)) - colorBias;
            code = std::uint32_t(word >> 62);
        }
        auto a = opaqueBase + code;
        if (code == 3) {
            if (pos >= src.size()) return 0;
            const auto tag = load<std::uint8_t>(src.data() + pos++);
            if (tag <= transparent) {
                const auto& c = corrections[tag];
                g += c[0]; r += c[1]; b += c[2]; a = c[3];
            } else if (tag != literal) {
                if (pos >= src.size()) return 0;
                const auto wide = (tag - wider) * 256 + load<std::uint8_t>(src.data() + pos++);
                if (wide >= wideTags) return 0;
                const auto d = wide / 8;
                g += (d / 121 - 4) * greenUnit;
                r += (d / 11 % 11 - 5) * colorUnit;
                b += (d % 11 - 5) * colorUnit;
                a = alphaBase + wide % 8;
            } else {
                if (src.size() - pos < 10) return 0;
                g += (load<std::uint16_t>(src.data() + pos) - 1u) * greenUnit;
                r += (load<std::uint16_t>(src.data() + pos + 2) - 1u) * colorUnit;
                b += (load<std::uint16_t>(src.data() + pos + 4) - 1u) * colorUnit;
                a = load<std::uint32_t>(src.data() + pos + 6);
                pos += 10;
            }
        }
        out[4*j] = std::bit_cast<float>(r + g);
        out[4*j+1] = std::bit_cast<float>(g);
        out[4*j+2] = std::bit_cast<float>(b + g);
        out[4*j+3] = std::bit_cast<float>(a);
    }
    return pos;
}

template<bool dense>
std::size_t encodePatch(const float* src, char* dst) {
    const auto key = [&](unsigned pixel) {
        const auto* value = src + 4 * pixel;
        return high(std::bit_cast<std::uint32_t>(value[0]), std::bit_cast<std::uint32_t>(value[1]),
                    std::bit_cast<std::uint32_t>(value[2]));
    };
    const auto left = key(32), middle = key(128), right = key(224);
    const auto top = left == right ? left : middle;
    unsigned exceptions = 0;
    std::size_t length = payload;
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
            if constexpr (dense) {
                const bool common = rgb == top && code <= 2;
                coverage |= (common ? code : 3u) << (2 * (j - i));
                if (length > rawBytes - 8) return 0;
                // Subtract in the packed 24-bit domain. Carries are reversible.
                const auto delta = (rgb + 0x010101u - top) & 0xffffffu;
                const auto dr = delta & 255, dg = (delta >> 8) & 255, db = delta >> 16;
                if (dr <= 2 && dg <= 2 && db <= 2 && a - alphaBase < 8) {
                    store(dst + length, std::uint8_t(((db * 3 + dg) * 3 + dr) * 8 + (a - alphaBase)));
                    length += !common;
                } else if (!a && !rgb) {
                    store(dst + length++, std::uint8_t(transparent));
                } else {
                    store(dst + length, (rgb << 8) | literal);
                    store(dst + length + 4, a);
                    length += 8;
                }
            } else {
                coverage |= (code & 3) << (2 * (j - i));
                if (rgb != (a == 0 ? 0 : top) || (a && code > 2)) {
                    if (exceptions == maxExceptions) return 0;
                    auto* entry = dst + payload + 8 * exceptions++;
                    store(entry, rgb | (j << 24));
                    store(entry + 4, a);
                }
            }
        }
        store(dst + header + colors + i/4, coverage);
    }
    store(dst, top | ((dense ? denseMarker : exceptions) << 24));
    return dense ? length : payload + exceptions * 8;
}

void unpack(float* dst, std::uint32_t top, std::uint32_t a, const char* src) {
#if defined(__aarch64__) && defined(__LITTLE_ENDIAN__)
    // The mask bytes after the RGB plane cover the last unaligned load.
    const auto data = vld1q_u8(reinterpret_cast<const uint8_t*>(src));
    const auto t = vreinterpretq_u8_u32(vdupq_n_u32(top));
    const auto lo = vqtbl1q_u8(data, uint8x16_t{0,1,2,255, 3,4,5,255, 6,7,8,255, 255,255,255,255});
    const auto hi = vqtbl1q_u8(t, uint8x16_t{255,255,255,0, 255,255,255,1, 255,255,255,2, 255,255,255,255});
    const auto rgba = vsetq_lane_u32(a, vreinterpretq_u32_u8(vorrq_u8(lo, hi)), 3);
    vst1q_f32(dst, vreinterpretq_f32_u32(rgba));
#else
    const auto rgb = load<std::uint64_t>(src);
    const auto blue = load<std::uint8_t>(src + 8);
    dst[0] = std::bit_cast<float>((top << 24) | (std::uint32_t(rgb) & 0xffffffu));
    dst[1] = std::bit_cast<float>(((top & 0xff00u) << 16) | (std::uint32_t(rgb >> 24) & 0xffffffu));
    dst[2] = std::bit_cast<float>(((top & 0xff0000u) << 8) | (std::uint32_t(blue) << 16) | std::uint32_t(rgb >> 48));
    dst[3] = std::bit_cast<float>(a);
#endif
}

// Each worker has a disjoint block of scratch. Commit in input order only
// after all reads in the batch finish, so the destination may alias the source.
// Use the existing single-block footprint for non-RAW and small buffers.
struct BlockEncoder {
    using Batch = std::span<const std::span<const char>>;
    static constexpr std::size_t capacity = 32;
    std::size_t batch;
    bool raw;
    std::unique_ptr<char[]> scratch;
    std::array<std::size_t, capacity> lengths;

    BlockEncoder(PackedFrame& table, std::size_t block, std::size_t count, bool camera)
        : batch(1), raw(camera) {
        if (camera && count / block >= 12) {
            // Small aligned blocks can be packed in larger batches within
            // the same per-worker scratch bound. Avoid a barrier per row.
            const auto workers = std::min<std::size_t>(12, detail::rangeWorkerLimit);
            batch = std::min(capacity, workers * PackedFrame::samplesPerBlock / block);
        }
        table.blockSamples = block;
        table.offsets.reserve(2 + (count - 1) / block);
        table.offsets.push_back(0);
        scratch = std::make_unique_for_overwrite<char[]>(block * sizeof(float) * batch);
    }

    template<class Output>
    bool append(PackedFrame& table, std::span<const float> input, Output emit) {
        const auto block = table.blockSamples, stride = block * sizeof(float);
        while (!input.empty()) {
            const auto n = std::min(batch, 1 + (input.size() - 1) / block);
            const auto encode = [&](std::size_t i) {
                const auto source = input.subspan(i * block, std::min(block, input.size() - i * block));
                lengths[i] = PackedFrame::encode(source, {scratch.get() + i * stride, stride}, raw);
            };
            if (n == 1) encode(0);
            else detail::parallelRanges(n, 1, [&](std::size_t first, std::size_t last) {
                for (auto i = first; i < last; ++i) encode(i);
            });
            std::array<std::span<const char>, capacity> chunks;
            for (std::size_t i = 0; i < n; ++i) {
                if (!lengths[i]) return false;
                chunks[i] = {scratch.get() + i * stride, lengths[i]};
            }
            emit(Batch(chunks.data(), n));
            for (std::size_t i = 0; i < n; ++i)
                table.offsets.push_back(table.offsets.back() + lengths[i]);
            input = input.subspan(std::min(input.size(), block * n));
        }
        return true;
    }
};
} // namespace

std::size_t PackedFrame::encode(std::span<const float> input, std::span<char> output, bool raw) {
    const auto size = input.size_bytes();
    if (input.size() > samplesPerBlock || size > output.size() || !size) return 0;
    std::size_t offset = 0, i = 0;
    const bool narrow = raw && preferNarrow(input);
    bool dense = false;
    for (; i + samples <= input.size(); i += samples) {
        if (size - offset < rawBytes) break;
        auto* dst = output.data() + offset;
        if (raw) {
            const auto* src = input.data() + i;
            if (!std::memcmp(src, src + 4, rawBytes - 16)) {
                store(dst, std::uint32_t(flatMarker << 24));
                std::memcpy(dst + header, src, 16);
                offset += header + 16;
                continue;
            }
            if (const auto length = narrow ? encodePredicted<true>(src, dst) : encodePredicted<false>(src, dst)) {
                offset += length;
                continue;
            }
        }
        const auto encoded = dense ? encodePatch<true>(input.data() + i, dst) :
                                     encodePatch<false>(input.data() + i, dst);
        // The previous patch predicts the next one. Keep the sparse fast
        // path for uniform FITS planes and restart at each random-access block.
        dense = !encoded || encoded > payload + (dense ? 8 : 8 * 8);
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
    // Row-aligned blocks often end halfway through a 256-pixel patch.
    // A short predictive patch is unambiguous only when strictly smaller
    // than the literal tail. Leave a full patch of encoder workspace.
    if (raw && !tail.empty() && tail.size() % (4 * group) == 0 && size - offset >= rawBytes) {
        const auto n = encodePredicted<false>(tail.data(), output.data() + offset, unsigned(tail.size() / 4));
        if (n && n < tail.size_bytes()) return offset + n;
    }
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
        if (input.size() < header) return false;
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
        if (top == (flatMarker << 24)) {
            if (input.size() < header + 16) return false;
            for (unsigned j = 0; j < pixels; ++j)
                std::memcpy(output.data() + 4*j, src + header, 16);
            input = input.subspan(header + 16);
            output = output.subspan(samples);
            continue;
        }
        if (count == predictedMarker || count == narrowMarker) {
            if (top & 0xffff00u) return false;
            const auto length = count == narrowMarker ? decodePredicted<true>(input, output.data(), top & 255)
                                                       : decodePredicted<false>(input, output.data(), top & 255);
            if (!length) return false;
            input = input.subspan(length);
            output = output.subspan(samples);
            continue;
        }
        if (input.size() < payload) return false;
        const auto emit = [&](unsigned j, std::uint32_t rgb, std::uint32_t alpha) {
            const auto* part = src + header + j * 9;
            unpack(output.data() + j * 4, rgb, alpha, part);
        };
        if (count == denseMarker) {
            std::size_t pos = payload;
            static constexpr auto deltas = [] {
                std::array<std::uint32_t, transparent> result{};
                for (unsigned k = 0; k < transparent; ++k) {
                    const unsigned d = k / 8;
                    result[k] = ((d % 3) | ((d / 3 % 3) << 8) | ((d / 9) << 16)) - 0x010101u;
                }
                return result;
            }();
            for (unsigned i = 0; i < pixels; i += 16) {
                auto mask = load<std::uint32_t>(src + header + colors + i/4);
                auto unusual = mask & (mask >> 1) & 0x55555555u;
                for (unsigned j = i; j < i + 16; ++j, mask >>= 2)
                    emit(j, top, firstAlpha + (mask & 3));
                while (unusual) {
                    const auto j = i + std::countr_zero(unusual) / 2;
                    unusual &= unusual - 1;
                    if (pos >= input.size()) return false;
                    const auto tag = load<std::uint8_t>(src + pos);
                    if (tag < transparent) {
                        emit(j, top + deltas[tag], alphaBase + (tag & 7));
                        ++pos;
                    } else if (tag == transparent) {
                        emit(j, 0, 0);
                        ++pos;
                    } else {
                        if (tag != literal || input.size() - pos < 8) return false;
                        emit(j, load<std::uint32_t>(src + pos) >> 8, load<std::uint32_t>(src + pos + 4));
                        pos += 8;
                    }
                }
            }
            input = input.subspan(pos);
            output = output.subspan(samples);
            continue;
        }
        if (count > maxExceptions || input.size() < payload + count * 8) return false;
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
    if (input.size() != output.size_bytes()) {
        if (input.size() < header || input.size() > output.size_bytes() || output.size() % (4 * group))
            return false;
        const auto top = load<std::uint32_t>(input.data());
        return (top >> 24) == predictedMarker && !(top & 0xffff00u) &&
            decodePredicted<false>(input, output.data(), top & 255, unsigned(output.size() / 4)) == input.size();
    }
    if (!input.empty()) std::memcpy(output.data(), input.data(), input.size());
    return true;
}

bool PackedFrame::restore(std::span<float> output, std::span<const char> encoded) const {
    if (output.empty() || !blockSamples || blockSamples > samplesPerBlock ||
        offsets.size() != 2 + (output.size() - 1) / blockSamples ||
        offsets.front() || offsets.back() != encoded.size()) return false;
    return restoreBlocks(output, encoded, 0);
}

bool PackedFrame::restoreBlocks(std::span<float> output, std::span<const char> encoded, std::size_t firstBlock) const {
    // The caller supplies complete blocks (including the short final block).
    std::atomic<bool> ok{true};
    detail::parallelRanges(1 + (output.size() - 1) / blockSamples, 4, [&](std::size_t first, std::size_t last) {
        using Clock = std::chrono::steady_clock;
        auto* profile = detail::currentStage.profile;
        const auto begin = profile ? Clock::now() : Clock::time_point{};
        for (auto j = first; j < last; ++j) {
            const auto start = blockSamples * j;
            const auto i = firstBlock + j;
            if (offsets[i] >= offsets[i + 1] || offsets[i + 1] > encoded.size() ||
                !decode(encoded.subspan(offsets[i], offsets[i + 1] - offsets[i]),
                        output.subspan(start, std::min(blockSamples, output.size() - start)))) {
                ok = false;
                break;
            }
        }
        if (profile)
            profile->io.unpackNanos += std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - begin).count();
    });
    return ok;
}

bool PackedFrame::restoreRows(std::span<const char> encoded, unsigned width, unsigned height, unsigned overlap,
                              const std::function<bool(const ImageBuffer&)>& consume) const {
    if (!consume || !width || !height || overlap > 512 || std::uint64_t(width) * height > SIZE_MAX / 16 ||
        !blockSamples || blockSamples > samplesPerBlock) return false;
    const auto stride = std::size_t(width) * 4, total = stride * height;
    if (offsets.size() != 2 + (total - 1) / blockSamples || offsets.front() || offsets.back() != encoded.size())
        return false;
    // The RAW block lattice is independent of both the sensor width and
    // the warp bands. Only a straddling block needs a scratch copy.
    const auto rows = std::min<unsigned>(height, std::clamp<std::size_t>((24U << 20) / sizeof(float) / stride, 1, 512));
    ImageBuffer band;
    band.width = width;
    band.sourceBitsPerChannel = 16;
    band.pixels.reserve(stride * std::min<std::size_t>(height, rows + overlap));
    PixelStorage boundary;
    std::span<const float> pending;
    std::size_t block = 0;
    for (unsigned y = 0; y < height;) {
        const auto count = std::min(rows, height - y), leading = std::min(y, overlap);
        const auto halo = stride * leading;
        if (leading)
            std::memmove(band.pixels.data(), band.pixels.data() + band.pixels.size() - halo, halo * sizeof(float));
        band.height = leading + count;
        band.pixels.resize(band.sampleCount());
        auto out = std::span<float>(band.pixels).subspan(halo);
        if (!pending.empty()) {
            const auto n = std::min(out.size(), pending.size());
            std::copy_n(pending.data(), n, out.data());
            pending = pending.subspan(n);
            out = out.subspan(n);
        }
        y += count;
        const auto direct = y == height ? out.size() : out.size() / blockSamples * blockSamples;
        if (direct) {
            if (!restoreBlocks(out.first(direct), encoded, block)) return false;
            block += 1 + (direct - 1) / blockSamples;
            out = out.subspan(direct);
        }
        if (!out.empty()) {
            boundary.resize(std::min(blockSamples, total - block * blockSamples));
            if (!restoreBlocks(boundary, encoded, block)) return false;
            ++block;
            std::copy_n(boundary.data(), out.size(), out.data());
            pending = std::span<const float>(boundary).subspan(out.size());
        }
        if (!consume(band)) return false;
    }
    return pending.empty() && block + 1 == offsets.size();
}

SpillWriter::BandResult SpillWriter::writeBands(const std::filesystem::path& path, std::size_t count,
        std::size_t limit, std::shared_ptr<const PackedFrame>& index, const BandProducer& produce,
        const Reserve& reserve, const RegionLease& lease) {
    index.reset();
    if (!produce || count < block_ || count > SIZE_MAX / sizeof(float)) return BandResult::Declined;
    // This path belongs to the caller's private temporary directory.
    // A failed render can arrive after the first block has been written.
    struct PendingFile {
        const std::filesystem::path& path;
        bool discard = false;
        ~PendingFile() {
            if (!discard) return;
            std::error_code ignored;
            std::filesystem::remove(path, ignored);
        }
    } pending{path};
    std::unique_ptr<char[]> writeBuffer;
    std::ofstream file;
    try {
        auto table = std::make_shared<PackedFrame>();
        BlockEncoder encoder(*table, block_, count, raw_);
        const auto bytes = count * sizeof(float);
        // Camera data can fit below half a plane, especially at empty
        // borders. Reserve virtual space once, charging only actual bytes.
        auto& memory = table->resident;
        if (lease) table->regions = std::make_shared<PackedRegions>();
        else if (limit >= (raw_ ? bytes / 16 * 7 : bytes / 2)) memory.reserve(std::min(limit, bytes));
        const auto spill = [&](BlockEncoder::Batch chunks) {
            const detail::StageScope writing(detail::Stage::CacheWrite);
            const std::lock_guard lock(mutex_);
            if (!file.is_open()) {
                constexpr auto bufferBytes = 1U << 20;
                writeBuffer = std::make_unique_for_overwrite<char[]>(bufferBytes);
                file.rdbuf()->pubsetbuf(writeBuffer.get(), bufferBytes);
                file.open(path, std::ios::binary | std::ios::trunc);
                pending.discard = file.is_open();
                if (!memory.empty()) {
                    file.write(memory.data(), std::streamsize(memory.size()));
                    platform::CacheStorage{}.swap(memory);
                }
            }
            for (auto chunk : chunks) file.write(chunk.data(), std::streamsize(chunk.size()));
        };
        const auto emit = [&](BlockEncoder::Batch chunks) {
            if (!file) return;
            if (!file.is_open() && lease) {
                // Cache a prefix only. After the first missed reservation
                // writes and reads stay sequential, even if more RAM frees up.
                std::size_t length = 0;
                for (auto chunk : chunks) length += chunk.size();
                if (auto held = lease(length)) {
                    platform::RegionStorage data;
                    data.reserve(length);
                    for (auto chunk : chunks) data.insert(data.end(), chunk.begin(), chunk.end());
                    const auto offset = table->offsets.back();
                    table->regions->prefix.push_back({offset, offset + length, std::move(held), std::move(data)});
                    return;
                }
            } else if (!file.is_open()) {
                while (!chunks.empty() && chunks.front().size() <= std::min(limit, memory.capacity()) - memory.size()) {
                    memory.insert(memory.end(), chunks.front().begin(), chunks.front().end());
                    chunks = chunks.subspan(1);
                }
            }
            // One writer admission per parallel batch. No lock is held
            // during registration, encoding or an in-memory append.
            if (!chunks.empty()) spill(chunks);
        };
        // Render boundaries and random-access blocks need not coincide.
        // Carry at most one incomplete block to the next callback.
        PixelStorage carry;
        std::size_t left = count;
        const auto append = [&](std::span<const float> band) {
            const detail::StageScope pack(detail::Stage::CachePack);
            if (band.empty() || band.size() > left) return false;
            left -= band.size();
            if (!carry.empty()) {
                const auto take = std::min(block_ - carry.size(), band.size());
                carry.insert(carry.end(), band.begin(), band.begin() + take);
                band = band.subspan(take);
                if (carry.size() < block_ && left) return true;
                if (!encoder.append(*table, carry, emit)) return false;
                carry.clear();
            }
            const auto whole = left ? band.size() / block_ * block_ : band.size();
            if (!encoder.append(*table, band.first(whole), emit)) return false;
            carry.assign(band.begin() + whole, band.end());
            return bool(file);
        };
        const bool complete = produce(append) && !left && carry.empty() &&
            table->offsets.size() == 2 + (count - 1) / block_;
        // Concurrent producers can exhaust the initial allowance. Commit
        // the exact encoded length once, or write the already encoded data.
        if (complete && !memory.empty() && reserve && !reserve(memory.size())) spill({});
        if (file.is_open()) file.close();
        if (!file) return BandResult::WriteFailed;
        if (!complete) return BandResult::Declined;
        pending.discard = false;
        if (table->regions || !memory.empty() || table->offsets.back() < bytes) index = std::move(table);
        return BandResult::Stored;
    } catch (const std::bad_alloc&) {
        return BandResult::Declined;
    }
}

bool SpillWriter::write(const std::filesystem::path& path, PixelStorage&& pixels,
                        std::shared_ptr<const PackedFrame>& index, const Reserve& reserve) {
    return storePlane(&path, pixels, index, reserve);
}

std::shared_ptr<const PackedFrame> SpillWriter::packForReuse(PixelStorage&& pixels, std::size_t limit) {
    std::shared_ptr<const PackedFrame> result;
    storePlane(nullptr, pixels, result, [limit](std::size_t n) { return n <= limit; });
    PixelStorage{}.swap(pixels);
    return result;
}

bool SpillWriter::storePlane(const std::filesystem::path* path, PixelStorage& pixels,
                             std::shared_ptr<const PackedFrame>& index, const Reserve& reserve) {
    const detail::StageScope pack(detail::Stage::CachePack);
    index.reset();
    const auto block = block_;
    if (pixels.size() < block) return path && writeRaw(*path, pixels);
    std::optional<BlockEncoder> encoder;
    std::shared_ptr<PackedFrame> table;
    try {
        table = std::make_shared<PackedFrame>();
        encoder.emplace(*table, block, pixels.size(), raw_);
    } catch (const std::bad_alloc&) {
        return path && writeRaw(*path, pixels);
    }
    auto* bytes = reinterpret_cast<char*>(pixels.data());
    if (!encoder->append(*table, pixels, [&](BlockEncoder::Batch chunks) {
            auto* next = bytes + table->offsets.back();
            for (auto chunk : chunks) {
                std::memcpy(next, chunk.data(), chunk.size());
                next += chunk.size();
            }
        })) return false;
    const auto length = table->offsets.back();
    // Charge the actual encoded length. Retaining the original vector here
    // would keep its full RGBA capacity even after an in-place resize.
    if (reserve && reserve(length)) {
        try {
            table->resident.assign(bytes, bytes + length);
            index = std::move(table);
            return true;
        } catch (const std::bad_alloc&) {
            // The owner returns the lease if the result is disk-backed.
        }
    }
    if (!path || !writeBytes(*path, bytes, length, {encoder->scratch.get(), block * sizeof(float)})) return false;
    if (length < pixels.size() * sizeof(float)) index = std::move(table);
    return true;
}

bool SpillWriter::writeRaw(const std::filesystem::path& path, std::span<const float> pixels) {
    return writeBytes(path, reinterpret_cast<const char*>(pixels.data()), pixels.size_bytes());
}

bool SpillWriter::writeBytes(const std::filesystem::path& path, const char* bytes, std::size_t length,
                             std::span<char> buffer) {
    std::unique_lock lock(mutex_, std::defer_lock);
    {
        const detail::StageScope waiting(detail::Stage::CacheWait);
        lock.lock();
    }
    const detail::StageScope writing(detail::Stage::CacheWrite);
    // libc++ otherwise subdivides even large writes into small transfers.
    // The encoder has finished with this block. Its storage outlives close().
    std::ofstream file;
    if (buffer.size() >= 65536) file.rdbuf()->pubsetbuf(buffer.data(), std::streamsize(buffer.size()));
    file.open(path, std::ios::binary | std::ios::trunc);
    if (!file) return false;
    constexpr std::size_t chunk = 8U << 20;
    for (std::size_t pos = 0; pos < length; pos += chunk)
        if (!file.write(bytes + pos, std::streamsize(std::min(chunk, length - pos)))) return false;
    file.close();
    return bool(file);
}
} // namespace photonstack::storage
