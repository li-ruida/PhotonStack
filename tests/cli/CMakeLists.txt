add_test(
  NAME photonstack_cli_invalid_numeric_arguments
  COMMAND
    ${CMAKE_COMMAND}
    "-DCLI=$<TARGET_FILE:photonstack>"
    -P "${CMAKE_CURRENT_SOURCE_DIR}/InvalidNumericArguments.cmake"
)

add_executable(photonstack_frequency_cli_tests
  FrequencyStackTests.cpp
  ../../apps/PhotonStackCLI/FrequencyStackCommand.cpp
)
target_include_directories(photonstack_frequency_cli_tests PRIVATE ../../apps/PhotonStackCLI)
target_link_libraries(photonstack_frequency_cli_tests PRIVATE photonstack_engine)
if(WIN32)
  target_include_directories(photonstack_frequency_cli_tests PRIVATE "${PROJECT_SOURCE_DIR}/engine/src")
endif()
target_compile_features(photonstack_frequency_cli_tests PRIVATE cxx_std_20)
add_test(NAME photonstack_frequency_cli_tests COMMAND photonstack_frequency_cli_tests)

add_test(NAME photonstack_nonlocal_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/NonlocalDenoise.cmake")

add_test(NAME photonstack_continuum_cooling_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/ContinuumCooling.cmake")
add_test(NAME photonstack_display_grid_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/DisplayGridReduction.cmake")

add_test(NAME photonstack_review_preview_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/ReviewPreview.cmake")

add_test(NAME photonstack_develop_reference_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/DevelopReference.cmake")

add_test(NAME photonstack_command_help_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/CommandHelp.cmake")

add_executable(photonstack_deep_sky_preflight_tests
  DeepSkyPreflightTests.cpp ../../apps/PhotonStackCLI/DeepSkyPreflight.cpp)
target_include_directories(photonstack_deep_sky_preflight_tests PRIVATE ../../apps/PhotonStackCLI)
target_link_libraries(photonstack_deep_sky_preflight_tests PRIVATE photonstack_engine)
target_compile_features(photonstack_deep_sky_preflight_tests PRIVATE cxx_std_20)
add_test(NAME photonstack_deep_sky_preflight_tests COMMAND photonstack_deep_sky_preflight_tests)
add_test(NAME photonstack_deep_sky_preflight_cli_tests COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/DeepSkyPreflight.cmake")

find_package(Python3 QUIET COMPONENTS Interpreter)
if(Python3_Interpreter_FOUND)
  add_test(NAME photonstack_analysis_identity COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_analysis_identity.py" "${CMAKE_COMMAND}")
  add_test(NAME photonstack_raw_worker COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_raw_worker.py" "$<TARGET_FILE:photonstack>"
    "$<$<BOOL:${PHOTONSTACK_APPLE_LIBRAW}>:--libraw>")
  add_test(NAME photonstack_image_commands COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_image_commands.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_output_conflicts COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_output_conflicts.py" "$<TARGET_FILE:photonstack>")
  set_tests_properties(photonstack_image_commands photonstack_output_conflicts PROPERTIES LABELS cpu-worker)
  add_test(NAME photonstack_capabilities COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_capabilities.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_master_registration COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_master_registration.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_channel_composition COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_channels.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_mosaic_seams COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_mosaic_seams.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_background_rbf COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_background_rbf.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_background_review COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_background_review.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_star_layers COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_star_layers.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_fits_export COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_fits_export.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_wcs_mosaic COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_wcs_mosaic.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_narrowband_sampling COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_narrowband_sampling.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_narrowband_extraction COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_narrowband.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_linear_match COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_linear_match.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_psf_measurement COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_psf_measurement.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_psf_restoration COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/test_psf_restoration.py $<TARGET_FILE:photonstack>)

  add_test(NAME photonstack_generalized_stretch_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_generalized_stretch.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_plate_solve_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_plate_solve.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_sky_annotation_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_sky_annotation.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_spectral_calibration_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_spectral_calibration.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_spectral_profile_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_spectral_profile.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_gaia_field_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_gaia_field.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_narrowband_profile_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_narrowband_profile.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_calibration_metadata_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_calibration_metadata.py $<TARGET_FILE:photonstack>)

  add_test(NAME photonstack_sensor_master_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_sensor_master.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_calibration_job_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_calibration_job.py $<TARGET_FILE:photonstack>)

  add_test(NAME photonstack_audit_cli_regressions COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_audit_regressions.py" "$<TARGET_FILE:photonstack>")
  add_test(NAME photonstack_coordinate_wrapping COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_coordinate_wrapping.py")
  add_test(NAME photonstack_acquisition_declaration_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_acquisition_declaration.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_sensor_quality_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_sensor_quality.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_cfa_drizzle_workflow_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_cfa_drizzle_workflow.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_linear_star_layers_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_linear_star_layers.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_ser_sequence_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_ser_sequence.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_xisf_exchange_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_xisf_exchange.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_image_plugin_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_image_plugin.py $<TARGET_FILE:photonstack>)
  add_test(NAME photonstack_time_series_cli COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test_time_series.py $<TARGET_FILE:photonstack>)
endif()

if(Python3_Interpreter_FOUND)
  add_test(NAME photonstack_deep_sky_analysis_cache_cli_tests COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/test_deep_sky_analysis_cache.py" "$<TARGET_FILE:photonstack>")
endif()

add_test(NAME photonstack_workflow_schema COMMAND ${CMAKE_COMMAND}
  "-DCLI=$<TARGET_FILE:photonstack>" -P "${CMAKE_CURRENT_SOURCE_DIR}/WorkflowSchema.cmake")

if(Python3_Interpreter_FOUND)
  set_tests_properties(photonstack_capabilities photonstack_deep_sky_analysis_cache_cli_tests
    photonstack_raw_worker photonstack_xisf_exchange_cli PROPERTIES LABELS cpu-worker)
endif()
