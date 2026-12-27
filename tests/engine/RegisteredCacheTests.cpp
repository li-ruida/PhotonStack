#include "../../engine/src/RegisteredStackCache.hpp"
#include "../../engine/src/Registration/BandRenderer.hpp"
#include "photonstack/SequenceQualityAnalyzer.hpp"
#include <chrono>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <utility>
using namespace photonstack;
namespace fs = std::filesystem;
void require(bool ok) { if (!ok) throw std::runtime_error("Registered RAM cache regression"); }
void equal(const ImageBuffer& a, const ImageBuffer& b) {
    require(a.width == b.width && a.height == b.height && a.channels == b.channels && a.pixels.size() == b.pixels.size());
    require(a.pixels.empty() || std::memcmp(a.pixels.data(), b.pixels.data(), a.pixels.size()*sizeof(float)) == 0);
}
void registeredBands(const fs::path& root) {
    using Writer = storage::SpillWriter;
    ImageBuffer image;
    image.width = 803;
    image.height = 537;
    image.pixels.resize(image.sampleCount());
    for (std::size_t p = 0; p < image.pixelCount(); ++p) {
        for (unsigned c = 0; c < 3; ++c) image.pixels[4*p+c] = float((p*19+c*11)%3001) / 134.F;
        image.pixels[4*p+3] = p % 57 ? 1.F : .67F;
    }
    const SimilarityTransform transform{1.04F, .021F, 4.2F, -5.25F};
    const auto mode = RegistrationInterpolation::Bicubic;
    const auto full = Registration(mode, ComputeBackend::CPU).applySimilarity(image, transform);
    const auto path = root / "rows";
    Writer writer(4 * image.width * 7, true);
    detail::RegisteredFrame dense, packed;
    require(detail::writeRegisteredFrame(path, full, true, dense, true).ok);
    SequenceQualityAnalyzer analyzer;
    SequenceQualityOptions options;
    options.sampleSide = 191;
    options.measureStars = false;
    const auto expected = analyzer.sample(full, options);
    const auto actual = analyzer.sample(image, options, [&](const RegistrationPixelGrid& grid) {
        ImageBuffer sampled;
        const auto status = detail::writeRegisteredBands(path, image.width, image.height, true, packed, writer,
            image.sampleCount() * sizeof(float), [](auto) { return true; }, [&](const auto& sink) {
                return detail::renderRegistrationBands(image, transform, mode, ComputeBackend::CPU, sink);
            }, &grid, &sampled);
        require(status == Writer::BandResult::Stored && packed.packed && !fs::exists(path));
        return sampled;
    });
    require(expected.ok && actual.ok && expected.luminance == actual.luminance && expected.coverage == actual.coverage &&
            expected.noise == actual.noise && expected.sky == actual.sky && expected.validFraction == actual.validFraction);
    require(packed.background == dense.background);
    auto restored = image;
    require(packed.packed->restore(restored.pixels));
    equal(full, restored);
    const auto original = packed.packed;
    for (bool stop : {false, true}) {
        // Coverage misses every coarse grid location. Fall back to the dense
        // scan without publishing a file, reservation or partial metadata.
        std::fill(image.pixels.begin(), image.pixels.end(), 0.F);
        image.pixels[7] = 1.F;
        const auto status = detail::writeRegisteredBands(path, image.width, image.height, true, packed, writer, 0,
            [](auto) { require(false); return false; }, [&](const auto& sink) {
                if (stop) {
                    require(sink({image.pixels.data(), image.width * 4 * 10}));
                    return false;
                }
                return sink(image.pixels);
            }, nullptr, nullptr);
        require(status == Writer::BandResult::Declined && !fs::exists(path) && packed.packed == original);
    }
}

int main() {
    const auto root = fs::temp_directory_path()/ ("photonstack-ram-cache-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::create_directories(root);
    struct Cleanup { fs::path p; ~Cleanup() {std::error_code e;fs::remove_all(p,e);} } cleanup{root};
    registeredBands(root);
    std::vector<fs::path> diskPaths, mixedPaths;
    std::vector<detail::RegisteredFrame> disk, mixed;
    for (unsigned f=0; f<19; ++f) {
        ImageBuffer image; image.width=131; image.height=83; image.pixels.resize(image.sampleCount());
        for (std::size_t p=0;p<image.pixelCount();++p) {
            for (unsigned c=0;c<3;++c) image.pixels[p*4+c] = float((p*71+f*43+c*91)%500)*.1f - 10.f;
            image.pixels[p*4+3] = p%19==0 ? 0.f : f%3==0 ? .3f : 1.f;
        }
        detail::RegisteredFrame a,b;
        diskPaths.push_back(root/("disk"+std::to_string(f)));
        mixedPaths.push_back(root/("mixed"+std::to_string(f)));
        require(detail::writeRegisteredFrame(diskPaths.back(),image,true,a).ok);
        const auto* allocation = image.pixels.data();
        require(detail::writeRegisteredFrame(mixedPaths.back(),std::move(image),true,b,f%2==0).ok);
        require(bool(b.resident)==(f%2==0));
        require((b.resident ? b.resident->data() : image.pixels.data()) == allocation);
        require(fs::exists(mixedPaths.back())==(f%2!=0));
        disk.push_back(a);mixed.push_back(b);
    }
    for (auto method : {StackMethod::Median,StackMethod::SigmaClip,StackMethod::WinsorizedSigmaClip,StackMethod::PercentileClip}) {
        StackOptions o; o.method=method; o.normalizeBackground=true; o.collectRejectionMaps=true;
        o.combineTileBytes=19*4*sizeof(float)*17; // cross-row and short final tiles
        o.combineWorkers=3;
        for (unsigned i=0;i<19;++i) o.frameWeights.push_back(float(i%5+1));
        if(method==StackMethod::SigmaClip) {
            o.sigma.medianMad=true;o.collectNoiseDiagnostic=true;o.collectAcceptedWeights=true;
            for(unsigned i=0;i<19;++i) {o.frameNoiseVariances.push_back(i%7+1);o.acceptedGroups.push_back(i%2);}
        }
        auto a=detail::combineRegisteredFrames(diskPaths,disk,o),b=detail::combineRegisteredFrames(mixedPaths,mixed,o);
        require(a.ok&&b.ok);equal(a.image,b.image);equal(a.rejectionLow,b.rejectionLow);equal(a.rejectionHigh,b.rejectionHigh);
        equal(a.noiseDiagnostic,b.noiseDiagnostic);equal(a.acceptedWeights,b.acceptedWeights);
        for(unsigned g=0;g<2;++g) {equal(a.acceptedGroupImages[g],b.acceptedGroupImages[g]);equal(a.acceptedGroupWeights[g],b.acceptedGroupWeights[g]);}
        require(a.comparedSamples==b.comparedSamples&&a.rejectedLowSamples==b.rejectedLowSamples&&a.rejectedHighSamples==b.rejectedHighSamples);
        o.progress=[](const auto& p){if(p.stage==StackProgressStage::Combining&&p.row>0) throw std::runtime_error("cancel");};
        bool cancelled=false;try{detail::combineRegisteredFrames(mixedPaths,mixed,o);}catch(const std::runtime_error& e){cancelled=std::string(e.what())=="cancel";} require(cancelled);
    }
    // Mixed RAM and disk frames with a partial-coverage pixel. The global
    // pedestal follows exposure weights even when a local frame is missing.
    std::vector<detail::RegisteredFrame> skies(3);
    std::vector<fs::path> paths;
    for (unsigned f = 0; f < 3; ++f) {
        ImageBuffer image;
        image.width = image.height = 8;
        image.pixels.resize(image.sampleCount());
        for (unsigned i = 0; i < 64; ++i) {
            for (unsigned c = 0; c < 3; ++c)
                image.pixels[4*i+c] = 100 + (c+1)*f*8 + (i == 6 ? 20 : 0);
            image.pixels[4*i+3] = (i == 0 && f == 2) ? 0 : 1;
        }
        paths.push_back(root/("sky"+std::to_string(f)));
        require(detail::writeRegisteredFrame(paths.back(),image,true,skies[f],f != 1).ok);
    }
    StackOptions normalized;
    normalized.method = StackMethod::WinsorizedSigmaClip;
    normalized.normalizeBackground = normalized.ensembleBackground = true;
    normalized.frameWeights = {1,1,2};
    auto combined = detail::combineRegisteredFrames(paths, skies, normalized);
    require(combined.ok && combined.image.pixels[3] == .5F);
    for (unsigned c = 0; c < 3; ++c) {
        require(combined.image.pixels[c] == 100 + (c+1)*10);
        require(combined.image.pixels[6*4+c] == 120 + (c+1)*10);
    }
    // Real mosaics can have fractional coverage throughout. Blank
    // panels must not bias the ensemble pedestal in either cache path.
    std::vector<detail::RegisteredFrame> partial(3);
    std::vector<fs::path> partialPaths;
    for (unsigned f = 0; f < 3; ++f) {
        ImageBuffer image;
        image.width = image.height = 8;
        image.pixels.resize(image.sampleCount());
        for (unsigned i = 0; i < 64; ++i) {
            for (unsigned c = 0; c < 3; ++c) image.pixels[4*i+c] = 50 + f*40 + c*2;
            image.pixels[4*i+3] = f == 0 || (i == 0 && f == 2) ? 0 : .5F;
        }
        partialPaths.push_back(root/("partial"+std::to_string(f)));
        require(detail::writeRegisteredFrame(partialPaths.back(),image,true,partial[f],f != 1).ok);
    }
    normalized.frameWeights = {1,1,1};
    auto panel = detail::combineRegisteredFrames(partialPaths, partial, normalized);
    require(panel.ok);
    for (unsigned c = 0; c < 3; ++c) {
        require(panel.image.pixels[c] == 110 + c*2);
        require(panel.image.pixels[4+c] == 110 + c*2);
    }
    StackOptions one;one.method=StackMethod::Median;
    const auto a=detail::combineRegisteredFrames({diskPaths[0]},{disk[0]},one);
    const auto b=detail::combineRegisteredFrames({mixedPaths[0]},{mixed[0]},one);
    require(a.ok&&b.ok);equal(a.image,b.image);
    std::cout<<"RAM/disk mixed-cache, weighted rejection, normalization, groups, short tiles and cancellation exact\n";
}
