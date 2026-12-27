#pragma once
#include <atomic>
#include <cstdint>
#include <memory>
#include <utility>

namespace photonstack::memory {

// Reservations survive moves, exceptions and asynchronous completion. An
// exhausted budget never blocks a worker waiting for a sibling's allocation.
class ResourceBudget {
    struct Account {
        explicit Account(std::uint64_t limit) : capacity(limit) {}
        const std::uint64_t capacity;
        std::atomic<std::uint64_t> used{0}, peak{0};
    };
    std::shared_ptr<Account> account_;
public:
    class Lease {
        friend class ResourceBudget;
        std::shared_ptr<Account> owner_;
        std::uint64_t bytes_ = 0;
        Lease(std::shared_ptr<Account> owner, std::uint64_t bytes)
            : owner_(std::move(owner)), bytes_(bytes) {}
    public:
        Lease() = default;
        Lease(const Lease&) = delete;
        Lease& operator=(const Lease&) = delete;
        Lease(Lease&& other) noexcept { *this = std::move(other); }
        Lease& operator=(Lease&& other) noexcept {
            if (&other != this) {
                reset();
                owner_ = std::move(other.owner_);
                bytes_ = std::exchange(other.bytes_, 0);
            }
            return *this;
        }
        ~Lease() { reset(); }
        explicit operator bool() const { return bool(owner_); }
        std::uint64_t bytes() const { return bytes_; }
        void reset() noexcept {
            if (owner_) {
                owner_->used.fetch_sub(bytes_, std::memory_order_relaxed);
                bytes_ = 0;
                owner_.reset();
            }
        }
    };

    explicit ResourceBudget(std::uint64_t limit) : account_(std::make_shared<Account>(limit)) {}
    std::uint64_t capacity() const { return account_->capacity; }
    std::uint64_t used() const { return account_->used.load(std::memory_order_relaxed); }
    std::uint64_t peak() const { return account_->peak.load(std::memory_order_relaxed); }

    // A stage can impose a lower ceiling without invalidating live leases.
    [[nodiscard]] Lease tryReserve(std::uint64_t bytes, std::uint64_t ceiling = UINT64_MAX) const noexcept {
        if (!bytes) return {};
        const auto limit = ceiling < capacity() ? ceiling : capacity();
        auto before = used();
        while (before < limit && bytes <= limit - before) {
            const auto after = before + bytes;
            if (!account_->used.compare_exchange_weak(before, after, std::memory_order_relaxed)) continue;
            auto high = peak();
            while (high < after && !account_->peak.compare_exchange_weak(high, after, std::memory_order_relaxed)) {}
            return Lease(account_, bytes);
        }
        return {};
    }
};

} // namespace photonstack::memory
