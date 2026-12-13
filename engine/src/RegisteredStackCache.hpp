#pragma once
#include "photonstack/Stacker.hpp"
#include "photonstack/Storage/PackedFrame.hpp"
#include <array>
#include <memory>

namespace photonstack::detail {
// Run-owned, interleaved linear RGBA float planes. The writer and reader live
// in one process; paths in a user recipe are never interpreted as this format.
struct RegisteredFrame {
    std::uint32_t width = 0, height = 0;
    std::array<float, 3> background{};
    std::shared_ptr<const PixelStorage> resident;
    std::shared_ptr<const storage::PackedFrame> packed{};
};
StackResult writeRegisteredFrame(const std::filesystem::path& path, const ImageBuffer& image, bool measureBackground,
                                 RegisteredFrame& metadata, bool retainInMemory = false,
                                 storage::SpillWriter* writer = nullptr);
// Transfers the pixel allocation only when retention succeeds.
StackResult writeRegisteredFrame(const std::filesystem::path& path, ImageBuffer&& image, bool measureBackground,
                                 RegisteredFrame& metadata, bool retainInMemory,
                                 storage::SpillWriter* writer = nullptr);
StackResult combineRegisteredFrames(const std::vector<std::filesystem::path>& paths,
                                    const std::vector<RegisteredFrame>& frames, const StackOptions& options);
} // namespace photonstack::detail
