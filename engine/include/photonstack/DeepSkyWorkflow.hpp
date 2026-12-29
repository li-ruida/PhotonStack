#pragma once
#include "photonstack/MultiscaleDenoiser.hpp"
#include "photonstack/ChannelAlignment.hpp"

#include <cstdint>
#include <filesystem>
#include <optional>
#include <span>
#include <functional>
#include <string>
#include <vector>

#include "photonstack/AstroDevelop.hpp"
#include "photonstack/BackgroundExtractor.hpp"
#include "photonstack/SequenceQualityAnalyzer.hpp"
#include "photonstack/Stacker.hpp"
#include "photonstack/MasterFrameBuilder.hpp"
#include "photonstack/Calibrator.hpp"
#include "photonstack/DeepSkyExecutionPlan.hpp"

namespace photonstack {

enum class DeepSkyBackground { None, Polynomial, Grid, PolynomialAndGrid };
enum class DeepSkyNoiseModel { Scene, IndependentLuminance };

// Execution preference, independent of recipe identity and saved analyses.
inline constexpr std::size_t defaultDeepSkyLights = 5000;
inline constexpr std::size_t maximumDeepSkyLights = 10000;

// Optional one-shot host memory. No handles or pixels enter a saved recipe.
struct RawReviewMemory {
    virtual ~RawReviewMemory() = default;
    virtual std::span<unsigned char> map(std::size_t limit, bool writing) = 0;
    virtual void release() = 0;
};

struct DeepSkyWorkflowOptions {
    StackOptions stack;
    SequenceQualityOptions quality;
    std::vector<std::filesystem::path> darks, biases, flats;
    MasterFrameMethod masterMethod = MasterFrameMethod::Median;
    CalibrationBiasState darkBiasState = CalibrationBiasState::Unknown;
    CalibrationBiasState flatBiasState = CalibrationBiasState::Unknown;
    // -1 selects a reference by measured stellar width/shape and coverage.
    int referenceIndex = -1;
    bool analysisOnly = false;
    // Optional previous analysis cache; invalid/incompatible caches fall back.
    // Supported cold runs publish a new cache in their own output directory.
    std::filesystem::path analysisCache;
    RawReviewMemory* reviewMemory = nullptr;
    // Execution limit for frame measurement and alignment. Zero selects a budget from
    // hardware and FITS geometry; one forces serial scheduling. Not a recipe field.
    std::size_t analysisWorkers = 0;
    std::size_t lightLimit = defaultDeepSkyLights;
    // Legacy override for Apple Core Image RAW rendering.
    bool gpuAcceleration = true;
    ComputeBackend computeBackend = ComputeBackend::Automatic;
    // Estimate and subtract sensor-fixed high-frequency residuals before CFA
    // interpolation. Requires uncalibrated FITS and sufficient field movement.
    bool sensorPattern = false;
    // Original CFA samples; average only, no interpolation or pixel rejection.
    bool cfaDrizzle = false;
    double drizzleScale = 2, drizzlePixfrac = 1;
    DeepSkyBackground background = DeepSkyBackground::PolynomialAndGrid;
    BackgroundPolynomialOptions polynomial;
    BackgroundGridOptions grid;
    // Largest axis-aligned rectangle meeting this coverage, without changing
    // orientation/aspect. Zero retains the complete reference canvas.
    double cropCoverage = 1;
    std::uint32_t cropInset = 0;
    // 0 disables, -1 estimates h from scientific noise, positive sets input units.
    double denoiseH = 0;
    double denoiseBlend = .8;
    MultiscaleDenoiseOptions multiscale;
    DeepSkyNoiseModel noiseModel = DeepSkyNoiseModel::Scene;
    double backgroundDenoiseStrength = 0;
    double starRestoration = 0;
    bool recoverStarWings = false;
    // Optional diagnostic snapshots; never needed to reuse the scientific master.
    // Background-corrected input and final developed output remain mandatory.
    bool saveDenoiseStages = false;
    // New stacks only crop and encode the viewing copy. Explicit opt-in
    // enables background removal, color correction, denoising and stretch.
    bool developEnabled = false;
    bool alignChannels = true;
    // Estimate global development statistics after background correction but
    // before any denoiser, keeping them stable as denoise strengths change.
    bool lockDenoiseStretch = false;
    AstroDevelopOptions develop;
    // One storage policy for planning and execution. Sensor correction
    // reuses registered intermediates even with a normally streaming reducer.
    bool usesRegisteredCache() const {
        const auto method = stack.method;
        return method == StackMethod::WinsorizedSigmaClip || method == StackMethod::SigmaClip ||
               method == StackMethod::Median || method == StackMethod::PercentileClip;
    }
    bool streamsSelectedFrames() const { return !usesRegisteredCache() && !sensorPattern && !cfaDrizzle; }

    DeepSkyWorkflowOptions();
};

struct DeepSkyFrameReport {
    std::filesystem::path input;
    std::uintmax_t bytes = 0;
    std::int64_t modifiedTicks = 0;
    std::string sha256;
    int sensorPatternModel = -1;
    // Native scalar metrics only. Temporal luminance/coverage grids are transient
    // implementation data and are not retained in a completed frame report.
    SequenceFrameSample native;
    RegistrationResult registration;
    SequenceFrameAssessment assessment;
    bool reference = false;
    double alignedCoverage = 0;
    float integrationWeight = 1;
    std::string errorCode, message;
    std::uint64_t rejectedLowSamples = 0, rejectedHighSamples = 0, comparedSamples = 0;
};

// Measurements on the linear stack before cropping. The candidate rectangle
// precedes the user inset and is available even when the crop is too small.
struct DeepSkyCoverageDiagnostics {
    std::uint32_t width = 0, height = 0, candidateWidth = 0, candidateHeight = 0;
    std::uint64_t incompletePixels = 0, roundedToFullPixels = 0, belowThresholdPixels = 0;
    double minimumCoverage = 1, threshold = 1;
};

struct DeepSkyWorkflowResult {
    bool ok = false;
    bool masterReused = false;
    unsigned restoredFieldNodes = 0;
    bool analysisReused = false;
    std::filesystem::path analysisCache;
    std::string analysisCacheStatus = "not-requested", analysisCacheMessage;
    std::vector<DeepSkyFrameReport> frames;
    std::size_t selectedCount = 0;
    std::size_t referenceIndex = 0;
    std::uint32_t cropX = 0, cropY = 0, cropWidth = 0, cropHeight = 0;
    std::filesystem::path master, backgroundMaster, developed, rejectionLow, rejectionHigh;
    std::filesystem::path monoMaster, monoCoverage;
    std::filesystem::path sensorPatternReport;
    std::filesystem::path drizzleWeights, drizzleProvenance;
    std::array<double, 3> drizzleCoverage{};
    double drizzleCompleteCoverage = 0;
    std::filesystem::path noiseReference, noiseReferenceManifest, noiseReferenceInputs;
    bool independentLuminanceNoise = false;
    bool denoiseStretchLocked = false;
    double denoiseH = 0;
    ChannelAlignmentResult channelAlignment;
    AstroDevelopResult development;
    std::string errorCode, message;
    DeepSkyExecutionPlan plan;
    std::optional<DeepSkyCoverageDiagnostics> coverageDiagnostics;
};

// Fraction is an overall phase-weighted indicator, not a time estimate. Step
// counts exposures except during stack-combine, where it counts completed rows.
using DeepSkyProgress = std::function<void(const std::string& stage, double fraction,
                                         std::size_t step, std::size_t total)>;

// Both desktop and command-line frontends invoke this same implementation.
// Optional calibration masters are built once; FITS sensor calibration precedes CFA decoding.
// No input is edited/deleted. Output directory must be new or empty. Aligned
// work files are owned by this run and removed on return, including failure.
class DeepSkyWorkflow {
  public:
    // Reuse an existing scientific stack; no calibration/registration is repeated.
    DeepSkyWorkflowResult finishMaster(const std::filesystem::path& master,
        const std::filesystem::path& outputDirectory, const DeepSkyWorkflowOptions& options,
        const DeepSkyProgress& progress = {}) const;
    DeepSkyWorkflowResult run(const std::vector<std::filesystem::path>& inputs,
                             const std::filesystem::path& outputDirectory,
                             const DeepSkyWorkflowOptions& options = {},
                             const DeepSkyProgress& progress = {}) const;
};
} // namespace photonstack
