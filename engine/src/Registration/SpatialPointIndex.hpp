#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <stdexcept>
#include <utility>
#include <vector>

namespace photonstack::registration {
struct IndexedPoint {
    std::size_t index = 0;
    float x = 0.0F;
    float y = 0.0F;
};

struct NearestPoint {
    bool found = false;
    std::size_t index = 0;
    float distanceSquared = std::numeric_limits<float>::max();
};

class SpatialPointIndex {
  public:
    SpatialPointIndex(float width, float height, float radius, std::vector<IndexedPoint> points)
        : cellSize_(std::max(1.0F, radius)), points_(std::move(points)) {
        // Bound empty grid cells independently of sensor size and matching tolerance.
        cellSize_ = std::max({cellSize_, width / 512.F, height / 512.F});
        columns_ = std::max(1, static_cast<int>(std::ceil(width / cellSize_)) + 2);
        rows_ = std::max(1, static_cast<int>(std::ceil(height / cellSize_)) + 2);
        if (points_.size() >= missing) throw std::length_error("Star catalog exceeds the index limit");
        heads_.assign(std::size_t(columns_) * rows_, missing);
        next_.resize(points_.size());
        // Reverse insertion preserves the original visit order within every
        // cell, including ties. Empty cells require a single 32-bit sentinel.
        for (auto pointIndex = points_.size(); pointIndex-- > 0;) {
            const auto& point = points_[pointIndex];
            if (!std::isfinite(point.x) || !std::isfinite(point.y)) continue;
            const int cellX = cellCoordinate(point.x, columns_);
            const int cellY = cellCoordinate(point.y, rows_);
            auto& head = heads_[cellIndex(cellX, cellY)];
            next_[pointIndex] = head;
            head = static_cast<std::uint32_t>(pointIndex);
        }
    }

    NearestPoint nearest(float x, float y, float radius, bool firstIndexOnTie = false) const {
        NearestPoint nearestPoint;
        const float radiusSquared = radius * radius;
        visit(x, y, radius, [&](const IndexedPoint& point) {
            const float dx = point.x - x;
            const float dy = point.y - y;
            const float distance = dx * dx + dy * dy;
            if (distance <= radiusSquared && (distance < nearestPoint.distanceSquared ||
                (firstIndexOnTie && distance == nearestPoint.distanceSquared && point.index < nearestPoint.index))) {
                nearestPoint = {.found = true, .index = point.index, .distanceSquared = distance};
            }
        });
        return nearestPoint;
    }

    template<class Visitor>
    void visit(float x, float y, float radius, Visitor visitor) const {
        if (!std::isfinite(x) || !std::isfinite(y) || !(radius >= 0)) return;
        const int centerX = cellCoordinate(x, columns_);
        const int centerY = cellCoordinate(y, rows_);
        const int cellRadius = static_cast<int>(std::clamp(std::ceil(radius / cellSize_), 1.F,
                                                           static_cast<float>(std::max(columns_, rows_))));
        const int minX = std::max(0, centerX - cellRadius);
        const int maxX = std::min(columns_ - 1, centerX + cellRadius);
        const int minY = std::max(0, centerY - cellRadius);
        const int maxY = std::min(rows_ - 1, centerY + cellRadius);

        for (int cellY = minY; cellY <= maxY; ++cellY) {
            for (int cellX = minX; cellX <= maxX; ++cellX) {
                for (auto pointIndex = heads_[cellIndex(cellX, cellY)]; pointIndex != missing; pointIndex = next_[pointIndex]) {
                    visitor(points_[pointIndex]);
                }
            }
        }
    }

  private:
    std::size_t cellIndex(int x, int y) const {
        return static_cast<std::size_t>(y * columns_ + x);
    }

    int cellCoordinate(float coordinate, int count) const {
        const float cell = std::floor(coordinate / cellSize_) + 1.F;
        return static_cast<int>(std::clamp(cell, 0.F, static_cast<float>(count - 1)));
    }

    float cellSize_ = 1.0F;
    int columns_ = 1;
    int rows_ = 1;
    std::vector<IndexedPoint> points_;
    static constexpr auto missing = std::numeric_limits<std::uint32_t>::max();
    std::vector<std::uint32_t> heads_, next_;
};

} // namespace photonstack::registration
