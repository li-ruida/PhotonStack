#pragma once
#include <cstdint>
#include <memory>
#include <new>
#include <type_traits>
#include <vector>
#if defined(__APPLE__)
#include <sys/mman.h>
#endif

namespace photonstack::platform {
#if defined(__APPLE__)
// Multi-megapixel packed planes vary in length. Returning them to the
// general heap can keep both the old and new cache generations resident.
// Use anonymous VM for large, long-lived entries only. Per-tile scratch
// and the reusable decoder / Metal allocations stay on their normal heaps.
template<class T, class Minimum = std::integral_constant<std::size_t, 128ULL << 20>> struct CacheAllocator {
    using value_type = T;
    static constexpr std::size_t threshold = Minimum::value / sizeof(T);
    CacheAllocator() noexcept = default;
    template<class U> CacheAllocator(const CacheAllocator<U, Minimum>&) noexcept {}
    [[nodiscard]] T* allocate(std::size_t n) {
        if (n < threshold) return std::allocator<T>{}.allocate(n);
        if (n > SIZE_MAX / sizeof(T)) throw std::bad_array_new_length();
        void* p = mmap(nullptr, n * sizeof(T), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) throw std::bad_alloc();
        return static_cast<T*>(p);
    }
    void deallocate(T* p, std::size_t n) noexcept {
        if (n < threshold) std::allocator<T>{}.deallocate(p, n);
        else munmap(p, n * sizeof(T));
    }
    template<class U> bool operator==(const CacheAllocator<U, Minimum>&) const noexcept { return true; }
};
using CacheStorage = std::vector<char, CacheAllocator<char>>;
// A consumed region should return its pages promptly, even when the
// adjacent regions of the same plane remain live for many more strips.
using RegionStorage = std::vector<char, CacheAllocator<char, std::integral_constant<std::size_t, 256U << 10>>>;
#else
using CacheStorage = std::vector<char>;
using RegionStorage = CacheStorage;
#endif
} // namespace photonstack::platform
