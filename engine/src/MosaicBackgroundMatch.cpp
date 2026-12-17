#include "photonstack/MosaicDiagnostics.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <numeric>
#include <vector>

namespace photonstack {
namespace {
using RGB = std::array<double, 3>;
using Terms = std::array<double, 6>;
constexpr int cellsPerAxis = 12, samplesPerCell = 16, strips = 6;

struct Cell {
    Terms basis;
    RGB difference;
    int column, row;

    double luminance() const {
        return .2126 * difference[0] + .7152 * difference[1] + .0722 * difference[2];
    }
};

Terms basis(const std::array<double, 4>& bounds, double x, double y) {
    x = std::clamp(2 * (x - bounds[0]) / (bounds[2] - bounds[0]) - 1, -1., 1.);
    y = std::clamp(2 * (y - bounds[1]) / (bounds[3] - bounds[1]) - 1, -1., 1.);
    return {1, x, y, x * y, x * x, y * y};
}

double predict(const Terms& values, const Terms& weights) {
    return std::inner_product(values.begin(), values.end(), weights.begin(), 0.);
}

double quantile(std::vector<double>& v, double f = .5) {
    auto it = v.begin() + static_cast<std::ptrdiff_t>((v.size() - 1) * f);
    std::nth_element(v.begin(), it, v.end());
    return *it;
}

// Use equally weighted grid cells. Exclude bright structure locally in the
// *sum* of the panels, not by the sign of their difference. Median residuals
// reject remaining stars as well as interpolation and weak filament outliers.
std::vector<Cell> collect(const std::array<double, 4>& bounds, const detail::MosaicSeamSampler& sample) {
    struct Point { double x, y, brightness; RGB difference; };
    std::vector<Point> points;
    std::vector<double> values;
    std::vector<Cell> cells;
    for (int j = 0; j < cellsPerAxis; ++j) for (int i = 0; i < cellsPerAxis; ++i) {
        points.clear();
        for (int sy = 0; sy < samplesPerCell; ++sy) for (int sx = 0; sx < samplesPerCell; ++sx) {
            const double x = std::lerp(bounds[0], bounds[2], (i + (sx + .5) / samplesPerCell) / cellsPerAxis);
            const double y = std::lerp(bounds[1], bounds[3], (j + (sy + .5) / samplesPerCell) / cellsPerAxis);
            const auto pair = sample(x, y);
            if (!pair) continue;
            Point point{x, y, 0, {}};
            for (unsigned c = 0; c < 3; ++c) {
                point.brightness += (*pair)[2][c] + (*pair)[3][c];
                point.difference[c] = (*pair)[2][c] - (*pair)[3][c];
            }
            if (std::isfinite(point.brightness)) points.push_back(point);
        }
        if (points.size() * 10 < 3 * samplesPerCell * samplesPerCell) continue;
        const std::size_t count = points.size() * 2 / 3;
        std::nth_element(points.begin(), points.begin() + count, points.end(),
            [](const Point& a, const Point& b) { return a.brightness < b.brightness; });
        double x = 0, y = 0;
        RGB difference{};
        for (unsigned c = 0; c < 3; ++c) {
            values.clear();
            for (std::size_t k = 0; k < count; ++k) {
                if (c == 0) { x += points[k].x; y += points[k].y; }
                values.push_back(points[k].difference[c]);
            }
            difference[c] = quantile(values);
        }
        cells.push_back({basis(bounds, x / count, y / count), difference, i, j});
    }
    return cells;
}

// Small robust ridge regression. The normalized domain makes the shrinkage
// independent of the actual width and height of this overlap.
Terms fit(const std::vector<const Cell*>& training, unsigned n) {
    Terms beta{};
    std::vector<double> errors(training.size());
    for (unsigned iteration = 0; iteration < 3; ++iteration) {
        std::transform(training.begin(), training.end(), errors.begin(), [&](const auto* p) {
            return std::abs(p->luminance() - predict(p->basis, beta));
        });
        const double huber = std::max(1.e-15, 2.2 * quantile(errors));
        double m[6][7]{};
        for (unsigned i = 1; i < n; ++i) m[i][i] = training.size() * .002;
        for (const auto* p : training) {
            const auto& x = p->basis;
            const double y = p->luminance(), error = std::abs(y - predict(x, beta));
            const double weight = iteration && error > huber ? huber / error : 1.;
            for (unsigned i = 0; i < n; ++i) {
                for (unsigned j = 0; j < n; ++j) m[i][j] += weight * x[i] * x[j];
                m[i][n] += weight * x[i] * y;
            }
        }
        // Positive definite after ridge regularization. The intercept has
        // positive support in every training split.
        for (unsigned k = 0; k < n; ++k) {
            const double pivot = m[k][k];
            if (!(pivot > 1.e-12)) return {};
            for (unsigned j = k; j <= n; ++j) m[k][j] /= pivot;
            for (unsigned i = 0; i < n; ++i) if (i != k) {
                const double scale = m[i][k];
                for (unsigned j = k; j <= n; ++j) m[i][j] -= scale * m[k][j];
            }
        }
        for (unsigned i = 0; i < n; ++i) beta[i] = m[i][n];
    }
    return beta;
}
} // namespace

double MosaicBackgroundMatch::evaluate(double x, double y) const {
    return std::clamp(predict(basis(bounds, x, y), coefficients), -limit, limit);
}

std::optional<MosaicBackgroundMatch> detail::fitMosaicBackground(
    const std::array<double, 4>& bounds, const MosaicSeamSampler& sample) {
    if (bounds[2] - bounds[0] < 192 || bounds[3] - bounds[1] < 192) return {};
    const auto cells = collect(bounds, sample);
    if (cells.size() < 64) return {};
    std::vector<const Cell*> training, held;
    std::array<int, 2> low{cellsPerAxis, cellsPerAxis}, high{};
    for (const auto& p : cells) for (unsigned axis = 0; axis < 2; ++axis) {
        const int value = axis ? p.row : p.column;
        low[axis] = std::min(low[axis], value);
        high[axis] = std::max(high[axis], value + 1);
    }
    if (high[0] - low[0] < 8 || high[1] - low[1] < 8) return {};
    RGB baseline{}, sum{};
    for (const auto& cell : cells) for (unsigned c = 0; c < 3; ++c) {
        baseline[c] += cell.difference[c] * cell.difference[c];
        sum[c] += cell.difference[c];
    }
    // A remaining constant bias, e.g. a deliberately limited exposure
    // offset, is not evidence for a spatially varying background.
    for (unsigned c = 0; c < 3; ++c)
        if (!(sum[c] * sum[c] < .90 * baseline[c] * cells.size())) return {};
    // Leave out contiguous strips across each axis, including both ends.
    // Compare against the original global exposure correction, held fixed
    // throughout. Require an improvement in each color and both directions.
    const auto amplitudeLimit = [&] {
        std::vector<double> offsets;
        for (const auto* p : training) offsets.push_back(std::abs(p->luminance()));
        return 1.25 * quantile(offsets, .95);
    };
    std::optional<MosaicBackgroundMatch> best;
    for (unsigned degree : {1, 2}) {
        const unsigned n = degree == 1 ? 3 : 6;
        std::array<RGB, 2> error{};
        for (unsigned axis = 0; axis < 2; ++axis) for (int k = 0; k < strips; ++k) {
            training.clear(); held.clear();
            for (const auto& cell : cells) {
                const int index = axis ? cell.row : cell.column;
                const int strip = (index - low[axis]) * strips / (high[axis] - low[axis]);
                (strip == k ? held : training).push_back(&cell);
            }
            if (held.size() < 3) return {};
            const auto beta = fit(training, n);
            const double limit = amplitudeLimit();
            for (const auto* p : held) {
                const double predicted = std::clamp(predict(p->basis, beta), -limit, limit);
                for (unsigned c = 0; c < 3; ++c) {
                    const double residual = p->difference[c] - predicted;
                    error[axis][c] += residual * residual;
                }
            }
        }
        MosaicBackgroundMatch candidate;
        candidate.bounds = bounds;
        candidate.cells = cells.size();
        candidate.degree = degree;
        bool ok = true;
        for (unsigned c = 0; c < 3; ++c) {
            const double sum = .5 * (error[0][c] + error[1][c]);
            if (!(std::max(error[0][c], error[1][c]) < baseline[c] && sum < .75 * baseline[c]))
                ok = false;
            candidate.constantRms[c] = std::sqrt(baseline[c] / cells.size());
            candidate.heldOutRms[c] = std::sqrt(sum / cells.size());
            if (best && candidate.heldOutRms[c] > .90 * best->heldOutRms[c]) ok = false;
        }
        if (ok) best = candidate;
    }
    if (!best) return {};
    training.clear();
    for (const auto& cell : cells) training.push_back(&cell);
    best->limit = amplitudeLimit();
    best->coefficients = fit(training, best->degree == 1 ? 3 : 6);
    return best;
}
} // namespace photonstack
