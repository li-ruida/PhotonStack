#include <cmath>
#include <array>
#include <cstring>
#include <limits>
#include <random>
#include "../../engine/src/Registration/PixelSampler.hpp"
#include "../../engine/src/Registration/BandRenderer.hpp"
#include "../../engine/src/Registration/MovingStarCatalog.hpp"
#include "../../engine/src/StraightAlphaSampling.hpp"
#include <stdexcept>
#include "photonstack/Registration.hpp"

void require(bool b) { if (!b) throw std::runtime_error("Registration sampling regression"); }

void checkMovingCatalog() {
    using namespace photonstack;
    using Catalog = detail::MovingStarCatalog;
    ImageBuffer field;
    field.width = 246;
    field.height = 192;
    field.pixels.resize(field.sampleCount());
    for (std::size_t p = 0; p < field.pixelCount(); ++p) field.pixels[4*p+3] = 1;
    for (int i = 0; i < 36; ++i) {
        const int cx = 14 + (i%6)*37 + i*13%11, cy = 11 + (i/6)*30 + i*7%9;
        for (int dy = -5; dy <= 5; ++dy) for (int dx = -5; dx <= 5; ++dx) {
            const auto p = (cy + dy) * field.width + cx + dx;
            const auto v = (1.F + i*.03F) * std::exp(-(dx*dx+dy*dy)/5.F);
            std::fill_n(field.pixels.data() + 4*p, 3, v);
        }
    }
    Registration reg;
    RegistrationOptions options;
    options.collectAlignmentStars = true;
    auto reference = reg.prepareReference(ImageBuffer(field), options);
    auto moving = reg.applyTranslation(field, {2, -1});
    auto blank = moving;
    for (std::size_t i = 0; i < blank.pixelCount(); ++i)
        std::fill_n(blank.pixels.data() + 4*i, 3, 0.F);
    for (const auto* image : {&moving, &blank}) {
        const auto cached = Catalog::capture(*image, options);
        require(cached.has_value());
        for (auto model : {Catalog::Model::Translation, Catalog::Model::Similarity, Catalog::Model::Affine}) {
            const auto expected = model == Catalog::Model::Affine ? reg.estimateAffine(reference, *image) :
                model == Catalog::Model::Similarity ? reg.estimateSimilarity(reference, *image) :
                reg.estimateTranslation(reference, *image);
            const auto fit = cached->match(reference, model);
            require(fit && fit->ok == expected.ok && fit->ok == (image == &moving));
            require(fit->errorCode == expected.errorCode && fit->message == expected.message &&
                    fit->matches == expected.matches && fit->alignedMovingStars == expected.alignedMovingStars &&
                    fit->usedFallback == expected.usedFallback && fit->inlierRatio == expected.inlierRatio);
            require(fit->translation.dx == expected.translation.dx && fit->translation.dy == expected.translation.dy &&
                    fit->transform.scale == expected.transform.scale &&
                    fit->transform.rotationRadians == expected.transform.rotationRadians &&
                    fit->affine.a == expected.affine.a && fit->affine.b == expected.affine.b &&
                    fit->affine.c == expected.affine.c && fit->affine.d == expected.affine.d);
        }
    }
    auto cached = Catalog::capture(moving, options);
    options.starDetection.border++;
    auto different = reg.prepareReference(ImageBuffer(field), options);
    require(!cached->match(different, Catalog::Model::Similarity));
    options.starDetection.border--;
    options.refineSimilarityCentroids = true;
    auto refined = reg.prepareReference(std::move(field), options);
    require(!cached->match(refined, Catalog::Model::Affine) && !Catalog::capture(moving, options));
    moving.pixels.back() = std::numeric_limits<float>::infinity();
    require(!Catalog::capture(moving, {}));
}

void checkBicubicPaths() {
    using namespace photonstack;
    std::mt19937 rng(721);
    ImageBuffer image;
    image.width = 251;
    image.height = 173;
    image.pixels.resize(image.sampleCount());
    for (std::size_t i = 0; i < image.pixels.size(); ++i) {
        const auto value = int(rng() % 1500000) - 750000;
        image.pixels[i] = i % 4 == 3 ? 1.F : (i % 13 ? value / 11.F : std::copysign(0.F, float(value)));
    }
    const Registration sharp(RegistrationInterpolation::Bicubic, ComputeBackend::CPU);
    const SimilarityTransform transform{1, 0, -.0137F, .6695F};
    for (float alpha : {1.F, .4F, 0.F}) {
        image.pixels[4 * (image.pixelCount() / 2) + 3] = alpha;
        const auto full = sharp.applySimilarity(image, transform);
        require(full.pixels.size() == image.sampleCount());
        unsigned row = 0;
        require(sharp.renderSimilarityRows(image, transform, [&](unsigned y, const float* samples, std::size_t n) {
            require(y == row++ && n == 4 * image.width);
            require(!std::memcmp(samples, full.pixels.data() + y * n, n * sizeof(float)));
            for (unsigned x = 0; x < image.width; ++x) {
                float expected[4];
                registration::sampleRegisteredPixel(image, x - transform.dx, y - transform.dy,
                                                    RegistrationInterpolation::Bicubic, expected);
                require(!std::memcmp(samples + 4 * x, expected, sizeof(expected)));
            }
            return true;
        }));
        require(row == image.height);
    }
    // The plane is masked elsewhere. A complete local stencil can use the
    // opaque kernel, but its bilinear coverage still rounds one step below 1.
    const SimilarityTransform offset{1, 0, -.001F, -.038F};
    const auto mixed = sharp.applySimilarity(image, offset);
    require(mixed.pixels.size() == image.sampleCount());
    float expected[4];
    registration::sampleRegisteredPixel(image, 2.F - offset.dx, 2.F - offset.dy,
                                        RegistrationInterpolation::Bicubic, expected);
    require(expected[3] == std::nextafter(1.F, 0.F));
    require(!std::memcmp(mixed.pixels.data() + 4 * (2 * image.width + 2), expected, sizeof(expected)));
    image.pixels.back() = std::numeric_limits<float>::infinity();
    require(sharp.applySimilarity(image, transform).empty());
}

void checkMaskedBicubicFallback() {
    using namespace photonstack;
    ImageBuffer image;
    image.width = image.height = 4;
    image.pixels.resize(image.sampleCount());
    for (unsigned p = 0; p < 16; ++p) {
        image.pixels[4*p] = p & 1 ? -3.e30F : 1.e30F;
        image.pixels[4*p+1] = (int(p) - 6) / 7.F;
        image.pixels[4*p+2] = p % 3 ? -0.F : .333F;
        image.pixels[4*p+3] = 1.F;
    }
    const auto check = [&](bool finite) {
        for (float x : {1.F, 1.031F, 1.5F, std::nextafter(2.F, 1.F)}) {
            for (float y : {1.F, 1.211F, 1.75F}) {
                float expected[4], actual[4];
                // Any of the 16 masked neighbors must use the same four
                // central pixels and channel-specific non-finite handling.
                detail::sampleBilinearPixel(image, x, y, false, expected);
                registration::sampleRegisteredPixel(image, x, y, RegistrationInterpolation::Bicubic, actual);
                require(!std::memcmp(actual, expected, sizeof(actual)));
                if (finite) {
                    registration::sampleRegisteredPixel<false, true>(
                        image, x, y, RegistrationInterpolation::Bicubic, actual);
                    require(!std::memcmp(actual, expected, sizeof(actual)));
                }
            }
        }
    };
    for (unsigned p = 0; p < 16; ++p) {
        for (float alpha : {-1.F, -0.F, 0.F, 1.e-6F, .375F, std::nextafter(1.F, 0.F), 2.F}) {
            image.pixels[4*p+3] = alpha;
            check(true);
        }
        image.pixels[4*p+3] = 1.F;
    }
    for (float alpha : {-1.F, 1.e-6F, std::nextafter(1.e-6F, 1.F)}) {
        for (unsigned p : {5, 6, 9, 10}) image.pixels[4*p+3] = alpha;
        check(true);
    }
    image.pixels[4*5] = std::numeric_limits<float>::quiet_NaN();
    image.pixels[4*9+3] = std::numeric_limits<float>::infinity();
    check(false);
}

void checkRegistrationBands() {
    using namespace photonstack;
    ImageBuffer image;
    image.width = 133;
    image.height = 1031; // short final CPU and Metal dispatches
    image.pixels.resize(image.sampleCount());
    for (std::size_t i = 0; i < image.pixelCount(); ++i) {
        for (unsigned c = 0; c < 3; ++c)
            image.pixels[4*i+c] = float(int((i * 31 + c) % 193) - 96) / 113.F;
        image.pixels[4*i+3] = i % 67 ? 1.F : i % 2 ? 0.F : .375F;
    }
    const Translation shift{1.75F, -3.25F};
    const SimilarityTransform similarity{.996F, .023F, .13F, -2.91F};
    const AffineTransform affine{1.01F, -.017F, .014F, .98F, .25F, 2.32F};
    const auto band = [&](unsigned first, unsigned count, unsigned overlap) {
        ImageBuffer rows;
        rows.width = image.width;
        rows.height = count + std::min(first, overlap);
        const auto end = image.pixels.begin() + (first + count) * image.width * 4;
        rows.pixels.assign(end - rows.sampleCount(), end);
        return rows;
    };
    for (auto backend : {ComputeBackend::CPU, ComputeBackend::Metal})
        for (auto interpolation : {RegistrationInterpolation::Bilinear, RegistrationInterpolation::Bicubic}) {
            const Registration registration(interpolation, backend);
            const auto check = [&](detail::BandTransform transform, const ImageBuffer& full) {
                std::size_t offset = 0, calls = 0;
                const bool ok = detail::renderRegistrationBands(image, transform, interpolation, backend,
                    [&](std::span<const float> part) {
                        require(part.size() && part.size() % (4 * image.width) == 0);
                        require(offset + part.size() <= full.pixels.size());
                        require(!std::memcmp(part.data(), full.pixels.data() + offset, part.size_bytes()));
                        offset += part.size();
                        ++calls;
                        return true;
                    });
                if (!ok && backend == ComputeBackend::Metal) return; // unavailable or declined
                require(ok && calls >= 2 && offset == image.sampleCount());
                // Vary source boundaries independently of the destination
                // and force the bicubic stencil to cross them.
                for (const auto lines : {127U, 512U}) {
                    offset = calls = 0;
                    const bool streamed = detail::renderRegistrationRegions(image.width, image.height, transform,
                        interpolation, backend, [&](unsigned overlap, const auto& feed) {
                            ++calls;
                            for (unsigned y = 0; y < image.height; y += lines) {
                                const auto n = std::min(lines, image.height - y);
                                if (!feed(band(y, n, overlap))) return false;
                            }
                            return true;
                        }, [&](std::span<const float> part) {
                            require(!part.empty() && offset + part.size() <= full.pixels.size());
                            require(!std::memcmp(part.data(), full.pixels.data() + offset, part.size_bytes()));
                            offset += part.size();
                            return true;
                        });
                    require(streamed && calls == 1 && offset == full.sampleCount());
                }
            };
            check(shift, registration.applyTranslation(image, shift));
            check(similarity, registration.applySimilarity(image, similarity));
            check(affine, registration.applyAffine(image, affine));
        }
    unsigned calls = 0;
    const auto regions = [&](detail::BandTransform t, const detail::RegistrationBandSource& decode) {
        return detail::renderRegistrationRegions(image.width, image.height, t, RegistrationInterpolation::Bicubic,
            ComputeBackend::CPU, decode, [&](auto) { ++calls; return true; });
    };
    require(!regions(SimilarityTransform{1.F, 3.14F, 0, 0}, [](unsigned, const auto&) { require(false); return true; }));
    require(!regions(affine, [&](unsigned n, const auto& feed) {
        return feed(band(0, 127, n));
    }) && calls > 0); // interrupted decode after a complete output prefix
    calls = 0;
    require(!regions(shift, [&](unsigned, const auto& feed) { return feed(ImageBuffer{}); }) && !calls);
    require(!regions(similarity, [&](unsigned n, const auto& feed) {
        auto first = band(0, 512, n);
        for (std::size_t i = 3; i < first.pixels.size(); i += 4) first.pixels[i] = 1.F;
        return feed(first) && feed(band(512, 512, n));
    }) && calls > 0); // a late mask invalidates the provisional opaque result
    calls = 0;
    require(!detail::renderRegistrationBands(image, similarity, RegistrationInterpolation::Bicubic,
        ComputeBackend::CPU, [&](auto) { ++calls; return false; }) && calls == 1);
    image.pixels.back() = std::numeric_limits<float>::infinity();
    require(!detail::renderRegistrationBands(image, similarity, RegistrationInterpolation::Bicubic,
        ComputeBackend::CPU, [&](auto) { ++calls; return true; }) && calls == 1);
}

int main() {
    using namespace photonstack;
    checkBicubicPaths();
    checkMaskedBicubicFallback();
    checkRegistrationBands();
    checkMovingCatalog();
    // Combined-channel interpolation must preserve the scalar contract at
    // borders, incomplete coverage, non-finite colors, and extra channels.
    for (const unsigned channels : {1U, 3U, 4U, 5U}) {
        ImageBuffer samples;
        samples.width = 9; samples.height = 7; samples.channels = channels;
        samples.pixels.resize(samples.sampleCount());
        for (std::size_t p = 0; p < samples.pixelCount(); ++p) {
            for (unsigned c = 0; c < channels; ++c)
                samples.pixels[p * channels + c] = float(int((p * 17 + c * 31) % 67) - 23) / 11.F;
            if (channels >= 4) samples.pixels[p * channels + 3] = float(p % 5) / 4.F;
        }
        samples.pixels[3 * channels] = std::numeric_limits<float>::quiet_NaN();
        if (channels >= 4) samples.pixels[4 * channels + 3] = std::numeric_limits<float>::infinity();
        for (bool clamp : {false, true}) for (int iy = -3; iy < 27; ++iy) for (int ix = -3; ix < 35; ++ix) {
            std::array<float, 5> out{};
            const float x = ix * .27F, y = iy * .27F;
            detail::sampleBilinearPixel(samples, x, y, clamp, out.data());
            for (unsigned c = 0; c < channels; ++c)
                require(out[c] == detail::sampleBilinearStraightAlpha(samples, x, y, c, clamp));
        }
    }
    ImageBuffer source;
    source.width = source.height = 33; source.channels = 4;
    source.colorEncoding = ColorEncoding::Linear;
    source.pixels.resize(source.sampleCount());
    const auto signal = [](double x, double y) { return -20 + 800*std::exp(-((x-16.3)*(x-16.3)+(y-15.7)*(y-15.7))/4.5); };
    for (int y=0;y<33;++y) for(int x=0;x<33;++x) {
        for(int c=0;c<3;++c) source.pixels[(y*33+x)*4+c]=signal(x,y);
        source.pixels[(y*33+x)*4+3]=1;
    }
    const Registration old, sharp(RegistrationInterpolation::Bicubic);
    const SimilarityTransform transform{1,0,.37F,-.42F};
    auto a=old.applySimilarity(source,transform), b=sharp.applySimilarity(source,transform);
    double ea=0,eb=0;
    for(int y=3;y<30;++y) for(int x=3;x<30;++x) {
        const auto i=(y*33+x)*4;
        const double expected=signal(x-transform.dx,y-transform.dy);
        ea+=std::pow(a.pixels[i]-expected,2); eb+=std::pow(b.pixels[i]-expected,2);
        require(b.pixels[i+3]==1);
    }
    require(eb<ea*.5);
    // The mono and RGB specializations use the same order and clamp as
    // opaque RGBA, including signed values and a fractional transform.
    for (unsigned channels : {1U, 3U}) {
        ImageBuffer plane;
        plane.width = source.width; plane.height = source.height; plane.channels = channels;
        plane.pixels.resize(plane.sampleCount());
        for (std::size_t p = 0; p < source.pixelCount(); ++p)
            std::copy_n(source.pixels.data() + p * 4, channels, plane.pixels.data() + p * channels);
        const auto warped = sharp.applySimilarity(plane, transform);
        require(warped.pixels.size() == plane.pixels.size());
        for (std::size_t p = 0; p < plane.pixelCount(); ++p)
            for (unsigned c = 0; c < channels; ++c)
                require(warped.pixels[p * channels + c] == b.pixels[p * 4 + c]);
    }
    for (auto index : {std::size_t(0), std::size_t(4095), std::size_t(4096), source.sampleCount() - 1}) {
        auto corrupt = source;
        corrupt.pixels[index] = std::numeric_limits<float>::infinity();
        require(sharp.applySimilarity(corrupt, transform).empty());
    }
    require(sharp.renderSimilarityRows(source,transform,[&](std::uint32_t y,const float* row,std::size_t n){
        for(std::size_t i=0;i<n;++i) require(row[i]==b.pixels[y*n+i]);
        return true;
    }));
    require(sharp.applyTranslation(source,{.37F,-.42F}).pixels==b.pixels);
    DistortionTransform polynomialOnly;
    polynomialOnly.usePolynomial = true;
    polynomialOnly.polynomialDx[0] = -.37F;
    polynomialOnly.polynomialDy[0] = .42F;
    require(sharp.applyDistortion(source, polynomialOnly).pixels == b.pixels);
    for(std::size_t i=0;i<source.pixelCount();++i) for(int c=0;c<3;++c) source.pixels[i*4+c]=-42;
    b=sharp.applySimilarity(source,transform);
    require(std::fabs(b.pixels[(16*33+16)*4]+42)<1e-5);
    // Invisible hostile RGB must neither bleed nor produce negative coverage.
    source.pixels[(16*33+16)*4]=1e8F; source.pixels[(16*33+16)*4+3]=0;
    a=old.applySimilarity(source,transform); b=sharp.applySimilarity(source,transform);
    for(int y=15;y<=17;++y) for(int x=15;x<=17;++x) {
        const auto i=(y*33+x)*4;
        for(int c=0;c<4;++c) require(std::fabs(a.pixels[i+c]-b.pixels[i+c])<1e-5);
        require(b.pixels[i+3]>=0 && b.pixels[i+3]<=1);
    }
}
