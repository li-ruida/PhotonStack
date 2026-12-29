// Link this probe against each Release engine. It measures the post-review
// removal operation including validation, image copy, masking and inpainting.
// From the checkout root, with BUILD set to the CMake Release directory:
// c++ -std=c++20 -O3 -DNDEBUG -pthread -Iengine/include tools/scripts/qa/artifact_removal_probe.cpp \
//     "$BUILD/engine/libphotonstack_engine.a" -o "$BUILD/artifact-probe"
#include "photonstack/ArtifactTrailRemover.hpp"

#include <bit>
#include <chrono>
#include <cmath>
#include <iostream>
#include <stdexcept>
#include <string_view>

using namespace photonstack;

namespace {
void run(std::string_view name, ArtifactTrailKind kind, float startY, float endY, unsigned points, unsigned trials) {
    ImageBuffer sky;
    sky.width = 2048;
    sky.height = 1365;
    sky.pixels.resize(sky.sampleCount(), 1.0F);
    for (std::size_t p = 0; p < sky.pixelCount(); ++p) {
        const float value = 0.026F + float(p / sky.width) * 0.00003F + float((p * 751u) % 997u) * 0.000003F;
        for (int channel = 0; channel < 3; ++channel)
            sky.pixels[p * 4 + channel] = value + 0.001F * channel;
    }
    ArtifactTrailOptions options;
    options.useDetectedTrails = true;
    auto& trail = options.detectedTrails.emplace_back();
    trail.kind = kind;
    trail.x1 = 32;
    trail.x2 = sky.width - 32;
    trail.y1 = startY;
    trail.y2 = endY;
    trail.width = 2.2F;
    trail.angleRadians = std::atan2(endY - startY, trail.x2 - trail.x1);
    trail.length = std::hypot(endY - startY, trail.x2 - trail.x1);
    const bool fitted = points > 1;
    const auto lights = fitted ? points : unsigned(trail.x2 - trail.x1) + 1;
    for (unsigned i = 0; i < lights; ++i) {
        const float t = float(i) / (lights - 1);
        const float x = trail.x1 + (trail.x2 - trail.x1) * t;
        const float y = startY + (endY - startY) * t + (fitted ? 72.0F * t * (1 - t) : 0.0F);
        if (fitted)
            trail.path.push_back({x, y});
        for (int dy = -1; dy <= 1; ++dy)
            for (int dx = -1; dx <= 1; ++dx)
                sky.pixels[((std::lround(y) + dy) * sky.width + std::lround(x) + dx) * 4] += 0.12F;
    }

    for (unsigned i = 0; i < trials; ++i) {
        using Clock = std::chrono::steady_clock;
        const auto begin = Clock::now();
        const auto result = ArtifactTrailRemover().remove(sky, options);
        const auto ms = std::chrono::duration<double, std::milli>(Clock::now() - begin).count();
        if (!result.ok || result.removedTrails != 1 || result.image.pixels.size() != sky.sampleCount())
            throw std::runtime_error("Unexpected removal result");
        std::uint64_t checksum = 14695981039346656037ULL;
        std::size_t changed = 0;
        for (std::size_t j = 0; j < sky.sampleCount(); ++j) {
            const float value = result.image.pixels[j];
            if (!std::isfinite(value) || (j % 4 == 3 && value != 1.0F))
                throw std::runtime_error("Corrupt result pixel");
            checksum = (checksum ^ std::bit_cast<std::uint32_t>(value)) * 1099511628211ULL;
            changed += value != sky.pixels[j];
        }
        if (!changed)
            throw std::runtime_error("No samples repaired");
        std::cout << name << ',' << i << ',' << ms << ',' << changed << ',' << checksum << '\n' << std::flush;
    }
}
} // namespace

int main() {
    std::cout << "scene,trial,ms,changed_samples,checksum\n";
    run("diagonal", ArtifactTrailKind::Drone, 120, 1160, 64, 3);
    run("horizon", ArtifactTrailKind::Drone, 1290, 1240, 64, 3);
    run("horizontal", ArtifactTrailKind::Drone, 350, 350, 64, 3);
    run("straight", ArtifactTrailKind::Satellite, 160, 1140, 0, 3);
}
