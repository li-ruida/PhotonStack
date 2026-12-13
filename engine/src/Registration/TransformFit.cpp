#include "TransformFit.hpp"
#include "TransformGeometry.hpp"
#include <algorithm>
#include <cmath>
#include <limits>

namespace photonstack::registration {


bool solveLinearSystem(std::vector<std::vector<double>>& matrix, std::vector<double>& out) {
    const std::size_t size = matrix.size();
    if (size == 0) {
        return false;
    }
    for (const auto& row : matrix) {
        if (row.size() != size + 1 || !std::all_of(row.begin(), row.end(), [](double v) { return std::isfinite(v); })) {
            return false;
        }
    }

    for (std::size_t column = 0; column < size; ++column) {
        std::size_t pivot = column;
        for (std::size_t row = column + 1; row < size; ++row) {
            if (std::fabs(matrix[row][column]) > std::fabs(matrix[pivot][column])) {
                pivot = row;
            }
        }
        if (!std::isfinite(matrix[pivot][column]) || std::fabs(matrix[pivot][column]) < 1.0e-12) {
            return false;
        }
        if (pivot != column) {
            std::swap(matrix[column], matrix[pivot]);
        }

        const double divisor = matrix[column][column];
        for (std::size_t k = column; k <= size; ++k) {
            matrix[column][k] /= divisor;
        }
        for (std::size_t row = 0; row < size; ++row) {
            if (row == column) {
                continue;
            }
            const double factor = matrix[row][column];
            for (std::size_t k = column; k <= size; ++k) {
                matrix[row][k] -= factor * matrix[column][k];
            }
        }
    }

    out.assign(size, 0.0);
    for (std::size_t row = 0; row < size; ++row) {
        out[row] = matrix[row][size];
        if (!std::isfinite(out[row])) return false;
    }
    return true;
}

float affineResidual(const MatchedStarPair& pair, const AffineTransform& transform) {
    const float x = transform.a * pair.moving.x + transform.b * pair.moving.y + transform.dx;
    const float y = transform.c * pair.moving.x + transform.d * pair.moving.y + transform.dy;
    const float residualX = x - pair.reference.x;
    const float residualY = y - pair.reference.y;
    return std::sqrt(residualX * residualX + residualY * residualY);
}

float similarityResidual(const MatchedStarPair& pair, const SimilarityTransform& transform) {
    const float cosTheta = std::cos(transform.rotationRadians);
    const float sinTheta = std::sin(transform.rotationRadians);
    const float x = transform.scale * (cosTheta * pair.moving.x - sinTheta * pair.moving.y) + transform.dx;
    const float y = transform.scale * (sinTheta * pair.moving.x + cosTheta * pair.moving.y) + transform.dy;
    const float residualX = x - pair.reference.x;
    const float residualY = y - pair.reference.y;
    return std::sqrt(residualX * residualX + residualY * residualY);
}

Star applySimilarityToStar(const Star& star, SimilarityTransform transform) {
    const float cosTheta = std::cos(transform.rotationRadians);
    const float sinTheta = std::sin(transform.rotationRadians);
    return {
        .x = transform.scale * (cosTheta * star.x - sinTheta * star.y) + transform.dx,
        .y = transform.scale * (sinTheta * star.x + cosTheta * star.y) + transform.dy,
        .flux = star.flux,
        .peak = star.peak,
        .fwhm = star.fwhm,
        .eccentricity = star.eccentricity,
    };
}

std::pair<float, float> inverseSimilarityPoint(float x, float y, SimilarityTransform transform) {
    const float scale = std::max(1.0e-6F, transform.scale);
    const float cosTheta = std::cos(transform.rotationRadians);
    const float sinTheta = std::sin(transform.rotationRadians);
    const float targetX = x - transform.dx;
    const float targetY = y - transform.dy;
    return {
        (cosTheta * targetX + sinTheta * targetY) / scale,
        (-sinTheta * targetX + cosTheta * targetY) / scale,
    };
}

Star applyProjectiveToStar(const Star& star, ProjectiveTransform transform) {
    const auto [x, y] = applyProjectivePoint(star.x, star.y, transform);
    return {
        .x = x,
        .y = y,
        .flux = star.flux,
        .peak = star.peak,
        .fwhm = star.fwhm,
        .eccentricity = star.eccentricity,
    };
}

float projectiveResidual(const MatchedStarPair& pair, const ProjectiveTransform& transform) {
    const auto [x, y] = applyProjectivePoint(pair.moving.x, pair.moving.y, transform);
    if (!std::isfinite(x) || !std::isfinite(y)) {
        return std::numeric_limits<float>::max();
    }
    const float residualX = x - pair.reference.x;
    const float residualY = y - pair.reference.y;
    return std::sqrt(residualX * residualX + residualY * residualY);
}

std::pair<float, float> inverseProjectivePoint(float x, float y, ProjectiveTransform t) {
    return applyInverseProjective(x, y, inverseProjectiveMatrix(t));
}

void multiply3x3(const double left[3][3], const double right[3][3], double output[3][3]) {
    double result[3][3] = {};
    for (int row = 0; row < 3; ++row) {
        for (int column = 0; column < 3; ++column) {
            for (int k = 0; k < 3; ++k) {
                result[row][column] += left[row][k] * right[k][column];
            }
        }
    }
    for (int row = 0; row < 3; ++row) {
        for (int column = 0; column < 3; ++column) {
            output[row][column] = result[row][column];
        }
    }
}

SimilarityFit fitSimilarityTransform(const std::vector<MatchedStarPair>& pairs, const std::vector<std::size_t>& indices) {
    if (indices.size() < 2) {
        return {};
    }

    double movingCenterX = 0;
    double movingCenterY = 0;
    double referenceCenterX = 0;
    double referenceCenterY = 0;
    for (const auto index : indices) {
        const auto& pair = pairs[index];
        movingCenterX += pair.moving.x;
        movingCenterY += pair.moving.y;
        referenceCenterX += pair.reference.x;
        referenceCenterY += pair.reference.y;
    }
    const double invCount = 1.0 / static_cast<double>(indices.size());
    movingCenterX *= invCount;
    movingCenterY *= invCount;
    referenceCenterX *= invCount;
    referenceCenterY *= invCount;

    double dot = 0;
    double cross = 0;
    double movingEnergy = 0;
    for (const auto index : indices) {
        const auto& pair = pairs[index];
        const double mx = pair.moving.x - movingCenterX;
        const double my = pair.moving.y - movingCenterY;
        const double rx = pair.reference.x - referenceCenterX;
        const double ry = pair.reference.y - referenceCenterY;
        dot += mx * rx + my * ry;
        cross += mx * ry - my * rx;
        movingEnergy += mx * mx + my * my;
    }
    if (movingEnergy <= 0.0F) {
        return {};
    }

    const double scale = std::hypot(dot, cross) / movingEnergy;
    const double rotation = std::atan2(cross, dot);
    const double cosTheta = std::cos(rotation);
    const double sinTheta = std::sin(rotation);
    const double dx = referenceCenterX - scale * (cosTheta * movingCenterX - sinTheta * movingCenterY);
    const double dy = referenceCenterY - scale * (sinTheta * movingCenterX + cosTheta * movingCenterY);

    SimilarityFit fit;
    fit.ok = true;
    fit.transform = {.scale = static_cast<float>(scale), .rotationRadians = static_cast<float>(rotation),
                     .dx = static_cast<float>(dx), .dy = static_cast<float>(dy)};
    fit.affine = {
        .a = static_cast<float>(scale * cosTheta),
        .b = static_cast<float>(-scale * sinTheta),
        .c = static_cast<float>(scale * sinTheta),
        .d = static_cast<float>(scale * cosTheta),
        .dx = static_cast<float>(dx),
        .dy = static_cast<float>(dy),
    };

    double residualSum = 0.0;
    for (const auto index : indices) {
        const float residual = similarityResidual(pairs[index], fit.transform);
        residualSum += static_cast<double>(residual) * residual;
    }
    fit.rms = std::sqrt(residualSum / static_cast<double>(indices.size()));
    return fit;
}

AffineFit fitAffineTransform(const std::vector<MatchedStarPair>& pairs, const std::vector<std::size_t>& indices) {
    if (indices.size() < 3) {
        return {};
    }

    double normal[3][3] = {};
    double rhsX[3] = {};
    double rhsY[3] = {};
    for (const auto index : indices) {
        const auto& pair = pairs[index];
        const double terms[3] = {pair.moving.x, pair.moving.y, 1.0};
        for (int row = 0; row < 3; ++row) {
            rhsX[row] += terms[row] * pair.reference.x;
            rhsY[row] += terms[row] * pair.reference.y;
            for (int column = 0; column < 3; ++column) {
                normal[row][column] += terms[row] * terms[column];
            }
        }
    }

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
        return {};
    }

    AffineFit fit;
    fit.ok = true;
    fit.transform = {
        .a = static_cast<float>(solutionX[0]),
        .b = static_cast<float>(solutionX[1]),
        .c = static_cast<float>(solutionY[0]),
        .d = static_cast<float>(solutionY[1]),
        .dx = static_cast<float>(solutionX[2]),
        .dy = static_cast<float>(solutionY[2]),
    };

    double residualSum = 0.0;
    for (const auto index : indices) {
        const float residual = affineResidual(pairs[index], fit.transform);
        residualSum += static_cast<double>(residual) * residual;
    }
    fit.rms = std::sqrt(residualSum / static_cast<double>(indices.size()));
    return fit;
}

bool plausibleAffineTransform(const AffineTransform& transform) {
    const float determinant = transform.a * transform.d - transform.b * transform.c;
    const float scaleX = std::hypot(transform.a, transform.c);
    const float scaleY = std::hypot(transform.b, transform.d);
    const float scaleRatio = std::max(scaleX, scaleY) / std::max(1.0e-6F, std::min(scaleX, scaleY));
    const float normalizedDot = (transform.a * transform.b + transform.c * transform.d) /
                                std::max(1.0e-6F, scaleX * scaleY);
    return std::isfinite(determinant) && std::isfinite(scaleX) && std::isfinite(scaleY) &&
           determinant > 0.0F && scaleX >= 0.25F && scaleX <= 4.0F &&
           scaleY >= 0.25F && scaleY <= 4.0F && scaleRatio <= 2.0F &&
           std::fabs(normalizedDot) <= 0.80F;
}

AffineFit fitAffineTransformRansac(
    const std::vector<MatchedStarPair>& pairs,
    std::size_t requiredMatches,
    float matchTolerance,
    std::vector<std::size_t>& inliers
) {
    if (pairs.size() < std::max<std::size_t>(3, requiredMatches)) {
        inliers.clear();
        return {};
    }

    const float residualLimit = std::max(2.0F, matchTolerance);
    std::vector<std::size_t> bestInliers;
    float bestRms = std::numeric_limits<float>::max();
    std::uint32_t state = 0x9e3779b9U ^ static_cast<std::uint32_t>(pairs.size());
    const auto nextIndex = [&]() {
        state = state * 1664525U + 1013904223U;
        return static_cast<std::size_t>(state % static_cast<std::uint32_t>(pairs.size()));
    };
    const std::size_t iterations = std::min<std::size_t>(1200, std::max<std::size_t>(240, pairs.size() * 8));
    for (std::size_t iteration = 0; iteration < iterations; ++iteration) {
        std::array<std::size_t, 3> sample = {nextIndex(), nextIndex(), nextIndex()};
        if (sample[0] == sample[1] || sample[0] == sample[2] || sample[1] == sample[2]) {
            continue;
        }
        const std::vector<std::size_t> sampleIndices(sample.begin(), sample.end());
        const auto candidate = fitAffineTransform(pairs, sampleIndices);
        if (!candidate.ok || !plausibleAffineTransform(candidate.transform)) {
            continue;
        }

        std::vector<std::size_t> candidateInliers;
        candidateInliers.reserve(pairs.size());
        double residualSum = 0.0;
        for (std::size_t index = 0; index < pairs.size(); ++index) {
            const float residual = affineResidual(pairs[index], candidate.transform);
            if (residual <= residualLimit) {
                candidateInliers.push_back(index);
                residualSum += static_cast<double>(residual) * residual;
            }
        }
        if (candidateInliers.size() < std::max<std::size_t>(3, requiredMatches)) {
            continue;
        }
        const float rms = static_cast<float>(std::sqrt(residualSum / static_cast<double>(candidateInliers.size())));
        if (candidateInliers.size() > bestInliers.size() ||
            (candidateInliers.size() == bestInliers.size() && rms < bestRms)) {
            bestInliers = std::move(candidateInliers);
            bestRms = rms;
        }
    }

    if (bestInliers.size() < std::max<std::size_t>(3, requiredMatches)) {
        inliers.clear();
        return {};
    }
    auto fit = fitAffineTransform(pairs, bestInliers);
    if (!fit.ok || !plausibleAffineTransform(fit.transform)) {
        inliers.clear();
        return {};
    }

    for (int iteration = 0; iteration < 4; ++iteration) {
        const float refinedLimit = std::max({residualLimit, fit.rms * 2.0F, 2.0F});
        std::vector<std::size_t> refined;
        refined.reserve(pairs.size());
        for (std::size_t index = 0; index < pairs.size(); ++index) {
            if (affineResidual(pairs[index], fit.transform) <= refinedLimit) {
                refined.push_back(index);
            }
        }
        if (refined.size() < std::max<std::size_t>(3, requiredMatches) || refined == bestInliers) {
            break;
        }
        bestInliers = std::move(refined);
        fit = fitAffineTransform(pairs, bestInliers);
        if (!fit.ok || !plausibleAffineTransform(fit.transform)) {
            inliers.clear();
            return {};
        }
    }

    inliers = std::move(bestInliers);
    return fitAffineTransform(pairs, inliers);
}

ProjectiveFit fitProjectiveTransform(const std::vector<MatchedStarPair>& pairs,
                                     const std::vector<std::size_t>& indices) {
    if (indices.size() < 4) {
        return {};
    }

    double movingCenterX = 0.0;
    double movingCenterY = 0.0;
    double referenceCenterX = 0.0;
    double referenceCenterY = 0.0;
    for (const auto index : indices) {
        const auto& pair = pairs[index];
        movingCenterX += pair.moving.x;
        movingCenterY += pair.moving.y;
        referenceCenterX += pair.reference.x;
        referenceCenterY += pair.reference.y;
    }
    const double invCount = 1.0 / static_cast<double>(indices.size());
    movingCenterX *= invCount;
    movingCenterY *= invCount;
    referenceCenterX *= invCount;
    referenceCenterY *= invCount;

    double movingDistance = 0.0;
    double referenceDistance = 0.0;
    for (const auto index : indices) {
        const auto& pair = pairs[index];
        const double movingDx = pair.moving.x - movingCenterX;
        const double movingDy = pair.moving.y - movingCenterY;
        const double referenceDx = pair.reference.x - referenceCenterX;
        const double referenceDy = pair.reference.y - referenceCenterY;
        movingDistance += std::sqrt(movingDx * movingDx + movingDy * movingDy);
        referenceDistance += std::sqrt(referenceDx * referenceDx + referenceDy * referenceDy);
    }
    movingDistance *= invCount;
    referenceDistance *= invCount;
    if (movingDistance <= 1.0e-6 || referenceDistance <= 1.0e-6) {
        return {};
    }

    const double rootTwo = std::sqrt(2.0);
    const double movingScale = rootTwo / movingDistance;
    const double referenceScale = rootTwo / referenceDistance;
    std::vector<std::vector<double>> matrix(8, std::vector<double>(9, 0.0));
    const auto accumulate = [&](const double terms[8], double rhs) {
        for (int row = 0; row < 8; ++row) {
            matrix[static_cast<std::size_t>(row)][8] += terms[row] * rhs;
            for (int column = 0; column < 8; ++column) {
                matrix[static_cast<std::size_t>(row)][static_cast<std::size_t>(column)] +=
                    terms[row] * terms[column];
            }
        }
    };

    for (const auto index : indices) {
        const auto& pair = pairs[index];
        const double x = (pair.moving.x - movingCenterX) * movingScale;
        const double y = (pair.moving.y - movingCenterY) * movingScale;
        const double u = (pair.reference.x - referenceCenterX) * referenceScale;
        const double v = (pair.reference.y - referenceCenterY) * referenceScale;
        const double xTerms[8] = {x, y, 1.0, 0.0, 0.0, 0.0, -u * x, -u * y};
        const double yTerms[8] = {0.0, 0.0, 0.0, x, y, 1.0, -v * x, -v * y};
        accumulate(xTerms, u);
        accumulate(yTerms, v);
    }
    for (int diagonal = 0; diagonal < 8; ++diagonal) {
        matrix[static_cast<std::size_t>(diagonal)][static_cast<std::size_t>(diagonal)] += 1.0e-10;
    }

    std::vector<double> solution;
    if (!solveLinearSystem(matrix, solution) || solution.size() != 8) {
        return {};
    }

    const double normalizedH[3][3] = {
        {solution[0], solution[1], solution[2]},
        {solution[3], solution[4], solution[5]},
        {solution[6], solution[7], 1.0},
    };
    const double sourceNormalization[3][3] = {
        {movingScale, 0.0, -movingScale * movingCenterX},
        {0.0, movingScale, -movingScale * movingCenterY},
        {0.0, 0.0, 1.0},
    };
    const double targetDenormalization[3][3] = {
        {1.0 / referenceScale, 0.0, referenceCenterX},
        {0.0, 1.0 / referenceScale, referenceCenterY},
        {0.0, 0.0, 1.0},
    };
    double normalizedTimesSource[3][3] = {};
    double pixelH[3][3] = {};
    multiply3x3(normalizedH, sourceNormalization, normalizedTimesSource);
    multiply3x3(targetDenormalization, normalizedTimesSource, pixelH);

    const double normalizer = std::fabs(pixelH[2][2]) > 1.0e-12 ? pixelH[2][2] : 1.0;
    ProjectiveTransform transform = {
        .h00 = static_cast<float>(pixelH[0][0] / normalizer),
        .h01 = static_cast<float>(pixelH[0][1] / normalizer),
        .h02 = static_cast<float>(pixelH[0][2] / normalizer),
        .h10 = static_cast<float>(pixelH[1][0] / normalizer),
        .h11 = static_cast<float>(pixelH[1][1] / normalizer),
        .h12 = static_cast<float>(pixelH[1][2] / normalizer),
        .h20 = static_cast<float>(pixelH[2][0] / normalizer),
        .h21 = static_cast<float>(pixelH[2][1] / normalizer),
        .h22 = static_cast<float>(pixelH[2][2] / normalizer),
    };

    double residualSum = 0.0;
    std::size_t finiteResiduals = 0;
    for (const auto index : indices) {
        const float residual = projectiveResidual(pairs[index], transform);
        if (!std::isfinite(residual)) {
            continue;
        }
        residualSum += static_cast<double>(residual) * residual;
        ++finiteResiduals;
    }
    if (finiteResiduals < 4) {
        return {};
    }

    ProjectiveFit fit;
    fit.ok = true;
    fit.transform = transform;
    fit.rms = static_cast<float>(std::sqrt(residualSum / static_cast<double>(finiteResiduals)));
    return fit;
}

ProjectiveFit fitProjectiveTransformRobust(const std::vector<MatchedStarPair>& pairs, std::size_t requiredMatches,
                                           float matchTolerance, std::vector<std::size_t>& inliers) {
    inliers.resize(pairs.size());
    for (std::size_t index = 0; index < inliers.size(); ++index) {
        inliers[index] = index;
    }
    if (inliers.size() < requiredMatches) {
        return {};
    }

    ProjectiveFit fit;
    for (int iteration = 0; iteration < 6; ++iteration) {
        fit = fitProjectiveTransform(pairs, inliers);
        if (!fit.ok) {
            break;
        }

        const float residualLimit = std::max({matchTolerance * 4.0F, fit.rms * 2.2F, 4.0F});
        std::vector<std::size_t> nextInliers;
        nextInliers.reserve(pairs.size());
        for (std::size_t index = 0; index < pairs.size(); ++index) {
            if (projectiveResidual(pairs[index], fit.transform) <= residualLimit) {
                nextInliers.push_back(index);
            }
        }
        if (nextInliers.size() < requiredMatches || nextInliers.size() == inliers.size()) {
            break;
        }
        inliers = std::move(nextInliers);
    }

    fit = fitProjectiveTransform(pairs, inliers);
    if (!fit.ok || inliers.size() < requiredMatches) {
        inliers.clear();
        return {};
    }
    return fit;
}

PolynomialCorrectionFit fitPolynomialCorrection(const std::vector<MatchedStarPair>& pairs,
                                                const std::vector<std::size_t>& indices,
                                                const DistortionTransform& transform,
                                                std::uint32_t width,
                                                std::uint32_t height) {
    if (indices.size() < kPolynomialFitTermCount) {
        return {};
    }

    std::vector<std::vector<double>> matrixX(kPolynomialFitTermCount, std::vector<double>(kPolynomialFitTermCount + 1, 0.0));
    std::vector<std::vector<double>> matrixY(kPolynomialFitTermCount, std::vector<double>(kPolynomialFitTermCount + 1, 0.0));
    const auto baseSource = [&](const MatchedStarPair& pair) {
        return transform.useProjective ? inverseProjectivePoint(pair.reference.x, pair.reference.y, transform.projective)
                                       : inverseSimilarityPoint(pair.reference.x, pair.reference.y, transform.global);
    };

    std::vector<std::size_t> validIndices;
    for (const auto index : indices) {
        const auto& pair = pairs[index];
        const auto [baseSourceX, baseSourceY] = baseSource(pair);
        if (!std::isfinite(baseSourceX) || !std::isfinite(baseSourceY) ||
            !std::isfinite(pair.moving.x) || !std::isfinite(pair.moving.y)) continue;
        validIndices.push_back(index);
        const double targetDx = static_cast<double>(pair.moving.x) - baseSourceX;
        const double targetDy = static_cast<double>(pair.moving.y) - baseSourceY;
        const auto terms = polynomialTerms(pair.reference.x, pair.reference.y, width, height);
        for (std::size_t row = 0; row < kPolynomialFitTermCount; ++row) {
            matrixX[row][kPolynomialFitTermCount] += terms[row] * targetDx;
            matrixY[row][kPolynomialFitTermCount] += terms[row] * targetDy;
            for (std::size_t column = 0; column < kPolynomialFitTermCount; ++column) {
                matrixX[row][column] += terms[row] * terms[column];
                matrixY[row][column] += terms[row] * terms[column];
            }
        }
    }

    if (validIndices.size() < kPolynomialFitTermCount) return {};
    const double regularization = std::max(1.0e-8, static_cast<double>(validIndices.size()) * 1.0e-7);
    for (std::size_t diagonal = 0; diagonal < kPolynomialFitTermCount; ++diagonal) {
        const double scale = diagonal == 0 ? regularization * 0.01 : regularization;
        matrixX[diagonal][diagonal] += scale;
        matrixY[diagonal][diagonal] += scale;
    }

    std::vector<double> solutionX;
    std::vector<double> solutionY;
    if (!solveLinearSystem(matrixX, solutionX) || !solveLinearSystem(matrixY, solutionY) ||
        solutionX.size() != kPolynomialFitTermCount || solutionY.size() != kPolynomialFitTermCount) {
        return {};
    }

    PolynomialCorrectionFit fit;
    fit.ok = true;
    for (std::size_t index = 0; index < kPolynomialFitTermCount; ++index) {
        fit.dx[index] = static_cast<float>(solutionX[index]);
        fit.dy[index] = static_cast<float>(solutionY[index]);
        if (!std::isfinite(fit.dx[index]) || !std::isfinite(fit.dy[index])) return {};
    }

    double residualSum = 0.0;
    for (const auto index : validIndices) {
        const auto& pair = pairs[index];
        const auto [baseSourceX, baseSourceY] = baseSource(pair);
        const auto [correctionX, correctionY] =
            evaluatePolynomialCorrection(pair.reference.x, pair.reference.y, width, height, fit.dx, fit.dy);
        const double residualX = static_cast<double>(baseSourceX + correctionX - pair.moving.x);
        const double residualY = static_cast<double>(baseSourceY + correctionY - pair.moving.y);
        residualSum += residualX * residualX + residualY * residualY;
    }
    fit.rms = static_cast<float>(std::sqrt(residualSum / static_cast<double>(validIndices.size())));
    if (!std::isfinite(fit.rms)) return {};
    return fit;
}

PolynomialCorrectionFit fitPolynomialCorrectionRobust(const std::vector<MatchedStarPair>& pairs,
                                                      const DistortionTransform& transform,
                                                      std::uint32_t width,
                                                      std::uint32_t height,
                                                      std::size_t requiredMatches,
                                                      float matchTolerance,
                                                      std::vector<std::size_t>& inliers) {
    inliers.clear();
    for (std::size_t index = 0; index < pairs.size(); ++index) {
        const auto& pair = pairs[index];
        const auto [x, y] = transform.useProjective
            ? inverseProjectivePoint(pair.reference.x, pair.reference.y, transform.projective)
            : inverseSimilarityPoint(pair.reference.x, pair.reference.y, transform.global);
        if (std::isfinite(x) && std::isfinite(y) && std::isfinite(pair.moving.x) && std::isfinite(pair.moving.y))
            inliers.push_back(index);
    }
    if (inliers.size() < requiredMatches) {
        return {};
    }

    PolynomialCorrectionFit fit;
    for (int iteration = 0; iteration < 5; ++iteration) {
        fit = fitPolynomialCorrection(pairs, inliers, transform, width, height);
        if (!fit.ok) {
            break;
        }

        const float residualLimit = std::max({matchTolerance * 2.0F, fit.rms * 2.2F, 3.0F});
        std::vector<std::size_t> nextInliers;
        nextInliers.reserve(pairs.size());
        for (std::size_t index = 0; index < pairs.size(); ++index) {
            const auto& pair = pairs[index];
            const auto [baseSourceX, baseSourceY] =
                transform.useProjective ? inverseProjectivePoint(pair.reference.x, pair.reference.y, transform.projective)
                                        : inverseSimilarityPoint(pair.reference.x, pair.reference.y, transform.global);
            if (!std::isfinite(baseSourceX) || !std::isfinite(baseSourceY) ||
                !std::isfinite(pair.moving.x) || !std::isfinite(pair.moving.y)) continue;
            const auto [correctionX, correctionY] =
                evaluatePolynomialCorrection(pair.reference.x, pair.reference.y, width, height, fit.dx, fit.dy);
            const float residualX = baseSourceX + correctionX - pair.moving.x;
            const float residualY = baseSourceY + correctionY - pair.moving.y;
            if (residualX * residualX + residualY * residualY <= residualLimit * residualLimit) {
                nextInliers.push_back(index);
            }
        }
        if (nextInliers.size() < requiredMatches || nextInliers.size() == inliers.size()) {
            break;
        }
        inliers = std::move(nextInliers);
    }

    fit = fitPolynomialCorrection(pairs, inliers, transform, width, height);
    if (!fit.ok || inliers.size() < requiredMatches) {
        inliers.clear();
        return {};
    }
    return fit;
}

void populateSimilaritySummary(RegistrationResult& result, const AffineTransform& affine) {
    const float sx = std::sqrt(affine.a * affine.a + affine.c * affine.c);
    const float sy = std::sqrt(affine.b * affine.b + affine.d * affine.d);
    result.translation = {.dx = affine.dx, .dy = affine.dy};
    result.transform = {
        .scale = (sx + sy) * 0.5F,
        .rotationRadians = std::atan2(affine.c - affine.b, affine.a + affine.d),
        .dx = affine.dx,
        .dy = affine.dy,
    };
}

} // namespace photonstack::registration
