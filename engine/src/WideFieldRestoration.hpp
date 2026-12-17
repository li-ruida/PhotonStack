#pragma once
#include "photonstack/ImageBuffer.hpp"

namespace photonstack::detail {
// Returns the number of field nodes with a measurable directional blur.
unsigned restoreWideFieldStars(ImageBuffer& image, float strength, float noise, bool recoverWings = false);
}
