#include "DeepSkyWorkflowInternal.hpp"
#include "RegisteredStackCache.hpp"
#include "FrameReadAhead.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/MonoStack.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/SensorPatternBuilder.hpp"
#include "photonstack/DeepSkyRecipe.hpp"
#include "DeepSkyNoiseReference.hpp"
#include "DeepSkyDrizzle.hpp"
#include "DeepSkyAnalysisScheduling.hpp"
#include "DeepSkyAnalysisCache.hpp"
#include "Registration/MovingStarCatalog.hpp"
#include "Registration/BandRenderer.hpp"
#include "RawReviewCache.hpp"
#include "DemosaicStarGuard.hpp"
#include "photonstack/Storage/CompactLight.hpp"
#include "Platform/StorageProfile.hpp"
#include "Platform/RasterBackend.hpp"
#include <fstream>
#include <iomanip>

#include "photonstack/Runtime/FrameResources.hpp"
#include "photonstack/WorkingMemory.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/RawCodec.hpp"

#include <algorithm>
#include <atomic>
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

using detail::workflow::WorkflowFailure;
using detail::workflow::ensure;
using detail::workflow::finishImage;
using detail::workflow::write;

struct OwnedWorkDirectory {
    fs::path path;
    ~OwnedWorkDirectory() { if (!path.empty()) { std::error_code e; fs::remove_all(path, e); } }
};
void checkIdentity(const DeepSkyFrameReport& frame) {
    ensure(fs::is_regular_file(frame.input) && fs::file_size(frame.input) == frame.bytes &&
        fs::last_write_time(frame.input).time_since_epoch().count() == frame.modifiedTicks,
        "InputChanged", "Source changed during processing: " + frame.input.string());
}
} // namespace

static DeepSkyWorkflowResult runLights(const std::vector<fs::path>& inputs, const fs::path& directory,
                                      const DeepSkyWorkflowOptions& o, const DeepSkyProgress& progress,
                                      double& lastFraction, std::vector<std::optional<FileVersion>>& inputVersions) {
    DeepSkyWorkflowResult result;
    OwnedWorkDirectory work;
    const bool retry = !inputVersions.empty();
    const auto emit = [&](const std::string& stage, double fraction, std::size_t step = 0, std::size_t total = 0) {
        lastFraction = std::clamp(fraction, lastFraction, 1.);
        if (progress) progress(stage, lastFraction, step, total ? total : inputs.size());
    };
    try {
        result.plan = DeepSkyExecutionPlan::forLights(inputs, o);
        const auto& plan = result.plan;
        ensure(std::isfinite(o.drizzleScale) && o.drizzleScale>=1 && o.drizzleScale<=3 &&
               std::isfinite(o.drizzlePixfrac) && o.drizzlePixfrac>=.1 && o.drizzlePixfrac<=1,
               "ArgumentInvalid", "Invalid CFA Drizzle geometry");
        ensure(!o.cfaDrizzle || (o.stack.method==StackMethod::Average && !o.stack.normalizeBackground &&
               !o.stack.collectRejectionMaps && !o.stack.sigma.medianMad && o.stack.debayerFits &&
               !o.stack.alignDistortion && !o.sensorPattern && o.noiseModel==DeepSkyNoiseModel::Scene &&
               o.darks.empty() && o.biases.empty() && o.flats.empty()),
               "CfaDrizzleUnsupported", "CFA Drizzle requires average without rejection, normalization or distortion; calibrate sensor lights first");
        const bool independentNoise = o.noiseModel == DeepSkyNoiseModel::IndependentLuminance && !plan.analysisOnly();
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
        bool cacheSupported = plan.cacheSupported();
        if (!cacheSupported) {
            result.analysisCacheStatus = "unsupported";
            result.analysisCacheMessage = plan.cacheMessage();
        }
        result.frames.resize(inputs.size());
        if (!retry) inputVersions.resize(inputs.size());
        const auto checkLight = [&](std::size_t i) {
            const auto& frame = result.frames[i];
            std::error_code error;
            ensure(fs::canonical(inputs[i], error) == frame.input && !error, "InputChanged",
                   "Light path changed during processing: " + inputs[i].string());
            ensure(inputVersions[i] && regularFileVersion(frame.input) == inputVersions[i], "InputChanged",
                   "Source changed during processing: " + inputs[i].string());
        };
        const auto backend = plan.backend;
        const detail::StageScope execution({detail::currentStage.profile, detail::currentStage.stage,
                                            plan.metalRegistration()});
        ImageReadOptions readOptions;
        readOptions.raw = o.stack.raw; readOptions.raw.linearOutput = true;
        readOptions.raw.useGPU = backend != ComputeBackend::CPU;
        // Calibration inputs must retain the same decoder response as existing
        // masters. Decide how to read lights after capturing their identities.
        readOptions.raw.suppressSharpening = false;
        readOptions.fits.mode = FitsDecodeMode::Scientific;
        readOptions.fits.maskNonFinitePixels = true;
        readOptions.fits.debayer = o.stack.debayerFits;
        readOptions.fits.preferMetal = plan.metalRegistration();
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
        const bool alignFrames = plan.alignFrames;
        const auto available = detail::optionalMemoryBudget();
        const auto masterBytes = (masterDark.pixels.size() + masterBias.pixels.size() + masterFlat.pixels.size()) * sizeof(float);
        const bool rawStack = std::all_of(inputs.begin(), inputs.end(), isRawPath);
        std::vector<detail::GuardReplay> guardReplay;
        constexpr std::size_t replayBudget = 64 * 1024 * 1024;
        if (!rawStack && available >= replayBudget && alignFrames && !o.sensorPattern && !calibrated && readOptions.fits.debayer &&
            readOptions.fits.demosaic == FitsDemosaic::MalvarGuarded) {
            const auto perFrame = std::min<std::size_t>(5000,
                replayBudget / inputs.size() / std::max<std::size_t>(80, sizeof(detail::GuardAperture)));
            guardReplay.reserve(inputs.size());
            for (std::size_t i = 0; i < inputs.size(); ++i) guardReplay.emplace_back(perFrame);
        }
        auto* io = detail::currentStage.profile ? &detail::currentStage.profile->io : nullptr;
        std::vector<unsigned char> readOnce(io ? inputs.size() : 0);
        // A candidate must be authenticated before using any cached evidence.
        // Cold FITS runs can hash the same chunks that supply the first decode.
        const auto measureDigest = [&](const fs::path& path) {
            return cacheSupported && !plan.validateCandidate && !independentNoise && !o.sensorPattern &&
                !o.cfaDrizzle && (isFitsPath(path) || isRawPath(path));
        };
        std::vector<detail::DenseCFA> layouts;
        const auto recordRead = [&](std::size_t index) {
            if (io) {
                ++io->lightReads;
                if (std::exchange(readOnce[index], 1)) ++io->repeatReads;
            }
        };
        const auto readLight = [&](std::size_t index, bool measuring = false) {
            recordRead(index);
            const auto& path = result.frames[index].input;
            auto* layout = layouts.empty() ? nullptr : &layouts[index];
            const bool digestNow = measuring && measureDigest(path);
            if (digestNow && isRawPath(path)) {
                // Cold RAW jobs may hash in the admitted worker, before the
                // decoder opens the file. Cache candidates stay on preflight.
                const detail::StageScope digestStage(detail::Stage::InputHash);
                result.frames[index].sha256 = fileSHA256(path);
                if (io) io->hashedBytes += result.frames[index].bytes;
                checkLight(index);
            }
            if (digestNow && isFitsPath(path)) {
                auto& frame = result.frames[index];
                auto decoded = detail::measureFitsWithDigest(path, readOptions.fits, calibrated ? &calibration : nullptr,
                    guardReplay.empty() ? nullptr : &guardReplay[index], frame.sha256, layout);
                if (io) {
                    io->hashedBytes += frame.bytes;
                    io->fusedHashBytes += frame.bytes;
                }
                return decoded;
            }
            if (!guardReplay.empty() && (measuring || guardReplay[index].ready()) && isFitsPath(path)) {
                auto decoded = detail::readAnalysisFits(path, readOptions.fits, guardReplay[index], layout);
                if (io && guardReplay[index].replayedLastRead()) ++io->guardHits;
                return decoded;
            }
            if (layout && isFitsPath(path)) return detail::readRegistrationFits(path, readOptions.fits, *layout);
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
        const bool directCache = plan.registeredCache;
        const bool streamSelected = plan.streamSelected;
        const auto suffix = directCache ? ".f32" : ".fits";
        std::vector<detail::RegisteredFrame> registered(inputs.size());
        const bool assessNativeGrid = !alignFrames;
        // Analysis ends after assessment. Reserve the stack/finish range only
        // for full runs, so the review progress bar uses its full scale.
        const double measureEnd = plan.analysisOnly() ? (assessNativeGrid ? .96 : .40) : .20;
        const double alignEnd = plan.analysisOnly() ? .98 : .55;
        std::vector<SequenceFrameSample> samples(inputs.size());
        std::size_t reference = 0;
        double best = -1;
        const auto cpuLimit = o.analysisWorkers ? std::min<std::size_t>(detail::rangeWorkerLimit, o.analysisWorkers)
                                                : detail::rangeWorkerLimit;
        const auto reserved = masterBytes + (guardReplay.empty() ? 0 : replayBudget);
        // Include simultaneous RGBA, interpolation planes, warp, and calibrated intermediates.
        const std::uint64_t pixelBytes = runtime::analysisScratchBytesPerPixel +
            (calibrated ? 32 : 0) + (o.sensorPattern ? 32 : 0) +
            (o.stack.fitsDemosaic == FitsDemosaic::Menon || o.stack.fitsDemosaic == FitsDemosaic::Ratio ? 64 : 0);
        const auto stars = std::uint64_t(o.stack.registration.starDetection.maxStars);
        // The translation vote tie path can retain a hash bin for every pair.
        const auto matchingBytes = stars > 8192 ? available : std::max<std::uint64_t>(128ULL << 20, 128 * stars * stars);
        const auto unreserved = cpuLimit > 1 ? runtime::remainingBytes(available, reserved) : 0;
        runtime::FrameResources resources(inputs.size(), unreserved,
            alignFrames || (streamSelected && !plan.analysisOnly()), directCache && !plan.analysisOnly());
        if (auto* profile = detail::currentStage.profile) {
            auto& r = profile->resources;
            r.analysisBudget = available;
            r.analysisReserved = reserved;
            r.retainedLimit = resources.retainedLimit();
            r.transientBytes = resources.transientBytes();
        }
        const auto cacheWriterBlock = storage::PackedFrame::blockSamplesFor(
            o.stack.combineTileBytes, inputs.size(), available);
        storage::SpillWriter cacheWriter(cacheWriterBlock, rawStack);
        std::optional<storage::SpillWriter> bandWriter;
        storage::SpillWriter::RegionLease regionLease;
        std::atomic<bool> regionDecode{raster::supportsRawBands};
        std::uint64_t bandLimit = 0;
        const auto candidates = o.quality.overrides.size() == inputs.size()
            ? inputs.size() - std::count(o.quality.overrides.begin(), o.quality.overrides.end(), FrameSelectionOverride::Reject)
            : inputs.size();
        const auto recordStorage = [&](std::size_t index, std::size_t bytes) {
            const auto retained = registered[index].residentBytes();
            if (!retained) resources.releaseRegistered(index);
            if (io) {
                const auto spill = registered[index].spillBytes();
                if (retained && registered[index].packed) io->packedResidentBytes += retained;
                if (!spill) {
                    ++io->residentFrames;
                    if (registered[index].packed) ++io->packedResidentFrames;
                } else {
                    if (retained) ++io->partialFrames;
                    ++io->spillFrames;
                    io->spillSourceBytes += bytes;
                    io->spillBytes += spill;
                }
            }
        };
        const auto saveAligned = [&](std::size_t index, auto&& image, bool lastReference = false) {
            if (o.quality.overrides.size() == inputs.size() &&
                o.quality.overrides[index] == FrameSelectionOverride::Reject) return;
            if (o.cfaDrizzle || streamSelected) return; // Only the measured transform is used; raw CFA is accumulated later.
            aligned[index] = work.path / (std::to_string(index) + suffix);
            if (directCache) {
                const auto bytes = image.pixels.size() * sizeof(float);
                if (regionLease && (lastReference || index == reference) && image.channels == 4 &&
                    image.colorEncoding == ColorEncoding::Linear && image.pixels.size() == image.sampleCount()) {
                    // The unwarped native reference can use the last fraction
                    // of the cache even when its complete plane cannot fit.
                    using Writer = storage::SpillWriter;
                    const auto r = detail::writeRegisteredBands(aligned[index], image.width, image.height,
                        o.stack.normalizeBackground, registered[index], *bandWriter, 0, {},
                        [&](const auto& sink) { return sink(image.pixels); }, nullptr, nullptr,
                        [&](std::size_t n) { return resources.retainRegion(n, resources.retainedLimit()); });
                    ensure(r != Writer::BandResult::WriteFailed, "TemporaryStorageWriteFailed",
                           "Unable to write registered frame: " + aligned[index].string());
                    if (r == Writer::BandResult::Stored) {
                        recordStorage(index, bytes);
                        return;
                    }
                }
                storage::SpillWriter::Reserve reserve;
                const auto count = result.analysisReused ? result.selectedCount : candidates;
                if (image.pixels.size() >= storage::PackedFrame::samplesPerBlock &&
                    runtime::StackMemoryPlan::compactFrames(resources.retainedLimit(), bytes, count)) {
                    // After the last warp, return scratch to the reference on
                    // long runs. Shorter runs can peak in the combine pass.
                    const bool releaseScratch = lastReference &&
                        (bandWriter || count / 2 > resources.retainedLimit() / (bytes / 2));
                    reserve = [&, bytes, count, releaseScratch](std::size_t length) {
                        const auto total = resources.retainedLimit();
                        const auto limit = rawStack && !releaseScratch
                            ? runtime::StackMemoryPlan::rawCacheLimit(total, bytes, count, length) : total;
                        return resources.retainRegistered(index, length, limit);
                    };
                }
                const bool resident = !reserve && resources.retainRegistered(index, bytes);
                const auto r = detail::writeRegisteredFrame(aligned[index], std::forward<decltype(image)>(image),
                                                             o.stack.normalizeBackground,
                                                             registered[index], resident,
                                                             bandWriter ? &*bandWriter : &cacheWriter, reserve);
                if (r.ok) recordStorage(index, bytes);
                ensure(r.ok, r.errorCode, r.message);
            } else write(image, aligned[index]);
        };
        struct CachedLight {
            ImageReadResult read;
            storage::CompactLight compact;
            std::shared_ptr<const detail::RegisteredFits> native;
            std::shared_ptr<const storage::PackedFrame> raw;
            std::unique_ptr<detail::RawReviewCache::View> review;
            std::optional<detail::MovingStarCatalog> catalog;
            std::size_t bytes() const {
                if (raw) return raw->resident.size() + (catalog ? catalog->bytes() : 0);
                if (catalog) return catalog->bytes();
                return native ? native->bytes() : read.image.pixels.size() * sizeof(float) + compact.bytes();
            }
            bool restoreRows(unsigned overlap, const std::function<bool(const ImageBuffer&)>& consume) const {
                const auto& packed = review ? review->index : *raw;
                const auto bytes = review ? review->encoded : std::span<const char>(packed.resident);
                return packed.restoreRows(bytes, read.image.width, read.image.height, overlap, consume);
            }
        };
        std::vector<CachedLight> decodedCache(inputs.size());
        const auto takeLight = [&](std::size_t i, bool keepCompact = false,
                                   std::shared_ptr<const detail::RegisteredFits>* native = nullptr) {
            auto& slot = decodedCache[i];
            if (slot.catalog && !slot.raw) {
                slot = {};
                resources.releaseDecoded(i);
            }
            if (!slot.read.ok) return readLight(i);
            if (slot.native) {
                auto captured = std::exchange(slot, {});
                resources.releaseDecoded(i);
                if (!captured.native->restoreNative(captured.read.image)) {
                    if (native) native->reset();
                    captured = {};
                    return readLight(i);
                }
                if (native) *native = std::move(captured.native);
                if (io) ++io->decodedHits;
                return std::move(captured.read);
            }
            if (slot.raw || slot.review || slot.compact.bytes()) {
                auto decoded = slot.read; // metadata only
                const bool fromReview = bool(slot.review);
                bool restored = false;
                if (slot.raw || slot.review) {
                    try {
                        decoded.image.pixels.resize(decoded.image.sampleCount());
                        restored = slot.review ? slot.review->index.restore(decoded.image.pixels, slot.review->encoded)
                                               : slot.raw->restore(decoded.image.pixels);
                    } catch (const std::bad_alloc&) {}
                } else restored = slot.compact.decode(decoded.image.pixels);
                if (!keepCompact || !restored || fromReview) {
                    slot = {};
                    resources.releaseDecoded(i);
                }
                if (!restored) {
                    decoded = {};
                    return readLight(i);
                }
                if (io) ++io->decodedHits;
                if (io && fromReview) ++io->reviewHits;
                return decoded;
            }
            if (io) ++io->decodedHits;
            resources.releaseDecoded(i);
            return std::exchange(slot.read, {});
        };
        auto sourceAccess = storage::AccessPlan::forMedium(storage::Medium::Local);
        bool windowed = directCache && !plan.analysisOnly() && !retry &&
            !o.stack.alignDistortion && !calibrated && !o.sensorPattern && !o.cfaDrizzle &&
            (!readOptions.fits.debayer || readOptions.fits.demosaic == FitsDemosaic::Bilinear ||
             readOptions.fits.demosaic == FitsDemosaic::Malvar || readOptions.fits.demosaic == FitsDemosaic::MalvarGuarded) &&
            candidates >= 64 && cpuLimit >= 4 && available >= (2ULL << 30);
        fs::path previousDirectory;
        bool reviewActive = false;
        const auto frameCapacity = [&](std::size_t i, std::uint64_t referencePixels,
                                       std::uint64_t referenceReserve = 0) -> std::size_t {
            const auto& f = result.frames[i];
            const auto memoryBudget = runtime::remainingBytes(resources.transientBytes(), referenceReserve);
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
            auto capacity = detail::analysisFrameCapacity(std::uint64_t(width) * height, referencePixels,
                inputs.size(), o.quality.sampleSide, memoryBudget, cpuLimit, pixelBytes + (isFitsPath(f.input) ? 0 : 64),
                matchingBytes);
            // A native RAW measurement never holds a warped plane or a
            // calibration master alongside the unmodified decoder output.
            // Permit one more CPU decoder only if both 80-byte workspaces,
            // the shared grid and per-worker scratch still fit.
            if (capacity == 1 && !referencePixels && !result.analysisReused && backend == ComputeBackend::CPU &&
                readOptions.raw.suppressSharpening && !calibrated && !o.sensorPattern && isRawPath(f.input)) {
                capacity = detail::analysisFrameCapacity(std::uint64_t(width) * height, 0, inputs.size(),
                    o.quality.sampleSide, memoryBudget, std::min<std::size_t>(cpuLimit, 2), pixelBytes + 16,
                    matchingBytes);
            }
            // Automatic RAW reference selection already budgets the pinned
            // candidate separately. No worker warps during that pass. Drop
            // only the warp plane from its estimate, and only admit a third
            // decoder when a complete candidate and all scratch still fit.
            if (capacity == 2 && referenceReserve && directCache && readOptions.raw.useGPU &&
                std::uint64_t(width) * height <= referenceReserve / 16) {
                capacity = detail::analysisFrameCapacity(std::uint64_t(width) * height, 0, inputs.size(),
                    o.quality.sampleSide, memoryBudget, std::min<std::size_t>(cpuLimit, 3), pixelBytes + 48,
                    matchingBytes);
            }
            if (reviewActive)
                capacity = std::min(capacity, runtime::StackMemoryPlan::rawReviewWorkers(std::uint64_t(width) * height));
            if (capacity > sourceAccess.sourceWorkers)
                return admitted(sourceAccess.sourceWorkers, "source storage concurrency");
            return admitted(capacity, "frame size, CPU and memory admission");
        };
        const auto prepareMeasurement = [&](std::size_t i) {
            auto& f = result.frames[i];
            f.input = fs::canonical(inputs[i]);
            const auto parent = f.input.parent_path();
            if (previousDirectory != parent) {
                if (windowed && !platform::supportsWindowedReads(parent)) windowed = false;
                const auto access = platform::storageProfile(parent, "PHOTONSTACK_SOURCE_STORAGE");
                if (access.sourceWorkers < sourceAccess.sourceWorkers) sourceAccess = access;
                previousDirectory = parent;
                if (io) io->sourceStorage = sourceAccess.name;
            }
            if (retry) checkLight(i);
            else inputVersions[i] = regularFileVersion(f.input);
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
            if ((o.sensorPattern || independentNoise || o.cfaDrizzle || cacheSupported) && !measureDigest(f.input)) {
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
        if (windowed) layouts.resize(inputs.size());
        // readLight uses the canonical path, whose extension may differ from
        // a symlink supplied by the caller. Keep all calibrated runs unchanged.
        readOptions.raw.suppressSharpening = o.darks.empty() && o.biases.empty() && o.flats.empty() &&
            std::all_of(result.frames.begin(), result.frames.end(),
                        [](const auto& frame) { return isRawPath(frame.input); });
        std::string cacheFingerprint;
        if (cacheSupported && plan.validateCandidate) {
            try { cacheFingerprint = detail::analysisFingerprint(o, plan, readOptions.raw, result.frames, calibrationIdentities); }
            catch (const std::exception& e) {
                cacheSupported = false;
                result.analysisCacheStatus = "write-failed";
                result.analysisCacheMessage = e.what();
            }
            if (cacheSupported) {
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
        const bool rawPair = rawStack && readOptions.raw.suppressSharpening && alignFrames &&
            !o.sensorPattern && !o.cfaDrizzle && inputs.size() >= 8;
        auto partialLimit = detail::rangeWorkerLimit;
        const auto beginRegistration = [&] {
            if (cpuLimit <= 1) return;
            const auto live = detail::optionalMemoryBudget();
            const auto before = resources.retainedBytes();
            resources.beginRegistration(runtime::remainingBytes(live, reserved),
                                        [&](std::size_t i) { decodedCache[i] = {}; });
            const auto& native = result.frames[reference].native;
            const auto frameBytes = std::uint64_t(native.width) * native.height * 4 * sizeof(float);
            const auto count = result.analysisReused ? result.selectedCount : candidates;
            if (directCache && !plan.analysisOnly() && !o.sensorPattern &&
                runtime::StackMemoryPlan::compactFrames(resources.retainedLimit(), frameBytes, count))
                resources.rebalanceForSpill(runtime::remainingBytes(live, reserved), frameBytes, count);
            if (rawPair && directCache && !plan.analysisOnly() && !o.stack.alignDistortion && count >= 16 &&
                frameBytes >= (16U << 20) && resources.transientBytes() >= frameBytes &&
                runtime::StackMemoryPlan::compactFrames(resources.retainedLimit(), frameBytes, count)) {
                const auto block = storage::PackedFrame::registeredBlockSamples(
                    native.width, o.stack.combineTileBytes, count, live);
                bandWriter.emplace(block, true);
                bandLimit = resources.retainedLimit();
                // Only use consumable regions for substantial frames. The
                // transform may still require a complete input to solve.
                const bool regional = frameBytes >= (32U << 20) && live >= (2ULL << 30);
                if (regional) regionLease = [&](std::size_t n) { return resources.retainRegion(n, bandLimit); };
                const auto pixels = std::uint64_t(native.width) * native.height;
                const auto extra = std::min(unreserved / 32, frameBytes / 4 * 3);
                const auto workers = std::min({cpuLimit, sourceAccess.sourceWorkers,
                    resources.registrationWorkers(detail::rangeWorkerLimit, pixels)});
                const auto capacity = [&](std::uint64_t scratch) {
                    return detail::analysisFrameCapacity(pixels, result.analysisReused ? 0 : pixels,
                        inputs.size(), o.quality.sampleSide,
                        scratch, workers, pixelBytes + 64, matchingBytes);
                };
                const auto scratch = resources.transientBytes();
                if (!result.analysisReused && count >= 32 && capacity(scratch) >= 2 &&
                    capacity(runtime::remainingBytes(scratch, extra)) == capacity(scratch)) {
                    resources.rebalanceForSpill(runtime::remainingBytes(live, reserved), frameBytes, count,
                                                true, bandLimit + extra);
                    // The reference remains live through every solve. Leave
                    // its packed share unused until all frame workers join.
                    bandLimit = std::max(bandLimit, runtime::remainingBytes(resources.retainedLimit(), frameBytes / 2));
                }
                if (regional) {
                    // The first strips need only a small window. Spend some
                    // of the deferred read-ahead on extra compressed blocks
                    // if this cannot lower the frame worker ceiling.
                    const auto access = platform::storageProfile(work.path, "PHOTONSTACK_WORK_STORAGE");
                    const auto previous = resources.retainedLimit();
                    const auto credit = access.registrationCredit(frameBytes, count, previous, block * sizeof(float));
                    const auto free = resources.transientBytes();
                    if (credit && capacity(free) >= 2 &&
                        capacity(runtime::remainingBytes(free, credit)) == capacity(free)) {
                        resources.rebalanceForSpill(runtime::remainingBytes(live, reserved), frameBytes, count,
                                                    true, previous + credit);
                        const auto admitted = resources.retainedLimit() - previous;
                        bandLimit += admitted;
                        if (auto* profile = detail::currentStage.profile) profile->resources.regionCredit = admitted;
                    }
                }
            }
            windowed = windowed && runtime::StackMemoryPlan::windowedRegistration(
                live, resources.retainedLimit(), frameBytes, native.width, count);
            const auto pixels = std::uint64_t(native.width) * native.height;
            // Some full-plane runs cannot use source windows.
            // Borrow spare scratch only when the original worker ceiling still
            // fits. Do not raise that ceiling as a side effect of a larger cache.
            if (!windowed && alignFrames && directCache && !plan.analysisOnly() && !result.analysisReused &&
                !o.sensorPattern && pixels && count >= 64 && unreserved >= (8ULL << 30) &&
                resources.retainedLimit() < runtime::FrameResources::partialSpillLimit(unreserved) &&
                runtime::StackMemoryPlan::compactFrames(resources.retainedLimit(), frameBytes, count) &&
                std::all_of(result.frames.begin(), result.frames.end(), [&](const auto& f) {
                    return !f.native.ok || (isFitsPath(f.input) && f.native.width == native.width &&
                                            f.native.height == native.height);
                })) {
                const auto scratch = unreserved - runtime::FrameResources::partialSpillLimit(unreserved);
                const auto ceiling = resources.registrationWorkers(detail::rangeWorkerLimit, pixels);
                const auto workers = std::min({cpuLimit, ceiling, sourceAccess.sourceWorkers});
                if (detail::analysisFrameCapacity(pixels, pixels, inputs.size(), o.quality.sampleSide,
                        scratch, workers, pixelBytes, matchingBytes) >= workers) {
                    const auto previous = resources.retainedLimit();
                    resources.rebalanceForSpill(runtime::remainingBytes(live, reserved), frameBytes, count, true);
                    if (resources.retainedLimit() > previous) partialLimit = ceiling;
                }
            }
            if (auto* profile = detail::currentStage.profile) {
                if (resources.retainedLimit() > profile->resources.retainedLimit) {
                    profile->resources.retainedLimit = resources.retainedLimit();
                    profile->resources.transientBytes = resources.transientBytes();
                }
                profile->resources.registrationBudget = live;
                profile->resources.evictedBytes = before - resources.retainedBytes();
            }
        };
        if (result.analysisReused) emit("analysis-cache-reuse", alignEnd, inputs.size());
        const Registration registration(o.stack.interpolation, backend);
        const auto deferRegistration = [&](std::size_t i, const ImageBuffer& source, const RegistrationResult* fit,
                                           SequenceFrameSample* deviceSample = nullptr,
                                           const detail::RegisteredFits* native = nullptr) {
            if (!windowed || !layouts[i].offset || !inputVersions[i] ||
                (o.quality.overrides.size() == inputs.size() &&
                 o.quality.overrides[i] == FrameSelectionOverride::Reject)) return false;
            detail::RegisteredFits::Transform transform;
            if (fit) {
                if (o.stack.alignAffine) transform = fit->affine;
                else if (o.stack.alignSimilarity) transform = fit->transform;
                else transform = fit->translation;
            } else if (!result.analysisReused && !runtime::StackMemoryPlan::windowedRegistration(
                           available, resources.retainedLimit(), source.pixels.size() * sizeof(float),
                           source.width, candidates)) {
                // Without alignment the initial measurement also produces
                // final frames, before beginRegistration can check geometry.
                return false;
            }
            const auto free = runtime::remainingBytes(resources.retainedLimit(), resources.retainedBytes());
            auto frame = detail::RegisteredFits::make(result.frames[i].input, *inputVersions[i], layouts[i], source,
                transform, o.stack.interpolation, std::min<std::uint64_t>(free, 16U << 20), plan.metalRegistration(), native);
            if (!frame) return false;
            if (frame->usesMetal() && deviceSample) {
                auto quality = o.quality;
                quality.measureStars = false;
                *deviceSample = analyzer.sample(source, quality,
                    [&](const RegistrationPixelGrid& grid) { return frame->measure(source, grid); });
                if (!deviceSample->ok) return false;
            }
            std::array<float, 3> background{};
            if (o.stack.normalizeBackground) {
                background = detail::registeredBackground(source, *frame);
                if (frame->usesMetal() && !std::isfinite(background[0])) return false;
            }
            if (!resources.retainRegistered(i, frame->bytes())) return false;
            auto& slot = registered[i];
            slot.width = source.width;
            slot.height = source.height;
            slot.background = background;
            slot.deferred = std::move(frame);
            aligned[i] = work.path / (std::to_string(i) + suffix);
            if (io) ++io->deferredFrames;
            return true;
        };
        std::vector<double> registeredVariances(inputs.size(),0);
        std::vector<DistortionTransform> distortions(inputs.size());
        const auto storeBands = [&](std::size_t i, const ImageBuffer* source, const RegistrationResult& fit,
                                    const RegistrationPixelGrid* grid, ImageBuffer* samplesOut) {
            if (!bandWriter || (o.quality.overrides.size() == inputs.size() &&
                o.quality.overrides[i] == FrameSelectionOverride::Reject)) return false;
            const auto& native = result.frames[i].native;
            const auto width = source ? source->width : native.width;
            const auto height = source ? source->height : native.height;
            if (source && (source->channels != 4 || source->colorEncoding != ColorEncoding::Linear ||
                           source->empty() || source->pixels.size() != source->sampleCount())) return false;
            auto& slot = decodedCache[i];
            const bool cached = !source && slot.read.ok && (slot.raw || slot.review);
            if (!source) {
                if (!regionLease || !native.ok || width != result.frames[reference].native.width ||
                    height != result.frames[reference].native.height) return false;
                if (cached) {
                    const auto& image = slot.read.image;
                    if (image.channels != 4 || image.colorEncoding != ColorEncoding::Linear ||
                        image.width != width || image.height != height) return false;
                } else if (slot.read.ok || !regionDecode.load(std::memory_order_relaxed) ||
                           readOptions.raw.blackLevelMode != RawBlackLevelMode::Camera ||
                           readOptions.raw.whiteBalanceMode == RawWhiteBalanceMode::Auto) return false;
            }
            detail::BandTransform transform = fit.translation;
            if (o.stack.alignAffine) transform = fit.affine;
            else if (o.stack.alignSimilarity) transform = fit.transform;
            auto path = work.path / (std::to_string(i) + suffix);
            // The bounded warp replaces the old full-plane scratch reserve.
            // Decoded inputs and packed outputs still share one hard limit.
            const auto free = runtime::remainingBytes(bandLimit, resources.retainedBytes());
            bool attempted = false;
            const auto status = detail::writeRegisteredBands(path, width, height, o.stack.normalizeBackground, registered[i],
                *bandWriter, free, [&](std::size_t n) { return resources.retainRegistered(i, n, bandLimit); },
                [&](const auto& sink) {
                    if (source)
                        return detail::renderRegistrationBands(*source, transform, o.stack.interpolation, backend, sink);
                    const auto decode = [&](unsigned overlap, const auto& accept) {
                        attempted = true;
                        if (cached) {
                            // This worker owns the input until the synchronous
                            // consumer returns. Keep it intact for dense retry.
                            return slot.restoreRows(overlap, accept);
                        }
                        recordRead(i);
                        return raster::tryReadRawBands(result.frames[i].input, readOptions, {width, height, accept, overlap});
                    };
                    // On replay the reference need not be held for matching.
                    // Forward its native pixels without even an identity warp.
                    if (i == reference)
                        return decode(0, [&](const ImageBuffer& rows) { return sink(rows.pixels); });
                    return detail::renderRegistrationRegions(width, height, transform, o.stack.interpolation, backend,
                                                             decode, sink);
                }, grid, samplesOut, regionLease);
            if (status == storage::SpillWriter::BandResult::Declined) {
                // A producer or decoder decline may have already read the
                // source. Bound retries to work in flight at the first miss.
                if (attempted && cached) {
                    if (io) ++io->cacheRegionFallbacks;
                } else if (attempted) {
                    regionDecode.store(false, std::memory_order_relaxed);
                    if (io) ++io->regionFallbacks;
                }
                return false;
            }
            ensure(status == storage::SpillWriter::BandResult::Stored, "TemporaryStorageWriteFailed",
                   "Unable to write registered frame: " + path.string());
            aligned[i] = std::move(path);
            recordStorage(i, std::size_t(width) * height * 4 * sizeof(float));
            if (cached) {
                if (io) {
                    ++io->decodedHits;
                    ++io->cacheRegionFrames;
                    if (slot.review) { ++io->reviewHits; ++io->reviewRegionFrames; }
                }
                slot = {};
                resources.releaseDecoded(i);
            } else if (!source && io) ++io->rawRegionFrames;
            if (io && i != reference) ++io->bandedFrames;
            return true;
        };
        const bool reviewEligible = o.reviewMemory && rawPair && cacheSupported && resources.cachesDecoded() &&
            runtime::StackMemoryPlan::rawReviewLimit(unreserved, 0);
        const bool shareReview = reviewEligible && plan.analysisOnly() && !result.analysisReused;
        reviewActive = shareReview;
        std::size_t reviewBytes = 0;
        if (o.reviewMemory && !shareReview && !result.analysisReused) o.reviewMemory->release();
        if (!result.analysisReused) {
            // A fixed reference lets the worker sample and warp the same
            // pixels. For automatic selection keep the original score and
            // input-order tie break, even when the winner changes late.
            const bool singlePass = rawPair && o.referenceIndex >= 0;
            const bool catalogEligible = rawPair && !singlePass && !o.stack.alignDistortion &&
                !o.stack.registration.refineSimilarityCentroids && stars <= 8192 && resources.cachesDecoded();
            // The provisional winner is one transient reference, never an
            // extra retained plane. Leave analysis-only workers that space
            // for the full-resolution detector alongside the native sample.
            const auto pinLimit = rawPair && !singlePass && !plan.analysisOnly() && resources.cachesDecoded()
                ? std::min<std::uint64_t>(resources.transientBytes() / 16, 512ULL << 20) : 0;
            std::atomic<double> committedRank{-1};
            const auto referenceRank = [&](const SequenceFrameSample& native, std::size_t i) {
                // Missing shape measurements must not win by looking like a zero-
                // width star. Keep a coverage-only fallback when all are unknown.
                const double score = native.medianFwhm > 0
                    ? 1 + native.validFraction * std::sqrt(double(native.starCount) + 1) *
                        (1 - .5 * native.medianEccentricity) / std::max(1.0, native.medianFwhm * native.medianFwhm)
                    : native.validFraction;
                return o.stack.alignDistortion && o.referenceIndex < 0
                    ? detail::distortionReferenceScore(score, i, inputs.size()) : score;
            };
            ImageReadResult ref;
            CachedLight packedRef;
            const bool regionalCandidates = catalogEligible && directCache && !plan.analysisOnly() &&
                candidates >= 16 && unreserved >= (2ULL << 30);
            struct Measurement {
                SequenceFrameSample native;
                std::string readError, readMessage;
                CachedLight decoded;
                ImageReadResult candidate;
            };
            const auto use = alignFrames && directCache && !o.sensorPattern
                ? runtime::FrameResources::Use::measurementBeforeRegistration
                : runtime::FrameResources::Use::overlapping;
            const auto rawPixelLimit = [&](std::uint64_t bytes) {
                // During review, leave space for luminance and coverage
                // planes without serializing the RAW decoders. Check again
                // on ordered commit in case other workers filled the cache.
                const auto limit = resources.retainedLimit();
                if (shareReview && singlePass)
                    return std::min(limit, runtime::StackMemoryPlan::rawReviewLimit(unreserved, bytes));
                if (plan.analysisOnly() && catalogEligible && unreserved < (8ULL << 30))
                    return limit - std::min(limit / 6, bytes * 3 / 4);
                return limit;
            };
            // Packing is destructive. After a miss at the end of the
            // allowance keep the remaining stars instead of repeatedly
            // encoding frames that cannot be kept. This is just a hint.
            std::atomic<std::uint64_t> rejectedSpace{0};
            const auto packRaw = [&](ImageReadResult& decoded, CachedLight& retained, bool mayPin = false) {
                const auto bytes = decoded.image.pixels.size() * sizeof(float);
                const auto estimate = bytes / 2;
                if (decoded.backend != ImageReadBackend::AppleRaw) return false;
                // A better candidate can use the already reserved reference
                // slot even if earlier workers fill the ordinary cache.
                const bool regional = regionalCandidates && bytes >= (32U << 20);
                const bool pin = regional && mayPin && bytes <= pinLimit;
                if (!pin && !resources.canRetainDecoded(estimate, use)) return false;
                if (!shareReview && (bytes < (16U << 20) || !runtime::StackMemoryPlan::compactFrames(
                        resources.retainedLimit(), bytes, rawPair ? inputs.size() : candidates))) return false;
                if (bytes < cacheWriterBlock * sizeof(float)) return false;
                const auto free = runtime::remainingBytes(rawPixelLimit(bytes), resources.retainedBytes());
                if (!pin && (free < estimate || (catalogEligible && free <= rejectedSpace.load(std::memory_order_relaxed))))
                    return false;
                // A cold alignment can solve from the same native detector
                // while keeping the pixels compressed up to the warp.
                if (regional) {
                    try { retained.catalog = detail::MovingStarCatalog::capture(decoded.image, o.stack.registration); }
                    catch (const std::bad_alloc&) {} // The dense solve remains available.
                }
                // A failed reservation never spills a second RAW copy.
                retained.raw = cacheWriter.packForReuse(std::move(decoded.image.pixels), pin ? pinLimit : free);
                if (retained.raw) retained.read = std::move(decoded);
                else if (catalogEligible) rejectedSpace.store(free, std::memory_order_relaxed);
                return true;
            };
            const auto measure = [&](std::size_t i) -> Measurement {
                auto decoded = readLight(i, true);
                if (!decoded.ok) return {{}, decoded.errorCode, decoded.message, {}, {}};
                auto native = analyzer.sample(decoded.image, o.quality, {}, assessNativeGrid);
                if (singlePass) return {std::move(native), {}, {}, {}, std::move(decoded)};
                if (native.ok && assessNativeGrid && !plan.analysisOnly() && !o.sensorPattern &&
                    !deferRegistration(i, decoded.image, nullptr))
                    saveAligned(i, std::move(decoded.image));
                CachedLight retained;
                const auto bytes = decoded.image.pixels.size() * sizeof(float);
                if (native.ok && alignFrames && (rawPair || (directCache && !plan.analysisOnly())) && !o.sensorPattern &&
                    packRaw(decoded, retained, regionalCandidates &&
                            referenceRank(native, i) > committedRank.load(std::memory_order_relaxed))) {
                    return {std::move(native), {}, {}, std::move(retained), {}};
                }
                if (native.ok && rawPair && decoded.backend == ImageReadBackend::AppleRaw &&
                    !resources.canRetainDecoded(bytes, use)) {
                    // A rejected transform needs no second RAW decode. Keep
                    // only the registration detector's exact native stars,
                    // never the downsampled quality detector's list.
                    if (catalogEligible && resources.canRetainDecoded(
                            sizeof(detail::MovingStarCatalog) + stars * sizeof(Star), use)) {
                        try { retained.catalog = detail::MovingStarCatalog::capture(decoded.image, o.stack.registration); }
                        catch (const std::bad_alloc&) {} // optional, fall back to the ordinary solve
                    }
                    // An earlier input has already won a tie. Its score can only
                    // increase while this candidate waits for ordered commit.
                    if (bytes > pinLimit || referenceRank(native, i) <= committedRank.load(std::memory_order_relaxed))
                        decoded = {};
                    return {std::move(native), {}, {}, std::move(retained), std::move(decoded)};
                }
                // Capture the exact native corrections once. Both the transform
                // solve and the later Metal windows can use the same evidence.
                if (native.ok && windowed && alignFrames && plan.metalRegistration() && layouts[i].offset &&
                    inputVersions[i] && runtime::StackMemoryPlan::windowedRegistration(available,
                        resources.retainedLimit(), bytes, decoded.image.width, candidates)) {
                    retained.native = detail::RegisteredFits::make(result.frames[i].input, *inputVersions[i],
                        layouts[i], decoded.image, {}, o.stack.interpolation, 16U << 20);
                    if (retained.native) PixelStorage().swap(decoded.image.pixels);
                }
                if (!retained.native && native.ok && !guardReplay.empty() && decoded.backend == ImageReadBackend::Fits &&
                    decoded.image.sourceBitsPerChannel == 16 && bytes >= (1U << 20) &&
                    runtime::StackMemoryPlan::compactFrames(resources.retainedLimit(), bytes, inputs.size()) &&
                    resources.canRetainDecoded(storage::CompactLight::minimumBytes(decoded.image.pixelCount()), use)) {
                    retained.compact = storage::CompactLight::encode(decoded.image);
                    if (retained.compact.bytes()) PixelStorage().swap(decoded.image.pixels);
                }
                if (native.ok && (retained.native || retained.compact.bytes() || resources.canRetainDecoded(bytes, use)))
                    retained.read = std::move(decoded);
                return {std::move(native), {}, {}, std::move(retained), {}};
            };
            const auto recordMeasurement = [&](std::size_t i, Measurement measured) {
                auto& f = result.frames[i];
                checkLight(i);
                if (!measured.readError.empty()) { f.errorCode = measured.readError; f.message = measured.readMessage; return; }
                f.native = std::move(measured.native);
                if (measured.decoded.raw && measured.decoded.catalog &&
                    !resources.canRetainDecoded(measured.decoded.bytes(), use) &&
                    resources.canRetainDecoded(measured.decoded.raw->resident.size(), use))
                    measured.decoded.catalog.reset();
                const auto bytes = measured.decoded.bytes();
                const bool room = !measured.decoded.raw || bytes <= runtime::remainingBytes(
                    rawPixelLimit(measured.decoded.read.image.sampleCount() * sizeof(float)), resources.retainedBytes());
                if (bytes && room && resources.retainDecoded(i, bytes, use)) {
                    decodedCache[i] = std::move(measured.decoded);
                } else if (measured.decoded.catalog && resources.retainDecoded(i, measured.decoded.catalog->bytes(), use)) {
                    // A packed plane can lose its reservation at ordered
                    // commit. Its exact star list may still avoid a reread.
                    decodedCache[i].catalog = std::move(measured.decoded.catalog);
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
                if (singlePass) {
                    // Never change a reference concurrently in use by a warp.
                    best = 0;
                    return;
                }
                const detail::StageScope referenceTimer(detail::Stage::Reference);
                const double rank = referenceRank(f.native, i);
                if (rank > best) {
                    best = rank;
                    committedRank.store(rank, std::memory_order_relaxed);
                    reference = i;
                    ref = std::move(measured.candidate);
                    packedRef = {};
                    if (regionalCandidates && measured.decoded.raw && measured.decoded.raw->resident.size() <= pinLimit) {
                        packedRef.raw = std::move(measured.decoded.raw);
                        packedRef.read = std::move(measured.decoded.read);
                    }
                }
            };
            const auto measureFrame = [&](std::size_t i) {
                const detail::FrameActivity activity;
                return measure(i);
            };
            if (singlePass) {
                reference = std::size_t(o.referenceIndex);
                checkLight(reference);
                emit("measure", 0, 1);
                auto first = measureFrame(reference);
                ref = std::move(first.candidate);
                recordMeasurement(reference, std::move(first));
            }
            // If an explicit reference fails, still report all native failures
            // and preserve the original NoUsableFrames / ReferenceInvalid order.
            if (!singlePass || !result.frames[reference].native.ok) {
                detail::orderedAnalysisFrames(inputs.size(), [&](std::size_t i) {
                    if (singlePass && i == std::size_t(o.referenceIndex)) return false;
                    checkLight(i); emit("measure", measureEnd * i / inputs.size(), i + 1); return true;
                }, [&](std::size_t i) { return frameCapacity(i, 0, pinLimit); }, measureFrame, recordMeasurement);
            }
            ensure(best >= 0, "NoUsableFrames", "None of the inputs has usable scientific samples");
            if (o.referenceIndex >= 0) reference = std::size_t(o.referenceIndex);
            ensure(result.frames[reference].native.ok, "ReferenceInvalid", "Selected reference is not usable");
            result.referenceIndex = reference; result.frames[reference].reference = true;
            if (!assessNativeGrid) {
                beginRegistration();
                if (packedRef.raw) {
                    // The winner now replaces its optional star-only entry.
                    resources.releaseDecoded(reference);
                    decodedCache[reference] = std::move(packedRef);
                }
                if (ref.ok) {
                    decodedCache[reference] = {};
                    resources.releaseDecoded(reference);
                    if (io) {
                        if (singlePass) ++io->fusedRawFrames;
                        else ++io->decodedHits;
                    }
                } else ref = takeLight(reference, shareReview);
                ensure(ref.ok, ref.errorCode, ref.message);
            }
            checkLight(reference);
            std::optional<PreparedRegistrationReference> prepared;
            if (alignFrames && (singlePass || std::any_of(result.frames.begin(), result.frames.end(),
                    [&](const auto& f) { return f.native.ok && !f.reference; })))
                prepared.emplace(registration.prepareReference(std::move(ref.image), o.stack.registration, o.stack.alignDistortion));
            const auto& referenceImage = prepared ? prepared->image() : ref.image;
            const auto warpLimit = std::min(partialLimit,
                resources.registrationWorkers(detail::rangeWorkerLimit, referenceImage.pixelCount()));
            std::optional<detail::DenseRegistrationSlots> denseSlots;
            if (regionalCandidates && regionLease && regionDecode.load() && backend == ComputeBackend::Automatic &&
                !plan.metalRegistration() && !calibrated && pixelBytes == runtime::analysisScratchBytesPerPixel &&
                readOptions.raw.blackLevelMode == RawBlackLevelMode::Camera &&
                readOptions.raw.whiteBalanceMode != RawWhiteBalanceMode::Auto &&
                runtime::extraRawBandWorkerFits(referenceImage.width, referenceImage.height, inputs.size(),
                    o.quality.sampleSide, resources.transientBytes(), std::min({cpuLimit, warpLimit, sourceAccess.sourceWorkers}),
                    matchingBytes) &&
                std::all_of(result.frames.begin(), result.frames.end(), [&](const auto& f) {
                    return !f.native.ok || (f.native.width == referenceImage.width && f.native.height == referenceImage.height);
                })) denseSlots.emplace();
            const auto prepareAlignment = [&](std::size_t i) {
                auto& f = result.frames[i];
                if (!singlePass && !f.native.ok) { samples[i].errorCode = f.errorCode; return false; }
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
                std::optional<Measurement> measured;
            };
            const auto rejected = [&](const RegistrationResult& fit) {
                return !fit.ok || fit.usedFallback || fit.matches < o.stack.registration.minimumMatches;
            };
            const auto align = [&](std::size_t i) {
                const detail::FrameActivity activity;
                // Release the slot after every full-plane owner on early returns, too.
                std::unique_lock<detail::DenseRegistrationSlots> dense;
                AlignedMeasurement measured;
                ImageReadResult decoded;
                std::shared_ptr<const detail::RegisteredFits> native;
                bool solved = false;
                if (singlePass && i != reference) {
                    auto& first = measured.measured.emplace(measure(i));
                    decoded = std::move(first.candidate);
                    if (!first.native.ok) return measured;
                    if (io) ++io->fusedRawFrames;
                } else if (i != reference && prepared && decodedCache[i].catalog) {
                    using Model = detail::MovingStarCatalog::Model;
                    const auto model = o.stack.alignAffine ? Model::Affine :
                        o.stack.alignSimilarity ? Model::Similarity : Model::Translation;
                    auto fit = decodedCache[i].catalog->match(*prepared, model);
                    decodedCache[i].catalog.reset();
                    if (!decodedCache[i].raw) resources.releaseDecoded(i);
                    if (fit) {
                        if (io) ++io->catalogHits;
                        measured.registration = std::move(*fit);
                        if (rejected(measured.registration)) {
                            decodedCache[i] = {};
                            resources.releaseDecoded(i);
                            if (io) ++io->catalogRejects;
                            return measured;
                        }
                        solved = true;
                    }
                }
                // A successful catalog solve already established geometry.
                // Use the reference only to define the quality grid. All
                // measured pixels come from this light's registered rows.
                if (solved && regionLease) {
                    auto quality = o.quality;
                    quality.measureStars = false;
                    bool stored = false;
                    measured.sample = analyzer.sample(referenceImage, quality, [&](const RegistrationPixelGrid& grid) {
                        ImageBuffer sampled;
                        stored = storeBands(i, nullptr, measured.registration, &grid, &sampled);
                        return sampled;
                    });
                    if (stored) return measured;
                }
                if (denseSlots && i != reference) dense = std::unique_lock(*denseSlots);
                // A streaming reducer will request this exact source again.
                // Borrow it through the solve instead of consuming its lease.
                const bool borrow = streamSelected && i != reference && !decodedCache[i].read.image.empty();
                if (borrow) {
                    if (io) ++io->decodedHits;
                } else if (i != reference && !decoded.ok) {
                    decoded = takeLight(i, streamSelected || shareReview, &native);
                    ensure(decoded.ok, decoded.errorCode, decoded.message);
                }
                const auto& source = i == reference ? referenceImage : borrow ? decodedCache[i].read.image : decoded.image;
                ImageBuffer registeredImage;
                auto sampleOptions = o.quality;
                sampleOptions.measureStars = false;
                const bool needsAlignment = i != reference && alignFrames;
                if (needsAlignment && !solved) {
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
                    if (rejected(measured.registration)) return measured;
                }
                if (needsAlignment) {
                    const auto render = [&](const RegistrationPixelGrid* grid) {
                        if (o.stack.alignDistortion) return registration.applyDistortion(source, measured.distortion, grid);
                        if (o.stack.alignAffine) return registration.applyAffine(source, measured.registration.affine, grid);
                        if (o.stack.alignSimilarity) return registration.applySimilarity(source, measured.registration.transform, grid);
                        return registration.applyTranslation(source, measured.registration.translation, grid);
                    };
                    if (plan.analysisOnly() || o.sensorPattern || (streamSelected && !plan.metalRegistration()) ||
                        deferRegistration(i, source, &measured.registration, &measured.sample, native.get())) {
                        if (!registered[i].deferred || !registered[i].deferred->usesMetal())
                            measured.sample = analyzer.sample(source, sampleOptions,
                                [&](const RegistrationPixelGrid& grid) { return render(&grid); });
                    } else {
                        if (bandWriter) {
                            bool stored = false;
                            measured.sample = analyzer.sample(source, sampleOptions, [&](const RegistrationPixelGrid& grid) {
                                ImageBuffer sampled;
                                stored = storeBands(i, &source, measured.registration, &grid, &sampled);
                                return sampled;
                            });
                            if (stored) return measured;
                        }
                        registeredImage = render(nullptr);
                        measured.sample = analyzer.sample(registeredImage, sampleOptions);
                    }
                } else {
                    measured.registration.ok = true;
                    measured.sample = analyzer.sample(source, sampleOptions);
                }
                if (needsAlignment && singlePass && shareReview && measured.sample.ok)
                    packRaw(decoded, measured.measured->decoded);
                if (needsAlignment && measured.sample.ok && !plan.analysisOnly() && !o.sensorPattern && !registered[i].deferred) {
                    if (singlePass && streamSelected) {
                        registeredImage = {};
                        auto& retained = measured.measured->decoded;
                        if (!packRaw(decoded, retained) && resources.canRetainDecoded(
                                decoded.image.pixels.size() * sizeof(float), use))
                            retained.read = std::move(decoded);
                        return measured;
                    }
                    decoded.image = {}; // Release the source before reserving an encoded plane.
                    saveAligned(i, std::move(registeredImage));
                }
                return measured;
            };
            const auto recordAlignment = [&](std::size_t i, AlignedMeasurement measured) {
                auto& f = result.frames[i];
                if (measured.measured) {
                    recordMeasurement(i, std::move(*measured.measured));
                    if (!f.native.ok) { samples[i].errorCode = f.errorCode; return; }
                }
                if (shareReview && decodedCache[i].raw) {
                    const auto bytes = decodedCache[i].bytes();
                    const auto fullBytes = std::uint64_t(f.native.width) * f.native.height * 4 * sizeof(float);
                    const auto limit = runtime::StackMemoryPlan::rawReviewLimit(unreserved, fullBytes);
                    if (measured.sample.ok && bytes <= runtime::remainingBytes(limit, reviewBytes)) reviewBytes += bytes;
                    else {
                        decodedCache[i] = {};
                        resources.releaseDecoded(i);
                    }
                }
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
            detail::orderedAnalysisFrames(inputs.size(), prepareAlignment, [&](std::size_t i) {
                if (denseSlots && regionDecode.load(std::memory_order_relaxed) && decodedCache[i].catalog)
                    return std::size_t{3};
                const auto admitted = frameCapacity(i, referenceImage.pixelCount());
                if (warpLimit < admitted && detail::currentStage.profile)
                    detail::currentStage.profile->admissionReason = "decoded cache and registration scratch";
                return std::min(warpLimit, admitted);
            }, align, recordAlignment);
            // All solves have joined. The reference now has a single owner
            // and can use the same move/pack path as every other output.
            if (alignFrames && !plan.analysisOnly() && !o.sensorPattern && samples[reference].ok) {
                if (prepared) ref.image = std::move(*prepared).takeImage();
                if (streamSelected) {
                    if (resources.retainDecoded(reference, ref.image.pixels.size() * sizeof(float)))
                        decodedCache[reference].read = std::move(ref);
                } else saveAligned(reference, std::move(ref.image), rawPair);
            }
            prepared.reset();
            ref.image = {};
        } // fresh measurement and registration
        // Streaming combine reads selected lights once more. Keep their
        // bounded, mosaic-verified repairs until that read, without capturing
        // any new entries on a cache hit or changing the reservation.
        const bool replayDuringCombine = streamSelected && !plan.analysisOnly() && !result.analysisReused;
        if (!replayDuringCombine) std::vector<detail::GuardReplay>().swap(guardReplay);
        emit("assess", plan.analysisOnly() ? .99 : .56);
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
                if (cacheFingerprint.empty())
                    cacheFingerprint = detail::analysisFingerprint(o, plan, readOptions.raw, result.frames, calibrationIdentities);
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
        // A transient pixel handoff never authorizes reuse on its own. Wait
        // for the independent checkpoint, source checks and new selection.
        if (o.reviewMemory && (shareReview || result.analysisReused)) {
            try {
                const std::shared_ptr<RawReviewMemory> mapping(o.reviewMemory, [](auto* memory) { memory->release(); });
                const auto& geometry = result.frames[reference].native;
                const auto frameBytes = std::uint64_t(geometry.width) * geometry.height * 4 * sizeof(float);
                const auto live = std::min(unreserved, detail::optionalMemoryBudget());
                const auto limit = reviewEligible ? runtime::StackMemoryPlan::rawReviewLimit(live, frameBytes) : 0;
                std::size_t used = 0;
                if (shareReview && !result.analysisCache.empty()) {
                    used = detail::RawReviewCache::publish(*o.reviewMemory, limit, cacheFingerprint,
                        result.frames, decodedCache, [&](std::size_t i) { resources.releaseDecoded(i); });
                } else if (result.analysisReused && !plan.analysisOnly()) {
                    used = detail::RawReviewCache::load(mapping, limit, cacheFingerprint, result.frames,
                        [&](std::size_t i, std::unique_ptr<detail::RawReviewCache::View> view) {
                            if (!resources.retainDecoded(i, view->encoded.size())) return;
                            auto& slot = decodedCache[i];
                            slot.review = std::move(view);
                            slot.read.ok = true;
                            slot.read.backend = ImageReadBackend::AppleRaw;
                            slot.read.image.width = result.frames[i].native.width;
                            slot.read.image.height = result.frames[i].native.height;
                            slot.read.image.sourceBitsPerChannel = 16;
                        });
                }
                if (io) io->reviewBytes = used;
                reviewActive = used != 0;
            } catch (const std::exception&) {} // The ordinary decoder remains available.
        }
        if (plan.analysisOnly()) {
            for (std::size_t i = 0; i < inputs.size(); ++i) checkLight(i);
            if (io) io->peakRetainedBytes = resources.peakBytes();
            result.ok = true; emit("complete", 1); return result;
        }
        if (result.analysisReused && !streamSelected) {
            beginRegistration();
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
                    if (regionLease &&
                        storeBands(i, nullptr, result.frames[i].registration, nullptr, nullptr)) return true;
                    auto decoded = takeLight(i);
                    ensure(decoded.ok, decoded.errorCode, decoded.message);
                    if (!alignFrames && deferRegistration(i, decoded.image, nullptr)) return true;
                    if (alignFrames && i != reference) {
                        const auto& fit = result.frames[i].registration;
                        if (deferRegistration(i, decoded.image, &fit) ||
                            storeBands(i, &decoded.image, fit, nullptr, nullptr)) return true;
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
        const auto& geometry = result.frames[reference].native;
        stackOptions.preferMetalCombine = plan.combineBackend(std::uint64_t(geometry.width) * geometry.height)
            == ComputeBackend::Metal;
        stackOptions.temporaryDirectory = work.path;
        stackOptions.alignTranslation = stackOptions.alignSimilarity = stackOptions.alignAffine = stackOptions.alignDistortion = false;
        stackOptions.registration.refineSimilarityCentroids = false;
        stackOptions.alignmentReference.clear(); stackOptions.frameWeights.clear();
        if (io && directCache) {
            for (std::size_t i = 0; i < inputs.size(); ++i) {
                const auto& frame = registered[i];
                if (!result.frames[i].assessment.selected) io->unselectedSpillBytes += frame.spillBytes();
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
            const bool memoryOnly = registered.at(sourceIndex).residentBytes() && !registered[sourceIndex].spillBytes();
            registered[sourceIndex] = {};
            resources.releaseRegistered(sourceIndex);
            if (memoryOnly) return;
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
        // Streamed lights are consumed in selection order. Overlap only
        // the next FITS decode with this warp and reduction. No speculative
        // alignment, callback or accumulator update happens on a worker.
        detail::FrameReadAhead ahead(geometry.width, geometry.height,
            streamSelected && cpuLimit > 1 && sourceAccess.sourceWorkers > 2 && !calibrated &&
            !o.sensorPattern && pixelBytes == runtime::analysisScratchBytesPerPixel,
            reserved + resources.retainedBytes());
        if (streamSelected) {
            std::map<fs::path, std::size_t> indices;
            for (std::size_t pos = 0; pos < selected.size(); ++pos) indices.emplace(selected[pos], pos);
            stackOptions.inputConsumed = {};
            stackOptions.readFrame = [&, indices = std::move(indices)](const fs::path& path) {
                const auto pos = indices.at(path);
                const auto i = selectedIndices[pos];
                checkLight(i);
                auto decoded = ahead.read(path, [&](const auto&) { return takeLight(i); });
                if (decoded.ok && pos + 1 < selected.size()) {
                    const auto next = selectedIndices[pos + 1];
                    if (!decodedCache[next].read.ok) {
                        const detail::ScopedRangeWorkerLimit limit(cpuLimit);
                        ahead.schedule(selected[pos + 1], [&, next](const auto&) {
                            checkLight(next);
                            return readLight(next);
                        });
                    }
                }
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
        // Only the streaming reader can still call takeLight during combine.
        // Avoid overlapping full-size masters with rejection maps or finishing.
        const auto releaseMasters = [&] {
            calibration = {};
            masterDark = {};
            masterBias = {};
            masterFlat = {};
        };
        if (!streamSelected) releaseMasters();
        StackResult stacked;
        if (o.cfaDrizzle) {
            stacked.image=detail::combineCfaDrizzle(selectedIndices,o,directory,result,progress);
            stacked.ok=true;
        } else {
            stacked=directCache ? detail::combineRegisteredFrames(selected, metadata, stackOptions)
                               : Stacker().stack(selected, stackOptions);
            for (auto i : selectedIndices) if (registered[i].deferred) checkLight(i);
            if (directCache && stacked.ok) {
                metadata.clear();
                for (auto i:selectedIndices) releaseAligned(i);
            }
        }
        ensure(stacked.ok, stacked.errorCode, stacked.message);
        if (streamSelected) releaseMasters();
        std::vector<detail::GuardReplay>().swap(guardReplay);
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

DeepSkyWorkflowResult DeepSkyWorkflow::run(const std::vector<fs::path>& inputs, const fs::path& directory,
                                         const DeepSkyWorkflowOptions& o, const DeepSkyProgress& progress) const {
    std::vector<std::optional<FileVersion>> versions;
    double fraction = 0;
    auto result = runLights(inputs, directory, o, progress, fraction, versions);
    // A device can become unavailable after selection. Never mix a CPU
    // reconstruction with a Metal measurement. No product has been published
    // at this point. Restart once with the original full-frame cache, checking
    // the first attempt's input identities and keeping progress monotonic.
    if (result.errorCode == "AcceleratorReplayUnavailable" && result.plan.metalRegistration())
        return runLights(inputs, directory, o, progress, fraction, versions);
    return result;
}
} // namespace photonstack
