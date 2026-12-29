# Portable mode uses the production FITS and CPU paths without Apple imaging or GPU SDKs.
set(PHOTONSTACK_PORTABLE_SOURCES
  src/DeepSkyExecutionPlan.cpp
  src/GeneralizedStretch.cpp
  src/Histogram.cpp
  src/NoiseReducer.cpp
  src/StageProfile.cpp
  src/WorkerPool.cpp
  src/Storage/FrameTileReader.cpp
  src/Storage/PackedFrame.cpp
  src/Platform/ExclusiveRename.cpp
  src/Platform/System.cpp
  src/ProcessingTask.cpp
  src/Platform/Paths.cpp
  src/Platform/RasterBackend.cpp
  src/Platform/RasterMetadata.cpp
  src/FileDigest.cpp
  src/ImageCodec.cpp
  src/LayerCompositor.cpp
  src/MaskBrush.cpp
  src/ImageExport.cpp
  src/ImageInspector.cpp
  src/RawCodec.cpp
  src/FitsCodec.cpp
  src/SkyProjection.cpp
  src/CalibrationMetadata.cpp
  src/CfaCalibration.cpp
  src/DemosaicMenon.cpp
  src/DemosaicRatio.cpp
  src/DemosaicStarGuard.cpp
  src/RegisteredFits.cpp
  src/SensorMasterBuilder.cpp
  src/SensorCalibration.cpp
  src/SensorQuality.cpp
  src/StarCentroid.cpp
  src/StarDetector.cpp
  src/Curves.cpp
  src/Calibrator.cpp
)

function(photonstack_link_platform target)
  if(WIN32)
    target_link_libraries(${target} PRIVATE bcrypt advapi32 psapi)
    target_compile_definitions(${target} PRIVATE _WIN32_WINNT=0x0A00)
    if(MSVC)
      target_compile_options(${target} PRIVATE /utf-8)
    endif()
  elseif(NOT APPLE)
    find_package(OpenSSL REQUIRED COMPONENTS Crypto)
    target_link_libraries(${target} PRIVATE OpenSSL::Crypto)
  endif()
endfunction()

option(PHOTONSTACK_APPLE_LIBRAW "Decode camera RAW files on macOS with LibRaw instead of Core Image" OFF)
if(PHOTONSTACK_APPLE_LIBRAW AND (NOT APPLE OR PHOTONSTACK_PORTABLE_ONLY))
  message(FATAL_ERROR "PHOTONSTACK_APPLE_LIBRAW requires a full macOS build")
endif()

if(PHOTONSTACK_PORTABLE_ONLY)
  add_library(photonstack_portable STATIC ${PHOTONSTACK_PORTABLE_SOURCES})
  find_package(Threads REQUIRED)
  target_link_libraries(photonstack_portable PUBLIC Threads::Threads)
  target_include_directories(photonstack_portable PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
  target_compile_definitions(photonstack_portable PUBLIC PHOTONSTACK_CPU_ONLY=1)
  photonstack_link_platform(photonstack_portable)
  return()
endif()

add_library(photonstack_engine STATIC
  ${PHOTONSTACK_PORTABLE_SOURCES}
  src/Platform/SystemRaster.cpp
  src/Platform/RasterIO.cpp
  src/Platform/RawBackend.cpp
  src/AstroDevelop.cpp
  src/AstrometricValidation.cpp
  src/SkyAnnotation.cpp
  src/SpectralCalibration.cpp
  src/SpectralCalibrator.cpp
  src/StellarPhotometry.cpp
  src/MasterRegistration.cpp
  src/LinearMatch.cpp
  src/PsfMeasurement.cpp
  src/MeasuredDeconvolution.cpp
  src/ChannelComposer.cpp
  src/ChannelAlignment.cpp
  src/ArtifactTrailRemover.cpp
  src/ArtifactTrailRepair.cpp
  src/ChromaticBeaconDetector.cpp
  src/BackgroundExtractor.cpp
  src/BackgroundDenoiser.cpp
  src/BackgroundPolynomial.cpp
  src/BackgroundSamples.cpp
  src/BackgroundRBF.cpp
  src/CfaDrizzle.cpp
  src/DeepSkyDrizzle.cpp
  src/CloudRemoval.cpp
  src/ComaReducer.cpp
  src/ColorAdjuster.cpp
  src/DisplayGridReducer.cpp
  src/Deconvolution.cpp
  src/DrizzleStacker.cpp
  src/FitsNumericTable.cpp
  src/SerSequence.cpp
  src/FrameQualityAnalyzer.cpp
  src/SequenceQualityAnalyzer.cpp
  src/SensorPatternBuilder.cpp
  src/DeepSkyAnalysisCache.cpp
  src/DeepSkyWorkflow.cpp
  src/DeepSkyFinish.cpp
  src/DeepSkyRecipe.cpp
  src/FrameNormalizer.cpp
  src/FrequencyCoadd.cpp
  src/ImageResizer.cpp
  src/LocalContrast.cpp
  src/Registration.cpp
  src/Registration/TransformFit.cpp
  src/Registration/WideFieldFit.cpp
  src/WideFieldRestoration.cpp
  src/Registration/WideFieldBootstrap.cpp
  src/Registration/Resampler.cpp
  src/ReconstructionProtection.cpp
  src/ScientificDisplayBridge.cpp
  src/Stacker.cpp
  src/Integration/RobustTile.cpp
  src/StarColorCalibrator.cpp
  src/StarColorCleanup.cpp
  src/StarMask.cpp
  src/StarReducer.cpp
  src/Stretch.cpp
  src/ReviewRenderer.cpp
  src/MasterFrameBuilder.cpp
  src/MeteorLayerComposer.cpp
  src/MosaicBuilder.cpp
  src/MosaicDiagnostics.cpp
  src/MosaicBackgroundMatch.cpp
  src/NonlocalDenoiser.cpp
  src/MultiscaleDenoiser.cpp
  src/PsfHomogenizer.cpp
  src/Sharpen.cpp
  src/TileProcessor.cpp
)

if(APPLE)
  target_sources(photonstack_engine PRIVATE src/AppleRawDecoder.mm src/MetalCompute.mm)
  target_compile_options(photonstack_engine PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
  if(PHOTONSTACK_APPLE_LIBRAW)
    target_compile_definitions(photonstack_engine PUBLIC PHOTONSTACK_APPLE_LIBRAW=1)
  endif()
endif()
photonstack_link_platform(photonstack_engine)

# Camera RAW selection is independent of the platform's display raster codecs.
if(NOT APPLE)
  find_package(PNG REQUIRED)
  find_package(JPEG REQUIRED)
  find_package(TIFF REQUIRED)
  find_path(LCMS2_INCLUDE_DIR lcms2.h REQUIRED)
  find_library(LCMS2_LIBRARY NAMES lcms2 REQUIRED)
  target_include_directories(photonstack_engine PRIVATE ${LCMS2_INCLUDE_DIR})
  target_link_libraries(photonstack_engine PRIVATE PNG::PNG JPEG::JPEG TIFF::TIFF ${LCMS2_LIBRARY})
  target_compile_definitions(photonstack_engine PUBLIC PHOTONSTACK_SYSTEM_RASTER=1)
endif()
if(NOT APPLE OR PHOTONSTACK_APPLE_LIBRAW)
  find_path(LIBRAW_INCLUDE_DIR libraw/libraw.h REQUIRED)
  find_library(LIBRAW_LIBRARY NAMES raw_r raw libraw REQUIRED)
  target_include_directories(photonstack_engine PRIVATE ${LIBRAW_INCLUDE_DIR})
  target_link_libraries(photonstack_engine PRIVATE ${LIBRAW_LIBRARY})
endif()

target_include_directories(photonstack_engine
  PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_compile_features(photonstack_engine PUBLIC cxx_std_20)

find_package(Threads REQUIRED)
target_link_libraries(photonstack_engine PUBLIC Threads::Threads PRIVATE photonstack_workflow)

# Reconfiguring updates provenance, but only Version.hpp consumers need to
# recompile. Keep the analysis cache fingerprint independent of this header.
configure_file(BuildInfo.hpp.in generated/photonstack/BuildInfo.hpp @ONLY)
target_include_directories(photonstack_engine PUBLIC "${CMAKE_CURRENT_BINARY_DIR}/generated")
target_compile_definitions(photonstack_engine PUBLIC PHOTONSTACK_CMAKE_BUILD=1)

if(APPLE)
  target_link_libraries(photonstack_engine
    PUBLIC
      "-framework Accelerate"
      "-framework CoreFoundation"
      "-framework CoreGraphics"
      "-framework CoreImage"
      "-framework Foundation"
      "-framework ImageIO"
      "-framework Metal"
  )
endif()

if(MSVC)
  target_compile_options(photonstack_engine PRIVATE /W4)
else()
  target_compile_options(photonstack_engine PRIVATE -Wall -Wextra -Wpedantic)
endif()

include(AnalysisIdentity.cmake)
photonstack_analysis_identity(photonstack_engine)

# The C ABI is an adapter over the engine. Native processing clients need
# neither the process-wide preview cache nor any C/Swift entry points.
add_library(photonstack_bridge STATIC src/PhotonStackBridge.cpp)
target_link_libraries(photonstack_bridge PUBLIC photonstack_engine)
if(MSVC)
  target_compile_options(photonstack_bridge PRIVATE /W4 /utf-8)
else()
  target_compile_options(photonstack_bridge PRIVATE -Wall -Wextra -Wpedantic)
endif()

# Compare evaluated build inputs, including target_sources and conditional lists.
if(APPLE AND PHOTONSTACK_BUILD_TESTS)
  file(GENERATE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/engine-sources-$<CONFIG>.txt"
    CONTENT "$<JOIN:$<TARGET_PROPERTY:photonstack_engine,SOURCES>,\n>\n$<JOIN:$<TARGET_PROPERTY:photonstack_bridge,SOURCES>,\n>\n")
endif()
