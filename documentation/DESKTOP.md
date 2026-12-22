# Linux and Windows desktop app

`desktop/` is one Qt 6 (Qt Quick) application for Linux and Windows on top of the
shared `libwavesearch` C ABI. macOS keeps its native SwiftUI app; the Qt build
runs there only for development and uses separate application data.

## Structure

| File | Responsibility |
| --- | --- |
| `src/core.*` | C++ ownership over the C API, serial worker threads |
| `src/pcm.*` | Blocking decode through Qt Multimedia's bundled FFmpeg |
| `src/waveform.*` | Core waveform analysis, catalog tiers, drawing |
| `src/refinement.*` | One background thread; admission, fairness and backoff come from the core |
| `src/library.*`, `src/watcher.*` | Folders, scans, inotify and `ReadDirectoryChangesW` |
| `src/results.*`, `src/player.*`, `src/clips.*` | Search, preview, editor imports |
| `src/app.*` | Catalog lifecycle and everything QML binds to |
| `src/selfcheck.*` | `--self-check`, an end-to-end run against disposable data |

Shutdown order is fixed in `App::~App`: stop admission, cancel, join every worker,
then destroy the engine. A lock file keeps a second process off the same catalog.

Compressed lengths are only estimates, while the core needs exact frame counts.
`PcmClip` therefore decodes once to count. It replays audio up to 64 MiB of Float32
from memory and decodes longer files a second time.

The catalog, settings and Exports live in `~/.local/share/WaveSearch` on Linux and
`%LOCALAPPDATA%\WaveSearch` on Windows. `WAVESEARCH_DATA_DIR` selects another folder.

## Build

Requires the pinned Zig, CMake 3.22+, a C++20 compiler and Qt 6.10+ with Multimedia.

```bash
cd core && zig build shared -Doptimize=safe --prefix zig-out/desktop && cd ..
cmake -S desktop -B build/desktop -DCMAKE_PREFIX_PATH=/path/to/Qt/6.10.3/gcc_64
cmake --build build/desktop
build/desktop/bin/WaveSearch --self-check desktop/fixtures
```

On macOS, build the core with `zig build lib` instead of `zig build shared`. After
changing interface text, run the `update_translations` target and complete
`desktop/i18n/wavesearch_es.ts`.

`scripts/package-desktop.sh` builds the packages on each system; see
[releases](RELEASING.md#linux-and-windows-packages).

## Differences from the macOS app

These parts of [#40](https://github.com/43curious/wavesearch/issues/40) and
[#41](https://github.com/43curious/wavesearch/issues/41) are not implemented:

- Spectrogram, semitone pitch control and shuttle acceleration. Rate changes can
  keep or follow pitch.
- Managing collections, renaming tags and relinking missing references. Favourites,
  adding tags, `tag:` search and JSON import/export work.
- Restoring a backup, integrity checks and cache deletion from Settings.
- UCS category browsing (`cat:` queries work), a global search shortcut and themes.
- An in-app semantic model installer. The app loads `wavesearch-clap/` from its data
  folder, or `WS_ORT_LIBRARY` and `WS_CLAP_MODEL_DIR`. On Linux x86_64,
  `scripts/install-clap-model.sh ~/.local/share/WaveSearch` creates that folder.

On Linux, Balanced analysis treats "idle" as time since WaveSearch was last used,
because X11 and Wayland share no session-idle query.

## Validation limits

CI runs the self-check from the finished packages with an offscreen display. It does
not establish audible playback, drag and drop into an editor, file dialogs, display
scaling, screen-reader behavior or installation on a clean desktop. Test those on
real systems before publishing.
