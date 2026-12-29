#pragma once

#include "photonstack/ArtifactTrailRemover.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <vector>

namespace photonstack::detail::artifacts {

struct TrailDistance {
    float distance = std::numeric_limits<float>::max();
    float signedDistance = 0.0F;
    float unitX = 1.0F;
    float unitY = 0.0F;
};

// Preserve the distinct contracts for a straight detection (normal distance
// inside its padded rectangle) and a fitted path (distance to a segment).
inline TrailDistance distanceToSegment(float px, float py, ArtifactTrailPathPoint a, ArtifactTrailPathPoint b,
                                       bool straight = false) {
    const float vx = b.x - a.x;
    const float vy = b.y - a.y;
    const float lengthSquared = std::max(1.0F, vx * vx + vy * vy);
    const float t = std::clamp(((px - a.x) * vx + (py - a.y) * vy) / lengthSquared, 0.0F, 1.0F);
    const float x = a.x + vx * t;
    const float y = a.y + vy * t;
    const float dx = px - x;
    const float dy = py - y;
    const float length = std::sqrt(lengthSquared);
    const float unitX = vx / length;
    const float unitY = vy / length;
    const float normal = dx * -unitY + dy * unitX;
    return {straight ? std::fabs(normal) : std::sqrt(dx * dx + dy * dy), normal, unitX, unitY};
}

inline TrailDistance distanceToPath(float px, float py, const ArtifactTrail& trail) {
    if (trail.path.size() < 2)
        return distanceToSegment(px, py, {trail.x1, trail.y1}, {trail.x2, trail.y2}, true);
    TrailDistance best;
    for (std::size_t i = 1; i < trail.path.size(); ++i) {
        const auto candidate = distanceToSegment(px, py, trail.path[i - 1], trail.path[i]);
        if (candidate.distance < best.distance)
            best = candidate;
    }
    return best;
}

struct Bounds {
    int minX, maxX, minY, maxY;
};

enum class TrailExtent { Mask, Endpoints, FullPath };

inline Bounds trailBounds(const ArtifactTrail& trail, const ImageBuffer& image, float radius, float padding,
                          TrailExtent extent) {
    float left = std::min(trail.x1, trail.x2), right = std::max(trail.x1, trail.x2);
    float top = std::min(trail.y1, trail.y2), bottom = std::max(trail.y1, trail.y2);
    if (extent == TrailExtent::FullPath || (extent == TrailExtent::Mask && trail.path.size() >= 2)) {
        for (const auto& p : trail.path) {
            left = std::min(left, p.x);
            right = std::max(right, p.x);
            top = std::min(top, p.y);
            bottom = std::max(bottom, p.y);
        }
    }
    // Mask coordinates snap to the nearest border. Cleanup passes intersect
    // the image and may have an empty rectangle. Clip before converting to int.
    const int outside = extent == TrailExtent::Mask ? 0 : 1;
    // Preserve the Float32 mask boundary beyond 2^24 columns. If it
    // rounds up, allow an empty interval but never an out-of-bounds visit.
    const auto upper = [&](int size, bool lowerBound) {
        const double last = size - 1;
        const double limit = last + int(lowerBound);
        return outside ? limit : std::min(limit, double(float(last)));
    };
    const auto low = [&](float v, int size) {
        return int(std::clamp<double>(std::floor(v - radius - padding), 0, upper(size, true)));
    };
    const auto high = [&](float v, int size) {
        return int(std::clamp<double>(std::ceil(v + radius + padding), -outside, upper(size, false)));
    };
    return {low(left, image.width), high(right, image.width), low(top, image.height), high(bottom, image.height)};
}

// Visit the exact mask in scanline order. Only segments whose expanded box
// intersects a row can contribute to it. Strict comparison keeps the first
// segment on ties, including repeated vertices and self-intersections.
template <class Visit>
void visitMaskCandidates(const ArtifactTrail& trail, const ImageBuffer& image, float radius, Visit visit) {
    const bool fitted = trail.path.size() >= 2;
    const auto [left, right, top, bottom] = trailBounds(trail, image, radius, 1.0F, TrailExtent::Mask);
    if (left > right || top > bottom)
        return;
    if (!fitted) {
        for (int y = top; y <= bottom; ++y) {
            for (int x = left; x <= right; ++x) {
                const auto distance = distanceToPath(float(x), float(y), trail);
                if (distance.distance <= radius)
                    visit(x, y, distance);
            }
        }
        return;
    }

    std::vector<TrailDistance> row(right - left + 1);
    // At large coordinates even one pixel can be smaller than a Float32 ULP.
    // The broad phase must include the rounded projection at both endpoints.
    const float margin =
        radius + std::max(1.0F, 64.0F * std::numeric_limits<float>::epsilon() * std::max(image.width, image.height));
    for (int y = top; y <= bottom; ++y) {
        int first = right + 1, last = left - 1;
        for (std::size_t i = 1; i < trail.path.size(); ++i) {
            const auto a = trail.path[i - 1], b = trail.path[i];
            if (float(y) < std::min(a.y, b.y) - margin || float(y) > std::max(a.y, b.y) + margin)
                continue;
            const int lo = int(std::clamp<double>(std::floor(std::min(a.x, b.x) - margin), left, right + 1));
            const int hi = int(std::clamp<double>(std::ceil(std::max(a.x, b.x) + margin), left - 1, right));
            if (lo > hi)
                continue;
            first = std::min(first, lo);
            last = std::max(last, hi);
            for (int x = lo; x <= hi; ++x) {
                const auto candidate = distanceToSegment(float(x), float(y), a, b);
                auto& best = row[x - left];
                if (candidate.distance < best.distance)
                    best = candidate;
            }
        }
        for (int x = first; x <= last; ++x) {
            auto& best = row[x - left];
            if (best.distance <= radius)
                visit(x, y, best);
            best = {};
        }
    }
}

} // namespace photonstack::detail::artifacts
