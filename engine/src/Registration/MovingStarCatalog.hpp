#pragma once
#include "photonstack/Registration.hpp"
#include <optional>

namespace photonstack::detail {

// Run-local moving detections for frames whose full pixels cannot be retained.
// Only catalogue-only fits may use them. A missing result requests the normal
// image path, whereas a failed fit is a complete registration result.
class MovingStarCatalog {
public:
    enum class Model { Translation, Similarity, Affine };
    static std::optional<MovingStarCatalog> capture(const ImageBuffer&, const RegistrationOptions&);
    std::optional<RegistrationResult> match(const PreparedRegistrationReference&, Model) const;
    std::size_t bytes() const { return sizeof(*this) + stars_.capacity() * sizeof(Star); }
private:
    MovingStarCatalog() = default;
    StarDetectionOptions options_;
    std::uint32_t width_, height_;
    std::uint16_t channels_;
    std::vector<Star> stars_;
};

} // namespace photonstack::detail
