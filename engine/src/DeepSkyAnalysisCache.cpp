#include "DeepSkyAnalysisCache.hpp"
#ifdef PHOTONSTACK_CMAKE_BUILD
#include "photonstack/AnalysisIdentity.hpp"
#endif
#include "photonstack/DeepSkyRecipe.hpp"
#include "photonstack/FileDigest.hpp"
#include <algorithm>
#include <bit>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <limits>
#include <locale>
#include <sstream>
#include <stdexcept>
#include <type_traits>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

namespace photonstack::detail {
namespace {
namespace fs = std::filesystem;
void check(bool value, const char* message = "Invalid analysis cache");
const std::string& engineIdentity() {
#ifdef PHOTONSTACK_ANALYSIS_ID
    static const std::string identity = PHOTONSTACK_ANALYSIS_ID;
#else
    // SwiftPM does not provide CMake's source fingerprint. Binding to the exact
    // host executable also detects a rebuilt bridge with the same app version.
    static const std::string identity = [] {
#ifdef __APPLE__
        std::uint32_t count = 0; _NSGetExecutablePath(nullptr, &count);
        check(count > 0 && count < (1U << 20));
        std::vector<char> path(count); check(_NSGetExecutablePath(path.data(), &count) == 0);
        return fileSHA256(fs::canonical(path.data()));
#else
        return fileSHA256(fs::canonical("/proc/self/exe"));
#endif
    }();
#endif
    return identity;
}
constexpr std::uint64_t maxBytes = 768ULL << 20;
constexpr std::size_t maxGrid = 512 * 512, maxStars = 100000, maxText = 16384;
void check(bool value, const char* message) {
    if (!value) throw std::runtime_error(message);
}
struct Writer {
    std::ofstream stream;
    explicit Writer(const fs::path& path) : stream(path, std::ios::binary | std::ios::trunc) { check(bool(stream)); }
    template<class T> void value(const T& v) requires std::is_arithmetic_v<T> {
        if constexpr (std::is_same_v<T, bool>) { const std::uint8_t b = v; value(b); }
        else {
            if constexpr (std::is_floating_point_v<T>) check(std::isfinite(v));
            stream.write(reinterpret_cast<const char*>(&v), sizeof(v)); check(bool(stream));
        }
    }
    void value(const std::string& s) { check(s.size() <= maxText); value(std::uint32_t(s.size())); stream.write(s.data(), s.size()); check(bool(stream)); }
    template<class T> void vector(const std::vector<T>& v, std::size_t limit) {
        static_assert(std::is_trivially_copyable_v<T>);
        check(v.size() <= limit); value(std::uint32_t(v.size()));
        stream.write(reinterpret_cast<const char*>(v.data()), v.size() * sizeof(T)); check(bool(stream));
    }
    template<class... T> void operator()(const T&... v) { (value(v), ...); }
};
struct Reader {
    std::ifstream stream;
    std::uint64_t remaining;
    Reader(const fs::path& path, std::uint64_t size) : stream(path, std::ios::binary), remaining(size) { check(bool(stream)); }
    void bytes(char* p, std::size_t n) { check(n <= remaining); stream.read(p, n); check(bool(stream)); remaining -= n; }
    template<class T> void value(T& v) requires std::is_arithmetic_v<T> {
        if constexpr (std::is_same_v<T, bool>) { std::uint8_t b; value(b); check(b <= 1); v = b; }
        else { bytes(reinterpret_cast<char*>(&v), sizeof(v)); if constexpr(std::is_floating_point_v<T>) check(std::isfinite(v)); }
    }
    void value(std::string& s) { std::uint32_t n; value(n); check(n <= maxText && n <= remaining); s.resize(n); bytes(s.data(), n); }
    template<class T> void vector(std::vector<T>& v, std::size_t limit) {
        static_assert(std::is_trivially_copyable_v<T>);
        std::uint32_t n; value(n); check(n <= limit && n <= remaining / sizeof(T));
        v.resize(n); bytes(reinterpret_cast<char*>(v.data()), n * sizeof(T));
    }
    template<class... T> void operator()(T&... v) { (value(v), ...); }
};
template<class A, class S> void sample(A& a, S& s) {
    a(s.ok,s.width,s.height,s.columns,s.rows,s.sky,s.noise,s.validFraction,s.starsMeasured,
      s.starCount,s.starShapeCount,s.medianFwhm,s.medianEccentricity,s.errorCode,s.message);
    a.vector(s.luminance,maxGrid); a.vector(s.coverage,maxGrid);
}
template<class A, class F> void frame(A& a, F& f) {
    sample(a,f.native);
    auto& r = f.registration;
    a(r.ok,r.translation.dx,r.translation.dy,r.transform.scale,r.transform.rotationRadians,r.transform.dx,r.transform.dy,
      r.affine.a,r.affine.b,r.affine.c,r.affine.d,r.affine.dx,r.affine.dy,r.matches,r.detectedReferenceStars,
      r.detectedMovingStars,r.inlierRatio,r.usedFallback,r.usedCentroidRefinement,r.centroidRefinementRms,
      r.usedCentroidAffine,r.centroidAffineValidationRatio,r.errorCode,r.message);
    a.vector(r.alignedMovingStars,maxStars); a.vector(r.centroidRefinementPairs,maxStars);
    a(f.reference,f.alignedCoverage,f.errorCode,f.message);
}
void validateSample(const SequenceFrameSample& s, bool grid) {
    check(s.width <= 1000000 && s.height <= 1000000 && std::uint64_t(s.width) * s.height <= (1ULL << 34));
    check(s.columns <= 512 && s.rows <= 512 && s.starCount <= 100000000 && s.starShapeCount <= 128);
    check(std::abs(s.sky) <= std::numeric_limits<float>::max() &&
          s.noise >= 0 && s.noise <= 2.0 * std::numeric_limits<float>::max() && s.validFraction >= 0 && s.validFraction <= 1 && s.medianFwhm >= 0 && s.medianFwhm <= 1000000 &&
          s.medianEccentricity >= 0 && s.medianEccentricity <= 1);
    const auto count = std::size_t(s.columns) * s.rows;
    check(s.luminance.size() == s.coverage.size());
    if (grid && s.ok) check(s.width && s.height && count && s.luminance.size() == count);
    if (!grid) check(s.luminance.empty());
    for (auto x : s.luminance) check(std::isfinite(x));
    for (auto x : s.coverage) check(std::isfinite(x) && x >= 0 && x <= 1);
}
void validateFrame(const DeepSkyFrameReport& f, const SequenceFrameSample& s) {
    validateSample(f.native,false); validateSample(s,true);
    const auto& r = f.registration;
    check(r.matches <= maxStars && r.detectedReferenceStars <= 100000000 && r.detectedMovingStars <= 100000000 &&
          r.inlierRatio >= 0 && r.inlierRatio <= 1 && r.centroidRefinementRms >= 0 &&
          r.centroidAffineValidationRatio >= -1 && r.centroidAffineValidationRatio <= 1 &&
          f.alignedCoverage >= 0 && f.alignedCoverage <= 1);
    check(r.transform.scale > 0 && r.transform.scale <= 1000000 && std::abs(r.transform.rotationRadians) <= 1000);
    for (float x : {r.translation.dx,r.translation.dy,r.transform.dx,r.transform.dy,r.affine.a,r.affine.b,
                    r.affine.c,r.affine.d,r.affine.dx,r.affine.dy}) check(std::abs(x) <= 1e9F);
    for (const auto& p : r.alignedMovingStars) for (auto x : p) check(std::isfinite(x) && std::abs(x) <= 1e9F);
    for (const auto& p : r.centroidRefinementPairs) for (auto x : p) check(std::isfinite(x) && std::abs(x) <= 1e9F);
    if (s.ok) check(f.native.ok && r.ok && !r.usedFallback && f.native.width == s.width && f.native.height == s.height);
}
} // namespace
std::string analysisFingerprint(const DeepSkyWorkflowOptions& o, ComputeBackend backend, const RawDecodeOptions& effectiveRaw,
    const std::vector<DeepSkyFrameReport>& lights, const std::vector<DeepSkyFrameReport>& calibration) {
    DeepSkyRecipe recipe; recipe.options = o;
    std::istringstream rows(recipe.serialize());
    std::ostringstream key; key.imbue(std::locale::classic()); key << std::setprecision(17);
    key << "PhotonStack analysis cache 1\n" << engineIdentity() << '\n'
        << sizeof(std::size_t) << ':' << int(std::endian::native == std::endian::little) << '\n';
    std::string line;
    while (std::getline(rows,line)) {
        if (line.starts_with("decode.") || line.starts_with("raw.") || line.starts_with("registration.") ||
            line.starts_with("calibration.") || line.starts_with("selection.sample-side ") ||
            line.starts_with("selection.measure-stars ")) key << line << '\n';
    }
    // The recipe only carries user controls. Include the decoder settings
    // resolved for these canonical lights, including the calibration policy.
    key << "effective-raw " << effectiveRaw.linearOutput << ' ' << effectiveRaw.useGPU << ' '
        << effectiveRaw.suppressSharpening << '\n';
    const auto& d = o.stack.registration.starDetection;
    key << int(backend) << ' ' << o.gpuAcceleration << ' ' << d.sigmaThreshold << ' ' << d.minPeak << ' ' << d.border << ' '
        << d.maxStars << ' ' << d.robustStatistics << ' ' << d.countAllDetections << ' '
        << o.stack.registration.similarityFallbackToTranslation << ' ' << o.stack.registration.collectAlignmentStars << '\n';
    for (const auto* group : {&lights,&calibration}) {
        key << group->size() << '\n';
        for (const auto& f : *group) key << std::quoted(f.input.string()) << ' ' << f.bytes << ' ' << f.sha256 << '\n';
    }
    const auto text = key.str();
    return bytesSHA256({reinterpret_cast<const unsigned char*>(text.data()),text.size()});
}
DeepSkyAnalysisData readAnalysisCache(const fs::path& path, const std::string& fingerprint, std::size_t frameCount) {
    const auto before = regularFileVersion(path);
    check(before && before->size >= 80 && before->size <= maxBytes,"Analysis cache missing or exceeds size limit");
    const fs::path receipt = path.string() + ".sha256";
    check(fs::is_regular_file(receipt) && fs::file_size(receipt) == 65,"Analysis cache checksum missing or invalid");
    std::ifstream checksum(receipt); std::string expected; std::getline(checksum,expected);
    check(expected.size() == 64 && fileSHA256(path) == expected,"Analysis cache checksum mismatch");
    Reader a(path,before->size);
    std::string magic, storedFingerprint; std::size_t count = 0;
    a(magic,storedFingerprint,count);
    check(magic == "PHOTONSTACK_ANALYSIS_1" && storedFingerprint == fingerprint,"Analysis cache inputs, settings or engine identity changed");
    check(count == frameCount && count >= 3 && count <= maximumDeepSkyLights);
    DeepSkyAnalysisData data; a(data.reference); check(data.reference < count);
    data.frames.resize(count); data.samples.resize(count);
    for (std::size_t i=0;i<count;++i) {
        frame(a,data.frames[i]); sample(a,data.samples[i]); validateFrame(data.frames[i],data.samples[i]);
        check(data.frames[i].reference == (i == data.reference));
    }
    check(data.frames[data.reference].native.ok && data.samples[data.reference].ok);
    check(a.remaining == 0 && regularFileVersion(path) == before,"Analysis cache changed while reading");
    return data;
}
void writeAnalysisCache(const fs::path& path, const std::string& fingerprint,
    const std::vector<DeepSkyFrameReport>& frames, const std::vector<SequenceFrameSample>& samples, std::size_t reference) {
    check(frames.size() == samples.size() && reference < frames.size());
    std::uint64_t estimate = 65536;
    for (std::size_t i=0;i<frames.size();++i) {
        validateFrame(frames[i],samples[i]);
        estimate += 65536 + 8 * samples[i].luminance.size() +
            8 * frames[i].registration.alignedMovingStars.size() + 16 * frames[i].registration.centroidRefinementPairs.size();
    }
    check(estimate <= maxBytes,"Analysis cache exceeds size limit; analysis remains valid");
    check(!fs::exists(path) && !fs::exists(path.string()+".sha256"),"Analysis cache destination already exists");
    const fs::path temporary = path.string() + ".partial";
    try {
        Writer a(temporary); const std::string magic = "PHOTONSTACK_ANALYSIS_1";
        a(magic,fingerprint,frames.size(),reference);
        for (std::size_t i=0;i<frames.size();++i) { frame(a,frames[i]); sample(a,samples[i]); }
        a.stream.close(); check(!a.stream.fail());
        const auto digest = fileSHA256(temporary);
        fs::rename(temporary,path);
        std::ofstream receipt(path.string()+".sha256",std::ios::binary); receipt << digest << '\n'; receipt.close(); check(!receipt.fail());
    } catch (...) {
        std::error_code error; fs::remove(temporary,error); fs::remove(path,error); fs::remove(path.string()+".sha256",error); throw;
    }
}
} // namespace photonstack::detail
