# WaveSearch Desktop (Linux & Windows · Qt 6)

Shared native frontend for **Linux** and **Windows** built on **C++20**,
**Qt 6.10+** (Widgets + Multimedia) and WaveSearch's portable Zig core
(`libwavesearch` + `core/include/wavesearch.h`). The released macOS app is
[`macos/WaveSearch`](../macos/WaveSearch); this app also builds on macOS for
development, under a separate name and data folder.

## Using it

Add a library with **+ Add Library**. It is followed while the app is open, and
marked *offline* while its drive is disconnected; an unplugged drive never
removes its sounds from the catalog. Libraries cannot overlap.

| Key | Action |
| --- | --- |
| `Ctrl+K`, `/` | Search; `Esc` moves between search and results |
| `j` / `k`, arrows | Next or previous result |
| `Space` / `Return` | Play or pause / play from the start of the range |
| `i` / `o` | Set the preview range at the playhead, or drag on the waveform |
| `b` | Show the file in the file manager |
| `Ctrl+I` | Edit the metadata inside WAV files, or rename them with their UCS names |
| `Ctrl+E` | Export the selected sounds or range with the preview's speed and pitch, fades and another format |
| `Ctrl+Shift+T` | Insert the sound or range at the playhead of DaVinci Resolve Studio or REAPER |

Drag a result into an editor to import the original file. **Speed** keeps the
pitch, and **Pitch** (±24 semitones) keeps the speed; sounds longer than about
six minutes in stereo at 48 kHz play at their original pitch. **Channel** plays
one channel of a sound alone. **Tags…** edits the selected
sound's tags and collections, saves the preview range with a collection, and
renames, browses, imports and exports all of them.

Waveforms, similar sounds and the optional semantic search are prepared in the
background. **Library → Background Analysis** chooses when: while idle and on
mains power (the default), always, or never.

Data lives in `~/.local/share/WaveSearch` on Linux and
`%LOCALAPPDATA%\WaveSearch` on Windows. Set `WAVESEARCH_DATA_DIR` to use another
folder. **Library → Semantic Search…** downloads and verifies the optional
[CLAP model and ONNX Runtime](../core/models/README.md) there;
`WS_CLAP_MODEL_DIR` and `WS_ORT_LIBRARY` select another copy.
**Library → Skipped Files…** lists what the last scan could not read.

## Architecture

- `CoreBridge`: C++20 RAII wrapper over `wavesearch.h`, without Qt, so it builds
  and tests independently.
- `LibraryWorker`: owns the catalog on its own thread; browsing keeps only the
  latest request and pages through long lists.
- `LibraryMonitor` + `DirectoryWatcher`: recursive inotify and
  `ReadDirectoryChangesW` watching. Events are only hints for subtree rescans,
  and lost or root-level ones cause a full scan.
- `Refinement`: the core's shared policy, queues and backoff on a low-priority
  thread, including `ws_host_audio_*` for formats the core does not decode.
- `Pcm`: Qt Multimedia (FFmpeg) decoding to Float32 for analysis and pitch.
- `Waveform`: streaming peaks, loudness and spectrogram columns from the core.
- `PitchShift`: time-domain pitch shift (WSOLA and resampling), without Qt.
- `PreviewPlayer`, `WaveformWidget`, `ResultsModel`, `Selects(Dialog)`,
  `MainWindow`: playback and interface.
- `SelfCheck`: `WaveSearch --self-check fixtures --screenshot window.png` drives
  the real window with disposable data. It needs no display with
  `QT_QPA_PLATFORM=offscreen`.

## Build

Install Zig (matching `../.zig-version`), CMake 3.22+, a C++20 compiler and
Qt 6.10 or later with Multimedia, from the
[Qt installer](https://www.qt.io/download-qt-installer-oss) or
[aqtinstall](https://github.com/miurahr/aqtinstall). Many distributions still
package an older Qt.

```bash
(cd core && zig build lib -Doptimize=safe)
cmake -S desktop -B build/dev -DCMAKE_PREFIX_PATH=/path/to/Qt/6.10.3/gcc_64 \
  -DWAVESEARCH_CORE_LIBRARY="$PWD/core/zig-out/lib/libwavesearch.a"
cmake --build build/dev
ctest --test-dir build/dev --output-on-failure
QT_QPA_PLATFORM=offscreen build/dev/WaveSearch --self-check desktop/fixtures
```

With MSVC, link the shared core instead: run `zig build shared-lib`, then pass
`zig-out/lib/wavesearch.lib` as `WAVESEARCH_CORE_LIBRARY` and
`zig-out/bin/wavesearch.dll` as `WAVESEARCH_CORE_RUNTIME`. Add
`-DWAVESEARCH_BUILD_UI=OFF` to build only `CoreBridge` and the tests without Qt.

## Packaging

`ZIG=… QT_ROOT_DIR=… bash scripts/package-desktop.sh 0.0.1` builds for the
current system, runs the self-check from the packaged files, and writes to
`dist/desktop` an AppImage and `.tar.xz` on Linux, or a per-user installer and
portable `.zip` on Windows, with `SHA256SUMS`. CI runs the same script for every
change on Linux x86_64/arm64 and Windows x86_64, and
[Build and upload Linux and Windows desktop packages](../.github/workflows/release-desktop.yml)
runs it for a chosen version and commit. Packages are not signed.

Linux packages need glibc 2.34 or later. License texts are in
[`packaging/licenses`](packaging/licenses).
