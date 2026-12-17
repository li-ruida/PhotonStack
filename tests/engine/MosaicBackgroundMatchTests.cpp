#include "photonstack/MosaicDiagnostics.hpp"
#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace photonstack;

namespace {
void require(bool passed, const char* message) {
    if (!passed) throw std::runtime_error(message);
}

double truth(double x, double y, bool curve) {
    const double u = x / 250 - 1, v = y / 2000 - 1;
    return 2 * u - v + (curve ? 6 * v * v - 2 : 0);
}
}

int main() {
    try {
        const std::array<double, 4> full{0, 0, 500, 4000};
        enum class Kind { Plane, Curve, SingleStrip, Chromatic, Constant, Small };
        const auto sample = [](Kind kind) {
            return [=](double x, double y) -> std::optional<detail::MosaicSeamSample> {
                if (kind == Kind::Small && x > 130) return {};
                const double star = std::fmod(71 * x + 97 * y, 59.) < 4 ? 8000 : 0;
                const double filament = 50 * std::exp(-std::pow((x - 240 - 60 * std::sin(.01 * y)) / 8, 2));
                detail::MosaicSeamSample pair{};
                for (unsigned c = 0; c < 3; ++c) {
                    const double scene = 1100 + 2 * c + star + (c == 0 ? filament : 0);
                    double difference = truth(x, y, kind == Kind::Curve);
                    if (kind == Kind::SingleStrip) difference = y < 420 ? -6 : 0;
                    if (kind == Kind::Chromatic && c == 2) difference *= -1;
                    if (kind == Kind::Constant) difference = 2;
                    pair[2][c] = scene + difference;
                    pair[3][c] = scene + .2 * star;
                }
                return pair;
            };
        };
        for (auto kind : {Kind::Plane, Kind::Curve}) {
            const auto model = detail::fitMosaicBackground(full, sample(kind));
            require(model && model->degree == (kind == Kind::Plane ? 1u : 2u), "Incorrect spatial model");
            for (unsigned c = 0; c < 3; ++c)
                require(model->heldOutRms[c] < .65 * model->constantRms[c], "No held-out improvement");
            for (double x : {50., 190., 420.}) for (double y : {320., 1400., 3600.})
                require(std::abs(model->evaluate(x, y) - truth(x, y, kind == Kind::Curve)) < .25,
                        "Stellar outliers changed the sky solution");
            require(std::abs(model->evaluate(1.e8, -1.e8)) <= model->limit, "Unbounded extrapolation");
        }
        for (auto kind : {Kind::Small, Kind::Constant, Kind::Chromatic, Kind::SingleStrip})
            require(!detail::fitMosaicBackground(full, sample(kind)), "Unvalidated fit was allowed");
        require(!detail::fitMosaicBackground({0, 0, 120, 4000}, sample(Kind::Plane)), "Tiny strip accepted");
        std::cout << "Spatial background matching and conservative fallbacks passed\n";
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
