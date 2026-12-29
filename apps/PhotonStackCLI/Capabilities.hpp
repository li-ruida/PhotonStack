#pragma once

#include "WorkerControl.hpp"
#include "photonstack/DeepSkyRecipe.hpp"
#include "photonstack/Version.hpp"
#include <ostream>

namespace photonstack::cli {
// Describe this worker binary, not a connected GPU or a particular camera.
// No device initialization, per-job probing or source reads.
inline void writeCapabilities(std::ostream& out) {
    out << R"({"type":"complete","command":"capabilities","version":1,"engineVersion":")"
        << kPhotonStackEngineVersion
        << R"(","taskVersion":1,"deepSkyRecipeVersion":)" << DeepSkyRecipe::version
        << R"(,"compiledBackends":["cpu")";
    if (DeepSkyExecutionPlan::metalCompiled()) out << R"(,"metal")";
    out << R"(],"imageRead":["fits")";
#ifdef PHOTONSTACK_SYSTEM_RASTER
    out << R"(,"tiff","png","jpeg","raw")";
#elif defined(__APPLE__)
    out << R"(,"tiff","png","jpeg","heif","raw")";
#endif
    out << R"(],"imageWrite":["fits")";
#ifdef PHOTONSTACK_SYSTEM_RASTER
    out << R"(,"tiff","png","jpeg")";
#elif defined(__APPLE__)
    out << R"(,"tiff","png","jpeg","heif")";
#endif
    out << R"(],"xisfDecompression":["zlib")";
#ifdef PHOTONSTACK_XISF_LZ4
    out << R"(,"lz4")";
#endif
#ifdef PHOTONSTACK_XISF_ZSTD
    out << R"(,"zstd")";
#endif
    out << R"(],"previewFitHeight":true,"fitsCheckedExport":true,"maskBrush":true,"workerControl":)";
    if (runtime::WorkerControl::protocol.empty()) out << "null";
    else out << '"' << runtime::WorkerControl::protocol << '"';
    out << "}\n";
}
} // namespace photonstack::cli
