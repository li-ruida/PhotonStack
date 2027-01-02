#include "../../engine/src/Denoise.hpp"
#include "../../engine/src/MultiscaleSupport.hpp"

#include <bit>
#include <cstring>
#include <limits>
#include <random>
#include <stdexcept>
#include <utility>

using namespace photonstack::detail;

namespace {
void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

void checkMedian(std::vector<float> values) {
    auto sorted = values;
    std::sort(sorted.begin(), sorted.end());
    const auto expected = sorted[values.size() / 2];
    const float actual = float(denoise::median(values));
    check(std::memcmp(&expected, &actual, sizeof(float)) == 0, "upper median changed");
}

void medians() {
    std::mt19937 rng(57);
    for (unsigned n : {31, 32767, 32768, 32769, 399999}) {
        std::vector<float> values(n);
        for (auto& v : values) {
            const auto magnitude = rng() % 0x7f800000u;
            v = std::bit_cast<float>(std::uint32_t(magnitude | (rng() & 0x80000000u)));
        }
        checkMedian(values);
        for (auto& v : values) v = -std::abs(v);
        checkMedian(values);
        for (auto& v : values) v = float(rng() % 77);
        checkMedian(values);
        std::fill(values.begin(), values.end(), -0.F);
        checkMedian(values);
        values[1] = std::numeric_limits<float>::infinity();
        values[2] = -values[1];
        checkMedian(values);
    }
}

// Independent scalar reference. Repeat reflections instead of using a period.
template<class Product>
void checkSpline(int w, int h, int step) {
    std::vector<float> input(w * h), horizontal(w * h), expected(w * h), scratch(w * h);
    std::mt19937 rng(w + step);
    for (auto& v : input) v = float(int(rng() % 200001) - 100000) / 77;
    input[0] = -0.F;
    input.back() = std::numeric_limits<float>::denorm_min();
    auto reflect = [](int p, int size) {
        if (size == 1) return 0;
        while (p < 0 || p >= size) p = p < 0 ? -p : 2 * (size - 1) - p;
        return p;
    };
    constexpr Product taps[]{1./16, 4./16, 6./16, 4./16, 1./16};
    for (int axis : {0, 1}) {
        const auto& src = axis == 0 ? input : horizontal;
        auto& dst = axis == 0 ? horizontal : expected;
        for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
            double sum = 0;
            for (int k = -2; k <= 2; ++k) {
                const int xx = axis == 0 ? reflect(x + k * step, w) : x;
                const int yy = axis == 1 ? reflect(y + k * step, h) : y;
                sum += taps[k + 2] * src[yy * w + xx];
            }
            dst[y * w + x] = float(sum);
        }
    }
    denoise::smooth<Product>(input, w, h, step, scratch, input);
    check(std::memcmp(expected.data(), input.data(), input.size() * sizeof(float)) == 0,
          "in-place spline changed a sample");
}

// Cross-check the sliding window against an integral image, including
// maximum population, clipped corners, partial strips and exact threshold ties.
void support(unsigned w, unsigned h, unsigned radius, bool full) {
    const auto n = w * h;
    std::vector<float> current(n), next(n);
    std::vector<std::uint8_t> rows(n);
    std::vector<unsigned> integral((w + 1) * (h + 1));
    for (unsigned y = 0; y < h; ++y) for (unsigned x = 0; x < w; ++x) {
        const auto p = y * w + x;
        current[p] = full || (p * 23 + x) % 31 < 11 ? -2.F : 1.F;
        const auto i = y * (w + 1) + x;
        integral[i + w + 2] = integral[i + 1] + integral[i + w + 1] - integral[i] + (current[p] == -2.F);
    }
    std::vector<unsigned> hits(n, ~0u), areas(n);
    denoise::structureSupport(current, next, w, h, 1., radius, rows,
        [&](std::size_t p, std::uint16_t count, std::size_t area) {
            hits[p] = count;
            areas[p] = unsigned(area);
        });
    for (unsigned y = 0; y < h; ++y) for (unsigned x = 0; x < w; ++x) {
        const auto l = x - std::min(x, radius), r = std::min(x + radius + 1, w);
        const auto t = y - std::min(y, radius), b = std::min(y + radius + 1, h);
        const auto sum = [&](unsigned x, unsigned y) { return integral[y * (w + 1) + x]; };
        check(hits[y*w+x] == sum(r,b) + sum(l,t) - sum(l,b) - sum(r,t), "support hit count");
        check(areas[y*w+x] == (r-l)*(b-t), "support area");
    }
}
} // namespace

int main() {
    medians();
    for (int step : {1, 2, 4, 8, 16, 32})
        for (auto [w,h] : {std::pair{1,129}, {129,1}, {3,7}, {128,131}, {357,901}}) {
            checkSpline<float>(w,h,step);
            checkSpline<double>(w,h,step);
        }
    for (unsigned threads : {1, 5}) {
        ScopedRangeWorkerLimit limit(threads);
        support(377, 1291, 64, true);
        support(377, 1291, 64, false);
        support(513, 793, 2, false);
        support(9, 13, 64, false);
    }
}
