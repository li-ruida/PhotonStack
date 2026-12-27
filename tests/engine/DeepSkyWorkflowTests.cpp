#include "photonstack/DeepSkyWorkflow.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/MonoStack.hpp"
#include "../../engine/src/DeepSkyAnalysisScheduling.hpp"

#include "../../engine/src/WideFieldRestoration.hpp"
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <random>
#include <source_location>
#include <stdexcept>

using namespace photonstack;
namespace fs = std::filesystem;
void require(bool ok, const std::source_location where = std::source_location::current()) {
    if (!ok) throw std::runtime_error("Deep-sky workflow check at line " + std::to_string(where.line()));
}
int main() {
    {
        ImageBuffer img;
        img.width = img.height = 512;
        img.channels = 4;
        img.colorEncoding = ColorEncoding::Linear;
        img.pixels.assign(img.sampleCount(), 1.F);
        require(detail::restoreWideFieldStars(img, 1, .001F) == 0);
        for (int y = 0; y < 512; ++y) for (int x = 0; x < 512; ++x) {
            const int dx = x % 32 - 16, dy = y % 32 - 16;
            const float star = .6F * std::exp(-.5F * (.25F * dx * dx + dy * dy));
            for (int c = 0; c < 3; ++c) img.pixels[(y * 512 + x) * 4 + c] = .01F + star;
        }
        const auto center = (208 * 512 + 208) * 4;
        const auto original = img.pixels[center];
        require(detail::restoreWideFieldStars(img, 0, .001F) == 0 && img.pixels[center] == original);
        // Two separated horizontal trails share only their outermost wing
        // samples. The first-pass bright core must retain its exact pixels.
        for (bool companion : {false, true}) {
            auto pair = img;
            const auto primary = center - 8 * 4;
            const auto secondary = primary + 14 * 4;
            for (int y = -15; y <= 15; ++y) for (int x = -15; x <= 15; ++x) {
                const auto profile = [](int dx, int dy) {
                    return std::exp(-.5F * (.25F * dx * dx + dy * dy));
                };
                const float light = .01F + .6F * profile(x + 8, y) + .4F * profile(x - 6, y) +
                                    (companion ? .12F * profile(x - 6, y - 6) : 0.F);
                for (int c = 0; c < 3; ++c) pair.pixels[center + (512 * y + x) * 4 + c] = light;
            }
            auto legacy = pair, recovered = pair;
            require(detail::restoreWideFieldStars(legacy, .8F, .001F) == 16);
            require(detail::restoreWideFieldStars(recovered, .8F, .001F, true) == 16);
            require(legacy.pixels[secondary] == pair.pixels[secondary]);
            require(legacy.pixels[primary] > pair.pixels[primary]);
            require(recovered.pixels[primary] == legacy.pixels[primary]);
            if (companion) require(recovered.pixels[secondary] == pair.pixels[secondary]);
            else require(recovered.pixels[secondary] > pair.pixels[secondary]);
            double residual = 0;
            for (std::size_t q = 0; q < pair.pixels.size(); q += 4) {
                residual += recovered.pixels[q] - pair.pixels[q];
                if (legacy.pixels[q] != pair.pixels[q]) require(recovered.pixels[q] == legacy.pixels[q]);
                require(recovered.pixels[q + 3] == pair.pixels[q + 3]);
            }
            require(std::abs(residual) < .0002);
        }
        auto colored = img;
        for (std::size_t i = 0; i < colored.pixelCount(); ++i) {
            colored.pixels[i*4] *= .4F;
            colored.pixels[i*4+2] *= .7F;
        }
        // A hole in a star's support must veto the whole patch. The next
        // isolated star is still corrected, conserving the RGB aperture sums.
        const auto masked = center - 4 * 32;
        colored.pixels[masked + 4*4 + 3] = 0;
        const auto before = colored;
        require(detail::restoreWideFieldStars(colored, .8F, .001F) == 16);
        require(colored.pixels[center] > before.pixels[center]);
        for (int c = 0; c < 4; ++c) {
            double change = 0;
            for (int y = -10; y <= 10; ++y) for (int x = -10; x <= 10; ++x) {
                const auto offset = (y * 512 + x) * 4 + c;
                require(colored.pixels[masked + offset] == before.pixels[masked + offset]);
                change += colored.pixels[center + offset] - before.pixels[center + offset];
            }
            require(std::abs(change) < 1.e-5);
        }
        require(detail::restoreWideFieldStars(img, .8F, .001F) == 16);
        require(img.pixels[center] > original && img.pixels[center+3] == 1.F);
        // Long-axis wings should fall near the local sky without punching a hole.
        require(img.pixels[center+4*3] >= .01F && img.pixels[center+4*3] < .05F);
        require(img.pixels[center+4*2] < .25F * img.pixels[center]);
        require(img.pixels[center+4*512] > .25F * img.pixels[center]);
        for (std::size_t i = 0; i < img.pixelCount(); ++i) {
            require(img.pixels[i*4+3] == 1.F);
            require(std::isfinite(img.pixels[i*4]) && img.pixels[i*4] >= .00999F);
        }
        require(img.pixels[center+4*12] < .01001F);
    }
    const auto root = fs::temp_directory_path() / ("photonstack-workflow-test-" +
        std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::create_directory(root);
    struct Cleanup { fs::path p; ~Cleanup() { std::error_code e; fs::remove_all(p, e); } } cleanup{root};
    {
        ImageBuffer stack;
        stack.width = stack.height = 2;
        stack.channels = 4;
        stack.colorEncoding = ColorEncoding::Linear;
        const float v = std::nextafter(1.F, 2.F);
        stack.pixels = {v,v,v,.125F, -23,-23,-23,1, 4,4,4,0, 0,0,0,1};
        const auto original = stack.pixels;
        const auto mono = root / "science.fits", coverage = root / "coverage.fits";
        require(writeMonoStack(stack, {"Ha", "Field", "ADU"}, {}, 3, mono, coverage));
        require(stack.pixels == original && !calibratedMonoIdentity(mono));
        const auto p = readLinearMonoMaster(mono).image;
        require(p.channels == 1 && p.pixels.size() == 4 && p.pixels[0] == v && p.pixels[1] == -23 &&
                std::isnan(p.pixels[2]) && p.pixels[3] == 0);
        require(readLinearMonoMaster(coverage).image.pixels == std::vector<float>({.125F, 1, 0, 1}));
        const auto cards = readFitsPrimaryValues(mono);
        require(cards.at("FILTER") == "Ha" && cards.at("BUNIT") == "ADU" && cards.at("STACKCNT") == "3");
        stack.pixels[1] = 1;
        require(!writeMonoStack(stack, {"Ha", "Field", "ADU"}, {}, 3, mono, coverage));
    }
    {
        using detail::distortionReferenceScore;
        require(distortionReferenceScore(3.5, 66, 134) > distortionReferenceScore(3.9, 132, 134));
        require(distortionReferenceScore(3.5, 66, 134) < distortionReferenceScore(5.0, 0, 134));
        require(distortionReferenceScore(1.1, 0, 9) > distortionReferenceScore(1, 4, 9));
        require(distortionReferenceScore(.75, 0, 9) == .75);
        require(distortionReferenceScore(4, 0, 1) == 4);
        require(distortionReferenceScore(4, 0, 6) == distortionReferenceScore(4, 5, 6));
        const auto megapixel = 1024ULL * 1024;
        const auto gib = 1024ULL * megapixel;
        require(detail::analysisFrameCapacity(8 * megapixel, 8 * megapixel, 711, 192, 3 * gib, 12) == 4);
        require(detail::analysisFrameCapacity(2 * megapixel, 2 * megapixel, 200, 128, 3 * gib, 12) == 11);
        require(detail::analysisFrameCapacity(32 * megapixel, 0, 711, 192, 3 * gib, 12) == 1);
        require(detail::analysisFrameCapacity(8 * megapixel, 8 * megapixel, 711, 192, gib, 12) == 1);
        require(detail::analysisFrameCapacity(0, 0, 20, 192, 3 * gib, 12) == 1);

        require(detail::analysisFrameCapacity(2 * megapixel, 0, 2050, 64, 12 * gib, 16) == 16);
        {
            const detail::ScopedRangeWorkerLimit parent(2);
            detail::orderedAnalysisFrames(6, [](std::size_t) { return true; },
                [](std::size_t) { return 8U; },
                [](std::size_t) { return detail::rangeWorkerLimit; },
                [](std::size_t, std::size_t inner) { require(inner == 1); });
        }

        // Frame 0 waits for frame 1 to finish. Results must nevertheless
        // be committed in source order, on the thread issuing progress.
        const auto caller = std::this_thread::get_id();
        std::promise<void> later;
        auto finished = later.get_future();
        std::vector<std::size_t> committed;
        detail::orderedAnalysisFrames(5,
            [&](std::size_t) { require(std::this_thread::get_id() == caller); return true; },
            [](std::size_t i) -> std::size_t { return i < 2 ? 2 : 1; },
            [&](std::size_t i) {
                if (i == 0) require(finished.wait_for(std::chrono::seconds(5)) == std::future_status::ready);
                if (i == 1) later.set_value();
                if (i >= 2) require(std::this_thread::get_id() == caller);
                return i;
            },
            [&](std::size_t i, std::size_t result) {
                require(std::this_thread::get_id() == caller && result == i);
                committed.push_back(i);
            });
        require(committed == std::vector<std::size_t>({0, 1, 2, 3, 4}));
        std::atomic<unsigned> ended{0};
        try {
            detail::orderedAnalysisFrames(4,
                [](std::size_t i) { if (i == 2) throw std::runtime_error("later input"); return true; },
                [](std::size_t) { return 2U; },
                [&](std::size_t i) {
                    ++ended;
                    if (i == 0) throw std::runtime_error("first input");
                    return i;
                }, [](std::size_t, std::size_t) {});
            require(false);
        } catch (const std::runtime_error& e) {
            require(std::string(e.what()) == "first input" && ended == 2);
        }
    }
    {
        std::vector<fs::path> stars;
        for (unsigned frame = 0; frame < 6; ++frame) {
            ImageBuffer image;
            image.width = 131; image.height = 119; image.channels = 1;
            image.pixels.assign(image.sampleCount(), 100 + frame);
            std::mt19937 rng(51);
            for (unsigned k = 0; k < 42; ++k) {
                const int cx = 10 + rng() % 106 + frame % 3, cy = 10 + rng() % 95 + frame / 2;
                for (int dy = -4; dy <= 4; ++dy) for (int dx = -4; dx <= 4; ++dx)
                    image.pixels[(cy + dy) * image.width + cx + dx] += float((100 + k) * std::exp(-(dx*dx + dy*dy) / 3.));
            }
            stars.push_back(root / ("stars-" + std::to_string(frame) + ".fits"));
            require(FitsCodec().write(image, stars.back()).ok);
        }
        DeepSkyWorkflowOptions o;
        o.analysisOnly = true;
        o.quality.sampleSide = 32;
        o.stack.registration.minimumMatches = 4;
        o.analysisWorkers = 1;
        const auto serial = DeepSkyWorkflow().run(stars, root / "serial-stars", o);
        o.analysisWorkers = 4;
        std::vector<std::size_t> measureSteps, alignSteps;
        const auto parallel = DeepSkyWorkflow().run(stars, root / "parallel-stars", o,
            [&](const auto& stage, double, std::size_t step, std::size_t) {
                if (stage == "measure") measureSteps.push_back(step);
                if (stage == "align") alignSteps.push_back(step);
            });
        require(serial.ok && parallel.ok && serial.referenceIndex == parallel.referenceIndex);
        require(serial.selectedCount == parallel.selectedCount && serial.selectedCount >= 3);
        require(measureSteps == std::vector<std::size_t>({1, 2, 3, 4, 5, 6}) && measureSteps == alignSteps);
        for (std::size_t i = 0; i < stars.size(); ++i) {
            const auto& a = serial.frames[i]; const auto& b = parallel.frames[i];
            require(a.native.starCount == b.native.starCount && a.native.medianFwhm == b.native.medianFwhm);
            require(a.registration.ok && b.registration.ok && a.registration.matches == b.registration.matches);
            require(a.registration.transform.dx == b.registration.transform.dx && a.registration.transform.dy == b.registration.transform.dy);
            require(a.assessment.residualRms == b.assessment.residualRms && a.assessment.reasons == b.assessment.reasons);
        }
    }
    {
        ImageBuffer sky;
        sky.width = sky.height = 64;
        sky.channels = 4;
        sky.colorEncoding = ColorEncoding::Linear;
        sky.pixels.resize(sky.sampleCount());
        for (std::size_t i=0; i<sky.pixelCount(); ++i) {
            sky.pixels[i*4] = .02F;
            sky.pixels[i*4+1] = .03F;
            sky.pixels[i*4+2] = .055F;
            sky.pixels[i*4+3] = 1.F;
        }
        const auto path = root / "blue-sky.fits";
        require(FitsCodec().write(sky, path).ok);
        DeepSkyWorkflowOptions plain;
        plain.develop.skyContrast = 1;
        plain.develop.saturation = 0;
        plain.starRestoration = 1;
        plain.saveDenoiseStages = true;
        const auto direct = DeepSkyWorkflow().finishMaster(path, root / "plain", plain);
        require(direct.ok && direct.restoredFieldNodes == 0 && !direct.denoiseStretchLocked);
        require(!fs::exists(root / "plain/stack-multiscale.fits"));
        ImageReadOptions read;
        read.fits.mode = FitsDecodeMode::Scientific;
        require(ImageCodec().read(direct.backgroundMaster, read).image.pixels == sky.pixels);
        const auto view = ImageCodec().read(direct.developed);
        require(view.ok && view.image.sourceBitsPerChannel == 16);
        for (int c = 0; c < 3; ++c)
            require(std::abs(view.image.pixels[c] - (1.055 * std::pow(sky.pixels[c], 1./2.4) - .055)) < .0001);
        for (std::size_t i=0; i<sky.pixelCount(); ++i)
            for (int c=0; c<3; ++c) sky.pixels[i*4+c] *= 1000;
        const auto counts = root / "counts.fits";
        require(FitsCodec().write(sky, counts).ok);
        const auto adu = DeepSkyWorkflow().finishMaster(counts, root / "adu", plain);
        require(adu.ok && adu.development.whitePoint == sky.pixels[2]);
        require(ImageCodec().read(adu.backgroundMaster, read).image.pixels == sky.pixels);
        const auto preview = ImageCodec().read(adu.developed);
        require(preview.ok && preview.image.pixels[0] < preview.image.pixels[1] &&
                preview.image.pixels[1] < preview.image.pixels[2]);
    }
    std::vector<fs::path> inputs;
    std::vector<std::uintmax_t> sizes;
    std::vector<fs::file_time_type> modified;
    std::vector<std::string> hashes;
    for (unsigned frame = 0; frame < 9; ++frame) {
        ImageBuffer image;
        image.width = 96; image.height = 128; image.channels = 4;
        image.pixels.resize(image.sampleCount());
        std::mt19937 random(frame + 1); std::normal_distribution<float> noise(0, 1);
        for (unsigned y = 0; y < image.height; ++y)
            for (unsigned x = 0; x < image.width; ++x) {
                const double nebula = 40 * std::exp(-((x - 48.) * (x - 48.) + (y - 64.) * (y - 64.)) / 140);
                const auto p = (y * image.width + x) * 4;
                for (int c = 0; c < 3; ++c)
                    image.pixels[p + c] = float(100 + frame * 10 + .2 * x + .1 * y + nebula + noise(random));
                if (frame == 0 && x == 25)
                    for (int c = 0; c < 3; ++c) image.pixels[p + c] += 400;
                image.pixels[p + 3] = x < 5 ? 0 : 1;
            }
        const auto path = root / ("light-" + std::to_string(frame) + ".fits");
        require(FitsCodec().write(image, path).ok); inputs.push_back(path);
        sizes.push_back(fs::file_size(path)); modified.push_back(fs::last_write_time(path));
        hashes.push_back(fileSHA256(path));
    }
    DeepSkyWorkflowOptions options;
    options.developEnabled = true;
    options.stack.alignSimilarity = false; // Synthetic frames already share coordinates.
    options.quality.measureStars = false;
    options.quality.sampleSide = 96;
    options.develop.stellarBalance = false;
    options.develop.toneScale = 10; options.develop.whitePoint = 200;
    options.polynomial.columns = 12; options.polynomial.rows = 16;
    double previous = 0;
    bool sawConsumedWork = false;
    bool sawCombineStart = false, sawCombineEnd = false;
    auto result = DeepSkyWorkflow().run(inputs, root / "first", options,
        [&](const std::string& stage, double fraction, std::size_t step, std::size_t total) {
            require(fraction >= previous && fraction >= 0 && fraction <= 1); previous = fraction;
            if (stage == "stack-combine") {
                require(total == 128 && step <= total);
                sawCombineStart |= step == 0;
                sawCombineEnd |= step == total;
            }
            if (stage == "stack" || stage == "stack-combine") {
                std::size_t copies = 0;
                for (const auto& item : fs::recursive_directory_iterator(root / "first/.aligned-work"))
                    if (item.is_regular_file()) ++copies;
                // At most one additional frame exists during conversion, never
                // two whole sequences of aligned FITS and internal float data.
                require(copies <= inputs.size()+1);
            }
            if ((stage == "stack" || stage == "stack-combine") && fraction > .58 + .27*.82) {
                std::size_t cachedFrames = 0;
                for (const auto& item : fs::recursive_directory_iterator(root / "first/.aligned-work")) {
                    require(item.path().extension() != ".fits");
                    if (item.path().extension() == ".f32") ++cachedFrames;
                }
                // A bounded subset can now live only in RAM. Disk entries must
                // still be owned f32 files; mixed RAM/disk pixel completeness is
                // checked independently by RegisteredCacheTests.
                require(cachedFrames <= inputs.size());
                for (const auto& input : inputs) require(fs::exists(input));
                sawConsumedWork = true;
            }
        });
    if (!result.ok) throw std::runtime_error(result.errorCode + ": " + result.message);
    require(result.selectedCount == inputs.size() && previous == 1 && sawConsumedWork);
    require(sawCombineStart && sawCombineEnd);
    // The report is persistent scalar evidence, not a second copy of the
    // per-exposure temporal grids. Large sequences must not retain that storage.
    for (const auto& frame : result.frames) {
        require(frame.native.ok && frame.native.noise > 0);
        require(frame.native.luminance.empty() && frame.native.luminance.capacity() == 0);
        require(frame.native.coverage.empty() && frame.native.coverage.capacity() == 0);
    }
    require(result.cropX == 5 && result.cropY == 0 && result.cropWidth == 91 && result.cropHeight == 128);
    require(result.frames[0].rejectedHighSamples > 200);
    require(fs::exists(result.master) && fs::exists(result.backgroundMaster) && fs::exists(result.developed));
    require(fs::exists(result.rejectionLow) && fs::exists(result.rejectionHigh));
    require(!fs::exists(root / "first/.aligned-work"));
    require(!fs::exists(root / "first/stack-multiscale.fits"));
    bool cancelledAfterConsumption = false;
    const auto cancelled = DeepSkyWorkflow().run(inputs, root / "cancelled", options,
        [&](const std::string& stage, double fraction, std::size_t, std::size_t) {
            if (stage == "stack" && fraction > .7) {
                cancelledAfterConsumption = true;
                throw std::runtime_error("test cancellation during cache conversion");
            }
        });
    require(cancelledAfterConsumption && !cancelled.ok);
    require(!fs::exists(root / "cancelled/.aligned-work") && !fs::exists(root / "cancelled/stack-linear.fits"));
    const auto developed = ImageCodec().read(result.developed);
    require(developed.ok && developed.image.width == 91 && developed.image.height == 128);
    require(developed.image.sourceBitsPerChannel == 16);
    auto again = DeepSkyWorkflow().run(inputs, root / "second", options);
    require(again.ok && again.selectedCount == result.selectedCount && again.referenceIndex == result.referenceIndex);
    require(ImageCodec().read(again.developed).image.pixels == developed.image.pixels);
    auto finish = DeepSkyWorkflow().finishMaster(result.master, root / "finish", options);
    require(finish.ok && finish.masterReused && finish.frames.empty());
    require(ImageCodec().read(finish.developed).image.pixels == developed.image.pixels);
    require(!DeepSkyWorkflow().finishMaster(result.master, root / "finish", options).ok);
    {
        auto mask = ImageCodec().read(result.master).image;
        require(mask.channels == 4);
        const auto middle = (64 * mask.width + 48) * 4 + 3;
        mask.pixels[middle] = std::nextafter(1.0F, 0.0F);
        for (unsigned y = 0; y < mask.height; ++y)
            mask.pixels[(y * mask.width + 5) * 4 + 3] = 0.999F;
        const auto path = root / "rounded-coverage.fits";
        require(FitsCodec().write(mask, path).ok);
        const auto digest = fileSHA256(path);
        const auto rounded = DeepSkyWorkflow().finishMaster(path, root / "rounded-finish", options);
        require(rounded.ok && rounded.cropX == 6 && rounded.cropWidth == 90 && rounded.cropHeight == 128);
        require(fileSHA256(path) == digest);
    }
    require(!result.denoiseStretchLocked && !finish.denoiseStretchLocked);
    auto lockedOptions = options;
    lockedOptions.lockDenoiseStretch = true;
    lockedOptions.develop.toneScale = 0; lockedOptions.develop.whitePoint = 0;
    lockedOptions.develop.starExposure = 1; lockedOptions.develop.starColorCleanup = 0;
    lockedOptions.backgroundDenoiseStrength = 0;
    lockedOptions.polynomial.exclusions = {{48,64,15,12,25}};
    const auto lockedBefore = DeepSkyWorkflow().finishMaster(result.master, root / "locked-before", lockedOptions);
    lockedOptions.backgroundDenoiseStrength = .8;
    const auto lockedAfter = DeepSkyWorkflow().finishMaster(result.master, root / "locked-after", lockedOptions);
    require(lockedBefore.ok && lockedAfter.ok && lockedBefore.denoiseStretchLocked && lockedAfter.denoiseStretchLocked);
    require(lockedBefore.development.sky == lockedAfter.development.sky);
    require(lockedBefore.development.gains == lockedAfter.development.gains);
    require(lockedBefore.development.toneScale == lockedAfter.development.toneScale);
    require(lockedBefore.development.whitePoint == lockedAfter.development.whitePoint);
    require(lockedBefore.development.shadowNoise == lockedAfter.development.shadowNoise);
    require(fileSHA256(lockedBefore.backgroundMaster) == fileSHA256(lockedAfter.backgroundMaster));
    const auto lockedA = ImageCodec().read(lockedBefore.developed), lockedB = ImageCodec().read(lockedAfter.developed);
    require(lockedA.ok && lockedB.ok && lockedA.image.pixels != lockedB.image.pixels);
    for(unsigned y=60;y<=68;++y)for(unsigned x=39;x<=47;++x)for(unsigned c=0;c<4;++c) {
        const auto p=(std::size_t(y)*lockedA.image.width+x)*4+c;
        require(lockedA.image.pixels[p] == lockedB.image.pixels[p]);
    }
    // All enabled denoisers use the same earlier statistics, including NLM.
    lockedOptions.denoiseH = 2;
    lockedOptions.multiscale.luminance = .9;
    lockedOptions.multiscale.chroma = 1;
    const auto lockedAll = DeepSkyWorkflow().finishMaster(result.master, root / "locked-all", lockedOptions);
    require(lockedAll.ok && lockedAll.denoiseStretchLocked);
    require(lockedAll.development.sky == lockedBefore.development.sky);
    require(lockedAll.development.toneScale == lockedBefore.development.toneScale);
    require(lockedAll.development.shadowNoise == lockedBefore.development.shadowNoise);
    const auto lockedRun = DeepSkyWorkflow().run(inputs, root / "locked-run", lockedOptions);
    require(lockedRun.ok && lockedRun.denoiseStretchLocked && !lockedRun.masterReused);
    require(fileSHA256(lockedRun.developed) == fileSHA256(lockedAll.developed));
    // A successful development followed by a failed export is not a finished
    // image, and must not advertise verified finishing provenance to the App.
    for (bool reuse : {false, true}) {
        const auto directory = root / (reuse ? "locked-export-failure-reuse" : "locked-export-failure-run");
        auto failExport = [&](const std::string& stage, double, std::size_t, std::size_t) {
            if (stage == "develop") fs::create_directory(directory / "developed.tiff");
        };
        const auto failed = reuse
            ? DeepSkyWorkflow().finishMaster(result.master, directory, lockedOptions, failExport)
            : DeepSkyWorkflow().run(inputs, directory, lockedOptions, failExport);
        require(!failed.ok && failed.development.ok && !failed.denoiseStretchLocked);
    }
    auto unsupportedNoise = options;
    unsupportedNoise.stack.collectNoiseDiagnostic = true;
    unsupportedNoise.stack.frameNoiseVariances.assign(inputs.size(), 1);
    const auto noiseRun = DeepSkyWorkflow().run(inputs, root / "unsupported-noise", unsupportedNoise);
    const auto noiseFinish = DeepSkyWorkflow().finishMaster(result.master, root / "unsupported-finish", unsupportedNoise);
    require(!noiseRun.ok && noiseRun.errorCode == "ArgumentInvalid");
    require(!noiseFinish.ok && noiseFinish.errorCode == "ArgumentInvalid");
    require(!fs::exists(root / "unsupported-noise") && !fs::exists(root / "unsupported-finish"));
    auto backgroundOptions = options;
    // A diagnostic belongs to the scientific stack and must survive finish-only
    // replay with exactly the same crop/colour transform. Disable clipping here
    // so this nine-frame fixture has >=3 accepted samples in both halves.
    auto independentOptions = options;
    independentOptions.stack.method = StackMethod::SigmaClip;
    independentOptions.stack.sigma.medianMad = true;
    independentOptions.noiseModel = DeepSkyNoiseModel::IndependentLuminance;
    independentOptions.lockDenoiseStretch = true;
    independentOptions.stack.sigma.sigmaLow = 1000;
    independentOptions.stack.sigma.sigmaHigh = 1000;
    independentOptions.quality.overrides.assign(inputs.size(), FrameSelectionOverride::Keep);
    auto independent = DeepSkyWorkflow().run(inputs, root / "independent", independentOptions);
    if (!independent.ok) throw std::runtime_error(independent.errorCode + ": " + independent.message);
    require(independent.independentLuminanceNoise && independent.cropX == 5);
    require(fs::exists(independent.noiseReference) && fs::exists(independent.noiseReferenceManifest) && fs::exists(independent.noiseReferenceInputs));
    auto replay = DeepSkyWorkflow().finishMaster(independent.master, root / "independent-replay", independentOptions);
    if (!replay.ok) throw std::runtime_error(replay.errorCode + ": " + replay.message);
    require(replay.independentLuminanceNoise && replay.noiseReference == independent.noiseReference);
    require(independent.denoiseStretchLocked && replay.denoiseStretchLocked);
    require(fileSHA256(replay.developed) == fileSHA256(independent.developed));
    auto missing = DeepSkyWorkflow().finishMaster(result.master, root / "missing-noise", independentOptions);
    require(!missing.ok && missing.errorCode == "NoiseReferenceInvalid" && !fs::exists(root / "missing-noise"));
    auto incompatible = independentOptions; incompatible.denoiseH = 5;
    require(!DeepSkyWorkflow().run(inputs, root / "nlm-noise", incompatible).ok);
    require(!DeepSkyWorkflow().finishMaster(independent.master, root / "nlm-replay", incompatible).ok);
    require(!fs::exists(root / "nlm-noise") && !fs::exists(root / "nlm-replay"));
    for (const auto& path : {independent.master, independent.noiseReference, independent.noiseReferenceInputs, independent.noiseReferenceManifest}) {
        std::ifstream original(path, std::ios::binary);
        const std::string bytes{std::istreambuf_iterator<char>(original), {}};
        original.close();
        { std::ofstream changed(path, std::ios::binary | std::ios::app); changed << "tampered"; }
        const auto stale = DeepSkyWorkflow().finishMaster(independent.master, root / "stale-noise", independentOptions);
        require(!stale.ok && stale.errorCode == "NoiseReferenceInvalid" && !fs::exists(root / "stale-noise"));
        { std::ofstream restore(path, std::ios::binary); restore << bytes; }
    }
    backgroundOptions.backgroundDenoiseStrength = .8;
    backgroundOptions.denoiseH = 2;
    backgroundOptions.saveDenoiseStages = true;
    backgroundOptions.polynomial.exclusions = {{48,64,15,12,25}};
    auto backgroundFinish = DeepSkyWorkflow().finishMaster(result.master, root / "finish-background", backgroundOptions);
    require(backgroundFinish.ok && backgroundFinish.cropX == 5);
    require(fs::exists(root / "finish-background/stack-denoised.fits"));
    auto compactOptions = backgroundOptions;
    compactOptions.saveDenoiseStages = false;
    const auto compact = DeepSkyWorkflow().finishMaster(result.master, root / "finish-compact", compactOptions);
    require(compact.ok && compact.master == backgroundFinish.master);
    require(fileSHA256(compact.developed) == fileSHA256(backgroundFinish.developed));
    require(fileSHA256(compact.backgroundMaster) == fileSHA256(backgroundFinish.backgroundMaster));
    for (const auto* name : {"stack-denoised.fits", "stack-multiscale.fits", "stack-background-denoised.fits"})
        require(!fs::exists(root / "finish-compact" / name));
    const auto unfiltered = FitsCodec().read(root / "finish-background/stack-multiscale.fits");
    const auto filtered = FitsCodec().read(root / "finish-background/stack-background-denoised.fits");
    require(unfiltered.ok && filtered.ok);
    // Native source (48,64) becomes (43,64) after the nonzero coverage crop.
    for(unsigned y=60;y<=68;++y)for(unsigned x=39;x<=47;++x)for(unsigned c=0;c<4;++c) {
        const auto p=(std::size_t(y)*filtered.image.width+x)*4+c;
        require(unfiltered.image.pixels[p] == filtered.image.pixels[p]);
    }
    auto collision = DeepSkyWorkflow().run(inputs, root / "first", options);
    require(!collision.ok && collision.errorCode == "OutputExists");
    require(ImageCodec().read(result.developed).image.pixels == developed.image.pixels);
    options.analysisOnly = true;
    auto analysis = DeepSkyWorkflow().run(inputs, root / "analysis", options);
    require(analysis.ok && analysis.master.empty() && analysis.developed.empty());
    require(!fs::exists(root / "analysis/.aligned-work"));
    require(analysis.referenceIndex == result.referenceIndex && analysis.selectedCount == result.selectedCount);
    for (std::size_t i = 0; i < inputs.size(); ++i) {
        const auto& analyzed = analysis.frames[i];
        const auto& stacked = result.frames[i];
        require(analyzed.native.luminance.capacity() == 0 && analyzed.native.coverage.capacity() == 0);
        require(analyzed.registration.ok && analyzed.alignedCoverage == stacked.alignedCoverage);
        require(analyzed.assessment.comparedSamples == stacked.assessment.comparedSamples);
        require(analyzed.assessment.residualRms == stacked.assessment.residualRms);
        require(analyzed.assessment.positiveFraction == stacked.assessment.positiveFraction);
        require(analyzed.assessment.negativeFraction == stacked.assessment.negativeFraction);
        require(analyzed.assessment.reasons == stacked.assessment.reasons &&
                analyzed.assessment.warnings == stacked.assessment.warnings);
    }
    // Reusing native grids must still report an unusable light, and must
    // fail if a previously measured input is replaced before assessment.
    {
        auto partial = inputs;
        partial.back() = root / "invalid.fits";
        std::ofstream(partial.back()) << "bad FITS";
        const auto invalid = DeepSkyWorkflow().run(partial, root / "one-invalid", options);
        require(invalid.ok && invalid.selectedCount == partial.size() - 1);
        require(!invalid.frames.back().native.ok && !invalid.frames.back().assessment.usable &&
                !invalid.frames.back().errorCode.empty());
        partial.back() = root / "changed.fits";
        fs::copy_file(inputs.back(), partial.back());
        const auto changed = DeepSkyWorkflow().run(partial, root / "changed-after-measure", options,
            [&](const std::string& stage, double, std::size_t step, std::size_t) {
                if (stage == "align" && step == 1)
                    std::ofstream(partial.back(), std::ios::app) << "source changed";
            });
        require(!changed.ok && changed.errorCode == "InputChanged");
        require(!fs::exists(root / "changed-after-measure/.aligned-work"));
#ifndef _WIN32
        partial.back() = root / "linked.fits";
        fs::create_symlink(inputs.back(), partial.back());
        const auto retargeted = DeepSkyWorkflow().run(partial, root / "retargeted", options,
            [&](const std::string& stage, double, std::size_t step, std::size_t) {
                if (stage == "align" && step == 1) {
                    fs::remove(partial.back());
                    fs::create_symlink(inputs.front(), partial.back());
                }
            });
        require(!retargeted.ok && retargeted.errorCode == "InputChanged");
#endif
    }
    options.quality.overrides.assign(inputs.size(), FrameSelectionOverride::Reject);
    auto rejected = DeepSkyWorkflow().run(inputs, root / "rejected", options);
    require(!rejected.ok && rejected.errorCode == "SelectionNeedsReview" && rejected.frames.size() == inputs.size());
    require(!fs::exists(root / "rejected/.aligned-work"));
    require(!fs::exists(root / "rejected/stack-linear.fits"));
    options.quality.overrides.clear();
    options.stack.alignSimilarity = true;
    options.stack.registration.minimumMatches = 10000;
    const auto badRegistration = DeepSkyWorkflow().run(inputs, root / "bad-registration", options);
    require(!badRegistration.ok && badRegistration.errorCode == "SelectionNeedsReview");
    require(badRegistration.selectedCount == 1);
    for (std::size_t i = 0; i < inputs.size(); ++i)
        if (i != badRegistration.referenceIndex)
            require(badRegistration.frames[i].errorCode == "RegistrationRejected" && !badRegistration.frames[i].assessment.usable);
    require(!fs::exists(root / "bad-registration/.aligned-work"));
    for (std::size_t i = 0; i < inputs.size(); ++i) {
        require(fs::file_size(inputs[i]) == sizes[i] && fs::last_write_time(inputs[i]) == modified[i]);
        require(fileSHA256(inputs[i]) == hashes[i]);
    }
}
