# Changelog

This file records WaveSearch's implemented changes. The first commit is
`0.1_alpha`; subsequent work stays under **Unreleased** until a new version is
explicitly assigned. Entries describe changes, not planned features.

## Unreleased

## 0.0.1 — 2026-12-28

First public alpha, build **1**: an unsigned macOS DMG that needs manual
first-launch approval. The number replaces the 0.2.0 below, which was never
published. The window and Settings checks have not run on this version.

### Added

- Listen to one channel alone and export it as a mono file. The channel menu
  shows the recorder's track names ("Boom", "Lav 1") or the speakers of surround
  files (`WS_CAP_CHANNEL_NAMES`).
- **Share Tags with Your Team** keeps the tags and collections of a library in
  step for everyone who opens the same folder on a file server. Nothing else to
  install; favourites stay personal (`WS_CAP_SHARED_TAGS`, schema 23).
- Saved searches, with their library, and the latest 15 searches that found
  something, in a menu beside the search field.
- **Edit Metadata…** writes the description, FX name, UCS category, keywords,
  notes, library, creator and source into WAV files, one or many, and can rename
  them with their UCS names. The audio is not touched, and favourites, tags and
  analysis stay with the file (`WS_CAP_METADATA_EDIT`).
- **Export…** writes the selected sounds or range as you hear them, with the
  preview's speed and pitch, fades, and a chosen bit depth and sample rate. WAV
  metadata such as the BWF description, time reference and iXML is kept
  (`WS_CAP_WAV_EXPORT`), also in trimmed copies for editors.
- **Insert in DaVinci Resolve** and **Insert in REAPER** place the selected
  sounds or range at the playhead, on a free track. The editor keeps a reference
  to the original with the range as its in and out points. Resolve needs the
  Studio edition; REAPER support has not been tried in REAPER itself.
- Selecting several sounds in both apps to drag, copy, reveal, tag, collect or
  mark as favourites together. A batch edit changes every sound or none
  (`WS_CAP_SELECTS_BATCH`, `ws_selects_edit_v2`).
- Sorting by name, duration, sample rate or modification date in both apps: click a
  column header, again to reverse it, and once more for relevance. The order is
  remembered (`WS_CAP_SEARCH_PAGES`, `ws_search_page_v1`, catalog schema 22).
- Semantic search installs from the app on Linux and Windows (**Library → Semantic
  Search…**), with the same pinned and verified files as the Mac app, and on Intel
  Macs, which use ONNX Runtime 1.23.2.
- Skipped-file lists in both apps, with the reason for each file or folder a scan
  could not read (`WS_CAP_SCAN_ISSUES`, `ws_scan_issue_v1`).
- Root [MIT License](LICENSE) and GitHub repository topics; updated
  [README.md](README.md) with licensing, `0.0.1` alpha metadata, and 3-platform
  build instructions (#25).
- Shared **Qt 6** desktop frontend for **Linux and Windows** under
  [`desktop/`](desktop/README.md): CMake 3.22+ build, pure C++20 RAII
  `CoreBridge` wrapper over `wavesearch.h` with end-to-end integration test
  (`desktop/tests/core_bridge_test.cpp`, covering lifecycle, search, tags,
  collections, selects JSON, example search, `ws_spectrum_column_v1`,
  `ws_host_audio_*` compressed PCM refinement, and backup/restore—verified
  natively and cross-compiled to `x86_64-linux-gnu` and `x86_64-windows-gnu`),
  Qt 6.10 Widgets + Multimedia UI with UCS category filter, Find Similar and
  DAW drag-and-drop. It browses complete libraries page by page; previews with
  independent speed and pitch (±24 semitones), loop and range; shows per-channel
  waveforms, loudness and a spectrogram; manages tags, ranged collections and
  favourites; follows library folders recursively and recognizes disconnected
  drives; analyzes every supported format, including MP3/FLAC/Ogg/M4A, while the
  computer is idle; and optionally runs semantic search (#40).
- Linux AppImage/`.tar.xz` (x86_64, arm64) and Windows installer/`.zip` built by
  `scripts/package-desktop.sh`, which also runs the app's new `--self-check` from
  the packaged files. Checks and the desktop release workflow share it (#40).
- Homebrew Cask template in `packaging/homebrew/wavesearch.rb` for `0.0.1`
  alpha (#27).
- [Showcase page](documentation/showcase/index.html) presenting the app, with an
  in-browser demo of search (including bilingual vocabulary, accent folding and
  prefix `cat:` filtering), keyboard-accessible waveform and spectrogram preview
  with hover readout, cached pitch shift, loudness, playable semantic/sonic
  matches, free-text descriptions matched by a word list, DAW-ruled editor
  timeline scrubbing, app screenshots with a light/dark comparison slider,
  platform logos, hidden easter eggs (secret calibration/novelty queries and
  descriptions, reverse playback with `R`, 5-click/Shift-click icon toggle, a
  million-dot `62 ms` scan with double-click timing and press-and-hold slow
  motion, Konami theme toggle, console note), and
  [two proposed app icons](documentation/showcase/logo.html) with SVG and PNG
  files.
- Shared refinement queue deferral/backoff scheduler C API
  (`ws_refinement_schedule_create_v1`, `ws_refinement_schedule_destroy_v1`,
  `ws_refinement_schedule_next_v1`, `ws_refinement_schedule_defer_v1`,
  `ws_refinement_schedule_deferred_mask_v1`,
  `ws_refinement_schedule_reset_v1`) using monotonic millisecond timestamps
  (#39).
- Opaque engine lifecycle handle C API (`WS_CAP_ENGINE_HANDLE`:
  `ws_engine_create_v1`, `ws_engine_open_v1`,
  `ws_engine_destroy_v1`) with single-active-handle exclusivity while
  preserving ABI-1 compatibility (#39).
- Non-truncating length-bearing path lookup C API (`WS_CAP_LONG_PATHS`:
  `ws_file_path_v1`) so hosts can retrieve full UTF-8 paths exceeding the
  1024-byte `WSResult` field limit (#39).
- `WSWaveformAnalyzerConfig` now accepts additive speaker-layout flags
  (`WS_WAVEFORM_ANALYZE_CHANNEL_MASK` with `WS_SPEAKER_*` bitmask in
  `reserved[0]`, or `WS_WAVEFORM_ANALYZE_UNKNOWN_LAYOUT` for uniform 1.0
  weights on discrete multi-mic recordings) while preserving legacy positional
  defaults and per-channel sample peaks; added
  `clap_audio.hasPolarityCancellation` for opposite-polarity stereo diagnostics
  (#64).
- Host-decoded PCM example search (`ws_search_by_example_pcm_v2` /
  `acoustic.searchPcm`) now runs the same optional CLAP window preprocessing
  and acoustic+semantic RRF fusion as file-path example search without writing
  catalog state (#58).
- `ws_search_by_example_id_v1` (`WS_EXAMPLE_NOT_ANALYZED`) lets Find Similar
  Sounds reuse a catalog file's stored fingerprint and/or active-model semantic
  embedding without reopening source audio or running CLAP inference, falling
  back to file/host-PCM decoding only when neither analysis is stored yet (#57).
- Scans of libraries on internal Apple silicon storage open, read metadata from
  and hash changed files on four worker threads (`WS_INDEX_PARALLEL`,
  `WS_CAP_PARALLEL_SCAN`). A 10,000-file first scan fell from 9–22 s to about
  2.7 s on a host with slow file opens. The walk and staging stay on one
  thread, publication is unchanged, and external, network and Intel volumes
  scan serially as before (#33).
- Sony Wave64 (`.w64`) files are indexed with their `bext`, `iXML`, `LIST` and
  ID3 metadata, duration and technical headers, and decoded by the core for
  fingerprints, semantic embeddings and search-by-example (#34).
- Shared core refinement policy, throughput estimator, and unified queue-status
  C API (`WS_CAP_REFINEMENT_POLICY`: `ws_refinement_policy_evaluate_v1`,
  `ws_refinement_estimator_*`, `ws_refinement_status_v1`), with macOS
  `RefinementPolicy` now delegating directly to the portable core (#39).
- Windows core & C API portability: `onnx_bridge.c` supports Win32
  `LoadLibraryW`/`SRWLOCK` and UTF-16 `CreateSession` paths,
  `filesystem_helpers.c` supports `GetFileInformationByHandle`,
  `search.zig`/`db.zig` normalize `/` vs `\` separators at the filesystem
  boundary, `wavesearch.h` includes `extern "C"` C++ guards, `Makefile` adds
  `make check-windows`, and GitHub CI adds a `windows-latest` core job (#38).
- An uppercase `OR` between words (`creak OR slam`, up to four groups) matches
  either group in lexical and hybrid search. Filters, exclusions, phrases and
  field constraints apply to every group, and hybrid ranking takes each row's
  best group tier (#35).
- `tag:name` search filters (quote names with spaces) keep only files carrying
  every named tag, ignoring ASCII case, in lexical, filter-only and hybrid
  search; the filter applies in SQL before top-k limits (#35).
- FLAC files now extract duration and technical headers (`sample_rate`,
  `channels`, `bit_depth`) from `STREAMINFO` without decoding audio, AIFF/AIFC
  files extract `NAME`/`AUTH`/`ANNO`/`ID3 ` metadata, M4A files extract
  `moov/udta/meta/ilst` tags without reading `mdat`, WAV/RF64 files extract
  headers above 1 GiB plus `LIST adtl` (`labl`/`note`/`ltxt`) cue/region
  labels, `axml`, and embedded `id3 ` chunks, and embedded `CATID` metadata in
  XML/Vorbis/ID3 classifies UCS categories when filenames lack a UCS prefix
  (#34). Ogg Vorbis/Opus, MP3 (Xing/VBRI or constant bitrate) and M4A
  (`mdhd`/`stsd`) files now also report duration, channels and sample rate
  from bounded header reads, so duration filters include them. Technical XML
  values such as UUIDs and timecodes no longer enter search text; extraction
  version 8 refreshes existing rows once on their next scan.
- Lexical, duration/category, and hybrid searches support `-term` exclusions
  (for example, `rain -loop`) and technical/format filters (`ch:mono`,
  `ch:stereo`, `sr:48k`, `bits:24`, `fmt:wav`/`fmt:flac`), and lexical
  FTS5/name/typo/duration queries run on a dedicated read-only WAL connection
  with 64-row batched `IN` hydration and trigram fallback gated to low-hit
  queries (#35). Searches also accept `"exact phrase"`, `name:` and `path:`
  constraints across lexical, filter-only and hybrid results, and a fully
  confident semantic match (cosine ≥ 0.45) now competes with folder-path and
  substring matches on fused score instead of always ranking below them.
  SQLite connections other than the shared main connection open `NOMUTEX`,
  since each already has one owner or its own mutex.
- Semantic search understands Spanish queries: a query with Spanish words is
  embedded as an English prompt built from a sound vocabulary, since the CLAP
  text model is English-only. On a held-out 50-category ESC-50 set, Spanish
  nDCG@10 rose from 0.440 to 0.845; English results are unchanged.
  `install-relevance-fixtures.sh DEST all` installs that evaluation set.
- Compressed library files (MP3, AAC/M4A, FLAC and other formats AVFoundation
  reads) receive acoustic fingerprints and semantic embeddings. The app decodes
  each file once and streams its PCM through the new `ws_host_audio_*` C API,
  which produces the same fingerprint and CLAP input as for a WAV of that PCM.
  Files previously recorded as unsupported are retried; undecodable ones are
  recorded once.
- Library watching rescans only the folders that changed instead of the whole
  library, through the new `ws_index_subtrees_v1` C API. Root-level changes,
  lost events, large bursts and failed scans still walk the whole library.
- [Proposed issues](documentation/history/PROPOSED_ISSUES.md) record the December 2026
  efficiency and design review as GitHub-ready issue drafts.

### Changed

- The Mac app's identifier is now `eus.castro.wavesearch`, which macOS treats as a
  different app from earlier builds. Move a catalog over with a
  [backup](documentation/OPERATIONS.md#moving-from-an-earlier-app-identifier).
- The Linux and Windows app scans libraries on solid-state drives with four
  workers, as the Mac app already did. Hard drives and network shares are still
  read one file at a time.
- Much faster sonic search and indexing with identical results: filing one
  fingerprint took 234 ms and now takes 7.5 ms, and find-similar went from 269 ms
  to 13 ms p50 on 400 overlapping mixes of real clips, by indexing votes per query, stopping hopeless
  comparisons early and comparing long candidate lists on a few threads.
  Fingerprint extraction is about twice as fast. See
  [the benchmark](documentation/BENCHMARKS.md#acoustic-library-benchmark).
- Background fingerprint and CLAP analysis works on up to four files at once
  (`WS_REFINEMENT_STEP_FILES`). The macOS app runs it at utility instead of
  background priority with two threads per inference instead of one: about six
  times less time per window for the same CPU time. It uses more of the CPU while
  it runs; the refinement modes decide when that is. See
  [the measurements](documentation/history/CLAP_INFERENCE_EXPERIMENTS.md#concurrent-files-and-priority-2026-12-24).
- Descriptions typed in search are encoded in about 4 ms instead of 16 ms by not
  computing the CLAP text model's padding, with bit-identical vectors, and stored
  vectors are scanned about 20% faster with integer arithmetic.
- Slimmed `acoustic.SearchResult` and `catalog_fingerprints.candidatesForIds`
  from 3,376-byte `SearchCandidate` (carrying unused 2 KiB `search_text`) to
  1,304-byte `WSResult` (-60.7% per acoustic candidate) (#67).
- Upgraded optional semantic search runtime pin from ONNX Runtime `1.29.0` to
  verified live **ONNX Runtime 1.32.0** (`OrtGetApiBase()->GetApi(29)` verified)
  in `CLAPInstaller.swift`, `CLAPInstallationView.swift`, `en`/`es`
  localizations, `THIRD_PARTY_NOTICES.md`, `core/models/README.md` (with PyPI
  `1.32.0` fallback notes), and `scripts/install-clap-model.sh` (extended to
  macOS arm64, Linux x86_64/aarch64, and Windows x86_64/arm64) (#26).
- Set alpha version to **0.0.1** in `project.pbxproj` (`MARKETING_VERSION`) and
  `wavesearch.pc`, and added an `unsigned` boolean input (default `true` for
  alpha) to `.github/workflows/release.yml` so free ad-hoc `--unsigned` DMGs can
  be built locally or in Actions without Developer ID credentials (#11).
- Core and macOS alpha-readiness simplifications and 3-platform packaging:
  removed unused Zig audio, manifest, waveform-blob, and `semantic.reset`
  helpers; unified terminal audio error classification
  (`clap_audio.isTerminalDecodeError`), `file_identity.verifyStatUnchanged`,
  `db.openSecondaryConnection`, `db.formatInClause`, `db.columnSlice`,
  `catalog_backup` SQLite helpers, `waveform.zig` endian helpers, `search.zig`
  token matchers, and `core/build.zig` tool definitions; added a cross-platform
  `shared-lib` Zig build step (`libwavesearch.{dylib,so,dll}` +
  `wavesearch.pc`), Windows `peakRssBytes` (`K32GetProcessMemoryInfo`) and
  `initAllocator` in `perf.zig`, `WS_API` / `_MSC_VER` deprecation macros in
  `wavesearch.h`, and an end-to-end C11 thin-host lifecycle smoke test in
  `waveform_abi_test.c`; split `PlayerPanel.swift` (`PlayerController`,
  `AudioMetadataStore`, `PlayerPanel`) and `MainView.swift`
  (`IndexingStatusView`, `ResultsListView`, `LibraryOverviewView`, `MainView`),
  extracted shared `RegularFileReader` and `cString`/`resolveFilePath` helpers,
  deduplicated `AppStore` exclusive mutations, `BackgroundRefinementCoordinator`
  acoustic/semantic step loops, `PlayerController` transport teardown,
  `ResultRow` actions, and `ZigWaveformAnalysis` C ABI constants; pinned
  `test-swift-build.sh` and `test-localization.sh` to `-target *-apple-macosx14.0`,
  wired `WS_CORE_LIBRARY`/`WS_CORE_HEADERS` into the window/Settings scripts,
  and hardened temp-dir cleanup in `build.sh` and `test-refinement-policy.sh`;
  updated `THIRD_PARTY_NOTICES.md` (vendored SQLite and ONNX Runtime headers),
  `PrivacyInfo.xcprivacy` (`UserDefaults` reason `CA92.1`), `core/models/README.md`
  (`WS_CLAP_THREADS` default), and `.github/workflows/release.yml` Xcode 26
  fallback.
- Rose is now the default color theme for anyone who has not chosen one; saved
  themes are kept. The app's accent asset, used by native selections, is the
  same pink. The selected library in the sidebar follows the theme's accent,
  tinted instead of gray when the list or window loses focus, and row icons turn
  white on a focused selection. The showcase page uses the same pink (`#ed5487`).
- Expanded C ABI test coverage in `core/src/waveform_abi_test.c` to exercise
  `ws_refinement_policy_evaluate_v1`, `ws_refinement_estimator_*`, and
  `ws_file_path_v1` argument validation directly from C (#39).
- Cached hot waveform-tier SQLite statements (`waveformTierBlobSize`,
  `loadWaveformTierBlob`, `touchDetailedWaveform`, `waveformCacheStatus`) in
  `db.HotStmt` (#66).
- Cached hot per-row lookup statements (`lookupFile`, `filePath`,
  `fileCategory`, `fileMetadata`, `fileIdentity`) in `db.HotStmt` to avoid
  repeated SQL preparation during result scrolling and playback selection (#66).
- Added `ws_file_path_v1` long-path resolution for background waveform work
  claims in `BackgroundRefinementCoordinator` (#39).
- Updated `LibraryRecovery.prepareRecoveredCopy` to use the opaque `WSEngine`
  handle, completing the macOS host migration off global `ws_init`/`ws_deinit`
  (#39).
- Aligned missing Spanish singular/plural SFX prompt entries in
  `core/src/spanish_prompts.zig` (`aplauso`, `risas`, `gritos`, `sirenas`,
  `trenes`, `llama`/`llamas`, `explosiones`, `alarmas`, `ambientes`, `subidas`,
  `impactos`) with `core/src/sound_vocabulary.zig` (#12).
- Added `ws_file_path_v1` long-path fallback for post-scan favourite move
  resolution in macOS `LibraryBackend.scan` (#39).
- Updated macOS `LibraryBackend.live` to open and close the catalog through the
  opaque `WSEngine` lifecycle handle (`ws_engine_create_v1`,
  `ws_engine_open_v1`, `ws_engine_destroy_v1`) (#39).
- Added an `AppStore` state-slice redraw-isolation check in
  `AppStoreLifecycleCheck.swift` and eliminated the Swift `weak var` compiler
  warning in `LatestRequestWorkerCheck.swift` (#72, #48).
- Added a `ws_file_path_v1` long-path fallback in macOS `SearchRequest` so
  results and indexed example lookups retrieve full paths exceeding the
  1024-byte `WSResult.path` ceiling without truncation (#39).
- Expanded the curated symmetric English/Spanish lexical sound vocabulary in
  `core/src/sound_vocabulary.zig` (adding concrete SFX groups such as
  thunder/trueno, fire/fuego, water/agua, glass/vidrio, bird/pájaro, dog/perro,
  crowd/público, siren/sirena, bell/campana, clock/reloj, gunshot/disparo,
  scream/grito, laugh/risa, applause/aplauso, car/coche, train/tren) while
  keeping exact-match ordering and zero false positives (#12).
- Documented `WS_CAP_LONG_PATHS`, `WS_CAP_ENGINE_HANDLE`, and
  `ws_refinement_schedule_*_v1` in `documentation/C_API.md` and added C ABI
  smoke coverage in `core/src/waveform_abi_test.c` (#39).
- Backed macOS `RefinementSchedule` and `BackgroundRefinementCoordinator`
  queue backoff/deferrals with the core `ws_refinement_schedule_*` monotonic
  scheduler instead of per-queue `Date` timers (#39).
- Split `AppStore.swift` (from 1,455 to 509 lines) into focused domain
  extensions and observable state slices (`SearchState` in
  `AppStore+Search.swift`, `SelectsState` in `AppStore+Selects.swift`,
  `RecoveryState` in `AppStore+Recovery.swift`, and `SettingsState` in
  `AppStore+LibraryMonitoring.swift`). The search workspace, results list,
  result rows, player panel and playback bar no longer observe `AppStore`, so
  sidebar, library, error, selects and settings mutations do not redraw them;
  library file-count updates no longer redraw result rows, and the row context
  menu follows favourite changes (#72).
- Consolidated the macOS waveform analysis pipeline across
  `AudioAnalysis.swift`, `AudioAnalysisRepository.swift`, and
  `ZigWaveformAnalysis.swift`: removed the unused 189-line legacy WWF2
  `WaveformCacheCodec`, merged source signature capture and legacy identity
  refresh into one detached task, kept WVT3 encode/decode off the actor
  executor, collapsed redundant `ExactWorkKind` branches, hoisted per-chunk
  plane-pointer array allocation out of the decode loop, and removed the
  duplicate `ws_waveform_result_info_v1` call during tier decode. Exact
  analysis now serializes WVT3 tiers straight from the analyzer's result
  instead of rebuilding a native result from display peaks before each store;
  the detailed and universal tier lookups share one detached task; the
  `ZigWaveformCore`, `WaveformTierCodec` and `prioritizeForeground` forwarders
  and an unreachable short-file persist branch are gone. Tiers, LUFS, sample
  peak and cache behavior are unchanged (#71).
- Collapsed macOS `BackgroundRefinementCoordinator` status polling onto a single
  `ws_refinement_status_v1` call and unified policy-input assembly. The core now
  reads every queue count under one catalog lock instead of five separate
  acquisitions, and `ws_acoustic_status` takes it once instead of twice (#70).
- Factored repetitive C-ABI error reporting, struct-size validation,
  example-result buffer checks, handle allocation and query-cancellation
  scoping in `core/src/main_c.zig` and `main_c_superseded.zig` (`fail`,
  `failErr`, `cStatus`, `createHandle`, `validateOutStruct`,
  `validateExampleResults`, `folderFilter`, `withQuery`), trimming over 600
  lines while preserving ABI-1 symbols, signatures and error messages. Every
  request-aware export now runs through `withQuery`, so a request canceled
  before or during a call returns `WS_QUERY_CANCELLED` (-2) uniformly; the
  C ABI test checks this for all of them (#69).
- Consolidated `clap_audio.zig` decoding (#68): one `AudioFile` owns file
  open, size cap, header parse, and post-read stat identity checks; core file
  fingerprints (`CoreSharedDecoder.initFingerprint`/`nextFingerprint`, which
  replaces `FingerprintReader`) and in-memory query PCM
  (`canonicalizeInterleavedPcm`) stream through the same `PcmStream` downmix
  and 16 kHz resampler as host-decoded audio, with byte-identical fingerprints
  and CLAP windows. Query PCM no longer keeps a full-length mono copy, and PCM
  shorter than one 16 kHz sample now fails as `EmptyAudio` rather than
  `AudioTooLarge`. The unused `preprocessFile` was removed. Per-call runtime
  `std.Io.Threaded.init` allocations use the shared `sync.blockingIo()`.
- Acoustic search now hydrates candidate rows and multi-member group IDs in
  64-ID batched `IN (...)` queries (skipping unused `search_text` copies) and
  sorts compact 8-byte indices instead of swapping 3.4 KB `SearchResult`
  structs during RRF fusion (#67).
- Cached hot invariant SQLite prepared statements on the main connection
  (`db.HotStmt` / `db.cachedStmtLocked`, finalized cleanly on close) to avoid
  repeated SQL parsing and query planning on revision, pending-queue, acoustic
  group, and status lookups (#66).
- Unified lexical, exact-name, duration, and semantic SQL filter clause
  assembly and named-parameter binding (`db.extraFilterClauses`,
  `db.bindFilterNamed`), eliminating four separate hardcoded positional
  parameter builders (#65).
- Core refinement (`acoustic.indexPendingExpected`) now uses
  `clap_audio.CoreSharedDecoder` to share one file open and decode pass for
  fingerprint analysis and CLAP windows when both are pending for a core-decoded
  file with CLAP loaded, while keeping sparse semantic-only reads and
  per-channel waveform analysis separate (#63).
- Lexical ranking adds soft term-proximity and English/Spanish natural-language
  duration-intent signals (`ranking.proximityBonus`,
  `ranking.durationIntentBonus`) strictly within the same match tier while
  keeping unknown duration neutral and exact filename/hard-filter rules
  authoritative (#62).
- Lexical and hybrid text search now diversify reliable acoustic families
  (`member_count > 1`, `confidence_ppm >= 120000`, clean group state) so the
  best member of each distinct recording surfaces before near-identical takes,
  while preserving exact filename/stem priority and keeping all takes in a
  deterministic secondary wave (#61).
- Fingerprint verification (`scoreLandmarks`) now precomputes query hash groups,
  neighborhoods, and sampled occurrences once in `fingerprint.CompareScratch`
  and reuses bounded vote-map capacity across candidates with bit-identical
  results (#60).
- Broad SQL-filtered semantic queries (`population >= SQ8_MIN_ROWS` without
  text predicates) now reuse packed `semantic_sq8_blocks` via sorted eligible
  ID merging and empty-block skipping, preserving exact Float32 parity and
  dirty-block handling (#59).

- A result row that scrolls out of view cancels its metadata inspection
  before an AVFoundation fallback starts, keeping previously cached values,
  instead of finishing work for a row nobody sees (#37).
- CLAP window preprocessing reuses one decode buffer per file instead of
  allocating about 2 MB per window, and resampling steps source positions
  exactly instead of dividing 128-bit integers per output sample. Output is
  byte-identical; a 290 s 44.1 kHz file's windows render about 10% faster.
  `optimization-bench clap-windows` measures this without a model (#36).
- Semantic preprocessing of float WAV/AIFF files checks the header, frame
  count and resampler table before scanning the whole file for non-finite
  samples, so files rejected by those checks skip the extra read. The scan
  stays: a non-finite sample outside the sparse semantic windows still rejects
  the file, matching fingerprints and host-decoded PCM (#36).
- Open work is tracked only in GitHub issues: the completed `ROADMAP.md` and
  the proposed-issue drafts moved to `documentation/history/`, and each open
  item of the performance and portability plan links the issue that owns it.
  `ACOUSTIC_SEARCH.md`, `BENCHMARKS.md` and `OPERATIONS.md` moved into
  `documentation/`; the root `WAVEFORM.md` summary and
  `WAVEFORM_CACHE_V10.md` merged into the audio preview and waveform
  algorithm references (#47).
- Superseded and legacy C API exports (`ws_search`, `ws_waveform`, the
  path-keyed waveform cache and the other ABI-1 forms) moved to
  `core/src/main_c_superseded.zig`, which forwards to the maintained
  implementations; exports and behavior are unchanged. The C API reference
  lists the host-unused exports kept deliberately for other hosts (#44).
- The scanned audio formats, and which of them the core decodes itself, are
  defined once in `core/src/audio_formats.zig`; scanning, refinement queries
  and the core-decoded SQL filter derive from it. Hosts ask the new
  `ws_core_decodes_path` (`WS_CAP_CORE_FORMATS`) instead of keeping their own
  list (#42).
- WAV, RF64 and Wave64 files are walked by one chunk walker shared by the PCM
  decoder and the metadata reader, and scanning reuses the metadata walk for
  the technical header instead of walking each file's chunks twice (#43).
- The macOS refinement estimator wraps the core's `ws_refinement_estimator_*`
  instead of keeping a Swift copy; the background refinement coordinator's
  file is now `BackgroundRefinementCoordinator.swift`, without the old
  `WaveformBackgroundCoordinator` alias (#46).
- The lifecycle, CLAP installer, library-watching and preview-inspection checks
  are subcommands of one executable that `scripts/build-swift-checks.sh` builds
  once and caches, instead of each script compiling the app sources. Native
  preview playback runs only with `--native-audio`, so a Mac whose output device
  exists but does not render no longer aborts the lifecycle suite (#48).
- Catalog schema creation, migrations and restore validation moved from
  `core/src/db.zig` into `db_migrations.zig`, and folder scan staging and
  publication into `index_stage.zig`, without behavior or schema changes (#45).

- BWF `bext` origination dates and times, and originator references that are
  only numeric/hex IDs, no longer enter search text, so queries such as `2031`
  or a time no longer match every take recorded then. Metadata extraction
  version 10 refreshes existing WAV rows once on their next scan (#34).
- Result rows look up their library location from per-folder roots computed
  when the library list changes, instead of scanning the folder list and
  normalizing the library path on every redraw (#37).
- Acoustic candidate lookup releases the main catalog lock between selectors
  (at most 27 posting queries per hold) instead of holding it across up to
  2,592, so background writes and UI reads interleave with example searches
  and fingerprint indexing (#36).
- Packed SQ8 semantic blocks are rebuilt during long refinement runs: a dirty
  block packs once its own 1,024-file range has no pending embeddings, instead
  of waiting until the whole semantic queue is empty (#36).
- Loading the CLAP provider opens only the text encoder; the audio encoder's
  ONNX session opens on the first audio inference and closes again once the
  semantic refinement queue is empty, so search-only use (such as a fully
  refined library) no longer keeps it resident. Audio model contract errors
  now surface on first refinement instead of at load (#36).
- A new keystroke's filename search, or browsing, no longer waits for the
  previous query's semantic text inference to finish: the hybrid stage runs on
  its own request worker, and drains after the lexical one (#37).
- GitHub CI caches the SHA-256-verified Zig archive per `.zig-version` and
  runner platform, limits `push` triggers to `main` while ignoring doc-only
  changes, falls back to the newest installed `Xcode_26*.app` if 26.6 is
  rotated, and runs the 7 independent headless Swift runtime checks in parallel
  via `scripts/run-headless-swift-checks.sh`.
- macOS `AudioMetadataStore` skips the second `stat` on matching signatures and
  no longer publishes its whole cache: each `ResultRow` observes a per-path
  signal, so one of up to 32 concurrent metadata completions redraws one row
  instead of every visible row. `ResultRow` computes
  `libraryLocation` once using fast prefix matching, `WaveformView` computes
  its envelope identity once per redraw, the 40 ms playhead tick no longer
  re-evaluates `WaveformView`, its interaction layer or the preview timeline
  (only the playhead line, played mask, time labels and accessibility value
  follow it), `BackgroundRefinementCoordinator` probes
  IOKit power sources off `@MainActor`, and `AppStore` skips unchanged
  `RefinementSnapshot` redraws and defers auto-loading `PlayerController` during
  intermediate lexical-before-hybrid typing updates (#37).
- CLAP text embedding lookup normalizes ASCII case and whitespace, uses LRU
  eviction instead of FIFO, deduplicates concurrent identical cache misses via
  single-flight locking, and `ws_search_needs_refinement` checks active
  embeddings on the read-only WAL reader without acquiring `db.mutex` (#36,
  #37).
- Acoustic indexing scores landmark neighbors directly without redundant
  metadata/group hydration or duplicate edge deletes, fingerprint candidate
  queries skip joining `files` when unscoped and filter `folder_id` in SQL
  before consuming the posting budget, PCM decoding precomputes the integer
  scale outside the sample loop, up to 16 sample-rate pairs share immutable
  resampler tables instead of copying 132 KiB from a 2-entry cache for every
  file, and the 1.9 MB loudness histogram is skipped for one-shots shorter than
  a 400 ms gating block and otherwise zeroed and scanned only over its touched
  bins (#36).
- Folder indexing inserts new files with their identity, UCS category and
  description in a single `INSERT` (avoiding double FTS5/trigram writes and
  redundant `catalog_stats` updates), skips per-row retained path updates when
  the library root has not moved, stages only target subtrees on partial
  rescans, and checks unchanged files with `stat` before opening them (#33).
  Schema 20 drops `idx_waveform_detailed_lru`, an exact duplicate of
  `idx_waveform_tiers_detail_lru` that doubled index maintenance on every
  detailed waveform write.
- The indexing status popover is shorter: one line per queue with a progress
  bar and ready/total count, skipped counts and time estimates only when they
  apply, file count and remaining time only during a scan, and no repeated
  explanations. The mode picker no longer wraps its label.
- Settings → Appearance offers five color themes (Ocean, Forest, Ember, Rose,
  Violet) instead of separate accent, waveform and played-waveform color
  pickers. A theme tints every window's controls, selections and waveforms at
  once. Previously chosen custom colors are not migrated; Ocean keeps the old
  default colors.
- Preview playback no longer redraws the whole player 25 times a second: the
  playhead is published separately, the waveform envelope is drawn once per
  source and the played part is a moving mask, and the workspace shadow no
  longer re-renders the results and waveform offscreen. The preview controls
  moved to a compact column beside the waveform. The seek slider below the
  waveform and the **In**/**Out**/clear-range buttons were removed: click or
  drag on the waveform, or use **h**/**l** and **i**/**o**. VoiceOver adjusts
  the waveform to seek and uses its in/out and clear-range actions.
- CoreML inference and batched CLAP windows were measured and not adopted;
  results are in `documentation/history/CLAP_INFERENCE_EXPERIMENTS.md`. The
  model documentation notes that the pinned ONNX Runtime download returned 404
  on 2026-12-06.
- Dated measurement records and audits move to `documentation/history/`: the
  search optimization results, semantic retrieval benchmark, repository audit,
  and the library watching validation records.
- `core/src/db.zig` is split into catalog modules for waveforms, embeddings,
  fingerprints and backup, and `tests.zig` into domain test files with shared
  fixtures. Behavior is unchanged.
- Nine superseded C API functions (`ws_search`, `ws_list_folder`,
  `ws_index_folder` and the unversioned example-search, pending-refinement and
  waveform-work calls) now trigger compiler deprecation warnings naming their
  replacements. They still work within ABI 1; define `WS_ALLOW_SUPERSEDED` to
  silence the warnings. The Swift checks now use the current forms.
- Catalog migrations apply one step per schema version in a single validated
  transaction, replacing per-version branches that each repeated every later
  change. Upgrades from released schemas 0 and 3–9 are now validated too.
- Waveforms and loudness use only the vectorized libwavesearch analyzer. It is
  as fast as the removed Swift/vDSP analyzer (34.6 vs 35.0 ms exact+LUFS for
  181 s) instead of 2.2× slower, and checks EBU Tech 3341 loudness references.
- Unfiltered semantic search reads SQ8 codes from derived blocks of 1,024
  files (schema 19), 3–5.6× faster at 100K synthetic vectors with identical
  results. Changed blocks fall back to the row scan until repacked after
  refinement, scans and opening.
- Scan and background refinement progress is published by a separate status
  object, so per-file progress updates redraw only the status button, popover
  and semantic settings instead of the results list, sidebar and player.

### Fixed

- macOS shows **Waveform unavailable** when a sound cannot be analyzed, instead of
  staying on **Analyzing waveform…**.
- Decode WAV files whose last, odd-length chunk lacks its pad byte.
- Broad searches no longer stop at 256 results. Both apps load every match while
  scrolling, show how many there are, and say when nothing contains the words and
  they show the closest matches instead.
- One unreadable file or folder no longer stops its whole library from updating.
  Scans skip it, keep what was indexed there, and update everything else.
- The opt-in semantic coverage experiment stopped before inference because its
  in-memory catalog failed the WAL check. It runs again, and its first real CLAP
  results and decision are [recorded](documentation/SEMANTIC_COVERAGE_EXPERIMENT.md#inference-results) (#6).
- Windows rescans no longer rewrite nested file paths with mixed `/` and `\`
  separators, which broke path lookups and forced per-row path updates (#40).
- CI installs the pinned Zig compiler from community mirrors, checked only
  against `.zig-checksums`, so a slow ziglang.org no longer fails every job.
- Bundled Zig's `compiler_rt` (`bundle_compiler_rt = true`) in `core/build.zig`
  static library targets (`macLibrary` and `lib`) so universal macOS `x86_64`
  Xcode Release builds and non-Zig static linkers resolve Zig runtime helpers
  such as `___zig_probe_stack`, and added a `diskutil image create from`
  fallback in `scripts/release-macos.py` when deprecated `hdiutil create` fails
  on macOS 26+ (#11).
- Fixed continuous GitHub Actions CI failures and hardened the CI/CD pipeline:
  heap-allocated the 64-row `Candidate` scratch buffers (~216 KiB each) in
  `catalog_fingerprints.candidatesForIds` and `db.hydrateLexicalHits` so small
  512 KiB worker stacks never overflow on Linux x86_64; added `.gitattributes`
  enforcing LF line endings so `zig fmt --check` passes on Windows runners;
  replaced fake-`curl` unlinking with a failing offline stub in
  `scripts/test-ci-toolchain.py` so corrupted-cache tests no longer fall
  through to system `curl` on Linux runners; pinned official Zig `0.17.0`
  SHA-256 digests in `.zig-checksums` and verified cached archives solely
  against the checked-in digests (preventing cache-poisoning bypasses) with
  TLS 1.2+, timeouts, Windows CRLF stripping, and Zip-Slip checks in
  `scripts/setup-ci-zig.sh`; switched hosted macOS CI/release runners from
  congested `macos-26` to `macos-15` (still selecting Xcode 26); and isolated
  unsigned alpha release jobs from the `release` environment's signing secrets
  in `.github/workflows/release.yml`.
- `catalog_backup.restoreFrom` now closes the read-only lexical reader, clears
  cached main-connection SQLite statements, and bumps `connection_serial`
  atomically before publishing a restored catalog; `backupTo`, `compactTo`, and
  `restoreFrom` now use UTF-8-safe `std.Io.Dir` rename/delete instead of ANSI
  CRT `rename`/`remove` so Windows backup overwrites and non-ASCII paths work
  cleanly (#38).
- Windows core portability fixes: `legacy_abi_test.c` now uses Win32 temp-dir
  and path conventions on `_WIN32`, `onnx_bridge.c` uses `LoadLibraryExW` with
  `LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS` plus
  `GetLastError()` diagnostics, and `search.normalizeSubtrees` rejects `\` and
  `:` (#38).
- macOS alpha fixes: `ZigWaveformAnalysis` now maps `AVAudioFormat.channelLayout`
  into `WS_WAVEFORM_ANALYZE_CHANNEL_MASK` / `WS_WAVEFORM_ANALYZE_UNKNOWN_LAYOUT`
  for multichannel recordings (#64), `HostAudioRefinement` falls back to
  `ws_file_path_v1` for paths ≥1024 bytes (#39), `MainView` matches `/` and
  letter shortcuts by character so Spanish ISO and other non-US layouts work
  (#28), `ResultRow.accessibilityActions` shares `contextMenu` actions including
  `Tags and Collections…` (#28), and `LibraryBackend.live` verifies
  `ws_abi_version() == WS_ABI_VERSION` on open.
- Fixed an unlocked `pool.jobs.ensureUnusedCapacity` race in parallel directory
  scans (`core/src/scan_inspect.zig`) by pre-allocating the bounded job queue
  before spawning workers (#33).
- Subtree rescans (`ws_index_subtrees_v1`) now verify candidate move-digest
  uniqueness against the whole library's committed `file_move_identities` via
  `idx_selects_sha`, so an identical source outside the rescanned directories
  declines ambiguous ID transfer just like a full scan (#52).

- Unicode phrase/exclusion checks, trigram query generation, and short-typo
  lookup now fold Latin case and diacritics (matching FTS5 `unicode61
  remove_diacritics 1`, including composed/decomposed forms and `ñ`/`Ñ` → `n`)
  and operate on complete UTF-8 codepoints instead of raw bytes (#56).
- The lazy CLAP audio encoder session now releases immediately after the final
  bounded core refinement step, host-decoded publication, or terminal failure
  drains global pending embeddings for the active model (without requiring an
  extra empty refinement call or churning while other folders/formats remain
  pending) (#54).
- Unchanged files reinspected for a newer metadata extraction version now also
  refresh `files.search_text` and `files.duration_ms` in the same publication
  transaction while preserving IDs and source-bound analysis, and
  `METADATA_EXTRACTION_VERSION` bumps to 11 so previously stamped catalogs
  repair once on their next scan (#51).
- Search exclusions (`-term`), quoted phrases, and `name:`/`path:` field
  constraints are now evaluated against full untruncated catalog columns before
  lexical, filter-only, and semantic candidate limits, preventing early
  rejected rows or >1,024/>2,048-byte metadata from hiding valid results (#55).
- The opt-in acoustic acceptance harness now excludes the query recording's
  exact catalog `file_id` before assigning top-5 ranks and counting precision,
  and reports per-transform retrieval counts (#53).
- Pending refinement queues (`pending_embeddings` and `pending_fingerprints`,
  schema v21) now index `core_decoded` directly from `audio_formats.zig`, so
  bounded one-file core and host-decoded queries seek in O(log N) instead of
  scanning every compressed file on each step (#50).
- Idle libraries no longer trigger a full catalog acoustic group rebuild after
  every fingerprint published in another library: `rebuildGroupsIfDrained` now
  coalesces across all libraries (with a 256-publication bounded maintenance
  interval) and `ws_acoustic_flush_groups_v1` flushes dirty groups when all
  available libraries drain despite an offline library (#49).
- The `stage` optimization benchmark gives its synthetic rows a current
  identity and metadata row again, so unchanged rows are retained instead of
  failing with `StageRegression`.
- The header status button no longer disappears when a search defers an
  automatic library rescan. The rescan's message now returns to the refinement
  status after it expires instead of being blanked (#37).
- Hybrid searches no longer fall back to lexical-only results (or fail, from
  `ws_search_embedding`) because a background scan or refinement write landed
  between their lexical and semantic reads: they retry up to three times with
  the already computed query embedding (#36).
- CamelCase filenames (`FootStep.wav`, `MetalDoorHit.wav`) no longer lose the
  first letter of each split word during indexing, `cat:` search filters match
  UCS CatIDs case-insensitively and use `idx_files_ucs` for category-only
  semantic retrieval, BWF `bext` text fields stop at the first NUL byte, and
  three-word Spanish CLAP prompt rules such as `"motor de coche"` are matched.
  Filename prefixes such as `airblow_` or `AIRBLOW_` now classify as their UCS
  category, while bare all-caps IDs that are ordinary words (`TEST`, `MIX`,
  `RAIN`) still need their exact case; extraction version 9 reclassifies
  existing rows once on their next scan (#32).
- Selecting a sound, resizing the window or switching to the app no longer
  stalls for seconds: the seek slider had a 0.01-second step, and SwiftUI laid
  out one tick mark per step (about 157,000 for a 26-minute file) on the main
  thread. That slider is gone.
- The "Compressed audio refinement is unavailable" message is translated into
  Spanish.
- The semantic installer's progress callback builds without capture
  diagnostics under Swift 6.4.
- Starting an audio example search from a tag, collection or favourites view
  keeps the example active through refreshes. Clearing it dismisses its error.
- Audio example search shows English and Spanish guidance for unreadable files
  and retains decoder and core diagnostics in the system log.
- Turning off preview autoplay leaves an explicit Play or Return command queued
  while the sound prepares.
- The pitch-capable preview applies quiet-file normalization above unity gain
  before limiting peaks.
- MP3 descriptions from whole-tag unsynchronised ID3v2.2 and v2.3 tags become
  searchable on the next scan within existing metadata budgets.
- Collection ranges entirely past the end of a shortened source show an
  unavailable message and leave the current preview selection in place.
- Find Similar searches started from indexed sounds follow verified renames and
  update the example name.
- Semantic model verification rejects non-regular runtime checksum receipts
  promptly and can repair the installation without waiting for a pipe writer.

## 0.2.0 — 2026-11-15

First distributable alpha, build **1**. The unsigned DMG requires manual
first-launch approval; clean-machine acceptance remains pending.

Changes since `0.1_alpha`, including
[a5a98d5](https://github.com/43curious/wavesearch/commit/a5a98d5) and the
changelog/agent documentation added afterward.

### Added

- Free `--unsigned` DMG packaging uses ad-hoc app signing without Apple
  credentials, with explicit manifest status and English/Spanish first-launch
  instructions. The signed/notarized release path remains available.

- Opt-in editor payload preparation and exact rendered-sample checks accompany
  a native Resolve 21.1.1 acceptance report: 12 WAV/AIFF/ALAC import-mode/range
  cases retained their paths and durations after project reopening and rendered
  correctly. Pointer drops, external drives and other editors remain unverified.

- Spectrogram frequency and source-time axes label their endpoints and midpoints
  with aligned center guides. The English/Spanish accessibility summary explains
  the linear frequency direction and amplitude scale.

- Optional semantic installation checks the destination volume for 1.5 GB of
  staging space before downloads. Low space has English/Spanish retry feedback;
  valid installed bundles can still be verified, and failed repairs retain their
  previous files. The app declares the disk-capacity API purpose.

- Tags and collections can be renamed across saved references from the selects
  editor. Existing destination entries merge without losing distinct ranges;
  active browsing follows the new name. Atomic budget-checked edits include
  unresolved references through an additive C API and English/Spanish controls.

- A printable Apollo-style WaveSearch systems page explains catalog/preview
  paths and editor import modes, with verified operating limits, an operator
  checklist, editable HTML and the bundled font notices.

- Grouped ID3v2.3/2.4 text and v2.4 data-length indicators now preserve searchable
  descriptions, including frame/tag unsynchronisation. Invalid prefixes and
  declared lengths stay bounded; existing metadata refreshes once on scan.

- BOM-identified UTF-16LE/BE WAV XML descriptions now preserve multilingual text,
  entities and supplementary characters without indexing markup or resolving
  external entities. Bounded decoding rejects incomplete code units; older
  metadata refreshes once on scan while retaining file IDs and analysis.

- Saved references, including unresolved imports, can be explicitly removed
  with confirmation. Their tags, ranges and favourite status are discarded while
  indexed sounds, analysis and source audio remain available.
- Bounded MP3 ID3v1/1.1 footer indexing adds legacy titles, comments, artists and
  albums when ID3v2 is absent. Existing catalogs refresh metadata once on scan;
  newer tags remain authoritative and track bytes stay out of search text.

- Extended the opt-in semantic benchmark with lexical/hybrid core search,
  hydration, startup and transactional-update timings. Recorded 500k–2M synthetic
  latency, exact recall, memory, disk and build costs; normal checks compile the
  harness. Real-library, inference/UI and cold-storage acceptance remain open.

- Audio mutation campaigns now call the compressed metadata reader with ID3v2,
  FLAC and Ogg Vorbis/Opus seeds, including Unicode, duplicate fields, skipped
  artwork and continued packets. Intact seeds run before budgeted mutations;
  extracted text, allocation and read limits remain bounded and replayable.

- Preview-only ±12-semitone pitch with independent rate, native streaming and
  peak limiting; unsupported formats/components retain basic playback with pitch
  disabled. The panel exposes original whole-file LUFS/sample peak and an opt-in,
  range-aware sampled spectrogram backed by bounded Zig FFT analysis. Headless
  checks cover spectrum isolation, replacement/drain and controlled pitch/rate.
  Native DSP checks cover generated mono/stereo tones; real-library audition and
  VoiceOver acceptance remain pending.

- A disposable WAV/AIFF/optional-ALAC interoperability fixture generator and
  explicit editor-import matrix record expected whole/range media, Unicode paths,
  editor copy settings, external-drive and post-quit persistence checks. Installed
  Logic/Resolve versions and clip-reference candidates are documented; actual
  editor timeline acceptance remains unverified without a desktop session.
- An explicit universal macOS Release/DMG script and manual Actions workflow
  require chosen metadata and Developer ID/Keychain credentials. App and DMG
  signing, notarization, stapling, Gatekeeper checks and final checksums precede
  artifact promotion; failures retain diagnostics. Release-only entitlements
  permit the optional external runtime. Actual signed-release acceptance remains
  pending; no release version, tag or public release is assigned automatically.
- Native English/Spanish interface resources cover views, menus, progress,
  errors and shortcut/accessibility copy. File/sound/match/channel counts use
  plural rules and grouped numbers; preview/audio times retain localized
  fractional seconds. Elapsed durations follow the locale. Headless checks load
  both language bundles and validate compiler-extracted keys and format arguments.
- Catalog-backed tags, named collections with optional saved ranges, favourites
  browsing, and versioned JSON import/export. Imports union annotations and
  preserve missing references and ID conflicts; users can explicitly relink
  unresolved entries. Schema 18 retains legacy favourites/backup compatibility
  and follows verified file IDs without writing source audio or sidecars.
- Bounded ID3v2 MP3 and FLAC/Ogg Vorbis-comment indexing preserves Unicode
  descriptions and selected Soundminer/ASWG text fields while skipping artwork.
  Versioned UCS 8.2.1 filename categories have additive catalog APIs, a native
  category menu and `cat:CatID` filters applied before lexical/vector result
  limits. Schema 17 refreshes older metadata on the next scan.
- Schema-16 technical audio metadata and an additive lookup API let macOS browse
  indexed WAV/AIFF headers without reopening AVAudioFile. Unknown or changed
  sources retain bounded native fallback; migration refreshes legacy rows on scan.
- Opt-in semantic model installation in Settings with terms, per-file progress,
  cancel/retry, pinned integrity checks and atomic activation. Repair retains
  the previous bundle; provider retry and lexical fallback remain available.
  Model-free installer fixtures run in the headless macOS checks.
- Automatic macOS library watching, enabled by default with a General setting.
  Coalesced FSEvents reconcile one library at a time, defer to foreground work,
  recover from downtime/lost events, and stop/drain before library teardown.
  Manual scanning remains available when native watching cannot start.
- Native selectable results with accessible sound summaries and actions,
  a labeled preview-position slider, waveform time/range/status values,
  search/scan/pause announcements, and Help → Keyboard Shortcuts (also **?**).
  Library menu actions and **Copy for Editor** (**Command–Shift–C**) support
  keyboard workflows; copying follows the existing import preference and
  rejects canceled, replaced-selection, and obsolete-library requests.
- Selection-aware preview with shared waveform/in/out marks, deferred Return
  and double-click playback, opt-in autoplay after preparation, whole-file/range
  looping, 0.5×–2× rate controls and Up/Down result navigation. New native checks
  cover preparation replacement, transport boundaries and text-input focus.
- Bounded symmetric English/Spanish sound vocabulary, including whoosh variants,
  sfx/fx and explicit sound terms/plurals, with model-free lexical judgments and
  a disposable filename-weight experiment. Exact filenames retain priority;
  broad bed/tone/build/drop associations no longer expand to unrelated sounds.
- Audio-example drops onto the search bar and macOS decoding of compressed
  examples, with a 60-second/64 MiB PCM limit, cooperative cancellation, and
  visible analysis, match-count, and failure feedback.
- Deterministic, model-free WAV/AIFF mutation checks in the core test suite,
  with bounded inputs and allocation budgets, saved replay inputs, and duration
  filter properties. Longer campaigns are available through `zig build audio-fuzz`.
- Per-queue refinement throughput and approximate active processing time in
  the indexing popover, with warm-up and suspended estimates for policy pauses,
  unavailable models, and missing-drive backoff.
- An opt-in global search shortcut in Settings → General, with selectable key
  combinations, registration conflict feedback, and search-window restoration.
  Recorded the Spotlight/Quick Look assessment and current verification limits.
- Global C ABI version and compiled-capability queries, with documented buffer,
  handle, concurrency and shutdown contracts and legacy/current C caller checks.
- GitHub Actions native Linux core and macOS core/app/lifecycle/policy checks
  using the pinned, checksum-verified Zig release and Xcode 26.6. A new
  `check-macos-headless` target leaves desktop checks in local `make check`.

- Opt-in long-recording CLAP coverage experiment comparing canonical five-window
  mean pooling with bounded timestamped segments and energy-rise selection.
  Includes held-out graded evaluation, negatives/localization/cost reporting,
  and controlled fixture preparation from installed ESC-50 audio. Default
  indexing remains unchanged pending real-library relevance acceptance.

- Explicit source hash kind/algorithm inspection and cancellable complete-byte
  duplicate verification through additive C APIs. Schema 14 labels historical
  identities unknown until a successful scan refreshes them.
- Versioned lossless grouped fingerprint storage and explicit, resumable repacking
  of legacy blobs, preserving landmarks, postings, and acoustic families.
- Editor import preference in **Settings → General**, with **Keep the files in
  place** as the default and **Copy files to Exports** as an option.
- A Finder shortcut to the Exports folder when copying is selected.
- **Show/Hide Sidebar** in the View menu, using **Control–Command–S** and the
  same visibility state as the toolbar button.
- App icon artwork and assets for the 128, 256, 512, and 1024 pixel sizes.
- This changelog and repository-wide `AGENTS.md`, with instructions to maintain
  both files and links from the project documentation.

### Changed

- Background refinement uses portable 2:1:1 waveform/acoustic/semantic turns
  with one-file steps and independent per-producer folder rotation. Acoustic
  and semantic work can progress before the waveform backlog drains; existing
  admission, backoff, cancellation, and shutdown draining remain in force.
- Consolidated byte-identical app icon assets and corrected `make clean` to
  remove both generated XCFramework copies and root/core Zig caches. Documented
  the repository audit and corrected outdated waveform/export guidance.
- Result-row and waveform drags now honor the same editor import preference.
  Keeping files in place supplies the original library URL, including files on
  external drives. A selected range supplies the full original file for the
  receiving editor to trim or copy.
- Copy mode preserves whole files byte for byte, including their original
  format. Partial waveform selections become trimmed PCM24 WAVs in the
  persistent Exports folder; each export receives a unique name.
- Copy preparation runs off the UI thread, respects library work admission and
  cancellation, and removes incomplete output while preserving source files.
- **Find Similar** is now a compact icon beside the search field.
- Updated import, waveform, operations, and keyboard shortcut documentation.
- Restyled the README with a centered app icon, title, introduction, and
  navigation links inspired by Ghostty, plus clearer sections for building,
  usage, documentation, and development.
- Extended the existing checks to cover original drag URLs, whole-file copies,
  selected-range exports, import preferences, and native menu behavior.

### Fixed

- Audio fuzz replay now accepts saved artifacts at the full 8 KiB campaign limit
  while rejecting larger files. Normal core checks exercise both CLI boundaries.

- Healthy library changes preempt another library's delayed retry timer instead
  of waiting for its 30-second backoff. Failed roots keep their retry deadline,
  and event bursts retain an already earlier wake.

- WAV XML indexing now reads quoted descriptive attributes, including XMP
  `logComment`, with Unicode/entity handling and existing metadata bounds.
  Namespace declarations and unrelated attributes remain excluded. Older rows
  refresh once on scan while retaining IDs and analysis.

- Semantic bundle verification rejects pipes, devices and directories before
  hashing and checks known artifact sizes before reading. Runtime symlinks still
  work; repairing a FIFO model uses verified atomic replacement and retains the
  previous bundle instead of blocking verification or shutdown.

- Selects failures now explain malformed/truncated JSON, duplicate fields,
  invalid source paths/identities and annotation errors in English and Spanish.
  Technical causes remain attached for diagnostics; rejected imports retain
  existing saved annotations.

- Selects JSON imports reject named pipes, devices and directories using the
  opened file descriptor. Symlinks to regular files remain supported; oversized
  files fail before reading, with the existing chunked size limit retained.

- Linux file/PCM example search now fits small worker stacks: fingerprint
  selector ranking uses heap sort instead of a large block-sort scratch cache.
  Both C search paths retain 512 KiB worker regression coverage, including Linux
  pthread TLS overhead.
- CI exports the checksum/version-verified Zig executable by absolute path so
  native build scripts cannot replace it through PATH changes. Local archive
  fixtures cover compiler shadowing, corrupt downloads and version mismatches.
- The preview-position slider has an explicit accessible name. Native keyboard
  checks establish search focus after indexing, inspect AppKit/SwiftUI AX nodes
  without dropping row bridges, and pin the English labels/timestamps they assert.
- Stereo pitch disables native spectral peak locking, which left opposite-phase
  audio unshifted. Mono keeps its default processing; native checks verify both
  channels, ±12 semitones, independent half/double speed and unchanged sources.
- External audio examples reject directories and named pipes on the search
  worker before opening a decoder. Lifecycle checks exercise native PCM search
  with CAF even without ALAC codecs, plus Unicode paths and regular-file symlinks.
- The CLAP installer and spectrogram explicitly import Combine so Xcode's
  per-file build can resolve their observable controllers and published state.
- Headless autoplay checks no longer assume an audio output device: the real
  controller always exercises a controlled transport clock, while native output
  and ALAC/pasteboard coverage report explicit skips or fail when required.
  External-example fixtures use isolated preferences instead of inheriting fake
  catalog folders.
- Desktop checks detect unavailable login/display services before launching and
  bound application startup to 30 seconds. `make check-macos-runtime` compiles and
  links all Swift sources and runs headless checks when Xcode project startup is
  unavailable; full checks still require the Xcode app build. Documented deferred
  real-library acceptance pending a corpus.
- Normal WAV scans now find metadata after large PCM chunks with bounded sparse
  reads. Descriptions preserve UTF-8/entities while excluding XML markup and
  binary BWF fields; descriptive text receives a separate lexical ranking weight.
- Unambiguous file moves within a library preserve IDs, valid analysis,
  favourites, selection and preview marks using complete-byte SHA-256 proof.
  Schema 15 preserves existing analysis without guessing missing proofs;
  copies, ambiguous duplicates and cross-library moves get new IDs. Volume/root
  checks preserve the previous snapshot when a scan loses its source.
- Bare preview/navigation keys now require results focus. Sidebar, text,
  slider, button, picker, and modal-window input retains native behavior;
  Escape moves from search to results and back without clearing control focus
  on every mouse click.
- Linux core-check compilation now uses Zig's libc peak-RSS binding rather than
  assuming glibc's translated `rusage` has a top-level `ru_maxrss` field.
  `make check-linux` also compiles the test and coverage-check executables.
- Global shortcut restoration explicitly makes the visible search window key
  before focusing its field, fixing intermittent minimize-to-search activation.
- Combined duration filters now intersect regardless of order, including
  approximate equality; duration filters exclude unknown catalog durations.
- Avoided a large stack scratch buffer when sorting example-search results,
  preventing a crash on native host worker threads.
- File fingerprint extraction streams canonical PCM through bounded overlap
  buffers instead of retaining the five-minute timeline. Full Float validation
  is fused into decoding, duration rejection precedes payload reads, and bounded
  resampler coefficient reuse preserves v3 output.
- Normal head/tail hashes are marked sampled; matching weak hashes no longer
  confirm exact duplicates. Legacy counts verify complete bytes for known
  full-hash groups and return zero for unknown or ambiguous identities.
- Unchanged-file rescans retain compact identity references instead of staging
  full paths and metadata again, and reconcile removals from the original
  snapshot without a second seen-path table. Relocation, cancellation, and
  atomic publication preserve valid analysis and file IDs.
- Broad folder/duration semantic searches now choose SQ8 from the matching
  population, preserving exact Float32 reranking. Small matching sets and
  incomplete SQ8 coverage retain exact retrieval.
- Semantic and acoustic refinement now resume from indexed, durable pending
  queues across bounded calls and restarts, avoiding repeated scans of completed
  files. Schema 13 migrates and restores queues from existing analysis; changed
  sources and cleared failures re-enqueue work. Acoustic fingerprints, postings,
  and verified edges publish together so an interrupted publication stays pending.
- Waveform drags no longer create an Exports file unconditionally, allowing
  editors to reference the source media in its original location by default.
- Removed the duplicate **Settings…** command from the WaveSearch menu.

### Removed

- C API entry points that no maintained host called, with `WS_ABI_VERSION` now 2:
  `ws_init`/`ws_deinit`, the superseded search, listing, indexing and waveform-work
  forms, `ws_waveform`, the path-keyed waveform cache, external embeddings,
  exact-duplicate verification, fingerprint repacking and backup compaction.
  Remaining signatures and layouts are unchanged; see
  [the replacements](documentation/C_API.md#changes-in-abi-2) (#44).
- Native **Show Tab Bar** and **Show All Tabs** commands by disabling automatic
  window tabbing. WaveSearch's library tabs remain available.
- Repeated library/count summaries beside search and above the results.
- The redundant results toolbar containing the Library/Results label, loaded
  result count, and Search/Nav/Marks/Play shortcut hints.

## 0.1_alpha — 2026-10-10

Initial application and portable core, introduced in
[1165343](https://github.com/43curious/wavesearch/commit/1165343).

### Added

- Native SwiftUI/AppKit macOS application with a library sidebar, library tabs,
  resizable sidebar, search results, audio preview panel, and global playback
  controls.
- Library folder indexing, browsing, favourites, missing-drive status,
  re-indexing, and reconnection of relocated libraries.
- Fast searchable scan snapshots, unchanged-file reuse, optional deep
  re-indexing, atomic publication, and cooperative scan cancellation.
- Zig indexing/search/audio core with vendored SQLite, FTS5, and a public C API
  for native frontend integration.
- Ranked lexical search with filename, path, and WAV metadata retrieval,
  duration filters, typo handling, bounded candidates, and paginated browsing.
- Optional offline CLAP hybrid semantic search through dynamically loaded ONNX
  Runtime, verified model identities, resumable embedding generation, and a
  pinned opt-in model/runtime installer for macOS arm64 and Linux x86_64.
- Built-in WAV and uncompressed AIFF/AIFC decoding for core audio processing,
  plus host-decoded PCM interfaces for additional formats.
- Acoustic fingerprints, duplicate/near-duplicate families, and search by
  example using fingerprint and optional semantic similarity.
- Audio playback, seeking, preview volume, keyboard navigation and in/out
  marks, original-file drags from results, and persistent trimmed PCM24 WAV
  exports from waveform selections.
- Sparse provisional waveform previews, exact channel envelopes, integrated
  loudness and sample peak analysis, and streaming PCM analysis.
- Two-tier WVT3 waveform storage, compact Int8 encoding, bounded detailed cache
  eviction, and resumable background waveform generation.
- **Fast only**, **Balanced**, and **Complete** background refinement modes,
  pause/resume controls, and admission based on host activity and resources.
- Bounded foreground search/playback workers, per-query cancellation,
  stale-result suppression, and shutdown/removal barriers that drain active
  work before closing the catalog or releasing file access.
- Schema migrations, source identity validation, bounded semantic retrieval
  with SQ8 candidate scoring and exact reranking, and search/storage
  optimizations documented with measured benchmarks.
- Catalog backup/restore, recovery safety copies, integrity checks, storage
  usage reporting, waveform cache deletion, and Finder links in Settings.
- Persistent appearance settings for system/light/dark mode, app accent,
  waveform colors, and color resets.
- Build scripts and Make targets for the macOS application, universal
  XCFramework, portable core tests/library, and Linux cross-compilation. Linux
  support covers the core; the desktop frontend is macOS-only.
- Core and C ABI tests, Swift lifecycle/policy/window/Settings checks, synthetic
  performance benchmarks, and opt-in real-audio acceptance tools.
- Architecture, search, audio, waveform algorithm/cache, recovery, performance,
  portability, roadmap, and third-party documentation.
