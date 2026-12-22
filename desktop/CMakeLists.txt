cmake_minimum_required(VERSION 3.22)
file(READ ${CMAKE_CURRENT_SOURCE_DIR}/version.txt version)
string(STRIP "${version}" version)
set(WS_VERSION ${version} CACHE STRING "Version shown by the app")
project(WaveSearchDesktop VERSION ${WS_VERSION} LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release)
endif()
set(OpenGL_GL_PREFERENCE LEGACY) # Many desktops install libGL but not libOpenGL.
find_package(Qt6 6.10 REQUIRED COMPONENTS LinguistTools Multimedia Quick QuickControls2)
qt_standard_project_setup(REQUIRES 6.10 I18N_TRANSLATED_LANGUAGES es)

# `zig build shared --prefix <WS_CORE_PREFIX>` produces a C ABI library that any
# C++ toolchain can link. macOS development builds use the static `zig build lib`.
set(WS_CORE_PREFIX ${CMAKE_CURRENT_SOURCE_DIR}/../core/zig-out/desktop CACHE PATH "Prefix of the built core library")
if(WIN32)
  set(core_link ${WS_CORE_PREFIX}/lib/wavesearch.lib)
  set(core_runtime ${WS_CORE_PREFIX}/bin/wavesearch.dll)
elseif(APPLE)
  set(core_link ${WS_CORE_PREFIX}/lib/libwavesearch.a)
else()
  set(core_link ${WS_CORE_PREFIX}/lib/libwavesearch.so)
  set(core_runtime ${core_link})
endif()
add_library(wavesearch_core UNKNOWN IMPORTED)
set_target_properties(wavesearch_core PROPERTIES
  IMPORTED_LOCATION ${core_link}
  INTERFACE_INCLUDE_DIRECTORIES ${CMAKE_CURRENT_SOURCE_DIR}/../core/include)

qt_add_executable(WaveSearch
  src/app.cpp src/app.h src/clips.cpp src/clips.h src/core.cpp src/core.h src/interface.h
  src/library.cpp src/library.h src/main.cpp src/pcm.cpp src/pcm.h src/player.cpp src/player.h
  src/refinement.cpp src/refinement.h src/results.cpp src/results.h src/selfcheck.cpp src/selfcheck.h
  src/watcher.cpp src/watcher.h src/waveform.cpp src/waveform.h)
qt_add_qml_module(WaveSearch URI WaveSearch VERSION 1.0
  QML_FILES qml/Main.qml qml/PlayerPanel.qml qml/Problem.qml qml/ResultList.qml qml/SettingsDialog.qml qml/Sidebar.qml)
qt_add_resources(WaveSearch icons PREFIX /icons BASE packaging FILES packaging/wavesearch.png)
qt_add_translations(WaveSearch TS_FILES i18n/wavesearch_es.ts PLURALS_TS_FILE i18n/wavesearch_en.ts RESOURCE_PREFIX /i18n)
target_include_directories(WaveSearch PRIVATE src)
target_compile_definitions(WaveSearch PRIVATE WAVESEARCH_VERSION="${PROJECT_VERSION}" QT_NO_CAST_FROM_ASCII)
target_link_libraries(WaveSearch PRIVATE wavesearch_core Qt6::Multimedia Qt6::Quick Qt6::QuickControls2)
if(MSVC)
  # C4702 (unreachable code) fires inside Qt headers during code generation.
  target_compile_options(WaveSearch PRIVATE /W4 /WX /wd4702 /utf-8)
else()
  target_compile_options(WaveSearch PRIVATE -Wall -Wextra -Werror)
endif()
# The QML module already owns the WaveSearch directory in the build tree.
set_target_properties(WaveSearch PROPERTIES WIN32_EXECUTABLE TRUE RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bin)
if(WIN32)
  target_sources(WaveSearch PRIVATE packaging/wavesearch.rc)
  # Windows finds DLLs beside the executable, also in the build tree.
  add_custom_command(TARGET WaveSearch POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different ${core_runtime} $<TARGET_FILE_DIR:WaveSearch>)
else()
  set_target_properties(WaveSearch PROPERTIES INSTALL_RPATH "$ORIGIN/../lib")
endif()

include(GNUInstallDirs)
install(TARGETS WaveSearch RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
if(WIN32) # Ship the C++ runtime beside the app instead of requiring its installer.
  set(CMAKE_INSTALL_SYSTEM_RUNTIME_DESTINATION ${CMAKE_INSTALL_BINDIR})
  include(InstallRequiredSystemLibraries)
endif()
if(NOT APPLE) # The released macOS app is macos/WaveSearch.
  install(FILES ${core_runtime} DESTINATION $<IF:$<BOOL:${WIN32}>,${CMAKE_INSTALL_BINDIR},lib>)
  # Qt deploys only the default platform plugin. The self-check runs offscreen, and
  # Linux sessions without XWayland need the Wayland one.
  install(DIRECTORY ${QT6_INSTALL_PREFIX}/${QT6_INSTALL_PLUGINS}/platforms/ DESTINATION plugins/platforms
    FILES_MATCHING PATTERN "libqoffscreen.so" PATTERN "libqwayland*.so" PATTERN "qoffscreen.dll")
  qt_generate_deploy_qml_app_script(TARGET WaveSearch OUTPUT_SCRIPT deploy_script)
  install(SCRIPT ${deploy_script})
endif()
