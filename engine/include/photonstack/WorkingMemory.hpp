#pragma once
#include <cstdint>

namespace photonstack::detail {
// Conservative live working set allowance in bytes. Zero disables optional allocations.
std::uint64_t workingMemoryBudget();
// The launcher's allowance can only lower the live estimate. Use this for
// caches and parallelism, never to reject an otherwise valid operation.
std::uint64_t optionalMemoryBudget();
} // namespace photonstack::detail
