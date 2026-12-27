#include "photonstack/StageProfile.hpp"
#include <algorithm>
#include "photonstack/Platform/System.hpp"
#include <string_view>

namespace photonstack::detail {
thread_local StageContext currentStage;
namespace {
thread_local double since;
void transition(StageContext next) {
    const auto previous = currentStage;
    // Backend preference changes do not leave/re-enter a profiled stage.
    // With profiling off, avoid both clocks and the task_info RSS system call.
    if ((!previous.profile && !next.profile) ||
        (previous.profile == next.profile && previous.stage == next.stage)) {
        currentStage = next;
        return;
    }
    const auto cpu = platform::threadCPU();
    const auto rss = platform::residentBytes();
    const auto update = [&](StageContext ctx, bool enter, auto now) {
        auto& m = ctx.profile->stages[unsigned(ctx.stage)];
        m.peakResidentBytes = std::max(m.peakResidentBytes, rss);
        if (enter) {
            if (!m.active++) m.started = now;
            m.peakWorkers = std::max(m.peakWorkers, m.active);
            ++m.visits;
        } else {
            m.cpu += cpu - since;
            if (!--m.active) m.wall += std::chrono::duration<double>(now - m.started).count();
        }
    };
    if (previous.profile && previous.profile == next.profile) {
        // Both sides share one timestamp and lock; keep the live active counts
        // synchronized so union wall time and concurrent worker peaks stay exact.
        std::lock_guard lock(previous.profile->mutex);
        const auto now = std::chrono::steady_clock::now();
        update(previous, false, now);
        update(next, true, now);
    } else {
        if (previous.profile) {
            std::lock_guard lock(previous.profile->mutex);
            update(previous, false, std::chrono::steady_clock::now());
        }
        if (next.profile) {
            std::lock_guard lock(next.profile->mutex);
            update(next, true, std::chrono::steady_clock::now());
        }
    }
    currentStage = next;
    since = cpu;
}
} // namespace
void StageProfile::sampleResidentMemory() {
    const auto bytes = platform::residentBytes();
    std::lock_guard lock(mutex);
    for (auto& stage : stages) if (stage.active)
        stage.peakResidentBytes = std::max(stage.peakResidentBytes, bytes);
}
StageScope::StageScope(StageContext next)
    : previous(currentStage),
      switched(next.preferMetal != previous.preferMetal || next.profile != previous.profile || (next.profile && next.stage != previous.stage)) {
    if (switched)
        transition(next);
}
StageScope::~StageScope() {
    if (switched)
        transition(previous);
}
FrameActivity::FrameActivity() {
    if (!profile)
        return;
    std::lock_guard lock(profile->mutex);
    profile->analysisPeak = std::max(profile->analysisPeak, ++profile->activeFrames);
}
FrameActivity::~FrameActivity() {
    if (!profile)
        return;
    std::lock_guard lock(profile->mutex);
    --profile->activeFrames;
}
void recordBackend(const char* backend, const char* reason, double gpuSeconds, const char* operation) {
    if (!currentStage.profile)
        return;
    std::lock_guard lock(currentStage.profile->mutex);
    auto& m = currentStage.profile->stages[unsigned(currentStage.stage)];
    m.backend = m.backendReported && std::string_view(m.backend) != backend ? "mixed" : backend;
    m.backendReported = true;
    if (*reason)
        m.fallback = reason;
    m.gpu += gpuSeconds;
    if (operation) ++m.metalOperations[operation];
}
} // namespace photonstack::detail
