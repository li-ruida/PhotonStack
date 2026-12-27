#pragma once
#include "RegisteredFits.hpp"
#include "photonstack/Stacker.hpp"
#include "photonstack/Storage/PackedFrame.hpp"
#include <array>
#include <memory>

namespace photonstack::detail {
// Run-owned backing for interleaved float planes. Scientific registered
// frames require linear RGBA. Standalone stacks retain their own channel
// count and encoding. Recipe paths never identify private cache files.
struct RegisteredFrame {
    std::uint32_t width = 0, height = 0;
    std::array<float, 3> background{};
    std::shared_ptr<const PixelStorage> resident;
    std::shared_ptr<const storage::PackedFrame> packed{};
    std::shared_ptr<const RegisteredFits> deferred{};
    std::size_t residentBytes() const {
        if (resident) return resident->size() * sizeof(float);
        if (deferred) return deferred->bytes();
        return packed ? packed->residentBytes() : 0;
    }
    std::size_t spillBytes() const {
        if (resident || deferred) return 0;
        return packed ? packed->spillBytes() : std::size_t(width) * height * 4 * sizeof(float);
    }
};
std::array<float, 3> registeredBackground(const ImageBuffer&, const RegisteredFits&);
storage::SpillWriter::BandResult writeRegisteredBands(const std::filesystem::path& path,
        unsigned width, unsigned height, bool normalize, RegisteredFrame& metadata, storage::SpillWriter& writer,
        std::size_t free, const storage::SpillWriter::Reserve& reserve, const storage::SpillWriter::BandProducer& render,
        const RegistrationPixelGrid* grid, ImageBuffer* samples,
        const storage::SpillWriter::RegionLease& lease = {});
StackResult writeRegisteredFrame(const std::filesystem::path& path, const ImageBuffer& image, bool measureBackground,
                                 RegisteredFrame& metadata, bool retainInMemory = false,
                                 storage::SpillWriter* writer = nullptr,
                                 const storage::SpillWriter::Reserve& reserve = {});
// The owned plane may be transferred or compacted in-place, even for a spill.
StackResult writeRegisteredFrame(const std::filesystem::path& path, ImageBuffer&& image, bool measureBackground,
                                 RegisteredFrame& metadata, bool retainInMemory,
                                 storage::SpillWriter* writer = nullptr,
                                 const storage::SpillWriter::Reserve& reserve = {});
StackResult combineRegisteredFrames(const std::vector<std::filesystem::path>& paths,
                                    const std::vector<RegisteredFrame>& frames, const StackOptions& options);
} // namespace photonstack::detail
