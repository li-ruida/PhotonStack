#include "photonstack/DeepSkyWorkflow.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/StageProfile.hpp"
#include "photonstack/WorkingMemory.hpp"
#include "photonstack/ParallelRanges.hpp"
#include "../../engine/src/DeepSkyAnalysisCache.hpp"
#include <chrono>
#include <cmath>
#include <fstream>
#include <iostream>
#include <random>
#include <source_location>
#include <stdexcept>

using namespace photonstack;
namespace fs = std::filesystem;
void require(bool ok, const std::source_location where = std::source_location::current()) {
    if (!ok) throw std::runtime_error("Analysis-cache check at line " + std::to_string(where.line()));
}
void sameEvidence(const DeepSkyWorkflowResult& a, const DeepSkyWorkflowResult& b) {
    require(a.ok && b.ok && a.referenceIndex == b.referenceIndex && a.selectedCount == b.selectedCount);
    require(a.frames.size() == b.frames.size());
    for (std::size_t i=0;i<a.frames.size();++i) {
        const auto& x=a.frames[i]; const auto& y=b.frames[i];
        require(x.input == y.input && x.sha256 == y.sha256 && x.reference == y.reference);
        require(x.native.sky == y.native.sky && x.native.noise == y.native.noise &&
            x.native.starCount == y.native.starCount && x.native.starShapeCount == y.native.starShapeCount &&
            x.native.medianFwhm == y.native.medianFwhm && x.native.medianEccentricity == y.native.medianEccentricity);
        require(x.registration.matches == y.registration.matches && x.registration.transform.dx == y.registration.transform.dx &&
            x.registration.transform.dy == y.registration.transform.dy && x.registration.transform.scale == y.registration.transform.scale &&
            x.registration.affine.a == y.registration.affine.a && x.registration.affine.dx == y.registration.affine.dx &&
            x.registration.centroidRefinementPairs == y.registration.centroidRefinementPairs);
        require(x.assessment.selected == y.assessment.selected && x.assessment.reasons == y.assessment.reasons &&
            x.assessment.warnings == y.assessment.warnings && x.assessment.residualRms == y.assessment.residualRms &&
            x.assessment.positiveFraction == y.assessment.positiveFraction && x.assessment.negativeFraction == y.assessment.negativeFraction &&
            x.assessment.comparedSamples == y.assessment.comparedSamples && x.assessment.trails.size() == y.assessment.trails.size());
        require(x.errorCode == y.errorCode && x.message == y.message && x.alignedCoverage == y.alignedCoverage);
    }
}
void sameMaster(const DeepSkyWorkflowResult& a, const DeepSkyWorkflowResult& b) {
    FitsDecodeOptions decode; decode.mode=FitsDecodeMode::Scientific;
    const auto x=FitsCodec().read(a.master,decode),y=FitsCodec().read(b.master,decode);
    require(x.ok && y.ok && x.image.width==y.image.width && x.image.height==y.image.height && x.image.pixels==y.image.pixels);
}
void checkStreamingGuards(const fs::path& root, const std::vector<fs::path>& inputs, DeepSkyWorkflowOptions options) {
    std::vector<fs::path> cfa;
    for (const auto& input : inputs) {
        cfa.push_back(root / ("bayer-" + input.filename().string()));
        fs::copy_file(input, cfa.back());
        std::fstream file(cfa.back(), std::ios::binary | std::ios::in | std::ios::out);
        std::string end(80, ' ');
        while (file.read(end.data(), 80) && !end.starts_with("END     ")) {}
        require(bool(file));
        file.seekp(-80, std::ios::cur);
        std::string card = "BAYERPAT= 'RGGB'";
        card.resize(80, ' ');
        file.write(card.data(), 80);
        file.write(end.data(), 80);
        require(bool(file));
    }
    // Serial scheduling prevents decoded-frame retention. Every selected
    // frame must be read once more after the registration pass.
    options.analysisOnly = false;
    options.analysisWorkers = 1;
    options.stack.method = StackMethod::Average;
    options.stack.collectRejectionMaps = false;
    options.stack.fitsDemosaic = FitsDemosaic::MalvarGuarded;
    detail::StageProfile profile;
    DeepSkyWorkflowResult cold;
    {
        const detail::StageScope scope({&profile, detail::Stage::Other});
        cold = DeepSkyWorkflow().run(cfa, root / "guard-cold", options);
    }
    require(cold.ok && !cold.analysisCache.empty());
    require(profile.io.repeatReads >= cfa.size() + cold.selectedCount);
    require(profile.io.guardHits == (profile.resources.analysisReserved ? profile.io.repeatReads.load() : 0));
    // A cache-only start has no guard records and must reconstruct the same image.
    options.analysisCache = cold.analysisCache;
    const auto warm = DeepSkyWorkflow().run(cfa, root / "guard-warm", options);
    require(warm.analysisReused);
    sameEvidence(cold, warm);
    sameMaster(cold, warm);
}
int main() {
    const auto root=fs::temp_directory_path()/("photonstack-analysis-cache-test-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::create_directory(root);
    struct Cleanup {fs::path path;~Cleanup(){std::error_code e;fs::remove_all(path,e);}} cleanup{root};
    std::vector<fs::path> inputs; std::vector<std::string> originals;
    for (unsigned frame=0;frame<6;++frame) {
        ImageBuffer image;image.width=131;image.height=119;image.channels=1;
        image.pixels.assign(image.sampleCount(),100+frame);
        std::mt19937 rng(51);
        for(unsigned k=0;k<42;++k) {
            const double x=10+rng()%106,y=10+rng()%95;
            const double angle=.003*frame,scale=1+.002*frame;
            const double cx=65+scale*(std::cos(angle)*(x-65)-std::sin(angle)*(y-59))+.37*frame;
            const double cy=59+scale*(std::sin(angle)*(x-65)+std::cos(angle)*(y-59))+.23*frame;
            for(int py=int(cy)-4;py<=int(cy)+4;++py) for(int px=int(cx)-4;px<=int(cx)+4;++px) {
                const double dx=px-cx,dy=py-cy;
                image.pixels[py*image.width+px]+=float((100+k)*std::exp(-(dx*dx+dy*dy)/3.));
            }
        }
        inputs.push_back(root/("light-"+std::to_string(frame)+".fits"));
        require(FitsCodec().write(image,inputs.back()).ok);originals.push_back(fileSHA256(inputs.back()));
    }
    DeepSkyWorkflowOptions o;o.analysisOnly=true;o.gpuAcceleration=false;o.computeBackend=ComputeBackend::CPU;
    o.analysisWorkers=1;o.quality.sampleSide=32;o.stack.registration.minimumMatches=4;
    o.stack.registration.collectAlignmentStars=true;
    o.background=DeepSkyBackground::None;o.multiscale.luminance=0;o.multiscale.chroma=0;o.alignChannels=false;
    o.cropCoverage=0;o.develop.stellarBalance=false;o.quality.applySelection=false;
    checkStreamingGuards(root, inputs, o);
    const auto started=std::chrono::steady_clock::now();
    const auto initial=DeepSkyWorkflow().run(inputs,root/"analysis",o);
    require(initial.ok && initial.analysisCacheStatus=="written" && !initial.analysisCache.empty());
    require(fs::exists(initial.analysisCache.string()+".sha256"));
    bool nontrivialWarp=false;
    for(const auto& f:initial.frames)nontrivialWarp|=std::abs(f.registration.transform.rotationRadians)>.002 && std::abs(f.registration.transform.scale-1)>.002;
    require(nontrivialWarp && o.stack.interpolation==RegistrationInterpolation::Bicubic);
    o.analysisCache=initial.analysisCache;
    {
        // The decoder policy is derived at runtime. It must invalidate a
        // cached measurement even when the recipe and source bytes agree.
        auto raw = o.stack.raw;
        raw.useGPU = false;
        const auto original = detail::analysisFingerprint(o, initial.plan, raw, initial.frames, {});
        const auto fingerprint = [&](const DeepSkyWorkflowOptions& options) {
            return detail::analysisFingerprint(options, initial.plan, raw, initial.frames, {});
        };
        auto downstream = o;
        downstream.develop.brightness = 1.5;
        downstream.background = DeepSkyBackground::Grid;
        downstream.saveDenoiseStages = true;
        downstream.stack.method = StackMethod::Average;
        downstream.quality.applySelection = true;
        downstream.quality.measureTrails = !o.quality.measureTrails;
        downstream.quality.minimumTemporalPeers += 1;
        downstream.quality.overrides.assign(inputs.size(), FrameSelectionOverride::Reject);
        require(fingerprint(downstream) == original);
        auto changed = o;
        changed.referenceIndex = 0;
        require(fingerprint(changed) != original);
        changed = o; changed.quality.sampleSide++;
        require(fingerprint(changed) != original);
        changed = o; changed.quality.measureStars = !o.quality.measureStars;
        require(fingerprint(changed) != original);
        changed = o; changed.stack.cfaInterpolationGains[0] = 1.25F;
        require(fingerprint(changed) != original);
        changed = o; changed.stack.registration.starDetection.robustStatistics = !o.stack.registration.starDetection.robustStatistics;
        require(fingerprint(changed) != original);
        changed = o; changed.stack.registration.collectAlignmentStars = false;
        require(fingerprint(changed) != original);
        changed = o; changed.stack.raw.exposureBias = .25F;
        require(fingerprint(changed) != original);
        changed = o; changed.biases = {inputs.front()};
        const auto bias = fingerprint(changed);
        changed.darks.swap(changed.biases);
        require(bias != original && fingerprint(changed) != bias);
        auto plan = initial.plan;
        plan.backend = ComputeBackend::Automatic;
        require(detail::analysisFingerprint(o, plan, raw, initial.frames, {}) != original);
        raw.suppressSharpening = true;
        require(detail::analysisFingerprint(o, initial.plan, raw, initial.frames, {}) != original);

        // A misleading RAW extension on a symlink must not change how the
        // canonical FITS target is decoded or whether its cache can be used.
        std::vector<fs::path> aliases;
        for (std::size_t i = 0; i < inputs.size(); ++i) {
            aliases.push_back(root / ("alias-" + std::to_string(i) + ".NEF"));
            fs::create_symlink(inputs[i], aliases.back());
        }
        const auto linked = DeepSkyWorkflow().run(aliases, root / "alias-hit", o);
        require(linked.analysisReused);
        sameEvidence(initial, linked);
    }
    unsigned measures=0,aligns=0,reuses=0,selectedRenders=0;
    const auto progress=[&](const std::string& stage,double,std::size_t,std::size_t){
        measures+=stage=="measure";aligns+=stage=="align";reuses+=stage=="analysis-cache-reuse";selectedRenders+=stage=="align-selected";
    };
    const auto replay=DeepSkyWorkflow().run(inputs,root/"analysis-hit",o,progress);
    require(replay.analysisReused && measures==0 && aligns==0 && reuses==1);sameEvidence(initial,replay);
    // Current decisions must replace old decisions even when the selected reference
    // itself is rejected. Original input order and every frame's evidence survive.
    o.quality.overrides.assign(6,FrameSelectionOverride::Automatic);
    o.quality.overrides[initial.referenceIndex]=FrameSelectionOverride::Reject;
    const auto other=(initial.referenceIndex+1)%6;o.quality.overrides[other]=FrameSelectionOverride::Reject;
    o.quality.maximumEccentricity=.2;o.quality.minimumKeptFraction=0;
    const auto decided=DeepSkyWorkflow().run(inputs,root/"decided",o,progress);
    auto cold=o;cold.analysisCache.clear();
    const auto fresh=DeepSkyWorkflow().run(inputs,root/"decided-cold",cold);
    require(decided.analysisReused && decided.selectedCount==4 && !decided.frames[initial.referenceIndex].assessment.selected);
    sameEvidence(decided,fresh);
    o.analysisOnly=false;cold.analysisOnly=false;
    for (const auto method : {StackMethod::WinsorizedSigmaClip,StackMethod::Average}) {
        o.stack.method=method;cold.stack.method=method;
        o.stack.collectRejectionMaps=method!=StackMethod::Average;cold.stack.collectRejectionMaps=o.stack.collectRejectionMaps;
        const auto suffix=method==StackMethod::Average?"stream":"robust";
        selectedRenders=0;
        const auto hit=DeepSkyWorkflow().run(inputs,root/(std::string(suffix)+"-hit"),o,progress);
        const auto miss=DeepSkyWorkflow().run(inputs,root/(std::string(suffix)+"-cold"),cold);
        if (!hit.ok || !miss.ok) std::cerr << suffix << " hit=" << hit.errorCode << ":" << hit.message << " cold=" << miss.errorCode << ":" << miss.message << "\n";
        require(hit.ok && miss.ok && hit.analysisReused && hit.selectedCount==4 && measures==0 && aligns==0);
        if(method==StackMethod::WinsorizedSigmaClip) {
            require(selectedRenders==4);
            auto parallelOptions=o;parallelOptions.analysisWorkers=4;
            detail::StageProfile profile;
            DeepSkyWorkflowResult parallel;
            const auto budget=detail::optionalMemoryBudget();
            const auto caller=std::this_thread::get_id();
            std::vector<std::size_t> renderSteps;
            {
                const detail::StageScope scope({&profile,detail::Stage::Other});
                parallel=DeepSkyWorkflow().run(inputs,root/"robust-parallel-hit",parallelOptions,
                    [&](const std::string& stage,double,std::size_t step,std::size_t total) {
                        require(std::this_thread::get_id()==caller);
                        if(stage=="align-selected") { require(total==4);renderSteps.push_back(step); }
                    });
            }
            require(parallel.analysisReused && profile.activeFrames==0 && profile.analysisPeak>=1 && profile.analysisPeak<=4);
            if(budget>=(2ULL<<30) && detail::hardwareWorkerLimit()>1)require(profile.analysisPeak>1);
            require(renderSteps==std::vector<std::size_t>({1,2,3,4}));
            sameEvidence(hit,parallel);sameMaster(hit,parallel);
            std::cout<<"warm retained-frame parallel peak="<<profile.analysisPeak<<"; serial/parallel master and evidence identical\n";
        }
        sameEvidence(hit,miss);sameMaster(hit,miss);
        require(!miss.analysisCache.empty());
    }
    o.analysisOnly=true;
    // Changed measurement/registration options and reordered inputs must miss.
    auto changed=o;changed.stack.registration.matchTolerance+=.1F;
    auto fallback=DeepSkyWorkflow().run(inputs,root/"settings-miss",changed);
    require(fallback.ok && !fallback.analysisReused && fallback.analysisCacheStatus=="miss");
    auto reordered=inputs;std::swap(reordered[0],reordered[1]);
    fallback=DeepSkyWorkflow().run(reordered,root/"order-miss",o);
    require(fallback.ok && !fallback.analysisReused);
    // Same-size source modification with its mtime restored still invalidates via SHA.
    const auto originalTime=fs::last_write_time(inputs[0]);
    {std::fstream f(inputs[0],std::ios::in|std::ios::out|std::ios::binary);f.seekg(-1,std::ios::end);char c;f.get(c);f.seekp(-1,std::ios::end);f.put(c^1);}
    fs::last_write_time(inputs[0],originalTime);
    fallback=DeepSkyWorkflow().run(inputs,root/"source-miss",o);
    require(fallback.ok && !fallback.analysisReused && fallback.analysisCacheStatus=="miss");
    {std::fstream f(inputs[0],std::ios::in|std::ios::out|std::ios::binary);f.seekg(-1,std::ios::end);char c;f.get(c);f.seekp(-1,std::ios::end);f.put(c^1);}
    fs::last_write_time(inputs[0],originalTime);
    // A corrupted payload and a forged-valid checksum with an enormous count
    // both reject before allocating attacker-controlled arrays.
    auto copyCache=[&](const char* name){const auto p=root/name;fs::copy_file(initial.analysisCache,p);fs::copy_file(initial.analysisCache.string()+".sha256",p.string()+".sha256");return p;};
    changed=o;changed.analysisCache=copyCache("damaged.bin");
    {std::fstream f(changed.analysisCache,std::ios::in|std::ios::out|std::ios::binary);f.put('x');}
    fallback=DeepSkyWorkflow().run(inputs,root/"damaged-miss",changed);
    require(fallback.ok && !fallback.analysisReused && fallback.analysisCacheMessage.find("checksum")!=std::string::npos);
    changed.analysisCache=copyCache("forged.bin");
    {std::fstream f(changed.analysisCache,std::ios::in|std::ios::out|std::ios::binary);
        for(int i=0;i<2;++i){std::uint32_t n;f.read(reinterpret_cast<char*>(&n),4);f.seekg(n,std::ios::cur);}
        const auto offset=f.tellg();f.seekp(offset);const std::size_t huge=std::numeric_limits<std::size_t>::max();f.write(reinterpret_cast<const char*>(&huge),sizeof(huge));}
    {std::ofstream receipt(changed.analysisCache.string()+".sha256");receipt<<fileSHA256(changed.analysisCache)<<'\n';}
    fallback=DeepSkyWorkflow().run(inputs,root/"forged-miss",changed);
    require(fallback.ok && !fallback.analysisReused);
    changed.analysisCache=copyCache("nan.bin");
    {std::fstream f(changed.analysisCache,std::ios::in|std::ios::out|std::ios::binary);
        for(int i=0;i<2;++i){std::uint32_t n;f.read(reinterpret_cast<char*>(&n),4);f.seekg(n,std::ios::cur);}
        const auto offset=f.tellg()+std::streamoff(2*sizeof(std::size_t)+1+4*sizeof(std::uint32_t));
        f.seekp(offset);const double nan=std::numeric_limits<double>::quiet_NaN();f.write(reinterpret_cast<const char*>(&nan),sizeof(nan));}
    {std::ofstream receipt(changed.analysisCache.string()+".sha256");receipt<<fileSHA256(changed.analysisCache)<<'\n';}
    fallback=DeepSkyWorkflow().run(inputs,root/"nan-miss",changed);
    require(fallback.ok && !fallback.analysisReused);
    // Both the affine and no-alignment branches keep their original evidence.
    for (int mode=0;mode<2;++mode) {
        changed=o;changed.analysisCache.clear();changed.stack.alignSimilarity=false;changed.stack.alignAffine=mode==1;
        const auto baseline=DeepSkyWorkflow().run(inputs,root/("mode-cold-"+std::to_string(mode)),changed);
        require(baseline.ok && !baseline.analysisCache.empty());changed.analysisCache=baseline.analysisCache;
        const auto cached=DeepSkyWorkflow().run(inputs,root/("mode-hit-"+std::to_string(mode)),changed);
        require(cached.analysisReused);sameEvidence(baseline,cached);
    }
    // Calibration bytes participate in identity even if file size/mtime do not change.
    ImageBuffer bias;bias.width=131;bias.height=119;bias.channels=1;bias.pixels.assign(bias.sampleCount(),1);
    const auto calibrationPath=root/"bias.fits";require(FitsCodec().write(bias,calibrationPath).ok);
    changed=o;changed.analysisCache.clear();changed.biases={calibrationPath};
    const auto calibrated=DeepSkyWorkflow().run(inputs,root/"calibrated",changed);
    require(calibrated.ok && !calibrated.analysisCache.empty());changed.analysisCache=calibrated.analysisCache;
    const auto calibratedHit=DeepSkyWorkflow().run(inputs,root/"calibrated-hit",changed);
    require(calibratedHit.analysisReused);sameEvidence(calibrated,calibratedHit);
    const auto calibrationTime=fs::last_write_time(calibrationPath);
    {std::fstream f(calibrationPath,std::ios::in|std::ios::out|std::ios::binary);f.seekg(-1,std::ios::end);char c;f.get(c);f.seekp(-1,std::ios::end);f.put(c^1);}
    fs::last_write_time(calibrationPath,calibrationTime);
    fallback=DeepSkyWorkflow().run(inputs,root/"calibration-miss",changed);
    require(fallback.ok && !fallback.analysisReused && fallback.analysisCacheStatus=="miss");
    // Unsupported distortion mode is explicit; it must not silently consume a
    // similarity cache even if an input list happens to be identical.
    changed=o;changed.stack.alignSimilarity=false;changed.stack.alignDistortion=true;
    fallback=DeepSkyWorkflow().run(inputs,root/"unsupported",changed);
    require(!fallback.analysisReused && fallback.analysisCacheStatus=="unsupported" && fallback.analysisCache.empty());
    // Cancellation/source mutation after the reuse notification cannot publish a result.
    bool modified=false;
    const auto mutation=DeepSkyWorkflow().run(inputs,root/"mid-run-change",o,[&](const std::string& stage,double,std::size_t,std::size_t){
        if(stage=="analysis-cache-reuse") {fs::last_write_time(inputs[0],originalTime+std::chrono::seconds(1));modified=true;}
    });
    require(modified && !mutation.ok && mutation.errorCode=="InputChanged");fs::last_write_time(inputs[0],originalTime);
    for(std::size_t i=0;i<inputs.size();++i)require(fileSHA256(inputs[i])==originals[i]);
    std::cout<<"analysis-cache: replay/selection/reference exclusion/robust+stream master identity/settings/order/source/checksum/bounds/NaN/mid-run identity PASS; seconds="
        <<std::chrono::duration<double>(std::chrono::steady_clock::now()-started).count()<<'\n';
}
