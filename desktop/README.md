# WaveSearch Desktop (Linux & Windows · Qt 6)

Shared thin native desktop frontend for **Linux** and **Windows** built on
**C++20**, **Qt 6** (Widgets + Multimedia), and WaveSearch's portable Zig core
(`libwavesearch` + `core/include/wavesearch.h`).

## Architecture

- `src/CoreBridge.{hpp,cpp}`: Pure C++20 RAII wrapper over `wavesearch.h`
  (`WSEngine`, `WSQueryRequest`, indexing, lexical/hybrid search, long paths,
  metadata, favourites/selects, waveforms, refinement status, and online
  backup/restore). Zero Qt dependencies so it builds and tests independently.
- `src/LibraryWorker.{hpp,cpp}`: Dedicated background worker thread keeping
  indexing, searches, `QFileSystemWatcher` subtree rescans, and backup/restore
  off the GUI thread, with cooperative latest-request cancellation.
- `src/ResultsModel.{hpp,cpp}`: Table model exposing drag-and-drop `text/uri-list`
  file URLs for Linux and Windows DAWs (Reaper, Bitwig, Ardour, Cubase,
  Ableton, FL Studio).
- `src/WaveformWidget.{hpp,cpp}` & `src/PreviewPlayer.{hpp,cpp}`: Rose-accented
  (`#ed5487`) interactive waveform display with in/out range selection and
  Qt Multimedia (`QMediaPlayer`) playback.
- `src/MainWindow.{hpp,cpp}`: Sidebar, instant search bar (`Ctrl+K`, `/`,
  `Esc`), keyboard-navigable results (`j`/`k`, arrows, `Space`, `Return`,
  `i`/`o`, `b`), and catalog backup/restore actions.

## Build (Linux)

Install Zig (matching `../.zig-version`), CMake 3.22+, a C++20 compiler, and
Qt 6 (`qt6-base-dev` + `qt6-multimedia-dev` on Ubuntu/Debian):

```bash
cd core && zig build lib -Doptimize=safe
cd ../desktop
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
ctest --test-dir build --output-on-failure
./build/WaveSearch
```

## Build (Windows)

Install Zig (matching `../.zig-version`), CMake 3.22+, MSVC or MinGW-w64, and
Qt 6 (`Widgets` + `Multimedia`):

```powershell
cd core
zig build lib -Doptimize=safe
cd ..\desktop
cmake -B build -DCMAKE_PREFIX_PATH="C:\Qt\6.8.0\msvc2022_64"
cmake --build build --config Release
ctest --test-dir build -C Release --output-on-failure
```

To build only the pure C++20 `CoreBridge` library and its integration test
without Qt installed:

```bash
cmake -B build -DWAVESEARCH_BUILD_UI=OFF
cmake --build build
ctest --test-dir build --output-on-failure
```
