#include "photonstack/StageProfile.hpp"
#include "RegisteredStackCache.hpp"
#include "WideFieldRestoration.hpp"
#include "photonstack/DeepSkyWorkflow.hpp"
#include "photonstack/BackgroundDenoiser.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/MonoStack.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/SensorPatternBuilder.hpp"
#include "photonstack/DeepSkyRecipe.hpp"
#include "CoverageCrop.hpp"
#include "DeepSkyNoiseReference.hpp"
#include "DeepSkyDrizzle.hpp"
#include "DeepSkyAnalysisScheduling.hpp"
#include "DeepSkyAnalysisCache.hpp"
#include "DemosaicStarGuard.hpp"
#include <fstream>
#include <iomanip>

#include "photonstack/Runtime/FrameResources.hpp"
#include "photonstack/WorkingMemory.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/RawCodec.hpp"
#include "photonstack/NonlocalDenoiser.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <numeric>
#include <set>
#include <stdexcept>
#include <optional>
#include <utility>

namespace photonstack {
namespace fs = std::filesystem;
namespace {

struct WorkflowFailure : std::runtime_error {
    std::string code;
    WorkflowFailure(std::string code, std::string message) : std::runtime_error(message), code(std::move(code)) {}
};
void ensure(bool ok, const std::string& code, const std::string& message) {
    if (!ok) throw WorkflowFailure(code, message);
}
struct OwnedWorkDirectory {
    fs::path path;
    ~OwnedWorkDirectory() { if (!path.empty()) { std::error_code e; fs::remove_all(path, e); } }
};
void checkIdentity(const DeepSkyFrameReport& frame) {
    ensure(fs::is_regular_file(frame.input) && fs::file_size(frame.input) == frame.bytes &&
        fs::last_write_time(frame.input).time_since_epoch().count() == frame.modifiedTicks,
        "InputChanged", "Source changed during processing: " + frame.input.string());
}
void write(const ImageBuffer& image, const fs::path& output) {
    const detail::StageScope timer(detail::Stage::Write);
    ImageWriteOptions options;
    options.bitDepth = ImageWriteBitDepth::Sixteen;
    const auto r = ImageCodec().write(image, output, options);
    ensure(r.ok, r.errorCode, r.message);
}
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
    for (std::uint32_t y = 0; y < h; ++y)
        for (std::uint32_t x = 0; x < w; ++x) {
            const auto x0 = x > 2 ? x - 2 : 0, y0 = y > 2 ? y - 2 : 0;
            const auto x1 = std::min(w, x + 3), y1 = std::min(h, y + 3);
            const double sum = summed[std::size_t(y1) * (w + 1) + x1] - summed[std::size_t(y0) * (w + 1) + x1] -
                summed[std::size_t(y1) * (w + 1) + x0] + summed[std::size_t(y0) * (w + 1) + x0];
            residual[std::size_t(y) * w + x] = float(std::max(0.0, luma(std::size_t(y) * w + x) - sum / ((x1 - x0) * (y1 - y0))));
        }
    ImageBuffer blend;
    blend.width = w; blend.height = h; blend.channels = 1; blend.format = PixelFormat::Float32Gray;
    blend.pixels.resize(blend.sampleCount());
    const double start = std::max(1.e-6, 5 * noise), span = std::max(1.e-6, 12.5 * noise);
    for (std::uint32_t y = 0; y < h; ++y)
        for (std::uint32_t x = 0; x < w; ++x) {
            double peak = 0;
            for (std::uint32_t yy = y > 3 ? y - 3 : 0; yy < std::min(h, y + 4); ++yy)
                for (std::uint32_t xx = x > 3 ? x - 3 : 0; xx < std::min(w, x + 4); ++xx)
                    peak = std::max(peak, double(residual[std::size_t(yy) * w + xx]));
            blend.pixels[std::size_t(y) * w + x] = float(amount * (1 - std::clamp((peak - start) / span, 0.0, 1.0)));
        }
    return blend;
}
void finishImage(ImageBuffer stacked, const fs::path& directory, const DeepSkyWorkflowOptions& o,
                 DeepSkyWorkflowResult& result, const std::function<void(const std::string&, double)>& emit,
                 ImageBuffer noise = {}) {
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
        // Resampling a constant unit mask can round down by one Float32 ULP.
        // A single such interior pixel splits the common-coverage rectangle.
        // Canonicalize only that neighbor on the working copy, leaving the
        // linear master and genuinely fractional coverage untouched.
        if (stacked.channels == 4) {
            const float roundedUnit = std::nextafter(1.0F, 0.0F);
            for (std::size_t i = 3; i < stacked.pixels.size(); i += 4)
                if (stacked.pixels[i] == roundedUnit) stacked.pixels[i] = 1.0F;
        }
        auto rectangle = detail::coverageRectangle(stacked, o.cropCoverage);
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
} // namespace

DeepSkyWorkflowOptions::DeepSkyWorkflowOptions() {
    stack.method = StackMethod::WinsorizedSigmaClip;
    stack.winsorizedSigma = {.sigmaLow = 3, .sigmaHigh = 3};
    stack.sigma = {.sigmaLow = 3, .sigmaHigh = 3, .medianMad = false, .iterations = 3};
    stack.alignSimilarity = true;
    stack.fitsDemosaic = FitsDemosaic::MalvarGuarded;
    stack.interpolation = RegistrationInterpolation::Bicubic;
    stack.normalizeBackground = true;
    stack.registration.minimumMatches = 30;
    stack.registration.similarityFallbackToTranslation = false;
    stack.collectRejectionMaps = true;
    quality.applySelection = true;
    polynomial.extraction.preserveBrightness = false;
    polynomial.extraction.clampOutput = false;
    grid.extraction.preserveBrightness = false;
    grid.extraction.clampOutput = false;
    grid.columns = 6; grid.rows = 8;
    grid.extrapolateEdges = true;
    multiscale.luminance = .6; multiscale.chroma = .8;
    develop.toneCurve = AstroToneCurve::Asinh;
    develop.shadowNeutralization = .8F;
    develop.starColorCleanup = .8F;
    develop.background = .018F; develop.brightness = 1; develop.saturation = .8F;
}

DeepSkyWorkflowResult DeepSkyWorkflow::run(const std::vector<fs::path>& inputs, const fs::path& directory,
                                         const DeepSkyWorkflowOptions& o, const DeepSkyProgress& progress) const {
    DeepSkyWorkflowResult result;
    OwnedWorkDirectory work;
    double lastFraction = 0;
    const auto emit = [&](const std::string& stage, double fraction, std::size_t step = 0, std::size_t total = 0) {
        lastFraction = std::clamp(fraction, lastFraction, 1.);
        if (progress) progress(stage, lastFraction, step, total ? total : inputs.size());
    };
    try {
        ensure(std::isfinite(o.drizzleScale) && o.drizzleScale>=1 && o.drizzleScale<=3 &&
               std::isfinite(o.drizzlePixfrac) && o.drizzlePixfrac>=.1 && o.drizzlePixfrac<=1,
               "ArgumentInvalid", "Invalid CFA Drizzle geometry");
        ensure(!o.cfaDrizzle || (o.stack.method==StackMethod::Average && !o.stack.normalizeBackground &&
               !o.stack.collectRejectionMaps && !o.stack.sigma.medianMad && o.stack.debayerFits &&
               !o.stack.alignDistortion && !o.sensorPattern && o.noiseModel==DeepSkyNoiseModel::Scene &&
               o.darks.empty() && o.biases.empty() && o.flats.empty()),
               "CfaDrizzleUnsupported", "CFA Drizzle requires average without rejection, normalization or distortion; calibrate sensor lights first");
        const bool independentNoise=o.noiseModel==DeepSkyNoiseModel::IndependentLuminance && !o.analysisOnly;
        ensure(o.noiseModel==DeepSkyNoiseModel::Scene || o.noiseModel==DeepSkyNoiseModel::IndependentLuminance,
               "ArgumentInvalid", "Invalid luminance noise model");
        ensure(!independentNoise || (o.denoiseH==0 && o.stack.method==StackMethod::SigmaClip),
               "NoiseReferenceUnsupported", "Independent luminance estimation requires sigma stacking and NLM disabled");
        ensure(o.lightLimit >= 3 && o.lightLimit <= maximumDeepSkyLights, "ArgumentInvalid", "Invalid deep-sky light limit");
        ensure(inputs.size() >= 3 && inputs.size() <= o.lightLimit, "ArgumentInvalid",
               "Deep-sky workflow requires 3 to " + std::to_string(o.lightLimit) + " lights");
        ensure(!directory.empty() && (!fs::exists(directory) || (fs::is_directory(directory) && fs::is_empty(directory))),
            "OutputExists", "Output directory must be new or empty");
        ensure(o.referenceIndex >= -1 && o.referenceIndex < int(inputs.size()) &&
            std::isfinite(o.cropCoverage) && o.cropCoverage >= 0 && o.cropCoverage <= 1 &&
            std::isfinite(o.denoiseH) && (o.denoiseH == -1 || o.denoiseH >= 0) &&
            std::isfinite(o.denoiseBlend) && o.denoiseBlend >= 0 && o.denoiseBlend <= 1,
            "ArgumentInvalid", "Invalid deep-sky workflow options");
        ensure(o.stack.alignmentReference.empty(), "ArgumentInvalid", "Select the reference by input index in this workflow");
        ensure(!o.stack.collectNoiseDiagnostic && o.stack.frameNoiseVariances.empty(), "ArgumentInvalid",
               "Use the workflow luminance noise model instead of supplying low-level diagnostic options");
        ensure(!o.sensorPattern || (o.darks.empty() && o.biases.empty() && o.flats.empty() && o.stack.debayerFits),
            "SensorPatternConflict", "Sensor pattern correction requires uncalibrated CFA FITS with debayer enabled");
        fs::create_directories(directory);
        const auto workPath = directory / ".aligned-work";
        ensure(fs::create_directory(workPath), "OutputExists", "Work directory already exists");
        work.path = workPath;
        std::set<fs::path> unique;
        std::set<std::string> sourceDigests;
        FitsSensorIdentity sensorIdentity;
        bool cacheSupported = !o.sensorPattern && !o.cfaDrizzle && !o.stack.alignDistortion &&
            o.noiseModel == DeepSkyNoiseModel::Scene;
        if (!cacheSupported) {
            result.analysisCacheStatus = "unsupported";
            result.analysisCacheMessage = "Analysis reuse is not supported for sensor-pattern, CFA drizzle, distortion or independent-noise modes; recomputing";
        }
        result.frames.resize(inputs.size());
        std::vector<std::optional<FileVersion>> inputVersions(inputs.size());
        const auto checkLight = [&](std::size_t i) {
            const auto& frame = result.frames[i];
            std::error_code error;
            ensure(fs::canonical(inputs[i], error) == frame.input && !error, "InputChanged",
                   "Light path changed during processing: " + inputs[i].string());
            ensure(inputVersions[i] && regularFileVersion(frame.input) == inputVersions[i], "InputChanged",
                   "Source changed during processing: " + inputs[i].string());
        };
        // Promote only the real-data validated family. Sparse grid analysis,
        // small batches and unrelated algorithms retain their CPU path.
        const bool automaticMetal = o.computeBackend == ComputeBackend::Automatic &&
            !o.analysisOnly && !o.sensorPattern && inputs.size() >= 64 && inputs.size() <= 240 &&
            o.darks.empty() && o.biases.empty() && o.flats.empty() &&
            o.stack.alignSimilarity && o.stack.interpolation == RegistrationInterpolation::Bicubic &&
            o.stack.fitsDemosaic == FitsDemosaic::MalvarGuarded && o.stack.debayerFits &&
            o.stack.method == StackMethod::WinsorizedSigmaClip && o.stack.frameWeights.empty() &&
            std::all_of(inputs.begin(), inputs.end(), [](const auto& path) { return isFitsPath(path); });
        const auto backend = !o.gpuAcceleration ? ComputeBackend::CPU :
            automaticMetal ? ComputeBackend::Metal : o.computeBackend;
        // Sparse analysis renders on CPU, while full-image Metal warps may differ
        // at threshold boundaries. Keep that family on the existing cold path.
        if (cacheSupported && backend == ComputeBackend::Metal) {
            cacheSupported = false;
            result.analysisCacheStatus = "unsupported";
            result.analysisCacheMessage = "Analysis reuse is not supported for Metal full-image registration; recomputing";
        }
        const detail::StageScope execution({detail::currentStage.profile, detail::currentStage.stage,
                                            backend == ComputeBackend::Metal});
        ImageReadOptions readOptions;
        readOptions.raw = o.stack.raw; readOptions.raw.linearOutput = true;
        readOptions.raw.useGPU = o.gpuAcceleration && backend != ComputeBackend::CPU;
        // Calibration inputs must retain the same decoder response as existing
        // masters. Decide how to read lights after capturing their identities.
        readOptions.raw.suppressSharpening = false;
        readOptions.fits.mode = FitsDecodeMode::Scientific;
        readOptions.fits.maskNonFinitePixels = true;
        readOptions.fits.debayer = o.stack.debayerFits;
        readOptions.fits.preferMetal = backend == ComputeBackend::Metal;
        readOptions.fits.demosaic = o.stack.fitsDemosaic;
        readOptions.fits.cfaInterpolationGains = o.stack.cfaInterpolationGains;
        const ImageCodec codec;
        ImageBuffer masterDark, masterBias, masterFlat;
        std::vector<DeepSkyFrameReport> calibrationIdentities;
        std::vector<std::pair<fs::path, FileVersion>> calibrationVersions;
        CalibrationOptions calibration;
        calibration.clampNegativeValues = false;
        calibration.darkBiasState = o.darkBiasState;
        calibration.flatBiasState = o.flatBiasState;
        auto masterOptions = MasterFrameOptions{};
        masterOptions.method = o.masterMethod; masterOptions.raw = readOptions.raw;
        masterOptions.temporaryDirectory = work.path;
        const auto makeMaster = [&](const std::vector<fs::path>& paths, ImageBuffer& image, const char* name) {
            if (paths.empty()) return;
            for (const auto& path : paths) {
                DeepSkyFrameReport identity;
                identity.input = fs::canonical(path);
                ensure(unique.insert(identity.input).second, "DuplicateInput", "A calibration frame was supplied more than once");
                identity.bytes = fs::file_size(identity.input);
                identity.modifiedTicks = fs::last_write_time(identity.input).time_since_epoch().count();
                if (independentNoise || cacheSupported) {
                    const auto version = regularFileVersion(path);
                    ensure(version.has_value(), "InputInvalid", "Expected a regular calibration file");
                    identity.sha256 = fileSHA256(identity.input);
                    ensure(regularFileVersion(path) == version, "InputChanged", "Calibration source changed");
                    calibrationVersions.emplace_back(path, *version);
                }
                calibrationIdentities.push_back(std::move(identity));
            }
            emit(name, 0);
            auto built = MasterFrameBuilder().build(paths, masterOptions);
            ensure(built.ok, built.errorCode, built.message);
            image = std::move(built.image);
            write(image, directory / (std::string(name) + ".fits"));
        };
        makeMaster(o.darks, masterDark, "master-dark");
        makeMaster(o.biases, masterBias, "master-bias");
        makeMaster(o.flats, masterFlat, "master-flat");
        calibration.dark = masterDark.empty() ? nullptr : &masterDark;
        calibration.bias = masterBias.empty() ? nullptr : &masterBias;
        calibration.flat = masterFlat.empty() ? nullptr : &masterFlat;
        const auto flatMeans = Calibrator::measureFlat(calibration);
        if (calibration.flat) calibration.flatMeans = &flatMeans;
        const auto masterValidation = Calibrator::validateMasters(calibration);
        calibration.masterValidation = &masterValidation;
        const bool calibrated = calibration.dark || calibration.bias || calibration.flat;
        const bool alignFrames = o.stack.alignTranslation || o.stack.alignSimilarity ||
                                 o.stack.alignAffine || o.stack.alignDistortion;
        std::vector<detail::GuardReplay> guardReplay;
        constexpr std::size_t replayBudget = 64 * 1024 * 1024;
        if (alignFrames && !o.sensorPattern && !calibrated && readOptions.fits.debayer &&
            readOptions.fits.demosaic == FitsDemosaic::MalvarGuarded) {
            const auto perFrame = std::min<std::size_t>(5000,
                replayBudget / inputs.size() / std::max<std::size_t>(80, sizeof(detail::GuardAperture)));
            guardReplay.reserve(inputs.size());
            for (std::size_t i = 0; i < inputs.size(); ++i) guardReplay.emplace_back(perFrame);
        }
        auto* io = detail::currentStage.profile ? &detail::currentStage.profile->io : nullptr;
        std::vector<unsigned char> readOnce(io ? inputs.size() : 0);
        const auto readLight = [&](std::size_t index) {
            if (io) {
                ++io->lightReads;
                if (std::exchange(readOnce[index], 1)) ++io->repeatReads;
            }
            const auto& path = result.frames[index].input;
            if (!guardReplay.empty() && isFitsPath(path)) {
                auto decoded = detail::readAnalysisFits(path, readOptions.fits, guardReplay[index]);
                if (io && guardReplay[index].replayedLastRead()) ++io->guardHits;
                return decoded;
            }
            if (!calibrated) return codec.read(path, readOptions);
            if (isFitsPath(path)) return FitsCodec().read(path, readOptions.fits, &calibration);
            auto read = codec.read(path, readOptions);
            if (!read.ok) return read;
            auto corrected = Calibrator().calibrate(read.image, calibration);
            read.ok = corrected.ok; read.errorCode = corrected.errorCode; read.message = corrected.message;
            read.image = std::move(corrected.image);
            return read;
        };
        const SequenceQualityAnalyzer analyzer;
        std::vector<fs::path> aligned(inputs.size());
        const bool directCache = o.usesRegisteredCache();
        const bool streamSelected = o.streamsSelectedFrames();
        const auto suffix = directCache ? ".f32" : ".fits";
        std::vector<detail::RegisteredFrame> registered(inputs.size());
        const bool assessNativeGrid = !alignFrames;
        // Analysis ends after assessment. Reserve the stack/finish range only
        // for full runs, so the review progress bar uses its full scale.
        const double measureEnd = o.analysisOnly ? (assessNativeGrid ? .96 : .40) : .20;
        const double alignEnd = o.analysisOnly ? .98 : .55;
        std::vector<SequenceFrameSample> samples(inputs.size());
        std::size_t reference = 0;
        double best = -1;
        const auto cpuLimit = std::min<std::size_t>(detail::hardwareWorkerLimit(),
            o.analysisWorkers == 0 ? detail::hardwareWorkerLimit() : o.analysisWorkers);
        const auto available = cpuLimit > 1 ? detail::workingMemoryBudget() : 0;
        const auto masterBytes = (masterDark.pixels.size() + masterBias.pixels.size() + masterFlat.pixels.size()) * sizeof(float);
        const auto reserved = masterBytes + (guardReplay.empty() ? 0 : replayBudget);
        // Include simultaneous RGBA, interpolation planes, warp, and calibrated intermediates.
        const std::uint64_t pixelBytes = 64 + (calibrated ? 32 : 0) + (o.sensorPattern ? 32 : 0) +
            (o.stack.fitsDemosaic == FitsDemosaic::Menon || o.stack.fitsDemosaic == FitsDemosaic::Ratio ? 64 : 0);
        const auto stars = std::uint64_t(o.stack.registration.starDetection.maxStars);
        // The translation vote tie path can retain a hash bin for every pair.
        const auto matchingBytes = stars > 8192 ? available : std::max<std::uint64_t>(128ULL << 20, 128 * stars * stars);
        const auto unreserved = available > reserved ? available - reserved : 0;
        runtime::FrameResources resources(inputs.size(), unreserved,
            alignFrames || (streamSelected && !o.analysisOnly), directCache && !o.analysisOnly);
        const auto memoryBudget = resources.transientBytes();
        storage::SpillWriter cacheWriter;
        const auto saveAligned = [&](std::size_t index, auto&& image) {
            if (o.quality.overrides.size() == inputs.size() &&
                o.quality.overrides[index] == FrameSelectionOverride::Reject) return;
            if (o.cfaDrizzle || streamSelected) return; // Only the measured transform is used; raw CFA is accumulated later.
            aligned[index] = work.path / (std::to_string(index) + suffix);
            if (directCache) {
                const auto bytes = image.pixels.size() * sizeof(float);
                const bool resident = resources.retainRegistered(index, bytes);
                const auto r = detail::writeRegisteredFrame(aligned[index], std::forward<decltype(image)>(image),
                                                             o.stack.normalizeBackground,
                                                             registered[index], resident, &cacheWriter);
                if (resident && !registered[index].resident) resources.releaseRegistered(index);
                if (io && r.ok) {
                    if (registered[index].resident) ++io->residentFrames;
                    else {
                        ++io->spillFrames;
                        io->spillSourceBytes += bytes;
                        io->spillBytes += registered[index].packed ? registered[index].packed->offsets.back() : bytes;
                    }
                }
                ensure(r.ok, r.errorCode, r.message);
            } else write(image, aligned[index]);
        };
        std::vector<ImageReadResult> decodedCache(inputs.size());
        const auto takeLight = [&](std::size_t i) {
            if (decodedCache[i].image.empty()) return readLight(i);
            if (io) ++io->decodedHits;
            resources.releaseDecoded(i);
            return std::move(decodedCache[i]);
        };
        const auto frameCapacity = [&](std::size_t i, std::uint64_t referencePixels) -> std::size_t {
            const auto& f = result.frames[i];
            const auto admitted = [&](std::size_t n, const char* reason) {
                if (detail::currentStage.profile && n < cpuLimit)
                    detail::currentStage.profile->admissionReason = reason;
                return n;
            };
            if (!memoryBudget) return admitted(1, cpuLimit <= 1 ? "CPU limit" : "memory budget unavailable");
            auto width = f.native.width, height = f.native.height;
            if (!width || !height) {
                // Admission uses the header, not compressed/file byte size.
                // Unsupported geometry retains the normal serial decode/error path.
                const auto header = ImageInspector().inspect(f.input);
                if (!header.ok) return admitted(1, "unknown image dimensions");
                width = header.metadata.width;
                height = header.metadata.height;
            }
            // Extremely narrow images can be enlarged by the detector's
            // minimum proxy width. Their scratch use is outside this estimate.
            if (width < 16 || height < 16) return admitted(1, "small or narrow frame");
            return admitted(detail::analysisFrameCapacity(std::uint64_t(width) * height, referencePixels, inputs.size(), o.quality.sampleSide,
                                                  memoryBudget, cpuLimit, pixelBytes + (isFitsPath(f.input) ? 0 : 64), matchingBytes), "frame size, CPU and memory admission");
        };
        const auto prepareMeasurement = [&](std::size_t i) {
            auto& f = result.frames[i];
            f.input = fs::canonical(inputs[i]);
            inputVersions[i] = regularFileVersion(f.input);
            ensure(unique.insert(f.input).second, "DuplicateInput", "A light was supplied more than once");
            ensure(fs::is_regular_file(f.input), "InputInvalid", "Expected a regular image file");
            f.bytes = fs::file_size(f.input); f.modifiedTicks = fs::last_write_time(f.input).time_since_epoch().count();
            if (o.sensorPattern) {
                const auto sensor = FitsCodec().inspectSensor(f.input);
                ensure(sensor.ok, sensor.errorCode, sensor.message);
                if (i == 0) sensorIdentity = sensor;
                ensure(sensor.sameAcquisition(sensorIdentity), "SensorPatternConflict", "All sensor acquisition settings must match");
            }
            if(o.cfaDrizzle) detail::validateDrizzleSource(f.input, inputs.front());
            if(o.sensorPattern || independentNoise || o.cfaDrizzle || cacheSupported) {
                const detail::StageScope digestStage(detail::Stage::InputHash);
                f.sha256=fileSHA256(f.input);
                if (io) io->hashedBytes += f.bytes;
                if (o.sensorPattern || independentNoise || o.cfaDrizzle)
                    ensure(sourceDigests.insert(f.sha256).second,"DuplicateInput","Identical source bytes cannot be independent samples");
                checkLight(i);
            }
            if (cacheSupported) emit("analysis-cache-validate", 0, i + 1);
            return true;
        };
        // Identity capture precedes reuse and holds the same source versions through
        // the entire run. No cache-provided pathname is ever used to read a light.
        for (std::size_t i = 0; i < inputs.size(); ++i) prepareMeasurement(i);
        // readLight uses the canonical path, whose extension may differ from
        // a symlink supplied by the caller. Keep all calibrated runs unchanged.
        readOptions.raw.suppressSharpening = o.darks.empty() && o.biases.empty() && o.flats.empty() &&
            std::all_of(result.frames.begin(), result.frames.end(),
                        [](const auto& frame) { return isRawPath(frame.input); });
        std::string cacheFingerprint;
        if (cacheSupported) {
            try { cacheFingerprint = detail::analysisFingerprint(o, backend, readOptions.raw, result.frames, calibrationIdentities); }
            catch (const std::exception& e) {
                cacheSupported = false;
                result.analysisCacheStatus = "write-failed";
                result.analysisCacheMessage = e.what();
            }
            if (cacheSupported && !o.analysisCache.empty()) {
                try {
                    auto cached = detail::readAnalysisCache(o.analysisCache, cacheFingerprint, inputs.size());
                    for (std::size_t i = 0; i < inputs.size(); ++i) {
                        cached.frames[i].input = result.frames[i].input;
                        cached.frames[i].bytes = result.frames[i].bytes;
                        cached.frames[i].modifiedTicks = result.frames[i].modifiedTicks;
                        cached.frames[i].sha256 = result.frames[i].sha256;
                        checkLight(i);
                    }
                    result.frames = std::move(cached.frames);
                    samples = std::move(cached.samples);
                    reference = cached.reference; result.referenceIndex = reference;
                    result.analysisReused = true;
                    result.analysisCache = fs::absolute(o.analysisCache).lexically_normal();
                    result.analysisCacheStatus = "hit";
                } catch (const std::exception& e) {
                    result.analysisCacheStatus = "miss";
                    result.analysisCacheMessage = e.what();
                }
            }
        }
        if (result.analysisReused) emit("analysis-cache-reuse", alignEnd, inputs.size());
        const Registration registration(o.stack.interpolation, backend);
        std::vector<double> registeredVariances(inputs.size(),0);
        std::vector<DistortionTransform> distortions(inputs.size());
        if (!result.analysisReused) {
            struct Measurement {
                SequenceFrameSample native;
                std::string readError, readMessage;
                ImageReadResult decoded;
            };
            const auto measure = [&](std::size_t i) -> Measurement {
                const detail::FrameActivity activity;
                auto decoded = readLight(i);
                if (!decoded.ok) return {{}, decoded.errorCode, decoded.message, {}};
                auto native = analyzer.sample(decoded.image, o.quality, {}, assessNativeGrid);
                if (native.ok && assessNativeGrid && !o.analysisOnly && !o.sensorPattern)
                    saveAligned(i, decoded.image);
                return {std::move(native), {}, {}, resources.cachesDecoded() ? std::move(decoded) : ImageReadResult{}};
            };
            const auto recordMeasurement = [&](std::size_t i, Measurement measured) {
                auto& f = result.frames[i];
                checkLight(i);
                if (!measured.readError.empty()) { f.errorCode = measured.readError; f.message = measured.readMessage; return; }
                f.native = std::move(measured.native);
                const auto bytes = measured.decoded.image.pixels.size() * sizeof(float);
                if (f.native.ok && resources.retainDecoded(i, bytes)) {
                    decodedCache[i] = std::move(measured.decoded);
                }
                // Reports retain scalar evidence only. With alignment disabled,
                // this is already the final temporal grid; move it into assessment.
                std::vector<float> luminance, coverage;
                luminance.swap(f.native.luminance);
                coverage.swap(f.native.coverage);
                if (assessNativeGrid && f.native.ok) {
                    samples[i] = f.native;
                    samples[i].luminance = std::move(luminance);
                    samples[i].coverage = std::move(coverage);
                }
                if (!f.native.ok) { f.errorCode = f.native.errorCode; f.message = f.native.message; return; }
                // Missing shape measurements must not win by looking like a zero-
                // width star. Keep a coverage-only fallback when all are unknown.
                const detail::StageScope referenceTimer(detail::Stage::Reference);
                const double score = f.native.medianFwhm > 0
                    ? 1 + f.native.validFraction * std::sqrt(double(f.native.starCount) + 1) *
                        (1 - .5 * f.native.medianEccentricity) / std::max(1.0, f.native.medianFwhm * f.native.medianFwhm)
                    : f.native.validFraction;
                const double rank = o.stack.alignDistortion && o.referenceIndex < 0
                    ? detail::distortionReferenceScore(score, i, inputs.size()) : score;
                if (rank > best) { best = rank; reference = i; }
            };
            detail::orderedAnalysisFrames(inputs.size(), [&](std::size_t i) {
                checkLight(i); emit("measure", measureEnd * i / inputs.size(), i + 1); return true;
            },
                [&](std::size_t i) { return frameCapacity(i, 0); }, measure, recordMeasurement);
            ensure(best >= 0, "NoUsableFrames", "None of the inputs has usable scientific samples");
            if (o.referenceIndex >= 0) reference = std::size_t(o.referenceIndex);
            ensure(result.frames[reference].native.ok, "ReferenceInvalid", "Selected reference is not usable");
            result.referenceIndex = reference; result.frames[reference].reference = true;
            ImageReadResult ref;
            if (!assessNativeGrid) {
                ref = takeLight(reference);
                ensure(ref.ok, ref.errorCode, ref.message);
            }
            checkLight(reference);
            std::optional<PreparedRegistrationReference> prepared;
            if (alignFrames && std::any_of(result.frames.begin(), result.frames.end(),
                    [&](const auto& f) { return f.native.ok && !f.reference; }))
                prepared.emplace(registration.prepareReference(std::move(ref.image), o.stack.registration, o.stack.alignDistortion));
            const auto& referenceImage = prepared ? prepared->image() : ref.image;
            const auto prepareAlignment = [&](std::size_t i) {
                auto& f = result.frames[i];
                if (!f.native.ok) { samples[i].errorCode = f.errorCode; return false; }
                emit("align", measureEnd + (alignEnd - measureEnd) * i / inputs.size(), i + 1);
                checkLight(i);
                if (assessNativeGrid) {
                    f.registration.ok = true;
                    f.alignedCoverage = samples[i].validFraction;
                    if (independentNoise) registeredVariances[i] = samples[i].noise * samples[i].noise;
                    return false;
                }
                return true;
            };
            struct AlignedMeasurement {
                RegistrationResult registration;
                DistortionTransform distortion;
                SequenceFrameSample sample;
            };
            const auto align = [&](std::size_t i) {
                const detail::FrameActivity activity;
                AlignedMeasurement measured;
                ImageReadResult decoded;
                if (i != reference) {
                    decoded = takeLight(i);
                    ensure(decoded.ok, decoded.errorCode, decoded.message);
                }
                const auto& source = i == reference ? referenceImage : decoded.image;
                ImageBuffer registeredImage;
                auto sampleOptions = o.quality;
                sampleOptions.measureStars = false;
                const bool needsAlignment = i != reference && alignFrames;
                if (needsAlignment) {
                    auto& distortion = measured.distortion;
                    if (o.stack.alignDistortion) measured.registration = prepared
                        ? registration.estimateDistortion(*prepared, source, distortion)
                        : registration.estimateDistortion(referenceImage, source, distortion, o.stack.registration);
                    else if (o.stack.alignAffine) measured.registration = prepared
                        ? registration.estimateAffine(*prepared, source)
                        : registration.estimateAffine(referenceImage, source, o.stack.registration);
                    else if (o.stack.alignSimilarity) measured.registration = prepared
                        ? registration.estimateSimilarity(*prepared, source)
                        : registration.estimateSimilarity(referenceImage, source, o.stack.registration);
                    else measured.registration = prepared ? registration.estimateTranslation(*prepared, source)
                        : registration.estimateTranslation(referenceImage, source, o.stack.registration);
                    const auto& validation = measured.registration.distortionValidation;
                    if ((validation.patches >= 32 && validation.patchAgreement < .58F) ||
                        (validation.edgePatches >= 20 && validation.edgePatchAgreement < .52F)) {
                        measured.registration.ok = false;
                        measured.registration.message = "Star patches disagree across the registered field";
                    }
                    if (!measured.registration.ok || measured.registration.usedFallback || measured.registration.matches < o.stack.registration.minimumMatches) {
                        return measured;
                    }
                    const auto render = [&](const RegistrationPixelGrid* grid) {
                        if (o.stack.alignDistortion) return registration.applyDistortion(source, distortion, grid);
                        if (o.stack.alignAffine) return registration.applyAffine(source, measured.registration.affine, grid);
                        if (o.stack.alignSimilarity) return registration.applySimilarity(source, measured.registration.transform, grid);
                        return registration.applyTranslation(source, measured.registration.translation, grid);
                    };
                    if (o.analysisOnly || o.sensorPattern || (streamSelected && backend != ComputeBackend::Metal)) {
                        measured.sample = analyzer.sample(source, sampleOptions,
                            [&](const RegistrationPixelGrid& grid) { return render(&grid); });
                    } else {
                        registeredImage = render(nullptr);
                        measured.sample = analyzer.sample(registeredImage, sampleOptions);
                    }
                } else {
                    measured.registration.ok = true;
                    measured.sample = analyzer.sample(source, sampleOptions);
                }
                if (measured.sample.ok && !o.analysisOnly && !o.sensorPattern) {
                    if (needsAlignment) saveAligned(i, std::move(registeredImage));
                    else saveAligned(i, source); // Reference is still shared with other workers.
                }
                return measured;
            };
            const auto recordAlignment = [&](std::size_t i, AlignedMeasurement measured) {
                auto& f = result.frames[i];
                f.registration = std::move(measured.registration);
                distortions[i] = std::move(measured.distortion);
                if (!f.registration.ok || f.registration.usedFallback ||
                    (i != reference && alignFrames && f.registration.matches < o.stack.registration.minimumMatches)) {
                    f.errorCode = "RegistrationRejected";
                    f.message = f.registration.message.empty() ? "Registration lacks reliable star matches" : f.registration.message;
                    samples[i].errorCode = f.errorCode;
                    return;
                }
                samples[i] = std::move(measured.sample);
                checkLight(i);
                if(independentNoise) registeredVariances[i]=samples[i].noise*samples[i].noise;
                f.alignedCoverage = samples[i].validFraction;
                // Native PSF/noise metrics remain comparable before interpolation.
                samples[i].noise = f.native.noise;
                samples[i].starsMeasured = f.native.starsMeasured;
                samples[i].starShapeCount = f.native.starShapeCount;
                samples[i].starCount = f.native.starCount;
                samples[i].medianFwhm = f.native.medianFwhm;
                samples[i].medianEccentricity = f.native.medianEccentricity;
                if (!samples[i].ok) { f.errorCode = samples[i].errorCode; f.message = samples[i].message; return; }
            };
            detail::orderedAnalysisFrames(inputs.size(), prepareAlignment,
                [&](std::size_t i) { return frameCapacity(i, referenceImage.pixelCount()); }, align, recordAlignment);
            prepared.reset();
            ref.image = {};
        } // fresh measurement and registration
        std::vector<detail::GuardReplay>().swap(guardReplay);
        emit("assess", o.analysisOnly ? .99 : .56);
        const auto assessment = analyzer.assess(samples, o.quality);
        for (const auto& frame : calibrationIdentities) checkIdentity(frame);
        for (const auto& [path, version] : calibrationVersions)
            ensure(regularFileVersion(path) == version, "InputChanged", "Calibration source changed");
        result.selectedCount = assessment.selectedCount;
        for (std::size_t i = 0; i < assessment.frames.size(); ++i) result.frames[i].assessment = assessment.frames[i];
        if (assessment.ok && cacheSupported && !result.analysisReused) {
            try {
                for (std::size_t i = 0; i < inputs.size(); ++i) checkLight(i);
                for (const auto& [path, version] : calibrationVersions)
                    ensure(regularFileVersion(path) == version, "InputChanged", "Calibration source changed");
                const auto path = directory / "analysis-cache.bin";
                detail::writeAnalysisCache(path, cacheFingerprint, result.frames, samples, reference);
                result.analysisCache = fs::absolute(path).lexically_normal();
                if (result.analysisCacheStatus != "miss") result.analysisCacheStatus = "written";
            } catch (const std::exception& e) {
                result.analysisCacheStatus = "write-failed";
                result.analysisCacheMessage = e.what();
            }
        }
        // Pixel grids have served their last consumer. Releasing them before
        // stack/finishing prevents sequence-size memory from overlapping the
        // full-resolution rejection maps and denoising buffers.
        std::vector<SequenceFrameSample>().swap(samples);
        ensure(assessment.ok, assessment.errorCode, assessment.message);
        if (o.analysisOnly) {
            for (std::size_t i = 0; i < inputs.size(); ++i) checkLight(i);
            result.ok = true; emit("complete", 1); return result;
        }
        if (result.analysisReused && !streamSelected) {
            std::vector<std::size_t> retained;
            for (std::size_t i = 0; i < inputs.size(); ++i)
                if (result.frames[i].assessment.selected) retained.push_back(i);
            // Reuse skips measurement and solving, not the parallel admission
            // used by a cold run. Every worker owns one original input/cache slot;
            // saveAligned shares a cache reservation counter and the spill writer lock.
            detail::orderedAnalysisFrames(retained.size(),
                [&](std::size_t slot) {
                    checkLight(retained[slot]);
                    emit("align-selected", .56 + .02 * (slot + 1) / retained.size(), slot + 1, retained.size());
                    return true;
                },
                [&](std::size_t slot) { return frameCapacity(retained[slot], 0); },
                [&](std::size_t slot) {
                    const detail::FrameActivity activity;
                    const auto i = retained[slot];
                    auto decoded = takeLight(i);
                    ensure(decoded.ok, decoded.errorCode, decoded.message);
                    if (alignFrames && i != reference) {
                        const auto& fit = result.frames[i].registration;
                        if (o.stack.alignAffine) decoded.image = registration.applyAffine(decoded.image, fit.affine);
                        else if (o.stack.alignSimilarity) decoded.image = registration.applySimilarity(decoded.image, fit.transform);
                        else decoded.image = registration.applyTranslation(decoded.image, fit.translation);
                    }
                    saveAligned(i, std::move(decoded.image));
                    return true;
                },
                [&](std::size_t slot, bool) { checkLight(retained[slot]); });
        }
        if (o.sensorPattern) {
            std::vector<std::size_t> usable;
            for (std::size_t i = 0; i < inputs.size(); ++i)
                if (result.frames[i].assessment.selected) usable.push_back(i);
            ensure(usable.size() >= 36, "SensorPatternInsufficient", "Sensor pattern correction needs at least 36 selected lights");
            const auto count = std::min<std::size_t>(60, usable.size());
            SensorPatternOptions patternOptions;
            patternOptions.temporaryDirectory = work.path;
            patternOptions.progress = [&](double p) { emit("sensor-pattern-estimate", .56 + .08 * p); };
            std::vector<fs::path> training;
            std::vector<std::size_t> trainingIndices;
            for (std::size_t slot = 0; slot < count; ++slot) {
                const auto i = usable[slot * (usable.size() - 1) / (count - 1)];
                const auto& f = result.frames[i];
                training.push_back(f.input); trainingIndices.push_back(i);
                // Global motion is an eligibility check, not scene-leakage proof.
                // Distortion models retain their exact warp for the replay below.
                auto transform = o.stack.alignDistortion ? distortions[i].global : f.registration.transform;
                double a=1, b=0, c=0, d=1, dx=0, dy=0;
                if (i != reference) {
                    if (o.stack.alignAffine && !o.stack.alignDistortion) {
                        const auto t = f.registration.affine;
                        a=t.a; b=t.b; c=t.c; d=t.d; dx=t.dx; dy=t.dy;
                    } else if (o.stack.alignSimilarity || o.stack.alignDistortion) {
                        a=d=transform.scale*std::cos(transform.rotationRadians);
                        c=transform.scale*std::sin(transform.rotationRadians); b=-c;
                        dx=transform.dx; dy=transform.dy;
                    } else if (o.stack.alignTranslation) { dx=f.registration.translation.dx; dy=f.registration.translation.dy; }
                }
                const double determinant=a*d-b*c;
                ensure(std::isfinite(determinant) && std::abs(determinant)>1.e-12,
                    "SensorPatternGeometry", "Cannot invert field motion for sensor estimation");
                const double x=sensorIdentity.width*.5-dx, y=sensorIdentity.height*.5-dy;
                patternOptions.sensorPositions.push_back({(d*x-b*y)/determinant, (a*y-c*x)/determinant});
            }
            for (const auto i : trainingIndices) checkLight(i);
            auto patterns = SensorPatternBuilder().build(training, patternOptions);
            ensure(patterns.ok, patterns.errorCode, patterns.message);
            // This is a run-owned model. Persist provenance, never load an
            // unrelated on-disk model by matching just camera/size/mtime.
            const auto reportPath = directory / "sensor-pattern.txt";
            std::ofstream provenance(reportPath);
            provenance << std::setprecision(17) << "PHOTONSTACK_SENSOR_PATTERN 1\n"
                << "algorithm cfa-highpass-crossfold-v2-soft-confidence\nminimumGroupSamples 12\nborder 24\nminimumMotion 8\nminimumCorrelation 0.2\n"
                << "camera " << std::quoted(sensorIdentity.camera) << "\nexposure " << sensorIdentity.exposure
                << "\ngain " << sensorIdentity.gain << "\nbayer " << sensorIdentity.bayer << "\n";
            for (std::size_t slot = 0; slot < count; ++slot) {
                const auto i=trainingIndices[slot];
                result.frames[i].sensorPatternModel = int(slot%3);
                provenance << "training " << slot << ' ' << i << ' ' << slot%3 << ' '
                    << result.frames[i].sha256 << ' ' << std::quoted(result.frames[i].input.string()) << ' '
                    << patternOptions.sensorPositions[slot][0] << ' ' << patternOptions.sensorPositions[slot][1] << "\n";
            }
            for (unsigned fold=0; fold<3; ++fold) {
                const auto modelPath=work.path / "sensor-model.fits";
                write(patterns.models[fold].correction, modelPath);
                provenance << "model " << fold << ' ' << fileSHA256(modelPath) << "\n";
                fs::remove(modelPath);
                for (unsigned c=0; c<4; ++c) provenance << "parity " << fold << ' ' << c << ' '
                    << patterns.models[fold].retention[c] << ' ' << patterns.models[fold].correlation[c] << "\n";
            }
            provenance.close(); ensure(bool(provenance), "WriteFailed", "Cannot write sensor provenance");
            result.sensorPatternReport = reportPath;
            const auto correctSensor = [&](std::size_t slot) {
                const detail::FrameActivity activity;
                const auto i=usable[slot]; auto& f=result.frames[i];
                checkLight(i);
                if (f.sensorPatternModel < 0) f.sensorPatternModel = int(slot%3);
                const auto& model=patterns.models[std::size_t(f.sensorPatternModel)].correction;
                auto decoded=FitsCodec().read(f.input, readOptions.fits, nullptr, &model);
                ensure(decoded.ok, decoded.errorCode, decoded.message);
                ImageBuffer image;
                if (i == reference) image=std::move(decoded.image);
                else if (o.stack.alignDistortion) image=registration.applyDistortion(decoded.image, distortions[i]);
                else if (o.stack.alignAffine) image=registration.applyAffine(decoded.image, f.registration.affine);
                else if (o.stack.alignSimilarity) image=registration.applySimilarity(decoded.image, f.registration.transform);
                else if (o.stack.alignTranslation) image=registration.applyTranslation(decoded.image, f.registration.translation);
                else image=std::move(decoded.image);
                checkLight(i);
                if(independentNoise) {
                    auto q=o.quality;q.measureStars=false;q.measureTrails=false;
                    const auto measured=analyzer.sample(image,q);
                    ensure(measured.ok,measured.errorCode,measured.message);
                    registeredVariances[i]=measured.noise*measured.noise;
                }
                saveAligned(i, std::move(image));
                return i;
            };
            detail::orderedAnalysisFrames(usable.size(), [](std::size_t) { return true; },
                [&](std::size_t slot) {
                    return frameCapacity(usable[slot], patterns.models.front().correction.pixelCount());
                }, correctSensor, [&](std::size_t slot, std::size_t) {
                    emit("sensor-pattern-apply", .64 + .06*(slot+1)/usable.size(), slot+1, usable.size());
                });
        }
        std::vector<fs::path> selected;
        std::vector<std::size_t> selectedIndices;
        auto stackOptions = o.stack;
        stackOptions.ensembleBackground = true;
        // Combining operates on registered float samples, independent of the
        // original codec/demosaic/calibration path. Keep warp promotion separate.
        const bool automaticCombine = backend == ComputeBackend::Automatic && inputs.size() >= 16 &&
            std::uint64_t(result.frames[reference].native.width) * result.frames[reference].native.height >= 16384 &&
            (o.stack.method == StackMethod::WinsorizedSigmaClip ||
             (o.stack.method == StackMethod::SigmaClip && o.stack.sigma.medianMad));
        stackOptions.preferMetalCombine = o.gpuAcceleration &&
            (backend == ComputeBackend::Metal || automaticCombine);
        stackOptions.temporaryDirectory = work.path;
        stackOptions.alignTranslation = stackOptions.alignSimilarity = stackOptions.alignAffine = stackOptions.alignDistortion = false;
        stackOptions.registration.refineSimilarityCentroids = false;
        stackOptions.alignmentReference.clear(); stackOptions.frameWeights.clear();
        if (io && directCache) {
            for (std::size_t i = 0; i < inputs.size(); ++i) {
                const auto& frame = registered[i];
                if (result.frames[i].assessment.selected || frame.resident || !frame.width) continue;
                io->unselectedSpillBytes += frame.packed ? frame.packed->offsets.back() :
                    std::uint64_t(frame.width) * frame.height * 4 * sizeof(float);
            }
        }
        const bool useDistortionWeights = o.stack.alignDistortion && o.stack.frameWeights.empty() &&
            o.stack.method != StackMethod::Maximum && o.stack.method != StackMethod::Minimum &&
            std::count_if(result.frames.begin(), result.frames.end(), [](const auto& f) {
                return f.assessment.selected && f.registration.distortionValidation.patches > 0;
            }) >= static_cast<std::ptrdiff_t>((result.selectedCount + 1) / 2);
        for (std::size_t i = 0; i < inputs.size(); ++i) if (result.frames[i].assessment.selected) {
            auto& frame = result.frames[i];
            ensure(o.cfaDrizzle || streamSelected || !aligned[i].empty(), "SelectionInvalid", "A selected frame has no valid registration output");
            selected.push_back(o.cfaDrizzle || streamSelected ? result.frames[i].input : aligned[i]); selectedIndices.push_back(i);
            if (!o.stack.frameWeights.empty()) {
                ensure(o.stack.frameWeights.size() == inputs.size(), "ArgumentInvalid", "One weight is required per input");
                frame.integrationWeight = o.stack.frameWeights[i];
                stackOptions.frameWeights.push_back(frame.integrationWeight);
            } else if (useDistortionWeights) {
                const auto& validation = frame.registration.distortionValidation;
                if (stackOptions.method == StackMethod::WinsorizedSigmaClip)
                    stackOptions.fieldWeights.push_back(validation.confidence);
                // With spatial weights, use measured patch shifts for the global
                // penalty. Catalog centroids of elongated stars are noisy even
                // for near-identical patches and can overweight the reference.
                const float blur = validation.refined && stackOptions.method == StackMethod::WinsorizedSigmaClip
                    ? std::max(0.F, std::max(validation.patchError, validation.edgePatchError) - .3F)
                    : std::max(0.F, std::max(validation.p90, validation.edgeP90) - .65F);
                if (!frame.reference && validation.patches) {
                    const float agreement = validation.edgePatches >= 20
                        ? std::min(validation.patchAgreement, validation.edgePatchAgreement) : validation.patchAgreement;
                    frame.integrationWeight = std::clamp(agreement * agreement / (1.F + 2.F * blur * blur), .2F, 1.F);
                }
                stackOptions.frameWeights.push_back(frame.integrationWeight);
            }
        }
        ensure(selected.size() >= 3, "SelectionNeedsReview", "At least three usable lights are required");
        if(independentNoise) {
            ensure(selected.size()>=6,"NoiseReferenceUnsupported","Independent luminance estimation requires at least six selected exposures");
            stackOptions.collectNoiseDiagnostic=true;
            for(const auto i:selectedIndices) {
                ensure(std::isfinite(registeredVariances[i]) && registeredVariances[i]>0,
                       "NoiseReferenceInvalid","Registered exposure noise could not be estimated");
                stackOptions.frameNoiseVariances.push_back(registeredVariances[i]);
            }
        }
        const auto releaseAligned = [&](std::size_t sourceIndex) {
            if (registered.at(sourceIndex).resident) {
                registered[sourceIndex].resident.reset();
                resources.releaseRegistered(sourceIndex);
                return;
            }
            const auto& path = aligned.at(sourceIndex);
            ensure(path.parent_path() == work.path && path.filename() == std::to_string(sourceIndex) + suffix &&
                !fs::is_symlink(path), "TemporaryStorageInvalid", "Aligned input is not an owned work file");
            std::error_code error;
            const bool removed = fs::remove(path, error);
            ensure(removed && !error, "TemporaryStorageReleaseFailed", "Unable to release aligned work file: " + path.string());
        };
        for (std::size_t i = 0; i < decodedCache.size(); ++i)
            if (!result.frames[i].assessment.selected) {
                decodedCache[i] = {};
                resources.releaseDecoded(i);
            }
        // Rejected images are no longer needed. Selected ones are released only
        // when Stacker guarantees it has consumed every sample from that file.
        for (std::size_t i = 0; i < aligned.size(); ++i)
            if (!aligned[i].empty() && !result.frames[i].assessment.selected) releaseAligned(i);
        stackOptions.inputConsumed = [&](std::size_t index) { releaseAligned(selectedIndices.at(index)); };
        stackOptions.progress = [&](const StackProgress& p) {
            const double fraction = (o.sensorPattern ? .70 : .58) + (o.sensorPattern ? .15 : .27) * p.progress;
            if (p.stage == StackProgressStage::Combining && p.rowCount > 0)
                emit("stack-combine", fraction, p.row, p.rowCount);
            else emit("stack", fraction, p.frame, p.frameCount);
        };
        if (streamSelected) {
            std::map<fs::path, std::size_t> indices;
            for (auto i : selectedIndices) indices.emplace(result.frames[i].input, i);
            stackOptions.inputConsumed = {};
            stackOptions.readFrame = [&, indices = std::move(indices)](const fs::path& path) {
                const auto i = indices.at(path);
                checkLight(i);
                auto decoded = takeLight(i);
                if (decoded.ok && alignFrames && i != reference) {
                    const auto& fit = result.frames[i].registration;
                    if (o.stack.alignDistortion) decoded.image = registration.applyDistortion(decoded.image, distortions[i]);
                    else if (o.stack.alignAffine) decoded.image = registration.applyAffine(decoded.image, fit.affine);
                    else if (o.stack.alignSimilarity) decoded.image = registration.applySimilarity(decoded.image, fit.transform);
                    else decoded.image = registration.applyTranslation(decoded.image, fit.translation);
                }
                checkLight(i);
                return decoded;
            };
        }
        std::vector<detail::RegisteredFrame> metadata;
        if (directCache) {
            for (const auto i : selectedIndices) metadata.push_back(registered[i]);
            stackOptions.inputConsumed = {};
        }
        StackResult stacked;
        if (o.cfaDrizzle) {
            stacked.image=detail::combineCfaDrizzle(selectedIndices,o,directory,result,progress);
            stacked.ok=true;
        } else {
            stacked=directCache ? detail::combineRegisteredFrames(selected, metadata, stackOptions)
                               : Stacker().stack(selected, stackOptions);
            if (directCache && stacked.ok) {
                metadata.clear();
                for (auto i:selectedIndices) releaseAligned(i);
            }
        }
        ensure(stacked.ok, stacked.errorCode, stacked.message);
        if (io) io->peakRetainedBytes = resources.peakBytes();
        decodedCache.clear();
        if (!o.cfaDrizzle) {
            result.master = directory / "stack-linear.fits";
            write(stacked.image, result.master);
            // The registration reference defines the untrimmed canvas. Export
            // before background removal, cropping, display gains or stretching.
            const auto mono = calibratedMonoIdentity(result.frames.front().input);
            if (mono && std::all_of(result.frames.begin() + 1, result.frames.end(), [&](const auto& frame) {
                    return calibratedMonoIdentity(frame.input) == mono;
                })) {
                std::optional<SolvedPanel> sky;
                try { sky = readOptionalFitsWcs(result.frames[reference].input); }
                catch (const std::invalid_argument&) {} // Unsupported WCS never becomes an assumed solution.
                const detail::StageScope timer(detail::Stage::Write);
                const auto science = directory / "stack-mono.fits";
                const auto coverage = directory / "stack-mono-coverage.fits";
                if (writeMonoStack(stacked.image, *mono, sky, result.selectedCount, science, coverage)) {
                    result.monoMaster = science;
                    result.monoCoverage = coverage;
                }
            }
        }
        ImageBuffer noise;
        if(independentNoise) {
            std::ostringstream provenance;provenance<<std::setprecision(17);
            DeepSkyRecipe original;original.inputs=inputs;original.options=o;
            provenance<<"PHOTONSTACK_NOISE_INPUTS 1\n"<<original.serialize()
                <<"\nvariance-estimator registered-luminance-highpass-mad-squared\n"
                <<"noise-stage registered-linear-rgba\nbackground-model-uncertainty excluded\n";
            for(std::size_t slot=0;slot<selectedIndices.size();++slot) {
                const auto i=selectedIndices[slot];const auto& f=result.frames[i];
                provenance<<"frame "<<i<<' '<<slot%2<<' '<<f.sha256<<' '<<f.bytes<<' '<<f.modifiedTicks<<' '
                    <<registeredVariances[i]<<' '<<(stackOptions.frameWeights.empty()?1:stackOptions.frameWeights[slot])
                    <<' '<<std::quoted(f.input.string())<<'\n';
            }
            for(const auto& f:calibrationIdentities)
                provenance<<"calibration "<<f.sha256<<' '<<std::quoted(f.input.string())<<'\n';
            if(!result.sensorPatternReport.empty()) provenance<<"sensor-models "<<fileSHA256(result.sensorPatternReport)<<'\n';
            auto bundle=detail::saveNoiseReference(result.master,std::move(stacked.noiseDiagnostic),provenance.str());
            result.noiseReference=bundle.imagePath;result.noiseReferenceManifest=bundle.manifestPath;result.noiseReferenceInputs=bundle.inputsPath;
            noise=std::move(bundle.image);
        }
        if (stackOptions.collectRejectionMaps) {
            result.rejectionLow = directory / "rejection-low.fits";
            result.rejectionHigh = directory / "rejection-high.fits";
            write(stacked.rejectionLow, result.rejectionLow); write(stacked.rejectionHigh, result.rejectionHigh);
            for (std::size_t i = 0; i < selectedIndices.size(); ++i) {
                auto& f = result.frames[selectedIndices[i]];
                f.rejectedLowSamples = stacked.rejectedLowSamples[i]; f.rejectedHighSamples = stacked.rejectedHighSamples[i];
                f.comparedSamples = stacked.comparedSamples[i];
            }
        }
        auto masterImage = std::move(stacked.image); stacked = {};
        finishImage(std::move(masterImage), directory, o, result,
            [&](const std::string& stage, double fraction) { emit(stage, fraction); },std::move(noise));
        for (std::size_t i = 0; i < inputs.size(); ++i) checkLight(i);
        for (const auto& [path, version] : calibrationVersions)
            ensure(regularFileVersion(path) == version, "InputChanged", "Calibration source changed during processing");
        result.ok = true; emit("complete", 1);
    } catch (const WorkflowFailure& e) { result.errorCode = e.code; result.message = e.what(); }
      catch (const std::exception& e) { result.errorCode = "WorkflowFailed"; result.message = e.what(); }
    if (!result.ok) result.denoiseStretchLocked = false;
    return result;
}
DeepSkyWorkflowResult DeepSkyWorkflow::finishMaster(const fs::path& master, const fs::path& directory,
                                                   const DeepSkyWorkflowOptions& options, const DeepSkyProgress& progress) const {
    DeepSkyWorkflowResult result;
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
