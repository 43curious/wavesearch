cmake_minimum_required(VERSION 3.22)
set(WAVESEARCH_VERSION 0.0.1 CACHE STRING "Version shown by the app")
project(wavesearch-desktop VERSION ${WAVESEARCH_VERSION} LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release)
endif()

option(WAVESEARCH_BUILD_UI "Build the Qt 6 desktop UI executable" ON)
option(WAVESEARCH_BUILD_TESTS "Build CoreBridge C++ tests" ON)

set(WAVESEARCH_CORE_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../core/include"
    CACHE PATH "Path to directory containing wavesearch.h")
set(WAVESEARCH_CORE_LIBRARY ""
    CACHE FILEPATH "Path to the libwavesearch static, shared or import library")
set(WAVESEARCH_CORE_RUNTIME ""
    CACHE FILEPATH "Shared core library to install beside the app (empty when linking the static library)")

if(NOT WAVESEARCH_CORE_LIBRARY)
    if(WIN32)
        find_library(WAVESEARCH_CORE_LIBRARY
            NAMES wavesearch libwavesearch
            HINTS
                "${CMAKE_CURRENT_SOURCE_DIR}/../core/zig-out/windows-x86_64/lib"
                "${CMAKE_CURRENT_SOURCE_DIR}/../core/zig-out/lib")
    else()
        find_library(WAVESEARCH_CORE_LIBRARY
            NAMES wavesearch
            HINTS
                "${CMAKE_CURRENT_SOURCE_DIR}/../core/zig-out/linux-x86_64/lib"
                "${CMAKE_CURRENT_SOURCE_DIR}/../core/zig-out/lib")
    endif()
endif()

if(NOT WAVESEARCH_CORE_LIBRARY)
    message(FATAL_ERROR
        "libwavesearch not found. Build the Zig core first (cd core && zig build shared-lib -Doptimize=fast) "
        "or pass -DWAVESEARCH_CORE_LIBRARY=/path/to/libwavesearch.a")
endif()

add_library(wavesearch_core_bridge STATIC
    src/CoreBridge.cpp
    src/CoreBridge.hpp
    src/Storage.cpp
    src/Storage.hpp
)
target_include_directories(wavesearch_core_bridge
    PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
        "${WAVESEARCH_CORE_INCLUDE_DIR}"
)
target_link_libraries(wavesearch_core_bridge PUBLIC "${WAVESEARCH_CORE_LIBRARY}")

if(UNIX AND NOT APPLE)
    find_package(Threads REQUIRED)
    target_link_libraries(wavesearch_core_bridge PUBLIC Threads::Threads m dl)
elseif(WIN32)
    target_link_libraries(wavesearch_core_bridge PUBLIC kernel32 user32 advapi32 ws2_32)
endif()

if(MSVC)
    target_compile_options(wavesearch_core_bridge PUBLIC /utf-8 PRIVATE /W4)
else()
    target_compile_options(wavesearch_core_bridge PRIVATE -Wall -Wextra -Wpedantic)
endif()

if(WAVESEARCH_BUILD_TESTS)
    enable_testing()
    add_executable(wavesearch_core_bridge_test tests/core_bridge_test.cpp)
    target_link_libraries(wavesearch_core_bridge_test PRIVATE wavesearch_core_bridge)
    add_test(NAME core_bridge_test COMMAND wavesearch_core_bridge_test)
    add_executable(wavesearch_pitch_shift_test tests/pitch_shift_test.cpp src/PitchShift.cpp)
    target_include_directories(wavesearch_pitch_shift_test PRIVATE src)
    add_test(NAME pitch_shift_test COMMAND wavesearch_pitch_shift_test)
endif()

if(WAVESEARCH_BUILD_UI)
    set(OpenGL_GL_PREFERENCE LEGACY) # Many desktops install libGL but not libOpenGL.
    find_package(Qt6 6.10 REQUIRED COMPONENTS Widgets Multimedia Network) # 6.10 plays other speeds at the original pitch.
    qt_standard_project_setup(REQUIRES 6.10)

    qt_add_executable(wavesearch-desktop WIN32
        src/main.cpp
        src/AudioExporter.cpp src/AudioExporter.hpp
        src/CoreText.hpp
        src/DirectoryWatcher.cpp src/DirectoryWatcher.hpp
        src/ExportDialog.cpp src/ExportDialog.hpp
        src/MetadataDialog.cpp src/MetadataDialog.hpp
        src/SearchMemory.cpp src/SearchMemory.hpp
        src/LibraryMonitor.cpp src/LibraryMonitor.hpp
        src/LibraryWorker.cpp src/LibraryWorker.hpp
        src/MainWindow.cpp src/MainWindow.hpp
        src/ModelInstaller.cpp src/ModelInstaller.hpp
        src/Pcm.cpp src/Pcm.hpp
        src/PitchShift.cpp src/PitchShift.hpp
        src/PreviewPlayer.cpp src/PreviewPlayer.hpp
        src/Refinement.cpp src/Refinement.hpp
        src/TimelineInserter.cpp src/TimelineInserter.hpp
        src/ResultsModel.cpp src/ResultsModel.hpp
        src/SelectsDialog.cpp src/SelectsDialog.hpp
        src/Selects.cpp src/Selects.hpp
        src/SelfCheck.cpp src/SelfCheck.hpp
        src/SerialWorker.hpp
        src/Waveform.cpp src/Waveform.hpp
        src/WaveformWidget.cpp src/WaveformWidget.hpp
    )
    qt_add_resources(wavesearch-desktop icons PREFIX /icons BASE packaging FILES packaging/wavesearch.png)
    target_compile_definitions(wavesearch-desktop PRIVATE WAVESEARCH_VERSION="${PROJECT_VERSION}")
    target_link_libraries(wavesearch-desktop PRIVATE wavesearch_core_bridge Qt6::Widgets Qt6::Multimedia Qt6::Network)
    set_target_properties(wavesearch-desktop PROPERTIES OUTPUT_NAME "WaveSearch")

    if(MSVC)
        # C4702 (unreachable code) fires inside Qt headers during code generation.
        target_compile_options(wavesearch-desktop PRIVATE /W4 /WX /wd4702 /utf-8)
    else()
        target_compile_options(wavesearch-desktop PRIVATE -Wall -Wextra -Werror)
    endif()

    include(GNUInstallDirs)
    if(WIN32)
        target_sources(wavesearch-desktop PRIVATE packaging/wavesearch.rc)
        if(WAVESEARCH_CORE_RUNTIME) # Windows finds DLLs beside the executable, also in the build tree.
            add_custom_command(TARGET wavesearch-desktop POST_BUILD
                COMMAND ${CMAKE_COMMAND} -E copy_if_different "${WAVESEARCH_CORE_RUNTIME}" $<TARGET_FILE_DIR:wavesearch-desktop>)
        endif()
        # Ship the C++ runtime beside the app instead of requiring its installer.
        set(CMAKE_INSTALL_SYSTEM_RUNTIME_DESTINATION ${CMAKE_INSTALL_BINDIR})
        include(InstallRequiredSystemLibraries)
    else()
        set_target_properties(wavesearch-desktop PROPERTIES INSTALL_RPATH "$ORIGIN/../lib")
    endif()
    install(TARGETS wavesearch-desktop RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
    if(NOT APPLE) # The released macOS app is macos/WaveSearch.
        if(WAVESEARCH_CORE_RUNTIME)
            install(FILES "${WAVESEARCH_CORE_RUNTIME}" DESTINATION $<IF:$<BOOL:${WIN32}>,${CMAKE_INSTALL_BINDIR},lib>)
        endif()
        # Downloads need a TLS plugin. Windows' uses the system; Linux' loads the system's OpenSSL 3.
        install(DIRECTORY ${QT6_INSTALL_PREFIX}/${QT6_INSTALL_PLUGINS}/tls/ DESTINATION plugins/tls
            FILES_MATCHING PATTERN "libqopensslbackend.so" PATTERN "qschannelbackend.dll")
        # Qt deploys only the default platform plugin. The self-check runs offscreen, and
        # Linux sessions without XWayland need the Wayland one.
        install(DIRECTORY ${QT6_INSTALL_PREFIX}/${QT6_INSTALL_PLUGINS}/platforms/ DESTINATION plugins/platforms
            FILES_MATCHING PATTERN "libqoffscreen.so" PATTERN "libqwayland*.so" PATTERN "qoffscreen.dll")
        qt_generate_deploy_app_script(TARGET wavesearch-desktop OUTPUT_SCRIPT deploy_script)
        install(SCRIPT ${deploy_script})
    endif()
endif()
