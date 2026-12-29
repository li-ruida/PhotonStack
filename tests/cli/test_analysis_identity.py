"""Exercise the production CMake identity generator without editing the checkout."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


def configure(root, *args):
    subprocess.run([sys.argv[1], "--no-warn-unused-cli", "-S", root, "-B", root / "out", *args],
                   stdout=subprocess.DEVNULL, check=True)
    header = root / "out/generated/photonstack/AnalysisIdentity.hpp"
    ids = dict(re.findall(r'char (\w+)\[\] = "([a-f0-9]{64})"', header.read_text()))
    assert set(ids) == {"abi", "common", "fits", "raw", "raster", "calibration", "measurement", "registration"}
    return ids


def check(root, apple, apple_libraw=False):
    engine = Path(__file__).resolve().parents[2] / "engine"
    root.mkdir()
    for name in ("AnalysisIdentity.cmake", "AnalysisIdentity.hpp.in"):
        shutil.copy2(engine / name, root / name)
    # Synthetic translation units keep this test independent of the host SDK.
    (root / "CMakeLists.txt").write_text("""
cmake_minimum_required(VERSION 3.20)
project(Identity NONE)
set(CMAKE_CONFIGURATION_TYPES "")
set(CMAKE_BUILD_TYPE Release)
set(APPLE """ + ("ON" if apple else "OFF") + """)
set(PHOTONSTACK_APPLE_LIBRAW """ + ("ON" if apple_libraw else "OFF") + """)
set(PNG_LIBRARY "${CMAKE_CURRENT_SOURCE_DIR}/libpng")
set(LIBRAW_LIBRARY "${CMAKE_CURRENT_SOURCE_DIR}/libraw")
add_library(engine INTERFACE)
include(AnalysisIdentity.cmake)
photonstack_analysis_identity(engine)
""")
    (root / "libpng").touch()
    (root / "libraw").touch()
    current = configure(root)
    assert current == configure(root, "-DPHOTONSTACK_GIT_COMMIT=changed", "-DPHOTONSTACK_BUILD_DATE=tomorrow")
    native_raw = apple and not apple_libraw
    changes = {
        "src/DeepSkyFinish.cpp": None, "src/ImageExport.cpp": None,
        "src/AstroDevelop.cpp": None, "src/ReviewRenderer.cpp": None,
        "src/Registration/PixelSampler.hpp": "registration",
        "src/Registration.cpp": "registration", "src/DemosaicStarGuard.cpp": "fits",
        "src/DemosaicMalvar16.hpp": "fits",
        "src/Stacker.cpp": "calibration", "src/MasterFrameBuilder.cpp": "calibration",
        "include/photonstack/StarDetector.hpp": "measurement",
        "src/SequenceQualityAnalyzer.cpp": "measurement",
        "src/Luminance.hpp": "measurement",
        "src/DeepSkyWorkflow.cpp": "common", "src/DeepSkyAnalysisCache.cpp": "common",
        "include/photonstack/Storage/CompactLight.hpp": "common", "src/FrameReadAhead.hpp": "common",
        "src/Registration/NewHelper.hpp": "common",
        "include/photonstack/Stacker.hpp": "common",
        "include/photonstack/Registration.hpp": "common",
        "src/AppleRawDecoder.mm": "raw" if native_raw else None,
        "src/Platform/RawBackend.cpp": None if native_raw else "raw",
        "src/Platform/RasterTransform.hpp": None if native_raw else "raw" if apple else "raster",
        "src/Platform/RasterIO.cpp": None if apple else "raster",
        "libpng": None if apple else "raster", "libraw": None if native_raw else "raw",
    }
    for name, group in changes.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        for contents in ("first", "other"):
            path.write_text(contents)
            updated = configure(root)
            delta = {key for key in current if current[key] != updated[key]}
            assert delta == ({group} if group else set()), (apple, name, delta, group)
            current = updated
    for flag in ("CMAKE_CXX_FLAGS_RELEASE", "CMAKE_CXX_FLAGS", "CMAKE_OBJCXX_FLAGS_RELEASE"):
        updated = configure(root, "-D" + flag + "=-ffast-math")
        assert {key for key in current if current[key] != updated[key]} == {"abi"}
        current = updated


with tempfile.TemporaryDirectory() as directory:
    for apple in (True, False):
        check(Path(directory) / ("apple" if apple else "worker"), apple)
    check(Path(directory) / "apple-libraw", True, apple_libraw=True)
