#pragma once

#include <stdexcept>
#include <string>
#ifdef __APPLE__
#include <sys/sysctl.h>
#ifdef PHOTONSTACK_APPLE_LIBRAW
#include <libraw/libraw.h>
#endif
#elif defined(PHOTONSTACK_SYSTEM_RASTER)
#include <cstdio>
#include <jpeglib.h>
#include <lcms2.h>
#include <libraw/libraw.h>
#include <png.h>
#include <tiffio.h>
#endif

namespace photonstack::platform {
// The installed decoder can change without rebuilding the worker. Only query
// these adapters for jobs which actually use the host's imaging libraries.
inline std::string decoderIdentity(bool raw) {
#ifdef __APPLE__
    char build[128]{};
    std::size_t size = sizeof(build);
    if (sysctlbyname("kern.osversion", build, &size, nullptr, 0) != 0 || size < 2 || size > sizeof(build))
        throw std::runtime_error("Cannot identify the system image decoder");
    std::string version(build, size - 1);
#ifdef PHOTONSTACK_APPLE_LIBRAW
    if (raw) version += std::string("/LibRaw/") + libraw_version();
#else
    (void)raw;
#endif
    return version;
#elif defined(PHOTONSTACK_SYSTEM_RASTER)
    std::string version = std::to_string(png_access_version_number()) + "/" + std::to_string(JPEG_LIB_VERSION)
        + "/" + std::to_string(cmsGetEncodedCMMversion()) + "/" + TIFFGetVersion();
    if (raw) version += std::string("/") + libraw_version();
    return version;
#else
    (void)raw;
    throw std::runtime_error("Unknown system image decoder");
#endif
}
} // namespace photonstack::platform
