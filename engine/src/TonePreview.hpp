#pragma once
#include "photonstack/AstroDevelop.hpp"
#include "photonstack/Stretch.hpp"

namespace photonstack::detail {
// Full-frame statistics and local star corrections precede sampling.
// Only the pointwise display transfer runs on the interactive grid.
struct ToneRange {
    double scale = 0;
    float white = 0;
    bool resolve(AstroDevelopResult&, const AstroDevelopOptions&) const;
};
AstroDevelopResult prepareDevelopment(const ImageBuffer&, const AstroDevelopOptions&, const ImageBuffer* reference,
                                      ToneRange* range = nullptr);
void renderDevelopment(AstroDevelopResult&, const ImageBuffer&, const AstroDevelopOptions&);

struct AutoStatistics {
    double background = 0, mad = 0, minimum = 0, maximum = 0, white = 0;
    bool valid = false;
};
AutoStatistics previewStatistics(const ImageBuffer&);
StretchOptions previewStretch(const AutoStatistics&, float target);
}
