# PyroWave: the vendored upstream codec and its C/Metal API, built as a static library.
# See third-party/pyrowave/CMakeLists.txt, third-party/pyrowave/metal, and docs/pyrowave-protocol.md.

if(SUNSHINE_ENABLE_PYROWAVE)
    if(APPLE)
        set(_pyrowave_metal_dir "${CMAKE_SOURCE_DIR}/third-party/pyrowave/metal")
        add_library(pyrowave_metal STATIC
            "${_pyrowave_metal_dir}/pyrowave_common.mm"
            "${_pyrowave_metal_dir}/pyrowave_encoder.mm"
            "${_pyrowave_metal_dir}/pyrowave_decoder.mm"
            "${_pyrowave_metal_dir}/pyrowave_bitstream.cpp"
        )
        set_source_files_properties(
            "${_pyrowave_metal_dir}/pyrowave_common.mm"
            "${_pyrowave_metal_dir}/pyrowave_encoder.mm"
            "${_pyrowave_metal_dir}/pyrowave_decoder.mm"
            PROPERTIES COMPILE_OPTIONS "-fobjc-arc"
        )
        target_include_directories(pyrowave_metal PUBLIC "${_pyrowave_metal_dir}")
        target_link_libraries(pyrowave_metal PUBLIC "-framework Metal" "-framework IOSurface")
        list(APPEND SUNSHINE_EXTERNAL_LIBRARIES pyrowave_metal)
    else()
        add_subdirectory("${CMAKE_SOURCE_DIR}/third-party/pyrowave" "${CMAKE_BINARY_DIR}/third-party/pyrowave")
        list(APPEND SUNSHINE_EXTERNAL_LIBRARIES pyrowave::capi)
    endif()
    list(APPEND SUNSHINE_DEFINITIONS SUNSHINE_ENABLE_PYROWAVE=1)
endif()
