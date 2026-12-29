#include "DeepSkyWorkflowInternal.hpp"
#include "CoverageCrop.hpp"
#include "DeepSkyNoiseReference.hpp"
#include "WideFieldRestoration.hpp"
#include "photonstack/BackgroundDenoiser.hpp"
#include "photonstack/NonlocalDenoiser.hpp"
#include "photonstack/ParallelRanges.hpp"

#include <algorithm>
#include <cmath>
#include <limits>

namespace photonstack {
namespace fs = std::filesystem;
namespace {
using detail::workflow::WorkflowFailure;
using detail::workflow::ensure;
using detail::workflow::finishImage;
using detail::workflow::write;

ImageBuffer denoiseMap(const ImageBuffer& image, double noise, double amount) {
    const auto w = image.width, h = image.height;
    std::vector<double> summed(std::size_t(w + 1) * (h + 1), 0);
    std::vector<float> residual(image.pixelCount(), 0);
    const auto luma = [&](std::size_t p) {
        return .2126 * image.pixels[p * image.channels] + .7152 * image.pixels[p * image.channels + 1] +
            .0722 * image.pixels[p * image.channels + 2];
    };
    for (std::uint32_t y = 0; y < h; ++y) {
        double row = 0;
        for (std::uint32_t x = 0; x < w; ++x) {
            row += luma(std::size_t(y) * w + x);
            summed[std::size_t(y + 1) * (w + 1) + x + 1] = row + summed[std::size_t(y) * (w + 1) + x + 1];
        }
    }
    detail::parallelRows(w, h, [&](unsigned y) noexcept {
        for (std::uint32_t x = 0; x < w; ++x) {
            const auto x0 = x > 2 ? x - 2 : 0, y0 = y > 2 ? y - 2 : 0;
            const auto x1 = std::min(w, x + 3), y1 = std::min(h, y + 3);
            const double sum = summed[std::size_t(y1) * (w + 1) + x1] - summed[std::size_t(y0) * (w + 1) + x1] -
                summed[std::size_t(y1) * (w + 1) + x0] + summed[std::size_t(y0) * (w + 1) + x0];
            residual[std::size_t(y) * w + x] = float(std::max(0.0, luma(std::size_t(y) * w + x) - sum / ((x1 - x0) * (y1 - y0))));
        }
    });
    // A rectangular maximum is separable. Reuse the integral image storage
    // for the horizontal maximum after every residual has been computed.
    detail::parallelRows(w, h, [&](unsigned y) noexcept {
        const auto offset = std::size_t(y) * w;
        for (unsigned x = 0; x < w; ++x) {
            float peak = 0;
            for (unsigned xx = x > 3 ? x - 3 : 0; xx < std::min(w, x + 4); ++xx)
                peak = std::max(peak, residual[offset + xx]);
            summed[offset + x] = peak;
        }
    });
    ImageBuffer blend;
    blend.width = w; blend.height = h; blend.channels = 1; blend.format = PixelFormat::Float32Gray;
    blend.pixels.resize(blend.sampleCount());
    const double start = std::max(1.e-6, 5 * noise), span = std::max(1.e-6, 12.5 * noise);
    detail::parallelRows(w, h, [&](unsigned y) noexcept {
        for (std::uint32_t x = 0; x < w; ++x) {
            double peak = 0;
            for (std::uint32_t yy = y > 3 ? y - 3 : 0; yy < std::min(h, y + 4); ++yy)
                peak = std::max(peak, summed[std::size_t(yy) * w + x]);
            blend.pixels[std::size_t(y) * w + x] = float(amount * (1 - std::clamp((peak - start) / span, 0.0, 1.0)));
        }
    });
    return blend;
}
} // namespace

void detail::workflow::finishImage(ImageBuffer stacked, const fs::path& directory, const DeepSkyWorkflowOptions& o,
                 DeepSkyWorkflowResult& result, const std::function<void(const std::string&, double)>& emit,
                 ImageBuffer noise) {
        const detail::StageScope timer(detail::Stage::Develop);
        const bool independent = o.noiseModel==DeepSkyNoiseModel::IndependentLuminance;
        ensure(o.noiseModel==DeepSkyNoiseModel::Scene || independent, "ArgumentInvalid", "Invalid luminance noise model");
        ensure(!independent || (o.denoiseH==0 && !noise.empty() && noise.width==stacked.width && noise.height==stacked.height),
               "NoiseReferenceInvalid", "Independent luminance noise requires a matching stack diagnostic and NLM disabled");
        ensure(std::isfinite(o.denoiseH) && (o.denoiseH == -1 || o.denoiseH >= 0) &&
               std::isfinite(o.denoiseBlend) && o.denoiseBlend >= 0 && o.denoiseBlend <= 1 &&
               std::isfinite(o.multiscale.luminance) && o.multiscale.luminance >= 0 && o.multiscale.luminance <= 1 &&
               std::isfinite(o.multiscale.chroma) && o.multiscale.chroma >= 0 && o.multiscale.chroma <= 1 &&
               o.multiscale.scales >= 1 && o.multiscale.scales <= 6 &&
               std::isfinite(o.backgroundDenoiseStrength) && o.backgroundDenoiseStrength >= 0 && o.backgroundDenoiseStrength <= 1,
               "ArgumentInvalid", "Invalid denoise options");
        emit("crop", .86);
        auto& coverage = result.coverageDiagnostics.emplace();
        coverage.width = stacked.width;
        coverage.height = stacked.height;
        coverage.threshold = o.cropCoverage;
        // Resampling a constant unit mask can round down by one Float32 ULP.
        // A single such interior pixel splits the common-coverage rectangle.
        // Canonicalize only that neighbor on the working copy, leaving the
        // linear master and genuinely fractional coverage untouched.
        if (stacked.channels == 4) {
            const float roundedUnit = std::nextafter(1.0F, 0.0F);
            // Count the original coverage in the existing pass. Report the
            // threshold failures separately, after unit rounding.
            for (std::size_t i = 3; i < stacked.pixels.size(); i += 4) {
                const float alpha = stacked.pixels[i];
                if (alpha == 1.0F) continue;
                if (!std::isfinite(alpha)) {
                    coverage.minimumCoverage = std::numeric_limits<double>::quiet_NaN();
                    ++coverage.incompletePixels;
                    coverage.belowThresholdPixels += o.cropCoverage > 0;
                    continue;
                }
                coverage.minimumCoverage = std::min(coverage.minimumCoverage, double(alpha));
                coverage.incompletePixels += alpha < 1.0F;
                if (alpha == roundedUnit) {
                    stacked.pixels[i] = 1.0F;
                    ++coverage.roundedToFullPixels;
                } else if (o.cropCoverage > 0 && alpha < o.cropCoverage) {
                    ++coverage.belowThresholdPixels;
                }
            }
        }
        auto rectangle = detail::coverageRectangle(stacked, o.cropCoverage);
        coverage.candidateWidth = rectangle.width;
        coverage.candidateHeight = rectangle.height;
        ensure(rectangle.width > 2ULL * o.cropInset + 15 && rectangle.height > 2ULL * o.cropInset + 15,
            "CoverageInsufficient", "No sufficiently large common-coverage rectangle; review registration and crop settings");
        rectangle.x += o.cropInset; rectangle.y += o.cropInset;
        rectangle.width -= 2 * o.cropInset; rectangle.height -= 2 * o.cropInset;
        result.cropX = rectangle.x; result.cropY = rectangle.y; result.cropWidth = rectangle.width; result.cropHeight = rectangle.height;
        auto image = detail::crop(std::move(stacked), rectangle);
        if (independent) noise = detail::crop(std::move(noise), rectangle);
        if (!o.developEnabled) {
            // Preserve the same product slots for project replay. The FITS copy
            // contains cropped linear samples. The TIFF writer only encodes
            // linear RGB as 16-bit sRGB, with no per-channel sky subtraction.
            result.backgroundMaster = directory / "stack-cropped.fits";
            result.developed = directory / "stack-preview.tiff";
            emit("write", .95);
            write(image, result.backgroundMaster);
            // FITS in detector counts can lie entirely above the sRGB unit
            // interval. Only when most covered pixels would be solid white,
            // express the viewing copy in peak-relative units, equally for RGB.
            std::size_t valid = 0, white = 0;
            float peak = 1;
            for (std::size_t i = 0; i < image.pixels.size(); i += image.channels) {
                const auto* p = image.pixels.data() + i;
                if ((image.channels == 4 && !(p[3] > 0)) || !std::isfinite(p[0]) ||
                    !std::isfinite(p[1]) || !std::isfinite(p[2])) continue;
                ++valid;
                white += std::min({p[0], p[1], p[2]}) >= 1;
                peak = std::max({peak, p[0], p[1], p[2]});
            }
            if (white > valid / 2 && peak > 1) {
                result.development.whitePoint = peak;
                for (std::size_t i = 0; i < image.pixels.size(); i += image.channels)
                    for (int c = 0; c < 3; ++c) image.pixels[i + c] /= peak;
            }
            write(image, result.developed);
            return;
        }
        if (o.alignChannels) {
            const detail::StageScope channelTimer(detail::Stage::Channels);
            emit("align-color-channels", .87);
            result.channelAlignment = ChannelAlignment().apply(image);
            ensure(result.channelAlignment.ok, result.channelAlignment.errorCode, result.channelAlignment.message);
            if(independent) {
                auto transformed=ChannelAlignment().applyMeasured(noise,result.channelAlignment);
                ensure(transformed.ok,transformed.errorCode,transformed.message);
                noise=std::move(transformed.image);
            }
            image = std::move(result.channelAlignment.image);
        }
        emit("background", .88);
        if (o.background == DeepSkyBackground::Polynomial || o.background == DeepSkyBackground::PolynomialAndGrid) {
            const detail::StageScope backgroundTimer(detail::Stage::Background);
            auto options = o.polynomial;
            for (auto& e : options.exclusions) { e.x -= rectangle.x; e.y -= rectangle.y; }
            auto background = BackgroundExtractor().extractPolynomial(image, options);
            ensure(background.ok, background.errorCode, background.message); image = std::move(background.image);
        }
        if (o.background == DeepSkyBackground::Grid || o.background == DeepSkyBackground::PolynomialAndGrid) {
            const detail::StageScope backgroundTimer(detail::Stage::Background);
            auto options = o.grid;
            options.exclusions = o.polynomial.exclusions;
            for (auto& e : options.exclusions) { e.x -= rectangle.x; e.y -= rectangle.y; }
            auto background = BackgroundExtractor().extractGrid(image, options);
            ensure(background.ok, background.errorCode, background.message); image = std::move(background.image);
        }
        result.backgroundMaster = directory / "stack-background.fits"; write(image, result.backgroundMaster);
        // The reference is this run's own background-corrected image: matching
        // calibration, units, channel alignment and crop, never an unrelated
        // file. Keep one optional full-size RGB copy; no extra disk snapshot.
        ImageBuffer developmentReference;
        if (o.lockDenoiseStretch) developmentReference = image;
        if (o.denoiseH != 0) {
            emit("denoise", .91);
            auto q = o.quality; q.measureStars = false;
            const auto measured = SequenceQualityAnalyzer().sample(image, q);
            ensure(measured.ok, measured.errorCode, measured.message);
            result.denoiseH = o.denoiseH < 0 ? std::max(1.e-6, measured.noise * 3) : o.denoiseH;
            auto blend = denoiseMap(image, measured.noise, o.denoiseBlend);
            auto denoised = NonlocalDenoiser().apply(image, blend, {.h = result.denoiseH});
            ensure(denoised.ok, denoised.errorCode, denoised.message); image = std::move(denoised.image);
            if (o.saveDenoiseStages) write(image, directory / "stack-denoised.fits");
        }
        if (o.multiscale.luminance > 0 || o.multiscale.chroma > 0) {
            emit("multiscale-denoise", .94);
            auto q = o.quality; q.measureStars = false;
            const auto measured = SequenceQualityAnalyzer().sample(image, q);
            ensure(measured.ok, measured.errorCode, measured.message);
            auto blend = denoiseMap(image, measured.noise, 1);
            auto multiscale=o.multiscale;
            if(independent) multiscale.noiseReferenceScope=MultiscaleNoiseReferenceScope::LuminanceOnly;
            // The fitted additive background is held fixed for this conditional
            // noise estimate. Subtracting the scene's model from a zero-signal
            // diagnostic would introduce false structure. Background-fit error,
            // shared patterns and PSF leakage are not modeled by this reference.
            auto reduced = MultiscaleDenoiser().apply(image, blend, multiscale, independent?&noise:nullptr);
            ensure(reduced.ok, reduced.errorCode, reduced.message); image = std::move(reduced.image);
            result.independentLuminanceNoise=independent && o.multiscale.luminance>0;
            if (o.saveDenoiseStages) write(image, directory / "stack-multiscale.fits");
        }
        if (o.backgroundDenoiseStrength > 0) {
            emit("background-denoise", .945);
            auto q = o.quality; q.measureStars = false;
            const auto measured = SequenceQualityAnalyzer().sample(image, q);
            ensure(measured.ok, measured.errorCode, measured.message);
            auto blend = denoiseMap(image, measured.noise, 1);
            // The same explicit target regions used for background extraction
            // retain their pixels exactly, with a smooth transition outside.
            for (const auto& e : o.polynomial.exclusions) {
                ensure(std::isfinite(e.x) && std::isfinite(e.y) && std::isfinite(e.major) &&
                    std::isfinite(e.minor) && std::isfinite(e.angleDegrees) && e.major > 0 && e.minor > 0,
                    "ArgumentInvalid", "Invalid background denoise target region");
                const double a = e.angleDegrees * 3.14159265358979323846 / 180;
                const double ca = std::cos(a), sa = std::sin(a);
                for (unsigned y=0;y<image.height;++y) for (unsigned x=0;x<image.width;++x) {
                    const double dx = x + double(rectangle.x) - e.x, dy = y + double(rectangle.y) - e.y;
                    const double radius = std::hypot((ca*dx+sa*dy)/e.major, (-sa*dx+ca*dy)/e.minor);
                    const double t = std::clamp((radius-1)*5, 0., 1.);
                    blend.pixels[std::size_t(y)*image.width+x] *= float(t*t*(3-2*t));
                }
            }
            auto reduced = BackgroundDenoiser().apply(image, blend, o.backgroundDenoiseStrength);
            ensure(reduced.ok, reduced.errorCode, reduced.message); image = std::move(reduced.image);
            if (o.saveDenoiseStages) write(image, directory / "stack-background-denoised.fits");
        }
        ensure(o.starRestoration >= 0 && o.starRestoration <= 1, "ArgumentInvalid", "Invalid star restoration strength");
        if (o.starRestoration > 0) {
            emit("star-restoration", .948);
            auto q = o.quality;
            q.measureStars = false;
            const auto measured = SequenceQualityAnalyzer().sample(image, q);
            if (measured.ok)
                result.restoredFieldNodes = detail::restoreWideFieldStars(
                    image, float(o.starRestoration), float(measured.noise), o.recoverStarWings);
            if (o.saveDenoiseStages) write(image, directory / "stack-stars-restored.fits");
        }
        emit("develop", .95);
        result.development = AstroDevelop().apply(image, o.develop,
            o.lockDenoiseStretch ? &developmentReference : nullptr);
        result.denoiseStretchLocked = o.lockDenoiseStretch && result.development.ok;
        ensure(result.development.ok, result.development.errorCode, result.development.message);
        result.developed = directory / "developed.tiff"; write(result.development.image, result.developed);
        result.development.image = {};
}

DeepSkyWorkflowResult DeepSkyWorkflow::finishMaster(const fs::path& master, const fs::path& directory,
                                                   const DeepSkyWorkflowOptions& options, const DeepSkyProgress& progress) const {
    DeepSkyWorkflowResult result;
    result.plan = DeepSkyExecutionPlan::forMaster(options);
    try {
        ensure(options.noiseModel==DeepSkyNoiseModel::Scene || options.noiseModel==DeepSkyNoiseModel::IndependentLuminance,
               "ArgumentInvalid","Invalid luminance noise model");
        ensure(options.noiseModel!=DeepSkyNoiseModel::IndependentLuminance || options.denoiseH==0,
               "NoiseReferenceUnsupported","Independent luminance estimation cannot follow NLM");
        ensure(!options.sensorPattern, "SensorPatternConflict", "Sensor pattern correction requires original CFA lights; it cannot be applied to an existing master");
        ensure(!options.stack.collectNoiseDiagnostic && options.stack.frameNoiseVariances.empty(), "ArgumentInvalid",
               "An existing master has no associated noise diagnostic in this workflow");
        ensure(fs::is_regular_file(master), "InputMissing", "Scientific stack master is missing");
        ensure(!directory.empty() && (!fs::exists(directory) || (fs::is_directory(directory) && fs::is_empty(directory))),
               "OutputExists", "Output directory must be new or empty");
        ensure(std::isfinite(options.cropCoverage) && options.cropCoverage >= 0 && options.cropCoverage <= 1,
               "ArgumentInvalid", "Invalid crop coverage");
        ImageReadOptions readOptions; readOptions.fits.mode = FitsDecodeMode::Scientific;
        readOptions.fits.maskNonFinitePixels = true;
        auto read = ImageCodec().read(master, readOptions);
        ensure(read.ok, read.errorCode, read.message);
        ensure(read.image.colorEncoding == ColorEncoding::Linear && (read.image.channels == 3 || read.image.channels == 4),
               "ScientificImageRequired", "Finishing requires a linear RGB stack, not a CFA raw or display image");
        ImageBuffer noise;
        if(options.noiseModel==DeepSkyNoiseModel::IndependentLuminance) {
            try {
                auto bundle=detail::loadNoiseReference(master,read.image);
                result.noiseReference=bundle.imagePath;result.noiseReferenceManifest=bundle.manifestPath;result.noiseReferenceInputs=bundle.inputsPath;
                noise=std::move(bundle.image);
            } catch(const std::exception& e) { throw WorkflowFailure("NoiseReferenceInvalid",e.what()); }
        }
        fs::create_directories(directory);
        result.master = fs::absolute(master); result.masterReused = true;
        finishImage(std::move(read.image), directory, options, result, [&](const std::string& stage, double fraction) {
            if (progress) progress(stage, std::clamp((fraction-.86)/.14, 0., 1.), 0, 0);
        },std::move(noise));
        if (progress) progress("complete", 1, 0, 0);
        result.ok = true;
    } catch (const WorkflowFailure& e) { result.errorCode = e.code; result.message = e.what(); }
      catch (const std::exception& e) { result.errorCode = "WorkflowFailed"; result.message = e.what(); }
    if (!result.ok) result.denoiseStretchLocked = false;
    return result;
}
} // namespace photonstack
