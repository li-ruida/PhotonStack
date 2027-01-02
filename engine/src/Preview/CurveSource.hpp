#pragma once

#include "FitsThumbnail.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageResizer.hpp"
#include <chrono>
#include <memory>
#include <mutex>
#include <stdexcept>

namespace photonstack::preview {
// Own only the working grid for the current inspector. Decoded full frames
// are temporary unless the inspector actually requests the original size.
struct CurveSource {
    ImageBuffer display;
    std::optional<ImageBuffer> scientific;
    std::uint32_t decodedWidth = 0, decodedHeight = 0;
    ImageReadBackend backend = ImageReadBackend::Unknown;
    bool usedFallback = false;
    std::string fallbackErrorCode, fallbackMessage;

    static ImageBuffer grid(ImageReadResult result, std::uint32_t width) {
        if (!result.ok) throw std::runtime_error(result.message.empty() ? result.errorCode : result.message);
        if (result.image.width == width) return std::move(result.image);
        auto resized = ImageResizer{}.resizeToWidth(result.image, width);
        if (!resized.ok) throw std::runtime_error(resized.message.empty() ? resized.errorCode : resized.message);
        return std::move(resized.image);
    }

    CurveSource(const std::filesystem::path& path, const ImageReadOptions& options,
                std::uint32_t width, bool needsScientific) {
        FitsThumbnail thumbnail{width};
        auto decoded = isFitsPath(path) && !needsScientific
            ? readFitsThumbnail(path, thumbnail, options.fits) : ImageCodec{}.read(path, options);
        decodedWidth = thumbnail.sourceWidth ? thumbnail.sourceWidth : decoded.image.width;
        decodedHeight = thumbnail.sourceHeight ? thumbnail.sourceHeight : decoded.image.height;
        backend = decoded.backend;
        usedFallback = decoded.usedFallback;
        fallbackErrorCode = std::move(decoded.fallbackErrorCode);
        fallbackMessage = std::move(decoded.fallbackMessage);
        display = grid(std::move(decoded), width);
        if (needsScientific) {
            auto science = options;
            science.fits.mode = FitsDecodeMode::Scientific;
            scientific = grid(ImageCodec{}.read(path, science), width);
        }
    }

    bool cacheable() const {
        const auto limit = (display.width <= decodedWidth ? 1024ULL : 128ULL) << 20;
        return display.pixels.size() <= limit / sizeof(float) / (scientific ? 2 : 1);
    }
};

inline std::int64_t currentSeconds() {
    using namespace std::chrono;
    return duration_cast<seconds>(system_clock::now().time_since_epoch()).count();
}

// Several writes can share one change-time tick (e.g. 4 ms on Linux).
// Don't admit the current timestamp bucket into the cache, even when a
// refreshed frame has exactly the same length and inode. Avoid a source
// rehash on every slider event. This rule affects display reuse only.
inline bool settledVersion(const FileVersion& version, std::int64_t nowSeconds) {
    return version.changedSeconds > 0 && version.changedSeconds < nowSeconds - 2;
}

template<class Key>
class CurveCache {
    std::mutex mutex;
    std::uint64_t generation = 0;
    std::optional<Key> key;
    std::shared_ptr<const CurveSource> current;
public:
    void clear() {
        std::scoped_lock lock(mutex);
        ++generation;
        current.reset();
        key.reset();
    }

    std::shared_ptr<const CurveSource> load(const Key& request, const std::filesystem::path& path,
                                             const ImageReadOptions& options, std::uint32_t width,
                                             std::int64_t now = currentSeconds()) {
        // A one-off file export never evicts the active in-memory preview.
        const bool retain = options.maximumDecodePixelSize != 0 && settledVersion(request.version, now);
        std::unique_lock lock(mutex);
        if (retain && key == request) return current;
        const auto ticket = retain ? ++generation : generation;
        lock.unlock();
        auto source = std::make_shared<CurveSource>(path, options, width, request.needsScientificSource);
        if (regularFileVersion(path) != request.version)
            throw std::runtime_error("Curve preview input changed during decoding");
        if (retain) {
            lock.lock();
            if (ticket == generation) {
                key.reset();
                current.reset();
                if (source->cacheable()) {
                    key.emplace(request);
                    current = source;
                }
            }
        }
        return source;
    }
};
} // namespace photonstack::preview
