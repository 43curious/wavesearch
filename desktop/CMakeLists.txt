cmake_minimum_required(VERSION 3.22)
project(wavesearch-desktop VERSION 0.0.1 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(WAVESEARCH_BUILD_UI "Build the Qt 6 desktop UI executable" ON)
option(WAVESEARCH_BUILD_TESTS "Build CoreBridge C++ tests" ON)

set(WAVESEARCH_CORE_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../core/include"
    CACHE PATH "Path to directory containing wavesearch.h")
set(WAVESEARCH_CORE_LIBRARY ""
    CACHE FILEPATH "Path to libwavesearch static or import library")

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
        "libwavesearch not found. Build the Zig core first (cd core && zig build lib -Doptimize=safe) "
        "or pass -DWAVESEARCH_CORE_LIBRARY=/path/to/libwavesearch.a")
endif()

add_library(wavesearch_core_bridge STATIC
    src/CoreBridge.cpp
    src/CoreBridge.hpp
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
    target_compile_options(wavesearch_core_bridge PRIVATE /W4 /utf-8)
else()
    target_compile_options(wavesearch_core_bridge PRIVATE -Wall -Wextra -Wpedantic)
endif()

if(WAVESEARCH_BUILD_TESTS)
    enable_testing()
    add_executable(wavesearch_core_bridge_test tests/core_bridge_test.cpp)
    target_link_libraries(wavesearch_core_bridge_test PRIVATE wavesearch_core_bridge)
    add_test(NAME core_bridge_test COMMAND wavesearch_core_bridge_test)
endif()

if(WAVESEARCH_BUILD_UI)
    set(CMAKE_AUTOMOC ON)
    set(CMAKE_AUTOUIC ON)
    set(CMAKE_AUTORCC ON)

    find_package(Qt6 6.4 REQUIRED COMPONENTS Widgets Multimedia)

    add_executable(wavesearch-desktop WIN32
        src/main.cpp
        src/MainWindow.hpp
        src/MainWindow.cpp
        src/LibraryWorker.hpp
        src/LibraryWorker.cpp
        src/HostAudioDecoder.hpp
        src/HostAudioDecoder.cpp
        src/SelectsDialog.hpp
        src/SelectsDialog.cpp
        src/ResultsModel.hpp
        src/ResultsModel.cpp
        src/WaveformWidget.hpp
        src/WaveformWidget.cpp
        src/PreviewPlayer.hpp
        src/PreviewPlayer.cpp
    )
    target_link_libraries(wavesearch-desktop
        PRIVATE
            wavesearch_core_bridge
            Qt6::Widgets
            Qt6::Multimedia
    )
    set_target_properties(wavesearch-desktop PROPERTIES
        OUTPUT_NAME "WaveSearch"
        MACOSX_BUNDLE OFF
    )

    if(MSVC)
        target_compile_options(wavesearch-desktop PRIVATE /W4 /utf-8)
    else()
        target_compile_options(wavesearch-desktop PRIVATE -Wall -Wextra)
    endif()

    install(TARGETS wavesearch-desktop RUNTIME DESTINATION bin)
endif()
