#include "photonstack/Platform/System.hpp"
#include "photonstack/WorkerPool.hpp"
#include "photonstack/WorkingMemory.hpp"
#include <charconv>
#include <cstdlib>
#include <string_view>
#include <cstdio>
#include <ctime>
#include <thread>
#include <algorithm>
#include <cstdint>
#if defined(__unix__) || defined(__APPLE__)
#include <sys/resource.h>
#include <unistd.h>
#endif
#ifdef __APPLE__
#include <mach/mach.h>
#include <sys/sysctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <cstring>
#include "photonstack/ProcessingTask.h"

int photonstack_create_review_memory_v1() {
    char name[30];
    std::snprintf(name, sizeof name, "/psr-%08x%08x%08x", arc4random(), arc4random(), arc4random());
    const int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return -1;
    if (shm_unlink(name) || fcntl(fd, F_SETFD, FD_CLOEXEC)) {
        close(fd);
        return -1;
    }
    return fd;
}

int photonstack_send_review_memory_v1(int socket, int descriptor) {
    char tag = 'M';
    iovec data{&tag, 1};
    alignas(cmsghdr) char control[CMSG_SPACE(sizeof(int))]{};
    msghdr message{};
    message.msg_iov = &data;
    message.msg_iovlen = 1;
    message.msg_control = control;
    message.msg_controllen = sizeof control;
    auto* header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    std::memcpy(CMSG_DATA(header), &descriptor, sizeof descriptor);
    return sendmsg(socket, &message, MSG_DONTWAIT) == 1;
}
#elif defined(_WIN32)
#define NOMINMAX
#include <windows.h>
#include <psapi.h>
#endif

namespace photonstack::platform {
#ifdef _WIN32
static PROCESS_MEMORY_COUNTERS processMemory() {
    PROCESS_MEMORY_COUNTERS counters{};
    if (!GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters))) return {};
    return counters;
}
#endif

double threadCPU() {
#ifdef _WIN32
    FILETIME created{}, exited{}, kernel{}, user{};
    if (!GetThreadTimes(GetCurrentThread(), &created, &exited, &kernel, &user)) return 0;
    const auto ticks = [](FILETIME t) { return (std::uint64_t(t.dwHighDateTime) << 32) | t.dwLowDateTime; };
    return (ticks(kernel) + ticks(user)) * 1.e-7;
#elif defined(CLOCK_THREAD_CPUTIME_ID)
    timespec value{};
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value);
    return value.tv_sec + value.tv_nsec * 1.e-9;
#else
    return 0;
#endif
}
std::uint64_t residentBytes() {
#ifdef __APPLE__
    mach_task_basic_info_data_t info{};
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, reinterpret_cast<task_info_t>(&info), &count) == KERN_SUCCESS)
        return info.resident_size;
#elif defined(_WIN32)
    return processMemory().WorkingSetSize;
#elif defined(__linux__)
    if (auto* f = std::fopen("/proc/self/statm", "r")) {
        unsigned long pages = 0;
        int fields = std::fscanf(f, "%*u %lu", &pages);
        std::fclose(f);
        if (fields == 1)
            return pages * std::uint64_t(sysconf(_SC_PAGESIZE));
    }
#endif
    return 0;
}

std::uint64_t peakResidentBytes() {
#ifdef _WIN32
    return processMemory().PeakWorkingSetSize;
#elif defined(__unix__) || defined(__APPLE__)
    rusage usage{};
    if (getrusage(RUSAGE_SELF, &usage) == 0) {
#ifdef __APPLE__
        return usage.ru_maxrss;
#else
        return std::uint64_t(usage.ru_maxrss) * 1024;
#endif
    }
#endif
    return 0;
}
} // namespace photonstack::platform

// Keep the existing scheduler and memory APIs. Platform headers stay private.
namespace photonstack::detail {
const WorkerTopology& workerTopology() {
    static const WorkerTopology topology = [] {
        WorkerTopology result;
        result.logical = std::max(1u, std::thread::hardware_concurrency());
        result.physical = result.logical;
#ifdef __APPLE__
        const auto query = [](const char* name, unsigned fallback) {
            unsigned value = 0;
            auto size = sizeof(value);
            return sysctlbyname(name, &value, &size, nullptr, 0) == 0 && value ? value : fallback;
        };
        result.logical = query("hw.logicalcpu", result.logical);
        result.physical = query("hw.physicalcpu", result.physical);
        const auto levels = query("hw.nperflevels", 1);
        if (levels > 1) {
            result.performanceLevel0Physical = query("hw.perflevel0.physicalcpu", 0);
            if (result.performanceLevel0Physical && result.performanceLevel0Physical <= result.physical)
                result.otherPerformancePhysical = result.physical - result.performanceLevel0Physical;
        }
#endif
        return result;
    }();
    return topology;
}

std::uint64_t workingMemoryBudget() {
#ifdef _WIN32
    MEMORYSTATUSEX memory{};
    memory.dwLength = sizeof(memory);
    if (!GlobalMemoryStatusEx(&memory)) return 0;
    return std::min(memory.ullTotalPhys / 3, memory.ullAvailPhys / 2);
#elif defined(_SC_PHYS_PAGES) && defined(_SC_PAGESIZE)
    const auto pages = sysconf(_SC_PHYS_PAGES), pageBytes = sysconf(_SC_PAGESIZE);
    if (pages <= 0 || pageBytes <= 0) return 0;
    auto budget = std::uint64_t(pages) * pageBytes / 3;
#ifdef __APPLE__
    vm_statistics64_data_t stats{};
    mach_msg_type_number_t length = HOST_VM_INFO64_COUNT;
    const auto host = mach_host_self();
    const auto status = host_statistics64(host, HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&stats), &length);
    mach_port_deallocate(mach_task_self(), host);
    if (status != KERN_SUCCESS) return 0;
    // File-backed and purgeable pages may already be inactive. Taking the
    // largest pool avoids double counting. Under pressure admit less work.
    int pressure = 0;
    std::size_t size = sizeof(pressure);
    sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nullptr, 0);
    const auto reclaimable = pressure > 1 ? stats.inactive_count / 2
        : std::max({stats.inactive_count, stats.external_page_count / 2, stats.purgeable_count});
    const auto available = std::uint64_t(stats.free_count) + reclaimable;
    budget = std::min(budget, available * pageBytes / 2);
#elif defined(_SC_AVPHYS_PAGES)
    const auto available = sysconf(_SC_AVPHYS_PAGES);
    if (available <= 0) return 0;
    budget = std::min(budget, std::uint64_t(available) * pageBytes / 2);
#endif
    return budget;
#else
    return 0;
#endif
}

std::uint64_t optionalMemoryBudget() {
    static const auto ceiling = []() -> std::uint64_t {
        const auto* value = std::getenv("PHOTONSTACK_OPTIONAL_MEMORY_BYTES");
        if (!value) return UINT64_MAX;
        const std::string_view text(value);
        std::uint64_t bytes = 0;
        const auto end = value + text.size();
        const auto result = std::from_chars(value, end, bytes);
        return result.ec == std::errc{} && result.ptr == end ? bytes : UINT64_MAX;
    }();
    return std::min(workingMemoryBudget(), ceiling);
}
} // namespace photonstack::detail
