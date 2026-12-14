#include "TransformGeometry.hpp"
#include "WideFieldFit.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "../StraightAlphaSampling.hpp"
#ifdef __APPLE__
#include "../MetalCompute.hpp"
#endif

namespace photonstack {
namespace {
using namespace registration;

float sampleNearest(const ImageBuffer& image, int x, int y, std::uint16_t channel) {
    if (x < 0 || y < 0 || x >= static_cast<int>(image.width) || y >= static_cast<int>(image.height)) {
        return 0.0F;
    }
    return image
        .pixels[(static_cast<std::size_t>(y) * image.width + static_cast<std::uint32_t>(x)) * image.channels + channel];
}

// Catmull-Rom reconstruction with a central-cell range clamp. Use the
// existing straight-alpha bilinear sampler near boundaries or incomplete
// coverage; negative kernel weights must never extrapolate through masks.
void sampleRegisteredPixel(const ImageBuffer& image, float x, float y, RegistrationInterpolation interpolation, float* out) {
    if (interpolation == RegistrationInterpolation::Bilinear || !std::isfinite(x) || !std::isfinite(y) ||
        x < 1 || y < 1 || x >= static_cast<float>(image.width) - 2 || y >= static_cast<float>(image.height) - 2) {
        detail::sampleBilinearPixel(image, x, y, false, out);
        return;
    }
    const int ix = static_cast<int>(std::floor(x)), iy = static_cast<int>(std::floor(y));
    const auto weights = [](float t) {
        return std::array<double, 4>{-.5*t + t*t - .5*t*t*t,
                                    1 - 2.5*t*t + 1.5*t*t*t,
                                    .5*t + 2*t*t - 1.5*t*t*t,
                                    -.5*t*t + .5*t*t*t};
    };
    const auto wx = weights(x-ix), wy = weights(y-iy);
    // renderMappedRows has already validated every source sample. Specialize
    // the contiguous RGB stencil so the compiler can vectorize across channels
    // without changing the order of the 16 double-precision additions.
    const auto stencil = [&]<unsigned stride, unsigned colors>() {
        const auto step = stride ? stride : image.channels;
        const auto row = std::size_t(image.width) * step;
        const auto* origin = image.pixels.data() + (iy - 1) * row + std::size_t(ix - 1) * step;
        for (unsigned base = 0; base < (stride ? colors : image.channels); base += colors) {
            std::array<double, colors> sums{};
            for (int j = 0; j < 4; ++j) {
                for (int i = 0; i < 4; ++i) {
                    const auto* source = origin + j * row + i * step + base;
                    if constexpr (stride == 4) {
                        if (source[3] != 1.F) {
                            detail::sampleBilinearPixel(image, x, y, false, out);
                            return;
                        }
                    }
                    const double weight = wx[i] * wy[j];
                    for (unsigned c = 0; c < colors; ++c) sums[c] += weight * source[c];
                }
            }
            for (unsigned c = 0; c < colors; ++c) {
                const auto* cell = origin + row + step + base + c;
                const auto lo = std::min({cell[0], cell[step], cell[row], cell[row + step]});
                const auto hi = std::max({cell[0], cell[step], cell[row], cell[row + step]});
                out[base + c] = std::clamp(float(sums[c]), lo, hi);
            }
        }
        if constexpr (stride == 4) {
            // The four float bilinear weights can sum to slightly less than
            // unity even on a completely opaque stencil.
            const float tx = x - ix, ty = y - iy;
            out[3] = float(double((1.F - tx) * (1.F - ty)) + double(tx * (1.F - ty)) +
                           double((1.F - tx) * ty) + double(tx * ty));
        }
    };
    if (image.channels == 4) stencil.operator()<4, 3>();
    else if (image.channels == 3) stencil.operator()<3, 3>();
    else stencil.operator()<0, 1>();
}

struct LocalGridControl {
    float distanceSquared = 0.0F;
    float x = 0.0F;
    float y = 0.0F;
    float dx = 0.0F;
    float dy = 0.0F;
};

struct LocalCorrection {
    bool ok = false;
    float dxDu = 0.0F;
    float dxDv = 0.0F;
    float dxOffset = 0.0F;
    float dyDu = 0.0F;
    float dyDv = 0.0F;
    float dyOffset = 0.0F;
};

LocalCorrection weightedAverageCorrection(const std::vector<LocalGridControl>& controls, float sigmaSquared) {
    float weightSum = 0.0F;
    float dxSum = 0.0F;
    float dySum = 0.0F;
    for (const auto& point : controls) {
        const float weight = std::exp(-point.distanceSquared / (2.0F * sigmaSquared)) /
                             std::max(16.0F, point.distanceSquared);
        weightSum += weight;
        dxSum += weight * point.dx;
        dySum += weight * point.dy;
    }
    if (weightSum <= 1.0e-8F) {
        return {};
    }
    return {.ok = true, .dxOffset = dxSum / weightSum, .dyOffset = dySum / weightSum};
}

LocalCorrection fitLocalAffineCorrection(const std::vector<LocalGridControl>& controls, float x, float y,
                                         float imageCenterX, float imageCenterY, float normalization,
                                         float sigmaSquared) {
    if (controls.size() < 6) {
        return weightedAverageCorrection(controls, sigmaSquared);
    }

    double normal[3][3] = {};
    double rhsX[3] = {};
    double rhsY[3] = {};
    double totalWeight = 0.0;
    for (const auto& point : controls) {
        const double terms[3] = {
            static_cast<double>((point.x - x) / normalization),
            static_cast<double>((point.y - y) / normalization),
            1.0,
        };
        const double weight =
            static_cast<double>(std::exp(-point.distanceSquared / (2.0F * sigmaSquared)) /
                                std::max(36.0F, point.distanceSquared));
        totalWeight += weight;
        for (int row = 0; row < 3; ++row) {
            rhsX[row] += weight * terms[row] * point.dx;
            rhsY[row] += weight * terms[row] * point.dy;
            for (int column = 0; column < 3; ++column) {
                normal[row][column] += weight * terms[row] * terms[column];
            }
        }
    }
    if (totalWeight <= 1.0e-9) {
        return {};
    }

    const double slopeRegularization = std::max(1.0e-6, totalWeight * 2.5e-3);
    const double offsetRegularization = std::max(1.0e-6, totalWeight * 1.0e-6);
    normal[0][0] += slopeRegularization;
    normal[1][1] += slopeRegularization;
    normal[2][2] += offsetRegularization;

    double matrixX[3][4] = {};
    double matrixY[3][4] = {};
    for (int row = 0; row < 3; ++row) {
        for (int column = 0; column < 3; ++column) {
            matrixX[row][column] = normal[row][column];
            matrixY[row][column] = normal[row][column];
        }
        matrixX[row][3] = rhsX[row];
        matrixY[row][3] = rhsY[row];
    }

    double solutionX[3] = {};
    double solutionY[3] = {};
    if (!solve3x3(matrixX, solutionX) || !solve3x3(matrixY, solutionY)) {
        return weightedAverageCorrection(controls, sigmaSquared);
    }

    const double centerOffsetX = static_cast<double>((imageCenterX - x) / normalization);
    const double centerOffsetY = static_cast<double>((imageCenterY - y) / normalization);
    return {
        .ok = true,
        .dxDu = static_cast<float>(solutionX[0]),
        .dxDv = static_cast<float>(solutionX[1]),
        .dxOffset = static_cast<float>(solutionX[2] + solutionX[0] * centerOffsetX + solutionX[1] * centerOffsetY),
        .dyDu = static_cast<float>(solutionY[0]),
        .dyDv = static_cast<float>(solutionY[1]),
        .dyOffset = static_cast<float>(solutionY[2] + solutionY[0] * centerOffsetX + solutionY[1] * centerOffsetY),
    };
}

template <typename Mapper, typename Sampler>
bool renderMappedRows(const ImageBuffer& image, const RegistrationRowConsumer& consumer,
                      const RegistrationPixelGrid* grid, Mapper mapper, Sampler sampler,
                      std::optional<RegistrationInterpolation> metalInterpolation = {}) {
    if (!consumer || !validImageBuffer(image)) return false;
#ifdef __APPLE__
    if (metalInterpolation && !grid && image.channels == 4 && image.pixelCount() >= 65536 &&
        image.pixelCount() <= UINT32_MAX) {
        std::vector<float> coordinates(2 * image.pixelCount());
        detail::parallelRanges(image.height, std::max<std::size_t>(1, 8192 / image.width),
            [&](std::size_t begin, std::size_t end) noexcept {
                for (auto y = begin; y < end; ++y) for (unsigned x = 0; x < image.width; ++x) {
                    const auto [sx, sy] = mapper(x, static_cast<unsigned>(y));
                    const auto i = 2 * (y * image.width + x);
                    coordinates[i] = sx;
                    coordinates[i + 1] = sy;
                }
            });
        ImageBuffer result;
        if (detail::metalMappedWarp(image, coordinates, *metalInterpolation, result)) {
            const auto stride = std::size_t(image.width) * image.channels;
            for (unsigned y = 0; y < image.height; ++y)
                if (!consumer(y, result.pixels.data() + y * stride, stride)) return false;
            return true;
        }
    }
#endif
    const auto render = [&](std::uint32_t width, std::uint32_t height, auto targetX, auto targetY) {
        const auto rowSamples = static_cast<std::size_t>(width) * image.channels;
        // A bounded strip lets independent rows share the pool and still calls
        // streaming consumers in order on their original thread.
        const std::size_t rows = std::min<std::size_t>(height, std::max<std::size_t>(1,
            std::min<std::size_t>(64, 1024 * 1024 / (sizeof(float) * rowSamples))));
        std::vector<float> strip(rows * rowSamples);
        for (std::size_t first = 0; first < height; first += rows) {
            const auto count = std::min<std::size_t>(rows, height - first);
            detail::parallelRanges(count, std::max<std::size_t>(1, 8192 / width),
                [&](std::size_t begin, std::size_t end) noexcept {
                    for (auto row = begin; row < end; ++row) {
                        const auto sy = targetY(static_cast<std::uint32_t>(first + row));
                        float* out = strip.data() + row * rowSamples;
                        for (std::uint32_t x = 0; x < width; ++x) {
                            const auto source = mapper(targetX(x), sy);
                            sampler(source.first, source.second, out);
                            out += image.channels;
                        }
                    }
                });
            for (std::size_t row = 0; row < count; ++row)
                if (!consumer(static_cast<std::uint32_t>(first + row), strip.data() + row * rowSamples, rowSamples)) return false;
        }
        return true;
    };
    if (!grid) {
        const auto identity = [](std::uint32_t i) { return i; };
        return render(image.width, image.height, identity, identity);
    }
    const auto validAxis = [](const auto& axis, std::uint32_t limit) {
        return !axis.empty() && axis.size() <= limit && std::is_sorted(axis.begin(), axis.end()) &&
            axis.back() < limit && std::adjacent_find(axis.begin(), axis.end()) == axis.end();
    };
    if (!validAxis(grid->columns, image.width) || !validAxis(grid->rows, image.height)) return false;
    return render(static_cast<std::uint32_t>(grid->columns.size()), static_cast<std::uint32_t>(grid->rows.size()),
        [&](std::uint32_t x) { return grid->columns[x]; }, [&](std::uint32_t y) { return grid->rows[y]; });
}

template <typename Render>
ImageBuffer collectRegisteredRows(const ImageBuffer& image, const RegistrationPixelGrid* grid, Render render) {
    const detail::StageScope timer(detail::Stage::Warp);
    ImageBuffer output;
    output.width = grid ? static_cast<std::uint32_t>(grid->columns.size()) : image.width;
    output.height = grid ? static_cast<std::uint32_t>(grid->rows.size()) : image.height;
    output.channels = image.channels;
    output.format = image.format;
    output.colorEncoding = image.colorEncoding;
    output.sourceBitsPerChannel = image.sourceBitsPerChannel;
    // Allocate after the renderer has checked dimensions, grid and transform.
    const auto collect = [&](std::uint32_t y, const float* row, std::size_t count) {
        if (y == 0) output.pixels.resize(output.sampleCount());
        std::copy_n(row, count, output.pixels.data() + static_cast<std::size_t>(y) * count);
        return true;
    };
    return render(collect) ? std::move(output) : ImageBuffer{};
}

class DistortionCoordinateMapper {
  public:
    DistortionCoordinateMapper(const DistortionTransform& transform, std::uint32_t width, std::uint32_t height)
        : transform_(transform), inverse_(inverseProjectiveMatrix(transform.projective)),
          cosine_(std::cos(transform.global.rotationRadians)), sine_(std::sin(transform.global.rotationRadians)),
          width_(width), height_(height),
          imageCenterX_(static_cast<float>(width - 1) * 0.5F),
          imageCenterY_(static_cast<float>(height - 1) * 0.5F),
          normalization_(std::max<float>(1.0F, std::max(width, height))) {
        if (transform_.controlPoints.empty()) {
            return;
        }

        gridWidth_ = width_ / gridSpacing_ + 2;
        gridHeight_ = height_ / gridSpacing_ + 2;
        const auto gridSize = static_cast<std::size_t>(gridWidth_) * gridHeight_;
        gridDxDu_.assign(gridSize, 0.0F);
        gridDxDv_.assign(gridSize, 0.0F);
        gridDxOffset_.assign(gridSize, 0.0F);
        gridDyDu_.assign(gridSize, 0.0F);
        gridDyDv_.assign(gridSize, 0.0F);
        gridDyOffset_.assign(gridSize, 0.0F);

        const float sigma = std::max(1.0F, transform_.influenceRadius);
        const float sigmaSquared = sigma * sigma;
        detail::parallelRanges(gridHeight_, 2, [&](std::size_t first, std::size_t last) {
            for (auto row = first; row < last; ++row) {
                const auto gy = static_cast<std::uint32_t>(row);
            for (std::uint32_t gx = 0; gx < gridWidth_; ++gx) {
                const float x = static_cast<float>(std::min(gx * gridSpacing_, width_ - 1));
                const float y = static_cast<float>(std::min(gy * gridSpacing_, height_ - 1));
                std::vector<LocalGridControl> nearby;
                nearby.reserve(transform_.controlPoints.size());
                for (const auto& point : transform_.controlPoints) {
                    const float dx = x - point.x;
                    const float dy = y - point.y;
                    nearby.push_back({
                        .distanceSquared = dx * dx + dy * dy,
                        .x = point.x,
                        .y = point.y,
                        .dx = point.dx,
                        .dy = point.dy,
                    });
                }

                const std::size_t keepCount = std::min<std::size_t>(nearby.size(), 28);
                if (keepCount == 0) {
                    continue;
                }
                if (keepCount < nearby.size()) {
                    std::nth_element(nearby.begin(), nearby.begin() + static_cast<std::ptrdiff_t>(keepCount),
                                     nearby.end(), [](const LocalGridControl& left, const LocalGridControl& right) {
                                         return left.distanceSquared < right.distanceSquared;
                                     });
                }
                nearby.resize(keepCount);

                std::vector<float> localDx;
                std::vector<float> localDy;
                localDx.reserve(nearby.size());
                localDy.reserve(nearby.size());
                for (const auto& point : nearby) {
                    localDx.push_back(point.dx);
                    localDy.push_back(point.dy);
                }
                const auto median = [](std::vector<float>& values) {
                    const auto middle = values.begin() + static_cast<std::ptrdiff_t>(values.size() / 2);
                    std::nth_element(values.begin(), middle, values.end());
                    return *middle;
                };
                const float medianDx = median(localDx);
                const float medianDy = median(localDy);

                std::vector<LocalGridControl> filtered;
                filtered.reserve(nearby.size());
                const float correctionLimit = std::max(8.0F, sigma * 0.14F);
                for (const auto& point : nearby) {
                    const float correctionDx = point.dx - medianDx;
                    const float correctionDy = point.dy - medianDy;
                    if (correctionDx * correctionDx + correctionDy * correctionDy <=
                        correctionLimit * correctionLimit) {
                        filtered.push_back(point);
                    }
                }
                if (filtered.size() < 6) {
                    filtered = std::move(nearby);
                }

                const auto correction = fitLocalAffineCorrection(filtered, x, y, imageCenterX_, imageCenterY_,
                                                                  normalization_, sigmaSquared);
                if (!correction.ok) {
                    continue;
                }
                const auto index = static_cast<std::size_t>(gy) * gridWidth_ + gx;
                gridDxDu_[index] = correction.dxDu;
                gridDxDv_[index] = correction.dxDv;
                gridDxOffset_[index] = correction.dxOffset;
                gridDyDu_[index] = correction.dyDu;
                gridDyDv_[index] = correction.dyDv;
                gridDyOffset_[index] = correction.dyOffset;
            }
            }
        });
    }

    std::pair<float, float> sourceForTarget(float targetX, float targetY) const {
        const auto base = baselineSourceForTarget(targetX, targetY);
        const auto polynomial = polynomialForTarget(targetX, targetY);
        if (transform_.controlPoints.empty())
            return {base.first + polynomial.first, base.second + polynomial.second};
        const auto local = localCorrectionForTarget(targetX, targetY);
        // Keep the inverse-warp Float32 evaluation order. Forward iteration
        // uses the combined correction, but regrouping this sum moves pixels.
        return {base.first + polynomial.first + local.first, base.second + polynomial.second + local.second};
    }

    std::pair<float, float> targetForSource(float sourceX, float sourceY) const {
        auto target = baselineTargetForSource(sourceX, sourceY);
        if (!transform_.usePolynomial && transform_.controlPoints.empty()) {
            return target;
        }

        for (int iteration = 0; iteration < 5; ++iteration) {
            const auto correction = correctionForTarget(target.first, target.second);
            const auto next = baselineTargetForSource(sourceX - correction.first, sourceY - correction.second);
            if (!std::isfinite(next.first) || !std::isfinite(next.second)) {
                break;
            }
            const float dx = next.first - target.first;
            const float dy = next.second - target.second;
            target = next;
            if (dx * dx + dy * dy < 1.0e-6F) {
                break;
            }
        }
        return target;
    }

  private:
    static constexpr std::uint32_t gridSpacing_ = 32;

    std::pair<float, float> baselineSourceForTarget(float targetX, float targetY) const {
        if (transform_.useProjective) return applyInverseProjective(targetX, targetY, inverse_);
        const float x = targetX - transform_.global.dx, y = targetY - transform_.global.dy;
        const float scale = std::max(1.e-6F, transform_.global.scale);
        return {(cosine_ * x + sine_ * y) / scale, (-sine_ * x + cosine_ * y) / scale};
    }

    std::pair<float, float> baselineTargetForSource(float sourceX, float sourceY) const {
        if (transform_.useProjective) {
            return applyProjectivePoint(sourceX, sourceY, transform_.projective);
        }
        const float cosTheta = cosine_;
        const float sinTheta = sine_;
        return {
            transform_.global.scale * (cosTheta * sourceX - sinTheta * sourceY) + transform_.global.dx,
            transform_.global.scale * (sinTheta * sourceX + cosTheta * sourceY) + transform_.global.dy,
        };
    }

    float sampleGrid(const std::vector<float>& grid, float x, float y) const {
        if (grid.empty()) {
            return 0.0F;
        }
        const float gx = std::clamp(x / static_cast<float>(gridSpacing_), 0.0F,
                                    static_cast<float>(gridWidth_ - 1));
        const float gy = std::clamp(y / static_cast<float>(gridSpacing_), 0.0F,
                                    static_cast<float>(gridHeight_ - 1));
        const auto x0 = static_cast<std::uint32_t>(std::floor(gx));
        const auto y0 = static_cast<std::uint32_t>(std::floor(gy));
        const auto x1 = std::min<std::uint32_t>(x0 + 1, gridWidth_ - 1);
        const auto y1 = std::min<std::uint32_t>(y0 + 1, gridHeight_ - 1);
        const float tx = gx - static_cast<float>(x0);
        const float ty = gy - static_cast<float>(y0);
        const auto index = [&](std::uint32_t px, std::uint32_t py) {
            return static_cast<std::size_t>(py) * gridWidth_ + px;
        };
        const float top = grid[index(x0, y0)] + (grid[index(x1, y0)] - grid[index(x0, y0)]) * tx;
        const float bottom = grid[index(x0, y1)] + (grid[index(x1, y1)] - grid[index(x0, y1)]) * tx;
        return top + (bottom - top) * ty;
    }

    std::pair<float, float> polynomialForTarget(float targetX, float targetY) const {
        return transform_.usePolynomial
            ? evaluatePolynomialCorrection(targetX, targetY, width_, height_, transform_.polynomialDx, transform_.polynomialDy)
            : std::pair<float, float>{0.F, 0.F};
    }

    std::pair<float, float> correctionForTarget(float targetX, float targetY) const {
        const auto polynomial = polynomialForTarget(targetX, targetY);
        if (transform_.controlPoints.empty()) return polynomial;
        const auto local = localCorrectionForTarget(targetX, targetY);
        return {polynomial.first + local.first, polynomial.second + local.second};
    }

    std::pair<float, float> localCorrectionForTarget(float targetX, float targetY) const {
        const float normalizedX = (targetX - imageCenterX_) / normalization_;
        const float normalizedY = (targetY - imageCenterY_) / normalization_;
        const float localX = sampleGrid(gridDxDu_, targetX, targetY) * normalizedX +
                             sampleGrid(gridDxDv_, targetX, targetY) * normalizedY +
                             sampleGrid(gridDxOffset_, targetX, targetY);
        const float localY = sampleGrid(gridDyDu_, targetX, targetY) * normalizedX +
                             sampleGrid(gridDyDv_, targetX, targetY) * normalizedY +
                             sampleGrid(gridDyOffset_, targetX, targetY);
        return {localX, localY};
    }

    const DistortionTransform& transform_;
    const std::array<double, 9> inverse_;
    const float cosine_, sine_;
    std::uint32_t width_ = 0;
    std::uint32_t height_ = 0;
    std::uint32_t gridWidth_ = 0;
    std::uint32_t gridHeight_ = 0;
    float imageCenterX_ = 0.0F;
    float imageCenterY_ = 0.0F;
    float normalization_ = 1.0F;
    std::vector<float> gridDxDu_;
    std::vector<float> gridDxDv_;
    std::vector<float> gridDxOffset_;
    std::vector<float> gridDyDu_;
    std::vector<float> gridDyDv_;
    std::vector<float> gridDyOffset_;
};

} // namespace

std::vector<std::pair<float, float>> registration::distortionSourcePositions(const DistortionTransform& transform,
    std::uint32_t width, std::uint32_t height, std::span<const MatchedStarPair> pairs) {
    const DistortionCoordinateMapper mapper(transform, width, height);
    std::vector<std::pair<float, float>> positions;
    positions.reserve(pairs.size());
    for (const auto& pair : pairs) positions.push_back(mapper.sourceForTarget(pair.reference.x, pair.reference.y));
    return positions;
}

bool Registration::renderTranslationRows(const ImageBuffer& image, Translation translation,
                                         const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid) const {
    if (!std::isfinite(translation.dx) || !std::isfinite(translation.dy)) {
        return false;
    }
    if (interpolation_ != RegistrationInterpolation::Bilinear)
        return renderSimilarityRows(image, {1, 0, translation.dx, translation.dy}, consumer, grid);
    return renderMappedRows(
        image, consumer, grid,
        [&](std::uint32_t x, std::uint32_t y) {
            return std::pair<int, int>{
                static_cast<int>(std::lround(static_cast<float>(x) - translation.dx)),
                static_cast<int>(std::lround(static_cast<float>(y) - translation.dy)),
            };
        },
        [&](int sourceX, int sourceY, float* out) {
            for (unsigned c = 0; c < image.channels; ++c) out[c] = sampleNearest(image, sourceX, sourceY, c);
        });
}

bool Registration::renderSimilarityRows(const ImageBuffer& image, SimilarityTransform transform,
                                        const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid) const {
    if (!finiteSimilarityTransform(transform)) {
        return false;
    }
    const float scale = std::max(1.0e-6F, transform.scale);
    const float cosTheta = std::cos(transform.rotationRadians);
    const float sinTheta = std::sin(transform.rotationRadians);
    return renderMappedRows(
        image, consumer, grid,
        [&](std::uint32_t x, std::uint32_t y) {
            const float targetX = static_cast<float>(x) - transform.dx;
            const float targetY = static_cast<float>(y) - transform.dy;
            return std::pair<float, float>{
                (cosTheta * targetX + sinTheta * targetY) / scale,
                (-sinTheta * targetX + cosTheta * targetY) / scale,
            };
        },
        [&](float sourceX, float sourceY, float* out) {
            sampleRegisteredPixel(image, sourceX, sourceY, interpolation_, out);
        });
}

bool Registration::renderAffineRows(const ImageBuffer& image, AffineTransform transform,
                                    const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid) const {
    if (!finiteAffineTransform(transform)) {
        return false;
    }
    const float determinant = transform.a * transform.d - transform.b * transform.c;
    if (std::fabs(determinant) < 1.0e-8F) {
        return renderMappedRows(
            image, consumer, grid, [](std::uint32_t, std::uint32_t) { return std::pair<float, float>{0.0F, 0.0F}; },
            [&](float, float, float* out) { std::fill_n(out, image.channels, 0.F); });
    }
    const float invA = transform.d / determinant;
    const float invB = -transform.b / determinant;
    const float invC = -transform.c / determinant;
    const float invD = transform.a / determinant;
    return renderMappedRows(
        image, consumer, grid,
        [&](std::uint32_t x, std::uint32_t y) {
            const float targetX = static_cast<float>(x) - transform.dx;
            const float targetY = static_cast<float>(y) - transform.dy;
            return std::pair<float, float>{invA * targetX + invB * targetY, invC * targetX + invD * targetY};
        },
        [&](float sourceX, float sourceY, float* out) {
            sampleRegisteredPixel(image, sourceX, sourceY, interpolation_, out);
        });
}

bool Registration::renderDistortionRows(const ImageBuffer& image, const DistortionTransform& transform,
                                        const RegistrationRowConsumer& consumer, const RegistrationPixelGrid* grid) const {
    if (!validImageBuffer(image) || !finiteDistortionTransform(transform)) {
        return false;
    }
    if (transform.controlPoints.empty() && !transform.useProjective && !transform.usePolynomial)
        return renderSimilarityRows(image, transform.global, consumer, grid);
    const DistortionCoordinateMapper mapper(transform, image.width, image.height);
    return renderMappedRows(image, consumer, grid,
        [&](std::uint32_t x, std::uint32_t y) { return mapper.sourceForTarget(float(x), float(y)); },
        [&](float x, float y, float* out) { sampleRegisteredPixel(image, x, y, interpolation_, out); },
        backend_ == ComputeBackend::Metal ? std::optional(interpolation_) : std::nullopt);
}

bool Registration::renderDistortionForwardRows(const ImageBuffer& image, const DistortionTransform& transform,
                                               const RegistrationCoordinateConsumer& consumer) const {
    if (!consumer || !validImageBuffer(image) || !finiteDistortionTransform(transform)) {
        return false;
    }

    const DistortionCoordinateMapper mapper(transform, image.width, image.height);
    std::vector<float> coordinates(static_cast<std::size_t>(image.width) * 2, 0.0F);
    for (std::uint32_t y = 0; y < image.height; ++y) {
        for (std::uint32_t x = 0; x < image.width; ++x) {
            const auto target = mapper.targetForSource(static_cast<float>(x), static_cast<float>(y));
            const auto offset = static_cast<std::size_t>(x) * 2;
            coordinates[offset] = target.first;
            coordinates[offset + 1] = target.second;
        }
        if (!consumer(y, coordinates.data(), coordinates.size())) {
            return false;
        }
    }
    return true;
}

ImageBuffer Registration::applyTranslation(const ImageBuffer& image, Translation translation,
                                          const RegistrationPixelGrid* grid) const {
    if (interpolation_ != RegistrationInterpolation::Bilinear)
        return applySimilarity(image, {1, 0, translation.dx, translation.dy}, grid);
    const detail::StageScope scope(detail::Stage::Warp);
    if (backend_ == ComputeBackend::Metal) detail::recordBackend("cpu", "integer translation sampler");
    return collectRegisteredRows(image, grid, [&](const auto& consume) {
        return renderTranslationRows(image, translation, consume, grid);
    });
}

ImageBuffer Registration::applySimilarity(const ImageBuffer& image, SimilarityTransform transform,
                                          const RegistrationPixelGrid* grid) const {
    const detail::StageScope scope(detail::Stage::Warp);
    if (backend_ == ComputeBackend::Metal) {
#ifdef __APPLE__
        if (!grid && image.channels == 4 && image.pixelCount() >= 65536 &&
            image.pixelCount() <= UINT32_MAX && finiteSimilarityTransform(transform) && validImageBuffer(image)) {
            ImageBuffer output;
            if (detail::metalWarp(image, transform, interpolation_, output)) return output;
        } else detail::recordBackend("cpu", "requires a full-size finite RGBA warp of at least 65536 pixels");
#else
        detail::recordBackend("cpu", "Metal unavailable on this platform");
#endif
    } else if (backend_ == ComputeBackend::Automatic) {
        detail::recordBackend("cpu", "automatic uses validated CPU registration");
    }
    return collectRegisteredRows(image, grid, [&](const auto& consume) {
        return renderSimilarityRows(image, transform, consume, grid);
    });
}

ImageBuffer Registration::applyAffine(const ImageBuffer& image, AffineTransform transform,
                                          const RegistrationPixelGrid* grid) const {
    const detail::StageScope scope(detail::Stage::Warp);
#ifdef __APPLE__
    if (backend_ == ComputeBackend::Metal && !grid && image.channels == 4 && image.pixelCount() >= 65536 &&
        image.pixelCount() <= UINT32_MAX && finiteAffineTransform(transform) && validImageBuffer(image)) {
        ImageBuffer result;
        if (detail::metalAffine(image, transform, interpolation_, result)) return result;
    }
#endif
    return collectRegisteredRows(image, grid, [&](const auto& consume) {
        return renderAffineRows(image, transform, consume, grid);
    });
}

ImageBuffer Registration::applyDistortion(const ImageBuffer& image, const DistortionTransform& transform,
                                          const RegistrationPixelGrid* grid) const {
    const detail::StageScope scope(detail::Stage::Warp);
    if (backend_ == ComputeBackend::Metal && transform.controlPoints.empty() && !transform.useProjective && !transform.usePolynomial &&
        finiteDistortionTransform(transform)) return applySimilarity(image, transform.global, grid);
    return collectRegisteredRows(image, grid, [&](const auto& consume) {
        return renderDistortionRows(image, transform, consume, grid);
    });
}

} // namespace photonstack
