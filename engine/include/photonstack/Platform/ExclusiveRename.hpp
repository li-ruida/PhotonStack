#pragma once
#include <filesystem>

namespace photonstack::platform {
// Same-filesystem publication. Never fall back to an existence check + rename.
void renameExclusive(const std::filesystem::path& source, const std::filesystem::path& destination,
                     const char* failure);
} // namespace photonstack::platform
