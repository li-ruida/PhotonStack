add_library(photonstack_engine STATIC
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
  src/GeneralizedStretch.cpp
  src/ChannelComposer.cpp
  src/ChannelAlignment.cpp
  src/ArtifactTrailRemover.cpp
  src/ChromaticBeaconDetector.cpp
  src/BackgroundExtractor.cpp
  src/BackgroundDenoiser.cpp
  src/BackgroundPolynomial.cpp
  src/BackgroundSamples.cpp
  src/BackgroundRBF.cpp
  src/Calibrator.cpp
  src/CfaCalibration.cpp
  src/CfaDrizzle.cpp
  src/DeepSkyDrizzle.cpp
  src/CloudRemoval.cpp
  src/ComaReducer.cpp
  src/ColorAdjuster.cpp
  src/Curves.cpp
  src/DemosaicMenon.cpp
  src/DemosaicRatio.cpp
  src/DemosaicStarGuard.cpp
  src/DisplayGridReducer.cpp
  src/Deconvolution.cpp
  src/DrizzleStacker.cpp
  src/FitsNumericTable.cpp
  src/SerSequence.cpp
  src/FitsCodec.cpp
  src/CalibrationMetadata.cpp
  src/SensorMasterBuilder.cpp
  src/SensorCalibration.cpp
  src/SensorQuality.cpp
  src/FileDigest.cpp
  src/FrameQualityAnalyzer.cpp
  src/SequenceQualityAnalyzer.cpp
  src/SensorPatternBuilder.cpp
  src/DeepSkyAnalysisCache.cpp
  src/DeepSkyWorkflow.cpp
  src/DeepSkyRecipe.cpp
  src/FrameNormalizer.cpp
  src/FrequencyCoadd.cpp
  src/Histogram.cpp
  src/ImageCodec.cpp
  src/ImageInspector.cpp
  src/ImageResizer.cpp
  src/LocalContrast.cpp
  src/RawCodec.cpp
  src/Registration.cpp
  src/Registration/TransformFit.cpp
  src/Registration/WideFieldFit.cpp
  src/WideFieldRestoration.cpp
  src/Registration/WideFieldBootstrap.cpp
  src/Registration/Resampler.cpp
  src/ReconstructionProtection.cpp
  src/ScientificDisplayBridge.cpp
  src/StageProfile.cpp
  src/WorkerPool.cpp
  src/Storage/FrameTileReader.cpp
  src/Storage/PackedFrame.cpp
  src/Stacker.cpp
  src/Integration/RobustTile.cpp
  src/StarDetector.cpp
  src/StarCentroid.cpp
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
  src/SkyProjection.cpp
  src/NoiseReducer.cpp
  src/NonlocalDenoiser.cpp
  src/MultiscaleDenoiser.cpp
  src/PhotonStackBridge.cpp
  src/PsfHomogenizer.cpp
  src/Sharpen.cpp
  src/TileProcessor.cpp
)

if(APPLE)
  target_sources(photonstack_engine PRIVATE src/AppleRawDecoder.mm src/MetalCompute.mm)
  target_compile_options(photonstack_engine PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
else()
  find_package(OpenSSL REQUIRED COMPONENTS Crypto)
  target_link_libraries(photonstack_engine PRIVATE OpenSSL::Crypto)
endif()

target_include_directories(photonstack_engine
  PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_compile_features(photonstack_engine PUBLIC cxx_std_20)

find_package(Threads REQUIRED)
target_link_libraries(photonstack_engine PUBLIC Threads::Threads)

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

# Bind disposable analysis caches to all engine implementation bytes and build
# settings, including uncommitted changes. Reconfigure when any owner changes.
file(GLOB_RECURSE PHOTONSTACK_ANALYSIS_SOURCES CONFIGURE_DEPENDS
  "${CMAKE_CURRENT_SOURCE_DIR}/src/*" "${CMAKE_CURRENT_SOURCE_DIR}/include/*")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${PHOTONSTACK_ANALYSIS_SOURCES})
set(PHOTONSTACK_ANALYSIS_ID "${CMAKE_SYSTEM_NAME};${CMAKE_SYSTEM_VERSION};${CMAKE_SYSTEM_PROCESSOR};${CMAKE_CXX_COMPILER_ID};${CMAKE_CXX_COMPILER_VERSION};${CMAKE_BUILD_TYPE};${CMAKE_CXX_FLAGS};${PHOTONSTACK_GIT_COMMIT};${PHOTONSTACK_BUILD_DATE}")
foreach(PHOTONSTACK_ANALYSIS_SOURCE IN LISTS PHOTONSTACK_ANALYSIS_SOURCES)
  file(SHA256 "${PHOTONSTACK_ANALYSIS_SOURCE}" PHOTONSTACK_ANALYSIS_SHA)
  string(APPEND PHOTONSTACK_ANALYSIS_ID "${PHOTONSTACK_ANALYSIS_SHA}")
endforeach()
string(SHA256 PHOTONSTACK_ANALYSIS_ID "${PHOTONSTACK_ANALYSIS_ID}")
# With the Makefiles generator even source-specific definitions are emitted
# in the target-wide flags.make. Keep this changing hash out of that file.
configure_file(AnalysisIdentity.hpp.in generated/photonstack/AnalysisIdentity.hpp @ONLY)
