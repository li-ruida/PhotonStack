#include "photonstack/MaskBrush.hpp"
#include "photonstack/ParallelRanges.hpp"

#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <utility>

namespace photonstack {
namespace {

using Point = MaskBrushPoint;
using Span = std::pair<double, double>;

// Integrate continuous horizontal spans on 256 evenly spaced scanlines.
// Fixed-point endpoints keep differences, prefix sums and alpha rounding
// exact and independent of the order of the segments.
constexpr int rows = 256;
constexpr int units = 1 << 15;
constexpr int full = rows * units;

struct Segment {
    Point a, b, normal;
    Segment(Point start, Point end, double radius) : a(start), b(end), normal{} {
        if (a.y > b.y) std::swap(a, b);
        const auto dx = b.x - a.x, dy = b.y - a.y;
        if (dy > 0) {
            const double length = std::hypot(dx, dy);
            normal = {radius * (dy / length), -radius * (dx / length)};
        }
    }

    // A rounded segment is convex. Its extremes along y=constant are
    // on an endpoint circle or on one of the two common tangents.
    Span intersect(double y, double radius, double width) const {
        double left = width, right = 0;
        for (auto p : {a, b}) {
            const double dy = y - p.y;
            if (std::abs(dy) > radius) continue;
            const double extent = std::sqrt((radius - dy) * (radius + dy));
            left = std::min(left, p.x - extent);
            right = std::max(right, p.x + extent);
        }
        if (b.y > a.y) {
            for (int sign : {-1, 1}) {
                const double t = (y - (a.y + sign * normal.y)) / (b.y - a.y);
                if (t < 0 || t > 1) continue;
                const double x = std::fma(t, b.x - a.x, a.x + sign * normal.x);
                left = std::min(left, x);
                right = std::max(right, x);
            }
        }
        return {std::max(left, 0.), std::min(right, width)};
    }
};

void setGray(float* pixel, int code) {
    pixel[0] = pixel[1] = pixel[2] = static_cast<float>(code) / 255;
    pixel[3] = 1;
}

void paint(ImageBuffer& mask, const MaskBrushStroke& stroke) {
    const int opacity = int(std::round(255 * stroke.opacity));
    if (!opacity) return;
    const int target = stroke.mode == MaskBrushMode::Reveal ? 255 : 0;
    const double radius = .5 * std::max(1., stroke.diameterFraction * std::min(mask.width, mask.height));
    auto scale = [&](Point p) { return Point{p.x * mask.width, p.y * mask.height}; };
    Point previous = scale(stroke.points.front());
    double left = previous.x, right = left, bottom = previous.y;
    std::vector<Segment> segments;
    segments.reserve(stroke.points.size());
    for (auto point : stroke.points) {
        const auto next = scale(point);
        if (next.x == previous.x && next.y == previous.y) continue;
        segments.emplace_back(previous, next, radius);
        left = std::min(left, next.x);
        right = std::max(right, next.x);
        bottom = std::max(bottom, next.y);
        previous = next;
    }
    if (segments.empty()) segments.emplace_back(previous, previous, radius);
    std::sort(segments.begin(), segments.end(), [](auto& a, auto& b) { return a.a.y < b.a.y; });
    const int first = std::max(0, int(left - radius));
    const int last = std::min(int(mask.width), int(std::ceil(right + radius)));
    const int top = std::max(0, int(segments.front().a.y - radius));
    const int end = std::min(int(mask.height), int(std::ceil(bottom + radius)));

    // Scratch is proportional to one scanline and the number of active
    // segments, not the area of the mask. Bound it on very long paths.
    const detail::ScopedRangeWorkerLimit limit(1 + maxMaskBrushPoints / segments.size());
    detail::parallelRanges(end - top, 32, [&](std::size_t begin, std::size_t stop) {
        std::vector<int> delta(last - first + 2);
        std::vector<const Segment*> active;
        std::vector<Span> spans;
        auto next = segments.begin();
        for (int row = top + int(begin); row < top + int(stop); ++row) {
            std::erase_if(active, [&](const Segment* s) { return s->b.y + radius <= row; });
            while (next != segments.end() && next->a.y - radius < row + 1) {
                if (next->b.y + radius > row) active.push_back(&*next);
                ++next;
            }
            int low = last, high = first;
            auto edge = [&](double x, int sign) {
                // Tangents at an integer edge can stray outside by one ulp.
                x = std::clamp(x, double(first), double(last));
                const int i = int(x);
                const int part = int(std::round((x - i) * units));
                delta[i - first] += sign * (units - part);
                delta[i - first + 1] += sign * part;
                low = std::min(low, i);
                high = std::max(high, i + 1);
            };
            for (int sample = 0; sample < rows; ++sample) {
                const double y = row + (sample + .5) / rows;
                spans.clear();
                for (const auto* s : active) {
                    auto span = s->intersect(y, radius, mask.width);
                    if (span.first < span.second) spans.push_back(span);
                }
                if (spans.empty()) continue;
                std::sort(spans.begin(), spans.end());
                auto [start, finish] = spans.front();
                for (std::size_t i = 1; i < spans.size(); ++i) {
                    if (spans[i].first > finish) {
                        edge(start, 1);
                        edge(finish, -1);
                        start = spans[i].first;
                    }
                    finish = std::max(finish, spans[i].second);
                }
                edge(start, 1);
                edge(finish, -1);
            }
            int area = 0;
            for (int x = low; x <= high; ++x) {
                area += std::exchange(delta[x - first], 0);
                if (!area || x >= last) continue;
                const int alpha = (area * opacity + full / 2) / full;
                auto* pixel = mask.pixels.data() + 4 * (std::size_t(row) * mask.width + x);
                const int old = int(std::round(pixel[1] * 255));
                setGray(pixel, (old * (255 - alpha) + target * alpha + 127) / 255);
            }
        }
    });
}

} // namespace

void validateMaskBrushSize(std::uint32_t width, std::uint32_t height) {
    if (!width || !height || width > 1048576 || height > 1048576 || std::uint64_t(width) * height > 268435456)
        throw std::invalid_argument("Invalid mask dimensions (maximum 1048576 per side and 268435456 pixels)");
}

ImageBuffer renderMaskBrushStrokes(ImageBuffer mask, std::span<const MaskBrushStroke> strokes) {
    validateMaskBrushSize(mask.width, mask.height);
    if (mask.channels != 4 || mask.format != PixelFormat::Float32RGBA ||
        mask.colorEncoding != ColorEncoding::SRGB || mask.pixels.size() != mask.sampleCount())
        throw std::invalid_argument("Expected an sRGB RGBA mask");
    if (strokes.size() > maxMaskBrushStrokes) throw std::invalid_argument("Too many mask strokes");
    std::size_t points = 0;
    for (const auto& stroke : strokes) {
        if ((stroke.mode != MaskBrushMode::Hide && stroke.mode != MaskBrushMode::Reveal) ||
            !(stroke.diameterFraction >= .0001 && stroke.diameterFraction <= 1) ||
            !(stroke.opacity >= 0 && stroke.opacity <= 1) ||
            stroke.points.empty() || stroke.points.size() > maxMaskBrushPoints - points)
            throw std::invalid_argument("Invalid mask stroke or too many points");
        points += stroke.points.size();
        for (const auto& p : stroke.points)
            if (!(p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1))
                throw std::invalid_argument("Mask brush coordinates must be in [0, 1]");
    }
    // Same effective weight as LayerCompositor: green over opaque black.
    detail::parallelRanges(mask.pixelCount(), 65536, [&](std::size_t start, std::size_t end) {
        for (auto i = start; i < end; ++i) {
            auto* p = mask.pixels.data() + 4 * i;
            for (int c = 0; c < 4; ++c)
                if (!(p[c] >= 0 && p[c] <= 1))
                    throw std::invalid_argument("Mask samples must be finite and in [0, 1]");
            setGray(p, int(std::round(double(p[1]) * p[3] * 255)));
        }
    });
    mask.sourceBitsPerChannel = 8;
    for (const auto& stroke : strokes) paint(mask, stroke);
    return mask;
}

} // namespace photonstack
