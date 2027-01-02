# Implementation identities for the one disposable deep-sky checkpoint. Classify
# exact units (source and matching private/public header). New files default to
# COMMON, including new helpers under a directory with a narrower scope.
function(photonstack_analysis_identity target)
  # CMake caches the AppleClang version in CMake<LANG>Compiler.cmake. Selecting
  # a new Xcode leaves /usr/bin/c++ unchanged. Refresh the live compiler and SDK
  # here and invalidate old object files on a toolchain switch, not on a clock.
  if(APPLE AND CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang")
    set(sdk "${CMAKE_OSX_SYSROOT}")
    if(NOT sdk)
      set(sdk macosx)
    endif()
    execute_process(COMMAND xcrun --sdk "${sdk}" --show-sdk-build-version
      OUTPUT_VARIABLE sdk_build OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
    if(NOT sdk_build)
      set(sdk_build "${sdk}")
    endif()
    foreach(lang CXX OBJCXX)
      execute_process(COMMAND "${CMAKE_${lang}_COMPILER}" --version
        OUTPUT_VARIABLE version ERROR_QUIET)
      if(version MATCHES "^(Apple clang version [^\n\r]+)")
        set(CMAKE_${lang}_COMPILER_VERSION "${CMAKE_MATCH_1}")
      endif()
    endforeach()
    string(SHA256 toolchain "${CMAKE_CXX_COMPILER_VERSION}/${CMAKE_OBJCXX_COMPILER_VERSION}/${sdk_build}")
    target_compile_definitions(${target} PRIVATE "PHOTONSTACK_APPLE_TOOLCHAIN_${toolchain}=1")
  endif()

  set(unused
    ArtifactTrailRemover ArtifactTrailGeometry ArtifactTrailEvidence ArtifactTrailRepair
    Preview/FitsThumbnail Preview/CurveSource AstroDevelop AstrometricValidation BackgroundDenoiser
    BackgroundExtractor BackgroundPolynomial BackgroundRBF BackgroundSamples BackgroundSurface
    CfaDrizzle ChannelAlignment ChannelComposer ChromaticBeaconDetector CloudRemoval ColorAdjuster
    ComaReducer CoverageCrop Curves Deconvolution DeepSkyDrizzle DeepSkyFinish DeepSkyNoiseReference Denoise
    DisplayGamut DisplayGridReducer DrizzleStacker FitsNumericTable FrequencyCoadd GeneralizedStretch
    Histogram ImageExport IntegerExportRange LinearMatch LocalContrast MasterRegistration
    MeasuredDeconvolution MeteorBackground MeteorLayerComposer MosaicBackgroundMatch MosaicBuilder
    MosaicDiagnostics MosaicSampling MultiscaleDenoiser MultiscaleSupport NoiseReducer NonlocalDenoiser PhotonStackBridge
    Preview/DisplayRange Preview/PlanarThumbnail
    Preview/PreviewApertures Preview/PreviewNoise Preview/PreviewSky Preview/PreviewStars
    Preview/PreviewStructure Preview/PreviewTone PsfHomogenizer PsfMeasurement ReconstructionProtection
    ReviewRenderer ScientificDisplayBridge ScientificFitsExport SensorPatternBuilder SerSequence
    Sharpen SkyAnnotation SpectralCalibration SpectralCalibrator StarColorCalibrator StarColorCleanup
    StarMask StarReducer StellarPhotometry Stretch TonePreview Version WideFieldRestoration)
  set(fits FitsCodec CalibrationMetadata CfaCalibration SensorCalibration SensorMasterBuilder
    SensorQuality DemosaicMalvar16 DemosaicMenon DemosaicRatio DemosaicStarGuard)
  # The default Apple RAW decoder can fall back through ImageIO.
  set(raster Platform/RasterBackend Platform/RasterMetadata)
  if(APPLE AND NOT PHOTONSTACK_APPLE_LIBRAW)
    set(raw AppleRawDecoder)
    list(APPEND unused Platform/RawBackend Platform/SystemRaster Platform/RasterIO Platform/RasterTransform)
  elseif(APPLE)
    set(raw Platform/RawBackend Platform/SystemRaster Platform/RasterTransform)
    list(APPEND unused AppleRawDecoder Platform/RasterIO)
  else()
    set(raw Platform/RawBackend)
    list(APPEND raster Platform/SystemRaster Platform/RasterIO Platform/RasterTransform)
    list(APPEND unused AppleRawDecoder MetalCompute)
  endif()
  # Calibration masters are built with Stacker before measuring the lights.
  set(calibration MasterFrameBuilder Calibrator Stacker FrameNormalizer FrameQualityAnalyzer
    Integration/RobustTile StreamingStackAccumulator)
  set(measurement Luminance SequenceQualityAnalyzer ImageResizer StarCentroid StarDetector StarDetectionStatistics)
  set(registration Registration Registration/TransformFit Registration/TransformGeometry
    Registration/SpatialPointIndex Registration/ReferenceCatalogCache Registration/MovingStarCatalog Registration/PixelSampler
    Registration/Resampler Registration/WideFieldFit Registration/WideFieldBootstrap)

  file(GLOB_RECURSE files CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}"
    "src/*" "include/*" "../core/*.cpp" "../core/*.h" "../core/*.hpp")
  list(SORT files)
  foreach(path IN LISTS files)
    string(REGEX REPLACE "^(src/|include/photonstack/)(.+)\\.(cpp|hpp|mm|h)$" "\\2" unit "${path}")
    if(unit IN_LIST unused)
      continue()
    endif()
    set(group common)
    foreach(candidate fits raster raw calibration measurement registration)
      if(unit IN_LIST ${candidate})
        set(group "${candidate}")
        break()
      endif()
    endforeach()
    # These headers also define options and report types used by runs which
    # do not invoke the corresponding implementation.
    if(path STREQUAL "include/photonstack/Stacker.hpp" OR path STREQUAL "include/photonstack/Registration.hpp")
      set(group common)
    endif()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/${path}")
    file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/${path}" sha)
    string(APPEND sources_${group} "${path}=${sha}\n")
    foreach(setting COMPILE_DEFINITIONS COMPILE_OPTIONS COMPILE_FLAGS)
      get_source_file_property(value "${path}" ${setting})
      if(value)
        string(APPEND sources_${group} "${setting}=${value}\n")
      endif()
    endforeach()
  endforeach()

  # Fingerprint linked host codecs independently of installation paths.
  if(NOT APPLE OR PHOTONSTACK_APPLE_LIBRAW)
    set(codecs LIBRAW_LIBRARY)
    if(NOT APPLE)
      list(PREPEND codecs PNG_LIBRARY JPEG_LIBRARY TIFF_LIBRARY ZLIB_LIBRARY LCMS2_LIBRARY)
    endif()
    foreach(name IN LISTS codecs)
      foreach(library IN LISTS ${name})
        if(library MATCHES "^(optimized|debug|general)$")
          continue()
        endif()
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${library}")
        file(SHA256 "${library}" sha)
        if(name STREQUAL "LIBRAW_LIBRARY")
          string(APPEND sources_raw "${name}=${sha}\n")
        else()
          string(APPEND sources_raster "${name}=${sha}\n")
        endif()
      endforeach()
    endforeach()
  endif()

  foreach(group common fits raster raw calibration measurement registration)
    string(SHA256 id_${group} "${group}/1\n${sources_${group}}")
  endforeach()

  # Multi-config generators may produce Debug and Release in one build tree.
  # Never mix those caches, or use the build clock, Git revision or source root.
  if(CMAKE_CONFIGURATION_TYPES)
    target_include_directories(${target} BEFORE PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/generated/$<CONFIG>")
    foreach(config IN LISTS CMAKE_CONFIGURATION_TYPES)
      photonstack_analysis_header(${target} "${config}" "generated/${config}")
    endforeach()
  else()
    photonstack_analysis_header(${target} "${CMAKE_BUILD_TYPE}" "generated")
  endif()
endfunction()

function(photonstack_analysis_header target config output)
  string(TOUPPER "${config}" suffix)
  set(settings "analysis-abi/1\n${config}\n")
  foreach(name SYSTEM_NAME SYSTEM_VERSION SYSTEM_PROCESSOR OSX_ARCHITECTURES OSX_DEPLOYMENT_TARGET
      MSVC_RUNTIME_LIBRARY)
    string(APPEND settings "${name}=${CMAKE_${name}}\n")
  endforeach()
  foreach(lang CXX OBJCXX)
    foreach(name COMPILER_ID COMPILER_VERSION COMPILER_TARGET STANDARD EXTENSIONS FLAGS FLAGS_${suffix})
      string(APPEND settings "${lang}_${name}=${CMAKE_${lang}_${name}}\n")
    endforeach()
  endforeach()
  foreach(property COMPILE_DEFINITIONS COMPILE_OPTIONS COMPILE_FEATURES INTERPROCEDURAL_OPTIMIZATION
      INTERPROCEDURAL_OPTIMIZATION_${suffix} MSVC_RUNTIME_LIBRARY)
    get_target_property(value ${target} ${property})
    string(APPEND settings "${property}=${value}\n")
  endforeach()
  string(SHA256 id_abi "${settings}")
  configure_file(AnalysisIdentity.hpp.in "${output}/photonstack/AnalysisIdentity.hpp" @ONLY)
endfunction()
