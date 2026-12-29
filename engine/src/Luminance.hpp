#pragma once

#include <cmath>

namespace photonstack::detail {

// Fix the order of rounding at the same points on arm64 and x86-64.
template<class T>
inline T rec709Luminance(T red, T green, T blue) {
    const T rg = std::fma(T(.2126), red, T(.7152) * green);
    return std::fma(T(.0722), blue, rg);
}

} // namespace photonstack::detail
