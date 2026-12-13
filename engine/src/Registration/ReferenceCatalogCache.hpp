#pragma once
#include "SpatialPointIndex.hpp"
#include "photonstack/Registration.hpp"
#include "photonstack/StarCentroid.hpp"
#include <memory>
#include <mutex>
#include <span>

namespace photonstack {
// The prepared catalogue owns the image and stable brightness-ranked indices.
// Fit only stars that actually reach refinement, sharing failures as well.
struct detail::ReferenceCatalogCache {
    struct Grid {
        std::size_t count;
        float tolerance;
        std::shared_ptr<const registration::SpatialPointIndex> index;
    };
    std::mutex mutex;
    std::vector<Grid> grids;

    static std::shared_ptr<const registration::SpatialPointIndex> build(
            const ImageBuffer& image, std::span<const Star> stars, float tolerance) {
        std::vector<registration::IndexedPoint> points;
        points.reserve(stars.size());
        for (std::size_t i = 0; i < stars.size(); ++i)
            points.push_back({i, stars[i].x, stars[i].y});
        return std::make_shared<const registration::SpatialPointIndex>(
            float(image.width), float(image.height), tolerance, std::move(points));
    }

    // One prepared image can serve a dense catalog and its coarse prefix.
    // Keep a bounded number of immutable grids, shared across frame workers.
    std::shared_ptr<const registration::SpatialPointIndex> index(
            const ImageBuffer& image, std::span<const Star> stars, float tolerance) {
        std::lock_guard lock(mutex);
        for (const auto& grid : grids)
            if (grid.count == stars.size() && grid.tolerance == tolerance) return grid.index;
        auto result = build(image, stars, tolerance);
        if (grids.size() < 2) grids.push_back({stars.size(), tolerance, result});
        return result;
    }

    struct Entry {
        std::once_flag once;
        StarCentroidFit fit;
    };
    std::vector<Entry> entries;
    explicit ReferenceCatalogCache(std::size_t n) : entries(n) {}
    StarCentroidFit get(const ImageBuffer& image, const Star& star, std::size_t index) {
        auto& entry = entries[index];
        std::call_once(entry.once, [&] { entry.fit = fitStarCentroid(image, star.x, star.y); });
        return entry.fit;
    }
};

} // namespace photonstack
