# Audacity Studio — Headless AU3 Engine for the native Mac editor and Desktop
cmake_minimum_required(VERSION 3.25)

# CMake initializes an empty deployment target during project(). Set the
# default first, including for existing build directories with an empty cache.
if(CMAKE_HOST_APPLE AND NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0" CACHE STRING "Minimum macOS deployment target" FORCE)
endif()
if(CMAKE_HOST_APPLE)
    set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "macOS build architecture")
endif()
project(AudacityStudioEngine LANGUAGES C CXX)
if(APPLE)
    enable_language(OBJC OBJCXX)
elseif(MSVC)
    add_compile_options(/bigobj /utf-8 /Zc:__cplusplus /permissive-)
    add_compile_definitions(_USE_MATH_DEFINES NOMINMAX _CRT_SECURE_NO_WARNINGS)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# Locate upstream Audacity 4.0.2 root
get_filename_component(AU4_ROOT "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(AUDACITY_ROOT "${AU4_ROOT}/au3")
set(MUSE_FRAMEWORK_PATH "${AU4_ROOT}/muse")
set(MUSE_FRAMEWORK_SRC_PATH "${MUSE_FRAMEWORK_PATH}/framework")

set(CMAKE_MODULE_PATH
    "${AU4_ROOT}"
    "${AU4_ROOT}/buildscripts/cmake"
    "${MUSE_FRAMEWORK_PATH}/buildscripts/cmake"
    "${MUSE_FRAMEWORK_PATH}/framework/cmake"
    ${CMAKE_MODULE_PATH}
)

# Feature options — full Audacity capability parity
set(AU_BUILD_CLOUD_AUDIOCOM OFF CACHE BOOL "" FORCE)
set(AU_MODULE_EFFECTS_VST ON CACHE BOOL "" FORCE)
set(AU_MODULE_EFFECTS_NYQUIST ON CACHE BOOL "" FORCE)
set(AU_MODULE_EFFECTS_AUDIO_UNIT "${APPLE}" CACHE BOOL "" FORCE)
set(AU_MODULE_EFFECTS_LV2 OFF CACHE BOOL "" FORCE)
set(AU_USE_SBSMS ON CACHE BOOL "" FORCE)
set(AU_USE_SOUNDTOUCH ON CACHE BOOL "" FORCE)
set(AU_USE_LIBCURL OFF CACHE BOOL "" FORCE)
# Studio on Mac selects Core Audio devices and mixes in software. Probing
# hardware mixer sources can block launch on an unrelated input device.
if(APPLE)
    set(AU_USE_PORTMIXER OFF CACHE BOOL "" FORCE)
else()
    set(AU_USE_PORTMIXER ON CACHE BOOL "" FORCE)
endif()
set(MUSE_ENABLE_UNIT_TESTS OFF CACHE BOOL "" FORCE)

include(GetPlatformInfo)
include(version)
include(SetupCompileWarnings)

# Qt6 Core + Network + Gui (required by au3-strings, au3-network-manager, au3-musehub; NO QML/Quick/Widgets!)
if(APPLE)
    list(APPEND CMAKE_PREFIX_PATH "/opt/homebrew/opt/qtbase" "/opt/homebrew")
endif()
find_package(Qt6 REQUIRED COMPONENTS Core Network Gui)

# Resolve external dependencies via muse_deps (uses prebuilts or offline-deps/downloads cache)
set(EXTDEPS_DIR "${AU4_ROOT}/muse_deps")
set(LOCAL_ROOT_PATH "${CMAKE_BINARY_DIR}/_deps")
if (NOT DEFINED EXTDEPS_CACHE AND EXISTS "${AU4_ROOT}/offline-deps")
    set(EXTDEPS_CACHE "${AU4_ROOT}/offline-deps" CACHE PATH "Offline dependency cache")
endif()
include("${EXTDEPS_DIR}/buildtools/manifest.cmake")

if(APPLE)
    # Use the dependency resolver's override hook for Studio's private
    # Core Audio backend. Include the upstream spec and the patch in the
    # recipe signature so existing build trees replace the stock dylib.
    function(portaudio_resolve_override mode local_path os arch version config)
        set(recipe "${local_path}/studio-recipe")
        file(MAKE_DIRECTORY "${recipe}")
        file(READ "${EXTDEPS_DIR}/recipes/portaudio/spec.cmake" spec)
        file(CONFIGURE OUTPUT "${recipe}/spec.cmake"
            CONTENT "${spec}\nlist(APPEND DEP_PATCHES portaudio-coreaudio-stop.patch)\n" @ONLY)
        configure_file("${CMAKE_CURRENT_FUNCTION_LIST_DIR}/patches/portaudio-coreaudio-stop.patch"
            "${recipe}/portaudio-coreaudio-stop.patch" COPYONLY)
        build_dep(NAME portaudio RECIPE_DIR "${recipe}" OS "${os}" ARCH "${arch}" CONFIG "${config}"
            WORK "${local_path}/work" INSTALL_DIR "${local_path}")
        _extdeps_resolve_installed(portaudio "${local_path}" "${os}" "${config}")
    endfunction()
endif()

include("${AU4_ROOT}/buildscripts/cmake/DependencyManifest.cmake")

# Collect runtime dylibs from consumed deps for bundling into Audacity Studio.app
set(AU_ENGINE_RUNTIME_LIBS "")
get_property(_extdeps_consumed GLOBAL PROPERTY EXTDEPS_CONSUMED)
foreach(_dep ${_extdeps_consumed})
    get_property(_libs GLOBAL PROPERTY ${_dep}_INSTALL_LIBRARIES)
    if (_libs)
        list(APPEND AU_ENGINE_RUNTIME_LIBS ${_libs})
    endif()
    if (EXISTS "${LOCAL_ROOT_PATH}/${_dep}/lib")
        list(APPEND CMAKE_BUILD_RPATH "${LOCAL_ROOT_PATH}/${_dep}/lib")
    endif()
endforeach()
if (AU_ENGINE_RUNTIME_LIBS)
    list(REMOVE_DUPLICATES AU_ENGINE_RUNTIME_LIBS)
endif()

# AU3 definitions and compatibility macros
include("${AU4_ROOT}/src/au3wrap/au3wrapDefs.cmake")

# Third-party engine libraries
add_subdirectory("${AU4_ROOT}/src/au3wrap/thirdparty/pffft" au3-pffft)
if(AU_USE_PORTMIXER)
    add_subdirectory("${AU4_ROOT}/src/au3wrap/thirdparty/portmixer" au3-portmixer)
endif()
tft_add_to_build()
rapidjson_add_to_build()

# Nyquist C/C++ Lisp DSP engine
add_subdirectory("${AU4_ROOT}/src/effects/nyquist/libnyquist" au3-libnyquist)

# VST3 SDK static library (clean standalone target without Muse module wrapper)
get_property(VST3_SDK_PATH GLOBAL PROPERTY vst3sdk_SOURCE_DIR)
if (NOT VST3_SDK_PATH)
    message(FATAL_ERROR "[vst3sdk] not populated by DependencyManifest")
endif()
add_library(vst_sdk_3 STATIC
    ${VST3_SDK_PATH}/base/source/baseiids.cpp
    ${VST3_SDK_PATH}/base/source/fbuffer.cpp
    ${VST3_SDK_PATH}/base/source/fdebug.cpp
    ${VST3_SDK_PATH}/base/source/fdynlib.cpp
    ${VST3_SDK_PATH}/base/source/fobject.cpp
    ${VST3_SDK_PATH}/base/source/fstreamer.cpp
    ${VST3_SDK_PATH}/base/source/fstring.cpp
    ${VST3_SDK_PATH}/base/source/updatehandler.cpp
    ${VST3_SDK_PATH}/base/source/timer.cpp
    ${VST3_SDK_PATH}/base/thread/source/fcondition.cpp
    ${VST3_SDK_PATH}/base/thread/source/flock.cpp
    ${VST3_SDK_PATH}/pluginterfaces/base/conststringtable.cpp
    ${VST3_SDK_PATH}/pluginterfaces/base/coreiids.cpp
    ${VST3_SDK_PATH}/pluginterfaces/base/funknown.cpp
    ${VST3_SDK_PATH}/pluginterfaces/base/ustring.cpp
    ${VST3_SDK_PATH}/public.sdk/source/common/commoniids.cpp
    ${VST3_SDK_PATH}/public.sdk/source/common/commonstringconvert.cpp
    ${VST3_SDK_PATH}/public.sdk/source/common/openurl.cpp
    ${VST3_SDK_PATH}/public.sdk/source/common/pluginview.cpp
    ${VST3_SDK_PATH}/public.sdk/source/common/memorystream.cpp
    ${VST3_SDK_PATH}/public.sdk/source/main/pluginfactory.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/vstpresetfile.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/connectionproxy.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/eventlist.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/hostclasses.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/module.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/parameterchanges.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/pluginterfacesupport.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/processdata.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/utility/stringconvert.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/vstinitiids.cpp
    ${VST3_SDK_PATH}/public.sdk/source/vst/hosting/plugprovider.cpp
)
set(sdk "${VST3_SDK_PATH}/public.sdk/source")
if(APPLE)
    target_sources(vst_sdk_3 PRIVATE ${sdk}/vst/hosting/module_mac.mm ${sdk}/common/threadchecker_mac.mm)
    target_compile_options(vst_sdk_3 PRIVATE -w -fobjc-arc)
elseif(WIN32)
    target_sources(vst_sdk_3 PRIVATE ${sdk}/vst/hosting/module_win32.cpp
        ${sdk}/common/threadchecker_win32.cpp ${sdk}/common/systemclipboard_win32.cpp)
else()
    target_sources(vst_sdk_3 PRIVATE ${sdk}/vst/hosting/module_linux.cpp ${sdk}/common/threadchecker_linux.cpp)
endif()
target_include_directories(vst_sdk_3 PUBLIC "${VST3_SDK_PATH}")
target_compile_definitions(vst_sdk_3 PRIVATE RELEASE)

# All headless AU3 libraries
add_subdirectory("${AUDACITY_ROOT}/libraries" au3-libraries)
if(APPLE)
    # Studio supplies the actual project rate at creation or load. Core Audio
    # opens streams even for PortAudio's format support query.
    target_compile_definitions(au3-project-rate PRIVATE STUDIO_DEFAULT_PROJECT_RATE=48000)
endif()

# AU3 import/export format modules (PCM/WAV/AIFF, FLAC, MP3, OGG, Opus, MP2, WavPack, FFmpeg)
set(AU3_IMPORT_EXPORT_SRC
    ${IMPORT_EXPORT_MODULE}/RegisterExportPlugins.cpp
    ${IMPORT_EXPORT_MODULE}/RegisterImportPlugins.cpp
    ${IMPORT_EXPORT_MODULE}/mod-mp3/ExportMP3.cpp
    ${IMPORT_EXPORT_MODULE}/mod-mpg123/ImportMP3_MPG123.cpp
    ${IMPORT_EXPORT_MODULE}/mod-wavpack/ExportWavPack.cpp
    ${IMPORT_EXPORT_MODULE}/mod-wavpack/ImportWavPack.cpp
    ${IMPORT_EXPORT_MODULE}/mod-pcm/ExportPCM.cpp
    ${IMPORT_EXPORT_MODULE}/mod-pcm/ImportPCM.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ogg/ExportOGG.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ogg/ImportOGG.cpp
    ${IMPORT_EXPORT_MODULE}/mod-flac/ExportFLAC.cpp
    ${IMPORT_EXPORT_MODULE}/mod-flac/ImportFLAC.cpp
    ${IMPORT_EXPORT_MODULE}/mod-opus/ExportOpus.cpp
    ${IMPORT_EXPORT_MODULE}/mod-opus/ImportOpus.cpp
    ${IMPORT_EXPORT_MODULE}/mod-mp2/ExportMP2.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/FFmpeg.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/FFmpegMetadata.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/ExportFFmpegOptions.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/FFmpegFunctions.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/FifoBuffer.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVCodecContextWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVCodecWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVDictionaryWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVFormatContextWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVFrameWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVInputFormatWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVIOContextWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVOutputFormatWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVPacketWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/wrappers/AVStreamWrapper.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/DynamicLibraryHelpers.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/FFmpegAPIResolver.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/55/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/55/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/55/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/52/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/57/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/57/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/57/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/55/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/58/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/58/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/58/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/56/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/59/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/59/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/59/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/57/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/60/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/60/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/60/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/58/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/61/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/61/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/61/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/59/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/62/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/62/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/62/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/60/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/63/AVCodecIDLookup.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/63/AVCodecImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/63/AVFormatImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/61/AVUtilImpl.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avcodec/AVCodecFunctionsLoader.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avformat/AVFormatFunctionsLoader.cpp
    ${IMPORT_EXPORT_MODULE}/mod-ffmpeg/lib-ffmpeg-support/impl/avutil/AVUtilFunctionsLoader.cpp
)

# All pure-C++ built-in DSP effects from Audacity 4's builtin_collection
set(BC "${AU4_ROOT}/src/effects/builtin_collection")
set(AU4_BUILTIN_EFFECTS_SRC
    ${BC}/common/generatoreffect.cpp
    ${BC}/amplify/amplifyeffect.cpp
    ${BC}/loudness/normalizeloudnesseffect.cpp
    ${BC}/clickremoval/clickremovaleffect.cpp
    ${BC}/dynamics/compressor/compressoreffect.cpp
    ${BC}/dynamics/limiter/limitereffect.cpp
    ${BC}/normalize/normalizeeffect.cpp
    ${BC}/removedcoffset/removedcoffseteffect.cpp
    ${BC}/tonegen/chirpeffect.cpp
    ${BC}/tonegen/toneeffect.cpp
    ${BC}/reverb/reverbeffect.cpp
    ${BC}/basstreble/basstrebleeffect.cpp
    ${BC}/paulstretch/paulstretcheffect.cpp
    ${BC}/dtmfgen/dtmfgenerator.cpp
    ${BC}/silencegen/silencegenerator.cpp
    ${BC}/slidingstretch/slidingstretcheffect.cpp
    ${BC}/noisegen/noisegenerator.cpp
    ${BC}/noisereduction/noisereductioneffect.cpp
    ${BC}/fade/fadeeffect.cpp
    ${BC}/equalization_common/equalizationenvelopeutils.cpp
    ${BC}/graphiceq/graphiceq.cpp
    ${BC}/filtercurveeq/filtercurveeq.cpp
    ${BC}/invert/inverteffect.cpp
    ${BC}/reverse/reverseeffect.cpp
    ${BC}/repair/repaireffect.cpp
    ${BC}/truncatesilence/truncatesilenceeffect.cpp
    ${BC}/changepitch/changepitcheffect.cpp
)

# On desktop the engine runs in a dedicated process. Keep all static
# registration units linked, without exporting a Windows C++ DLL ABI.
if(APPLE)
    set(engine_type SHARED)
else()
    set(engine_type OBJECT)
endif()
add_library(AudacityEngine ${engine_type}
    src/engine_core.cpp
    src/engine_project.cpp
    src/engine_tracks.cpp
    src/engine_arrangement.cpp
    src/engine_inserts.cpp
    src/engine_routing.cpp
    src/engine_measurement.cpp
    src/engine_review.cpp
    src/engine_mask.cpp
    src/engine_transport.cpp
    src/engine_takes.cpp
    src/engine_waveform.cpp
    src/engine_spectrum.cpp
    src/engine_effects.cpp
    src/muse_shims.cpp
    ${AU4_ROOT}/src/au3audio/internal/defaultplaybackpolicy.cpp
    ${AU4_ROOT}/src/shared/types/decibel.cpp
    ${AU3_IMPORT_EXPORT_SRC}
    ${AU4_BUILTIN_EFFECTS_SRC}
)

if(APPLE)
    target_sources(AudacityEngine PRIVATE src/engine_plugin_ui.mm src/engine_native_import.mm)
    set_source_files_properties(src/engine_plugin_ui.mm src/engine_native_import.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
endif()

target_include_directories(AudacityEngine
    PUBLIC
        "${CMAKE_CURRENT_LIST_DIR}/include"
    PRIVATE
        "${CMAKE_CURRENT_LIST_DIR}/shims"
        "${AU4_ROOT}/src"
        "${AU4_ROOT}/src/au3audio/internal"
        "${AU4_ROOT}/src/effects/builtin_collection"
        "${MUSE_FRAMEWORK_PATH}"
        "${MUSE_FRAMEWORK_SRC_PATH}"
        "${MUSE_FRAMEWORK_SRC_PATH}/global"
        ${AU3_INCLUDE}
)

target_compile_definitions(AudacityEngine
    PRIVATE
        ${AU3_DEF}
        -DBUILTIN_EFFECTS_API=
        -DUSE_NYQUIST=1
)

if(APPLE)
    target_compile_options(AudacityEngine PRIVATE -w)
    foreach(fw IN ITEMS AppKit AVFoundation AudioToolbox AudioUnit CoreAudio CoreAudioKit CoreFoundation CoreMedia)
        find_library(${fw}_FW ${fw} REQUIRED)
        target_link_libraries(AudacityEngine PRIVATE ${${fw}_FW})
    endforeach()
endif()

target_link_libraries(AudacityEngine
    PRIVATE
        ${AU3_LIBRARIES_LIST}
        ${AU3_LINK}
        twolame
        SndFile::sndfile
        sqlite
        rapidjson::rapidjson
        libsbsms
        soundtouch
        libnyquist
        pffft
        $<$<BOOL:${AU_USE_PORTMIXER}>:portmixer>
        vst_sdk_3
        Qt6::Core
        Qt6::Network
        Qt6::Gui
        ${CMAKE_DL_LIBS}
)
if(APPLE)
    set_target_properties(AudacityEngine PROPERTIES
        INSTALL_RPATH "@loader_path;@loader_path/../Frameworks"
        BUILD_WITH_INSTALL_RPATH OFF)
endif()

# Write out runtime dylib manifest so the packaging script bundles every dependency cleanly
file(WRITE "${CMAKE_BINARY_DIR}/runtime_libs.txt" "")
foreach(_lib ${AU_ENGINE_RUNTIME_LIBS})
    file(APPEND "${CMAKE_BINARY_DIR}/runtime_libs.txt" "${_lib}\n")
endforeach()

add_executable(studio-engine EXCLUDE_FROM_ALL src/desktop_main.cpp)
target_link_libraries(studio-engine PRIVATE AudacityEngine Qt6::Core)

if(NOT APPLE)
    # A real processor for a worker integration test. Built only on request
    # and never staged in the editor or in the engine runtime cache.
    set(delay_src "${VST3_SDK_PATH}/public.sdk/samples/vst/adelay/source")
    file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/test-version/projectversion.h"
        "#define FULL_VERSION_STR \"1.0.0\"\n")
    add_library(studio-delay-test MODULE EXCLUDE_FROM_ALL
        ${delay_src}/adelaycontroller.cpp ${delay_src}/adelayprocessor.cpp ${delay_src}/factory.cpp
        ${sdk}/main/moduleinit.cpp ${sdk}/common/pluginview.cpp
        ${sdk}/vst/vstaudioeffect.cpp ${sdk}/vst/vstbus.cpp
        ${sdk}/vst/vstcomponent.cpp ${sdk}/vst/vstcomponentbase.cpp
        ${sdk}/vst/vsteditcontroller.cpp ${sdk}/vst/vstparameters.cpp
        ${sdk}/vst/utility/testing.cpp)
    target_compile_features(studio-delay-test PRIVATE cxx_std_20)
    target_compile_definitions(studio-delay-test PRIVATE RELEASE)
    target_include_directories(studio-delay-test PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/test-version")
    target_link_libraries(studio-delay-test PRIVATE vst_sdk_3)
    set_target_properties(studio-delay-test PROPERTIES PREFIX "" OUTPUT_NAME ADelay
        LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/test-plugin"
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/test-plugin")
    if(WIN32)
        target_sources(studio-delay-test PRIVATE ${sdk}/main/dllmain.cpp)
        set_target_properties(studio-delay-test PROPERTIES SUFFIX ".vst3")
        target_link_libraries(studio-delay-test PRIVATE ole32 uuid)
    else()
        target_sources(studio-delay-test PRIVATE ${sdk}/main/linuxmain.cpp)
    endif()
    return()
endif()

# Automated end-to-end engine smoke test
add_executable(audacity_engine_smoke_test tests/engine_smoke_test.cpp)
target_link_libraries(audacity_engine_smoke_test PRIVATE AudacityEngine rapidjson::rapidjson)
target_include_directories(audacity_engine_smoke_test PRIVATE "${CMAKE_CURRENT_LIST_DIR}/include")
target_compile_definitions(audacity_engine_smoke_test PRIVATE AU4_DEFAULT_SHARE_DIR="${AU4_ROOT}/share")

add_executable(audacity_project_test tests/project_test.cpp)
target_link_libraries(audacity_project_test PRIVATE AudacityEngine rapidjson::rapidjson sqlite Qt6::Core)
target_compile_definitions(audacity_project_test PRIVATE AU4_DEFAULT_SHARE_DIR="${AU4_ROOT}/share")

add_executable(audacity_meter_test tests/meter_test.cpp)
target_include_directories(audacity_meter_test PRIVATE "${CMAKE_CURRENT_LIST_DIR}/src")

# Simulate the capture samples at the same append boundary AudioIO uses.
add_executable(audacity_recording_test tests/recording_test.cpp)
target_link_libraries(audacity_recording_test PRIVATE AudacityEngine Qt6::Core sqlite wxBase)
target_include_directories(audacity_recording_test PRIVATE "${CMAKE_CURRENT_LIST_DIR}/src")
target_include_directories(audacity_recording_test SYSTEM PRIVATE
    $<TARGET_PROPERTY:AudacityEngine,INCLUDE_DIRECTORIES>)
target_compile_definitions(audacity_recording_test PRIVATE $<TARGET_PROPERTY:AudacityEngine,COMPILE_DEFINITIONS>)

add_executable(audacity_core_test tests/core_test.cpp)
target_link_libraries(audacity_core_test PRIVATE AudacityEngine Qt6::Core wxBase)
target_include_directories(audacity_core_test SYSTEM PRIVATE $<TARGET_PROPERTY:AudacityEngine,INCLUDE_DIRECTORIES>)
target_compile_definitions(audacity_core_test PRIVATE $<TARGET_PROPERTY:AudacityEngine,COMPILE_DEFINITIONS>)

enable_testing()
add_test(NAME studio.core COMMAND audacity_core_test)
add_test(NAME studio.smoke COMMAND audacity_engine_smoke_test "${AU4_ROOT}/share")
add_test(NAME studio.project COMMAND audacity_project_test "${AU4_ROOT}/share")
add_test(NAME studio.meters COMMAND audacity_meter_test)
add_test(NAME studio.recording COMMAND audacity_recording_test "${AU4_ROOT}/share")
if(APPLE AND CMAKE_NM)
    # Inspect the binaries used for packaging. The Core Audio listener
    # and any new engine dependency on finished callbacks both need review.
    add_test(NAME studio.coreaudio_stop
        COMMAND "${CMAKE_NM}" -u -j ${portaudio_INSTALL_LIBRARIES} $<TARGET_FILE:AudacityEngine>)
    set_tests_properties(studio.coreaudio_stop PROPERTIES
        FAIL_REGULAR_EXPRESSION "AudioUnitAddPropertyListener|Pa_SetStreamFinishedCallback")
    # Device enumeration runs on the main thread before the editor opens.
    # Only the separate audio I/O library should open a hardware stream.
    add_test(NAME studio.passive_devices
        COMMAND "${CMAKE_NM}" -u -j $<TARGET_FILE:au3-audio-devices> $<TARGET_FILE:au3-project-rate>)
    set_tests_properties(studio.passive_devices PROPERTIES
        FAIL_REGULAR_EXPRESSION "Pa_Open(Default)?Stream|Px_OpenMixer|GetOptimalSupportedSampleRate")
endif()
