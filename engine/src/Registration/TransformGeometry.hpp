#pragma once
#include "photonstack/Registration.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <span>
#include <utility>

namespace photonstack::registration {
inline bool validImageStructure(const ImageBuffer& image) {
    return !image.empty() && image.channels > 0 && image.pixels.size() == image.sampleCount();
}

inline bool validImageSamples(std::span<const float> samples, bool* opaqueRGBA) {
    // Test coverage during the finite scan, before selecting the fast
    // bicubic sampler. One masked pixel keeps the general path for all rows.
    if (opaqueRGBA) {
        if (samples.size() % 4) return false;
        unsigned masked = 0;
        for (std::size_t i = 0; i < samples.size();) {
            const auto end = i + std::min<std::size_t>(4096, samples.size() - i);
            unsigned invalid = 0;
            for (; i < end; i += 4) {
                const auto* p = samples.data() + i;
                for (unsigned c = 0; c < 4; ++c) invalid |= !std::isfinite(p[c]);
                masked |= p[3] != 1.F;
            }
            if (invalid) return false;
        }
        *opaqueRGBA = !masked;
        return true;
    }
    // Reduce a block at a time so the finite scan can use SIMD without
    // sacrificing early exit on a corrupt image.
    for (std::size_t i = 0; i < samples.size();) {
        const auto end = i + std::min<std::size_t>(4096, samples.size() - i);
        unsigned invalid = 0;
        for (; i < end; ++i) invalid |= !std::isfinite(samples[i]);
        if (invalid) return false;
    }
    return true;
}

inline bool validImageBuffer(const ImageBuffer& image, bool* opaqueRGBA = nullptr) {
    if (!validImageStructure(image)) return false;
    if (opaqueRGBA) *opaqueRGBA = false;
    return validImageSamples(image.pixels, image.channels == 4 ? opaqueRGBA : nullptr);
}

inline bool finiteSimilarityTransform(const SimilarityTransform& transform) {
    return std::isfinite(transform.scale) && std::isfinite(transform.rotationRadians) &&
           std::isfinite(transform.dx) && std::isfinite(transform.dy);
}

// Map in the full image coordinate system, including when the sampler only
// has a window of source rows. Keep the arithmetic identical for both paths.
struct RoundedTranslation {
    Translation shift;
    std::pair<int, int> operator()(std::uint32_t x, std::uint32_t y) const {
        return {int(std::lround(float(x) - shift.dx)), int(std::lround(float(y) - shift.dy))};
    }
};

struct InverseSimilarity {
    float scale, cosine, sine, dx, dy;
    explicit InverseSimilarity(SimilarityTransform t)
        : scale(std::max(1.0e-6F, t.scale)), cosine(std::cos(t.rotationRadians)),
          sine(std::sin(t.rotationRadians)), dx(t.dx), dy(t.dy) {}

    std::pair<float, float> operator()(std::uint32_t x, std::uint32_t y) const {
        const float targetX = static_cast<float>(x) - dx;
        const float targetY = static_cast<float>(y) - dy;
        // A single ULP at the boundary changes coverage and rejection counts.
        return {std::fma(cosine, targetX, sine * targetY) / scale,
                std::fma(-sine, targetX, cosine * targetY) / scale};
    }
};

struct InverseAffine {
    float a, b, c, d, dx, dy;
    static float determinant(AffineTransform t) { return t.a * t.d - t.b * t.c; }
    InverseAffine(AffineTransform t, float det)
        : a(t.d / det), b(-t.b / det), c(-t.c / det), d(t.a / det), dx(t.dx), dy(t.dy) {}

    std::pair<float, float> operator()(std::uint32_t x, std::uint32_t y) const {
        const float targetX = static_cast<float>(x) - dx;
        const float targetY = static_cast<float>(y) - dy;
        return {a * targetX + b * targetY, c * targetX + d * targetY};
    }
};

inline bool finiteAffineTransform(const AffineTransform& transform) {
    return std::isfinite(transform.a) && std::isfinite(transform.b) && std::isfinite(transform.c) &&
           std::isfinite(transform.d) && std::isfinite(transform.dx) && std::isfinite(transform.dy);
}

inline bool finiteProjectiveTransform(const ProjectiveTransform& transform) {
    return std::isfinite(transform.h00) && std::isfinite(transform.h01) && std::isfinite(transform.h02) &&
           std::isfinite(transform.h10) && std::isfinite(transform.h11) && std::isfinite(transform.h12) &&
           std::isfinite(transform.h20) && std::isfinite(transform.h21) && std::isfinite(transform.h22);
}

inline bool finiteDistortionTransform(const DistortionTransform& transform) {
    if (!finiteSimilarityTransform(transform.global) || !finiteProjectiveTransform(transform.projective) ||
        !std::isfinite(transform.influenceRadius)) {
        return false;
    }
    const auto finiteValue = [](float value) { return std::isfinite(value); };
    if (!std::all_of(transform.polynomialDx.begin(), transform.polynomialDx.end(), finiteValue) ||
        !std::all_of(transform.polynomialDy.begin(), transform.polynomialDy.end(), finiteValue)) {
        return false;
    }
    return std::all_of(transform.controlPoints.begin(), transform.controlPoints.end(), [](const auto& point) {
        return std::isfinite(point.x) && std::isfinite(point.y) && std::isfinite(point.dx) &&
               std::isfinite(point.dy);
    });
}

inline bool solve3x3(double matrix[3][4], double out[3]) {
    for (int column = 0; column < 3; ++column) {
        int pivot = column;
        for (int row = column + 1; row < 3; ++row) {
            if (std::fabs(matrix[row][column]) > std::fabs(matrix[pivot][column])) {
                pivot = row;
            }
        }
        if (std::fabs(matrix[pivot][column]) < 1.0e-9) {
            return false;
        }
        if (pivot != column) {
            for (int k = column; k < 4; ++k) {
                std::swap(matrix[column][k], matrix[pivot][k]);
            }
        }

        const double divisor = matrix[column][column];
        for (int k = column; k < 4; ++k) {
            matrix[column][k] /= divisor;
        }
        for (int row = 0; row < 3; ++row) {
            if (row == column) {
                continue;
            }
            const double factor = matrix[row][column];
            for (int k = column; k < 4; ++k) {
                matrix[row][k] -= factor * matrix[column][k];
            }
        }
    }

    out[0] = matrix[0][3];
    out[1] = matrix[1][3];
    out[2] = matrix[2][3];
    return true;
}

inline std::pair<float, float> applyProjectivePoint(float x, float y, ProjectiveTransform transform) {
    const double denominator =
        static_cast<double>(transform.h20) * x + static_cast<double>(transform.h21) * y + transform.h22;
    if (std::fabs(denominator) < 1.0e-9) {
        const float quietNaN = std::numeric_limits<float>::quiet_NaN();
        return {quietNaN, quietNaN};
    }
    return {
        static_cast<float>((static_cast<double>(transform.h00) * x + static_cast<double>(transform.h01) * y +
                            transform.h02) /
                           denominator),
        static_cast<float>((static_cast<double>(transform.h10) * x + static_cast<double>(transform.h11) * y +
                            transform.h12) /
                           denominator),
    };
}

inline std::array<double, 9> inverseProjectiveMatrix(ProjectiveTransform transform) {
    const double h00 = transform.h00;
    const double h01 = transform.h01;
    const double h02 = transform.h02;
    const double h10 = transform.h10;
    const double h11 = transform.h11;
    const double h12 = transform.h12;
    const double h20 = transform.h20;
    const double h21 = transform.h21;
    const double h22 = transform.h22;

    const double c00 = h11 * h22 - h12 * h21;
    const double c01 = h02 * h21 - h01 * h22;
    const double c02 = h01 * h12 - h02 * h11;
    const double c10 = h12 * h20 - h10 * h22;
    const double c11 = h00 * h22 - h02 * h20;
    const double c12 = h02 * h10 - h00 * h12;
    const double c20 = h10 * h21 - h11 * h20;
    const double c21 = h01 * h20 - h00 * h21;
    const double c22 = h00 * h11 - h01 * h10;
    const double determinant = h00 * c00 + h01 * c10 + h02 * c20;
    if (!std::isfinite(determinant) || std::fabs(determinant) < 1.0e-12) {
        return {};
    }

    return {c00 / determinant, c01 / determinant, c02 / determinant,
            c10 / determinant, c11 / determinant, c12 / determinant,
            c20 / determinant, c21 / determinant, c22 / determinant};
}
inline std::pair<float, float> applyInverseProjective(float x, float y, const std::array<double, 9>& m) {
    const double denominator = m[6] * x + m[7] * y + m[8];
    if (!std::isfinite(denominator) || std::fabs(denominator) < 1.0e-9) {
        return {std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::quiet_NaN()};
    }
    return {
        static_cast<float>((m[0] * x + m[1] * y + m[2]) / denominator),
        static_cast<float>((m[3] * x + m[4] * y + m[5]) / denominator),
    };
}

inline std::array<double, DistortionTransform::polynomialTermCount> polynomialTerms(float x, float y,
                                                                             std::uint32_t width,
                                                                             std::uint32_t height) {
    const double centerX = static_cast<double>(width - 1) * 0.5;
    const double centerY = static_cast<double>(height - 1) * 0.5;
    const double normalization = std::max<double>(1.0, std::max(width, height));
    const double u = (static_cast<double>(x) - centerX) / normalization;
    const double v = (static_cast<double>(y) - centerY) / normalization;
    return {
        1.0,
        u,
        v,
        u * u,
        u * v,
        v * v,
        u * u * u,
        u * u * v,
        u * v * v,
        v * v * v,
    };
}

inline std::pair<float, float> evaluatePolynomialCorrection(
    float x, float y, std::uint32_t width, std::uint32_t height,
    const std::array<float, DistortionTransform::polynomialTermCount>& coefficientsX,
    const std::array<float, DistortionTransform::polynomialTermCount>& coefficientsY) {
    const auto terms = polynomialTerms(x, y, width, height);
    double dx = 0.0;
    double dy = 0.0;
    for (std::size_t index = 0; index < terms.size(); ++index) {
        dx += static_cast<double>(coefficientsX[index]) * terms[index];
        dy += static_cast<double>(coefficientsY[index]) * terms[index];
    }
    return {static_cast<float>(dx), static_cast<float>(dy)};
}

} // namespace photonstack::registration
