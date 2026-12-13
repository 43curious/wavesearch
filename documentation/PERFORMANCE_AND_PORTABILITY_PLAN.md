# WaveSearch performance and portability plan

## Search optimization follow-up

Recommendations 1–9 are implemented; [measured results and remaining acceptance](history/SEARCH_OPTIMIZATION_RESULTS.md)
include schema-12 storage/counters, bounded retrieval/staging, pagination,
metadata caching and graded ranking. The original inventory below remains
historical; this follow-up does not claim every unchecked portability item done.

Schema 14 adds [bounded fingerprint extraction, lossless repacking, and explicit
source identity verification](INDEXING_STORAGE_IDENTITIES.md), with canonical v3
output retained. Reduced-detail trigrams and on-demand universal waveforms remain
experiments rather than assumed storage improvements.

Schema 15 adds [verified file moves and macOS library watching](LIBRARY_RECONCILIATION.md).
Events coalesce into [subtree rescans](LIBRARY_RECONCILIATION.md#subtree-rescans)
with full-root fallbacks; native event-delivery acceptance and representative
cold-storage/foreground measurements remain open.

## Scope and evidence

Keep Zig, SQLite, and native frontends. The largest opportunities are eliminating unnecessary work, bounding concurrency, and keeping blocking operations away from the UI. This plan records the source review; it is not a new profiling report. References name the reviewed functions because line numbers change during implementation.

WaveSearch is a sound-effects indexing application with a Zig core and SwiftUI macOS frontend. The goal is responsive interaction, bounded CPU/RAM/disk use, and a reusable core for macOS, Linux, and Windows—not a rewrite.

**Status:** P0 A and P0 B are implemented and validated. Open work is tracked only in GitHub issues: each unchecked item links the issue that owns it, and plain bullets are standing guidance rather than tasks. The findings below describe the reviewed baseline.

### Priorities

| Priority | Area | Main benefit |
| --- | --- | --- |
| P0 | A: UI blocking and lifecycle | Avoid freezes and teardown races |
| P0 | B: cancellation and bounded requests | Prevent obsolete searches/playback preparation from accumulating |
| P1 | C: semantic retrieval | Keep large-library queries responsive |
| P1 | D: refinement queues/status | Avoid repeated work as libraries approach completion |
| P1 | E: filesystem scanning | Bound memory and cold-storage I/O |
| P1 | F: row metadata | Keep scrolling smooth and memory bounded |
| P1 | I: acoustic candidate generation | Bound similarity-search and refinement work |
| P1 | Portability: optional CLAP, engine/API boundaries | Remove concrete platform blockers before adding frontends |
| P2 | G/H: audio preprocessing and rendering | Reduce measured hot-path costs without changing audio semantics |

P0/P1/P2 indicate recommended order, not measured severity. Reprioritize using real-library profiles.

Swift paths below are relative to `macos/WaveSearch/WaveSearch/`; Zig paths are relative to `core/src/`.

## A. Keep blocking operations off the UI thread

### Problem

- `AppStore.bootstrap` synchronously initialized/migrated SQLite and loaded folder counts.
- `AppStore.removeFolder` synchronously waited for the core mutation lock, deleted catalog data, and rebuilt acoustic groups.
- `LibraryFolder.isMissing` probed the filesystem during view evaluation and frequent policy polling, potentially blocking on disconnected/network storage.
- Coordinator stop/canceled-load paths synchronously unloaded CLAP; teardown can wait for active provider references.
- Core mutation, database, and provider lifecycle synchronization used yield-spinning even for long waits (`main_c.zig`, `db.zig`, `clap_provider.zig`). Indexing holds the mutation lock during filesystem traversal, so another mutation can wait on slow storage.
- The legacy `ws_waveform` export holds that mutation lock across cache lookup, decoding/DSP, and cache save. Moving computation outside the lock requires revalidating source identity before publication.
- App teardown must drain active and detached work before `ws_deinit` and before releasing security-scoped resources; cancellation alone is not proof of completion.

### Required fixes

- [x] Initialize/migrate/read catalog counts on a worker; expose readiness and guard operations during startup/shutdown.
- [x] Remove folders asynchronously, reject overlapping mutations, cancel/drain affected foreground work, and release file-access grants only after relevant work finishes.
- [x] Replace render-time availability probes with asynchronously refreshed state. Coalesce probes, refresh after mount/unmount/wake and periodically, and reject stale observations.
- [x] Move provider teardown and filesystem probes off the main actor. Copy thread-local errors on the same worker as the failing call.
- [x] Provide explicit shutdown/drain ordering before closing SQLite or releasing access grants.
- [x] Replace long yield-spin waits with blocking synchronization. Keep slow DSP out of publication locks when cache identity can be preserved safely.

### Acceptance criteria

Blocked storage, database mutation, and provider teardown must not block the main actor. Repeated bootstrap calls must not reopen a live database. Stop/shutdown must not allow canceled workers to restart or publish after teardown. Existing saved library preferences must decode without requiring new persisted availability fields.

### A implementation contract

- `LibraryBackend.swift` contains the blocking open/restore/count, bookmark authorization, removal, availability, and close operations. `AppStore` dispatches them off-main and exposes readiness/library-change/shutdown state.
- `BlockingWorkRegistry.swift` closes admission before draining real detached calls; canceling an outer task cannot make the registry report completion early. Host file work uses generation tickets to reject operations scheduled before a suspend/resume cycle.
- Availability is a cached, non-persisted `LibraryFolder` property. One coalesced worker refreshes it on mount/unmount/wake and every 30 seconds; responses must match both folder ID and path.
- Removal conservatively pauses/drains refinement, playback/analysis, foreground database calls, metadata inspection, and clip exports before deleting catalog data and releasing the removed root's access grant. Other library playback can pause during this barrier; correctness takes precedence over uninterrupted playback during removal.
- Normal application Quit uses `AppLifecycleDelegate` and AppKit's asynchronous termination reply. Callers must await `AppStore.shutdown()` before discarding an initialized store. Shutdown waits for startup/removal, drains workers, closes the core off-main, and then releases remaining access grants. Forced process termination cannot run this barrier.
- These changes track query lifetimes for safe teardown. P0 B adds latest-request scheduling and per-query core cancellation; an already-running native/OS call can still delay completion, without blocking the UI thread.

Validation command: `bash scripts/test-app-lifecycle.sh`. Set `WS_CORE_LIBRARY` to a freshly built native `libwavesearch.a` when testing core changes. The harness compiles production Swift sources and uses gated backend operations plus a temporary real WAV/catalog smoke test; it never opens the user's database. Final test results are recorded in the status section below.

## B. Bound and cancel foreground requests

### Problem

`AppStore.search` canceled the outer Swift task but left detached `ws_search` work running. With CLAP loaded this includes inference and a full matching-vector scan. Rapid changes could accumulate expensive obsolete work. `PlayerController.load` similarly left detached AVAudioPlayer preparation running for obsolete selections.

### Required fixes

- [x] Use latest-request-wins execution: at most one active operation and one replaceable newest pending request per worker, including browse/example requests.
- [x] Cancellation must signal the real core request, not merely suppress UI publication. Cancellation before dispatch remains effective.
- [x] Add an additive, per-query C cancellation interface while preserving legacy exports and independent refinement/scan cancellation.
- [x] Check cancellation during retrieval and preprocessing and before/after inference. Cancellation is not silently turned into lexical fallback success.
- [x] Publish lexical results before optional hybrid refinement; accept later results only for the same current request.
- [x] Run the hybrid stage on its own `LatestRequestWorker`, so a new keystroke's lexical search (and browsing) never waits behind the previous query's uncancellable text inference. Shutdown and catalog switches drain the lexical worker, then the hybrid one.
- [x] Bound playback preparation, discard obsolete outputs, and drain it during stop/shutdown. Swift task cancellation is not assumed to interrupt AVFoundation.
- [x] Regression-test replacement, stale-result suppression, cancellation isolation, reentrant completion, and actual draining with deterministic gates.

### Cancellation limits

OS file operations and native runtime calls may be uninterruptible while inside the call. Cooperative cancellation bounds subsequent work; latest-request execution prevents additional obsolete calls from accumulating. Do not describe this as hard real-time cancellation. Keep the request handle alive until all operations and cancellers have finished.

## C. Make semantic retrieval scale beyond exact scans

**Evidence:** The exact baseline processes about **2.048 GB of Float32 payload** per unrestricted million-vector, 512-dimensional query, excluding SQLite overhead. Schema 11 now scans 520-byte SQ8 codes and reads original vectors selectively using exact reranking and conservative error-bound refinement. Measured million-row synthetic retrieval improved **2.08–5.61×**, with 1.000 recall@20/@256, approximately 83 MiB query-process peak RSS, and 558 MiB added disk storage. See [measurements, tradeoffs, and reproduction](history/SEMANTIC_RETRIEVAL_BENCHMARK.md); these are not real-audio or end-to-end UI latency claims.

- [x] Avoid invalidating coherent snapshot results for unrelated embedding insertions. Connection/model/generation validation is implemented, but every generation change still rejects a completed scan. Done: a completed scan now checks only the connection and active model; embedding inserts no longer reject it.
- [x] Reuse one bounded read-only connection for semantic scans; cancellation rolls back the read transaction and the next scan reuses the connection safely.
- [x] Avoid an unnecessary vector-row sort and hydrate semantic result metadata in one bounded `IN` query instead of one SQLite query per result.
- [x] Use selective vector retrieval for large collections. Evaluated SQ8 plus exact reranking against the exact baseline at up to one million vectors, measuring recall, latency, process RSS, disk overhead, and build time. Small matching sets remain exact; broad folder/duration filters now select SQ8 using a bounded population probe. Ambiguous candidates receive additional exact scoring rather than sacrificing near-duplicate recall. See [filtered measurements](history/SEMANTIC_RETRIEVAL_BENCHMARK.md#filtered-population-selection-2026-10-11).

Compact scans still do O(N×dimension) work and may need a second pass; selective Float32 reads do not make this ANN. Migration backfills codes atomically off-main, delaying library readiness once. Representative CLAP and controlled cold-storage benchmarks remain follow-up acceptance work.

## D. Eliminate repeated catalog-wide refinement work

**Evidence:** `db.pendingSemanticFilesLocked` and `db.pendingFingerprintFiles` used to query from the beginning with correlated `NOT EXISTS` checks. Small batches could repeatedly traverse the completed prefix, approaching quadratic candidate checks under ascending-ID traversal; `waveformCacheStatus` runs several catalog-wide aggregates under the DB mutex, and the coordinator refreshed status after each step.

- [x] Use operation-local resumable ID cursors for semantic and acoustic queues; existing source/model identity checks still re-enqueue changed rows.
- [x] Persist pending work across bounded calls and process restarts, with re-enqueueing for changed files/model revisions and cleared failures. Schema 13 uses indexed derived queues; see [publication, recovery, and measured discovery work](REFINEMENT_QUEUES.md).
- [x] Maintain cheap progress counters and periodically reconcile them instead of recounting the entire catalog per item. Done: schema-12 trigger-maintained `catalog_stats`, `embedding_models` and `fingerprint_algorithms` counters, reconciled by integrity checks.
- [x] Use one-file host refinement steps so foreground admission and queue selection occur between files. Caller-selected bounded batches remain available in the core; never hold a write transaction while decoding/inferencing.
- [x] Interleave available queues with portable 2:1:1 weighted turns and independent per-producer folder rotation. See [the step bound, cancellation limits, and checks](REFINEMENT_QUEUES.md#fair-background-scheduling); storage-sensitive tuning remains a profiling task.

## E. Bound real filesystem scan memory and I/O

**Current implementation:** `search.indexFolderWithOptions` stages discovery and old identities in disposable SQLite tables. Changed files share one open descriptor and a bounded cached prefix across metadata, duration and hashing. Manifest copying and atomic publication use a separate WAL connection, allowing metadata searches to read the committed catalog. All WAV metadata discovery now skips PCM chunks, with separate payload/header limits; [schema-16 measurements and technical caching](AUDIO_METADATA.md) distinguish reader bytes from real-library acceptance.

- [x] Stage large scans in disk-backed tables/a staging database while preserving atomic old-or-new publication and cancellation rollback.
- [x] Retain unchanged identities in the copied old manifest and stage full records only for new/changed files; reuse old observation flags for deletion reconciliation instead of a second seen-path table. See [space, timing, and cancellation checks](history/SEARCH_OPTIMIZATION_RESULTS.md#compact-scan-staging-and-filtered-retrieval-2026-10-11).
- [x] Reuse open descriptors and cached header bytes across metadata/duration/identity extraction, retaining the existing duration parser and path identity checks.
- [x] Extend bounded sparse discovery to every WAV scan mode, with Unicode character data, descriptive weighting and persisted technical headers. Compressed descriptive metadata remains separate work.
- [x] Introduce only measured, storage-sensitive concurrency: SSD, HDD, removable, and network storage have different optimal access patterns. `WS_INDEX_PARALLEL` inspects changed files on four workers; the macOS app sets it only for internal Apple silicon volumes. See [the measurement](history/SEARCH_OPTIMIZATION_RESULTS.md#parallel-scan-inspection-2026-12-11).

Keep fast/deep indexing and unchanged-file reuse. Fast sampling reduces per-file bytes but total I/O still scales with file count.

## F. Bound row metadata inspection

**Historical evidence:** the original `AudioMetadataStore` retained every inspected path indefinitely and started detached work per unseen file. The current host has a 256-entry cache and a 32-worker admission ceiling; schema 16 also serves validated catalog headers before native fallback. Each visible row observes only a weakly held per-path `AudioMetadataSignal`, so a completion redraws one row.

- [x] Persist sample rate, channel count, bit depth and encoding during indexing, with an additive catalog lookup and explicit unknown fields.
- [x] Use a bounded, source-signature-keyed host fallback cache for formats needing AVFoundation.
- [x] Bound metadata inspection concurrency and stop obsolete work after rows disappear. Rows run at most 32 inspections, and a row that disappears cancels its inspection before native work starts.
- [x] Narrow observation to relevant values rather than publishing a global dictionary on every insertion.

Opening source audio during scrolling should be a fallback, not the normal path.

## G. Avoid duplicate float-audio validation passes

**Evidence:** `clap_audio.WindowReader.initFile` validates the entire float payload before selected-window reads. `decodeFingerprintFile` performs validation before rejecting unsupported long recordings. `validateFiniteFloatData` originally had no cancellation checks.

- [x] Move cheap duration/format eligibility checks before validation. Header, frame-count and resampler-table checks now precede the float scan.
- [x] Fuse finiteness validation into full-timeline decoding. Fingerprint and host-decoded `PcmStream` decoding check samples inline; only sparse semantic windows keep the separate float scan.
- [x] Decide explicitly whether invalid samples outside sparse semantic windows must reject the file before removing whole-file validation. Decided: they still reject it, so the same PCM gets the same outcome as fingerprints and host-decoded `PcmStream` input; the float scan stays.
- [x] Keep cancellation checks throughout validation, decoding, and resampling. Cancellation coverage overlaps B; pass elimination remains G.

## H. Profile smaller audio/rendering improvements

- [x] Cache stationary waveform geometry; update playhead/progress separately (`WaveformView`). Envelopes are equatable layers, and only the playhead line, played mask, time labels and accessibility value observe the 40 ms tick.
- [x] Process portable waveform pushes as bucket-aligned runs rather than wide bucket division per frame; add appropriate vector reductions (`waveform.Analyzer.push`).
- [x] Reuse bounded resampler coefficient tables; precompute PCM scales. Up to 16 rate pairs share immutable process-lifetime tables (about 2 MiB); further pairs get owned tables, so header rates cannot grow memory.
- [x] Reuse resampler buffers and use incremental rational phase stepping. Preserve preprocessing identity and numerical parity. Window decode buffers persist per reader and source positions step exactly; output digests are unchanged and a 290 s 44.1 kHz file's CLAP windows render about 10% faster (`clap-windows` benchmark).
- [x] Reduce redundant peak scans and high-channel-count scratch buffers in Accelerate loudness. Superseded: the Swift analyzer was removed; Zig scratch is bounded to 1,024-frame blocks.
- [x] Avoid per-file loudness histogram setup: files shorter than one 400 ms gating block allocate no bins, and longer ones zero only the touched bin range.
- Address acoustic candidate generation separately under I; this is a library-scaling concern, not merely a small DSP optimization.
- [ ] Replace or migrate legacy `ws_waveform` callers: it uses fingerprint preprocessing, materializes the resampled timeline, and inherits a five-minute limit. Preserve RMS semantics for compatibility; the modern extrema analyzer is not a drop-in numerical replacement. ([#44](https://github.com/43curious/wavesearch/issues/44))
- [x] Throttle temporary clip-export cleanup instead of scanning prior exports on every request. Obsolete: selected-range exports are persistent media now, so no prior-export scan runs per request.

## I. Bound acoustic candidate generation and refinement

**Evidence:** acoustic candidate retrieval (now in `catalog_fingerprints.zig`) counts the fingerprint corpus, probes up to 96 selectors with 27 neighboring hashes each, accumulates candidate IDs, and sorts before applying the final verification cap. At a million fingerprints, the frequency cutoff can permit roughly 50,000 document IDs per selector before rejection. `acoustic.zig` repeats retrieval per indexed file and can load/compare up to 1,024 references individually.

A cap of 128 full query verifications does **not** bound posting enumeration, candidate-map memory, or refinement reference reads.

- [x] Maintain selector frequencies rather than repeatedly deriving corpus statistics. Done: `fingerprint_df` is maintained with postings.
- [x] Probe rare selectors first, with explicit limits on postings visited, unique candidates retained, and total work per request. Done: rare-first selectors with 32K posting and 8K candidate ceilings.
- [x] Maintain bounded top-K candidates before expensive verification; measure recall against the existing algorithm. Candidate IDs pass through a bounded heap before verification; the [acoustic acceptance set](ACOUSTIC_SEARCH.md) enforces precision ≥ 0.99 and source-family recall@5 ≥ 0.90.
- [x] Fetch reference fingerprints in batches and reuse statements. Done: `loadFingerprintBatch`.
- [x] Bound main-connection lock hold during candidate lookup: the lock is released between selectors (at most 27 posting probes per hold), and a catalog close or reopen in the gap aborts the lookup.
- [x] Measure whether `ORDER BY file_id LIMIT remaining` posting reads bias recall toward older files once the posting budget runs low, before changing their order or per-probe share. Resolved by analysis: only the one probe that reaches the posting or candidate ceiling is truncated in `file_id` order; every later probe is skipped or adds no new IDs regardless of file ID.
- [x] Review fingerprint/edge publication for safe bounded batching and recovery. Reviewed: `upsertFingerprintWithEdges` publishes a file's fingerprint, postings and edges in one transaction after decoding and scoring finish; batching across files would only delay publication, since host refinement already runs one file per step.

## J. Treat model and database resources as explicit budgets

### Duplicate inference on concurrent cache misses

`clap_provider.zig` has a bounded **32-entry LRU query-embedding cache** keyed by normalized text. Cache misses run under one text-inference mutex and recheck the cache inside it, so concurrent misses for the same query share one inference.

- [x] Add single-flight inference: concurrent callers share one in-progress computation, with independent cancellation/lifetime rules.
- Do not propose an unbounded or simply larger embedding cache as the primary fix.
- [ ] Benchmark uncached inference separately from lexical retrieval and vector scanning. ([#36](https://github.com/43curious/wavesearch/issues/36))

### Session memory and threading

ONNX already uses configured intra-op threads, one inter-op thread, graph optimizations, and the CPU arena. No platform execution provider is currently appended.

- [ ] Measure idle, text-only, audio-only, combined-session, and post-unload resident memory. ([#36](https://github.com/43curious/wavesearch/issues/36))
- [x] Separate text/audio session lifetimes: the provider opens the text session at load and the audio session on first audio inference, so a search-only provider (for example on a fully refined library) never holds the audio encoder. Both close together at unload.
- [x] Release an idle audio session without load/unload churn: after any bounded or unbounded core refinement step, host-decoded publication, or terminal failure, `clap_provider.releaseAudioIfDrained` closes the lazy audio session once no embedding remains pending for the model in any folder or format (preserving the text session and prompt cache); the next audio inference reopens it.
- [x] Benchmark thread settings on representative machines; extra threads can compete with playback, scanning, and rendering. Measured in [CLAP inference experiments](history/CLAP_INFERENCE_EXPERIMENTS.md#batching-and-threads); the app keeps two refinement threads.
- [x] Evaluate accelerated execution providers only with latency, memory, numerical, and packaging tests—not as an assumed improvement. CoreML was evaluated in [CLAP inference experiments](history/CLAP_INFERENCE_EXPERIMENTS.md) and not adopted.

### SQLite memory and contention

SQLite is built with a 64 MiB default page-cache setting and uses `temp_store=MEMORY`. Actual memory depends on workload and connections. The main connection uses SQLite `FULLMUTEX` plus an application mutex; WAL does not make calls sharing that connection run in parallel. The lexical and semantic read-only readers, scan staging, index publication, duplicate verification and backup connections each have one owner or their own mutex and open with `NOMUTEX`.

- [x] Set explicit connection/cache/temp-work budgets, including independent semantic readers. Each connection sets its own: 8 MiB for the main and stage catalogs, 16 MiB for semantic and lexical readers, 2 MiB for scan manifests and short-lived readers, plus 2 MiB temp caches.
- [ ] Measure lock hold time and busy waits before removing any synchronization. ([#36](https://github.com/43curious/wavesearch/issues/36))
- Preserve WAL, foreign-key checks, source validation, and atomic publication. `synchronous=NORMAL` means per-file transactions do not necessarily imply a filesystem sync per file.

## K. Make audio semantics an explicit portable contract

The Zig analyzer is the only loudness implementation. Channel count/index is used to infer LFE and surround weighting; this is not a general channel-layout contract, especially for unusual multichannel files.

- [ ] Define channel layout, LFE exclusion, surround weighting, sample format, and numerical tolerances at the PCM boundary. ([#40](https://github.com/43curious/wavesearch/issues/40))
- [ ] Extend differential tests across mono, stereo, unusual channel layouts, sample rates, silence, clipped/non-finite input, and chunk boundaries. ([#40](https://github.com/43curious/wavesearch/issues/40))
- Preserve borrowed planar PCM buffers and bounded pushes; keep AVFoundation decoding/playback in the macOS adapter.
- [x] Document backend selection. Superseded: the app always uses the portable Zig analyzer.

**Memory opportunities:** the Zig analyzer's per-channel scratch is bounded to 1,024-frame blocks (about 3 MiB at 256 channels). Two 120,001-bin loudness histograms reserve about 1.92 MB per analyzer, but only the touched bin range is written, and files shorter than one gating block allocate none. Reuse one filtered-channel workspace/shared energy accumulation where semantics permit, and measure setup cost on very short effects.

The resampler builds an approximately 128 KiB coefficient table per conversion; it already shares that table across windows. Cache it only with a bounded key space and preserve the existing Int16 round-trip and preprocessing-version identity.

## Existing optimizations to preserve

- SQLite WAL, atomic publication, unchanged-file reuse, and cancellation rollback.
- Bounded streaming PCM buffers and compact versioned WVT3 waveform tiers.
- Bounded semantic top-K working storage and existing candidate caps.
- Explicit optional model installation, integrity checks, and lexical fallback. Model hashing/session construction already occur outside the provider publication lock, keeping lexical search available during startup.
- The existing 32-entry text-embedding cache, cooperative scan bursts, and generation-aware background cancellation.
- Sparse preview before full selected-file analysis; the second pass is an intentional first-display latency tradeoff, not automatically redundant work.
- Interaction, idle/AC, thermal, memory-pressure and pause admission rules.
- AVFoundation decoding and the vectorized portable waveform analyzer (about 35 ms exact+LUFS for 181 seconds, warm storage).

Treat CLAP as a separate resource tier. Its approximately 754 MiB installation size is disk size, not measured resident RAM. Measure text/audio session memory independently, consider separate lifetimes, retain integrity verification, and avoid frequent load/unload churn. Keep SQLite/cache/worker budgets explicit and bounded; do not blindly increase thread counts or cache sizes.

## Ghostty-style `libwavesearch` architecture

WaveSearch already builds `libwavesearch.a`, exposes `core/include/wavesearch.h`, and has a portable PCM streaming analyzer. Evolve that foundation rather than rewriting the application.

Ghostty shares Zig behavior across application runtimes; its macOS embedded runtime lets Swift own the app lifecycle. Its internal app embedder interface is distinct from the public `libghostty-vt` terminal-state library:

- <https://github.com/ghostty-org/ghostty/blob/main/src/apprt.zig>
- <https://github.com/ghostty-org/ghostty/blob/main/src/apprt/embedded.zig>
- <https://github.com/ghostty-org/ghostty/blob/main/include/ghostty.h>

```text
SwiftUI/AppKit (macOS)    GTK (Linux)    WinUI or Qt (Windows)
          \                  |                  /
                    Thin native adapters
                            |
                  Versioned C interface
                            |
                       libwavesearch
        catalog / search / jobs / analysis / caches
                            |
           SQLite / portable DSP / optional CLAP
```

Keep the library in-process; no daemon, RPC protocol, web frontend, or shared GPU renderer is necessary.

### Shared responsibilities

- Core owns catalog/schema/migrations, indexing, query interpretation, ranking, pagination, cache identity, analysis semantics, fingerprints, embeddings, and resource budgets.
- [ ] Extract a core request/refinement module owning priorities, cancellation, draining, retry/backoff, and cheap progress snapshots. Moving DSP alone leaves substantial behavior duplicated in every frontend. ([#39](https://github.com/43curious/wavesearch/issues/39))
- Native hosts own windowing, menus, accessibility, permissions/bookmarks, file dialogs, OS mount/watch signals, playback-device integration, and native codec/acceleration adapters.
- [ ] Hosts report power/idle/thermal/memory/availability facts; shared policy decides what work is admissible. ([#39](https://github.com/43curious/wavesearch/issues/39))

### Engine ownership and C interface

- [ ] Replace singleton DB/provider/job state with an opaque engine handle. `db.zig` (shared by the `catalog_*.zig` modules), `clap_provider.zig`, `operations.zig`, and `cancellation.zig` hold shared process-global state today. Normally one engine serves the application, not one per window; independent engines should not cancel or close each other's work. ([#39](https://github.com/43curious/wavesearch/issues/39))
- [x] Document current blocking behavior, cancellation/draining, ownership, buffer lifetimes, ABI negotiation and compiled capabilities in the [C API contract](C_API.md). Calls are synchronous and invoke no host callbacks.
- [ ] Prefer submit/result/progress operations over exposing internal scheduler bookkeeping. ([#39](https://github.com/43curious/wavesearch/issues/39))
- [ ] Replace fixed path buffers in new interfaces with length-bearing strings or immutable result handles. Existing `WSResult.path[1024]` and `name[256]` are limiting; `db.copyText` and waveform work-item/claim copies in `main_c.zig` can silently truncate paths. Define UTF-8 byte lengths, embedded-NUL rejection, and explicit insufficient-buffer errors. ([#44](https://github.com/43curious/wavesearch/issues/44))
- [ ] Introduce explicitly sized IDs and operation-local errors in future interfaces. Current layouts and ABI negotiation are covered by the C API contract; thread-local errors must be copied immediately on the thread that made the failing call. ([#44](https://github.com/43curious/wavesearch/issues/44))
- [ ] Add pagination/bulk metadata, C++ linkage guards and shared-library export macros. ([#44](https://github.com/43curious/wavesearch/issues/44))
- Retain bounded PCM interfaces with portable WAV/AIFF and optional host/shared compressed decoders; preserve canonical semantics with platform acceleration.

### Windows and packaging

- [ ] Make CLAP optional at build time. `onnx_bridge.c` currently rejects non-macOS/Linux platforms and is always compiled by `core/build.zig`. ([#38](https://github.com/43curious/wavesearch/issues/38))
- [ ] First make metadata/search/waveform functionality run on Windows without CLAP. ([#38](https://github.com/43curious/wavesearch/issues/38))
- [ ] Add Windows dynamic loading, synchronization, Unicode/ONNX path handling, and verified runtime installation support. `onnx_bridge.c` unconditionally includes `pthread.h`, uses `dlopen`/`dlsym`/`dlclose`, and passes a narrow `char` model path to `CreateSession`; Windows needs platform-appropriate equivalents. ([#38](https://github.com/43curious/wavesearch/issues/38))
- [ ] Port benchmark tooling too: `perf.zig` unconditionally imports `sys/resource.h`, which is a separate Windows obstacle from the library. ([#38](https://github.com/43curious/wavesearch/issues/38))
- [ ] Define runtime distribution per platform. The macOS App Store build must bundle/sign executable runtime code rather than download it; optional model data installation is a separate concern. ([#40](https://github.com/43curious/wavesearch/issues/40))
- [ ] Package static/shared libraries and headers independently of the macOS XCFramework. ([#40](https://github.com/43curious/wavesearch/issues/40))
- [ ] Run public C-interface tests on each OS, including lifecycle, cancellation, Unicode/long paths and codec behavior; cross-compilation alone is insufficient. ([#38](https://github.com/43curious/wavesearch/issues/38))

## Recommended sequence and measurement gates

1. Implement A/B responsiveness and bounded foreground execution.
2. Fix pending queues, expensive status reads, scan staging and metadata retention.
3. Extract engine ownership/shared scheduling beneath the existing frontend.
4. Prove the C interface with headless Linux and Windows clients before adding GUIs.
5. Add native frontends and optional providers.
6. Optimize DSP/rendering only after profiling.

The million-row harness in `core/src/perf.zig` inserts synthetic metadata directly. It does not measure a real million-file walk, SwiftUI, or CLAP. Existing `BENCHMARKS.md` numbers are regression baselines, not proof of end-to-end resource bounds. Its 30 repeated fixed-query runs also do not establish cold-cache or representative query-distribution performance.

**Benchmark safety:** the harness deletes the database at its supplied path and its WAL/SHM files. Use a dedicated disposable location, never a user's live library database.

For context only, the recorded schema-10 million-row ReleaseSafe run on an Apple M5 Pro/24 GiB reported approximately 45.52 s synthetic insertion, 384 MiB peak RSS, 563 MiB database size, 61.98 ms exact-search p95, and 133.03 ms typo-search p95. These exclude ONNX/model memory and are not fresh measurements.

Measure: first real scan and unchanged/changed rescans; cold/removable/network storage; rapid query changes with and without CLAP; cancellation latency and obsolete operation count; refinement throughput near 0%, 50%, and 99% completion; cold startup/migration/removal; idle wakeups/CPU; application plus ONNX peak memory; waveform-cache, embedding, DB and WAL disk growth. Keep release-mode latency/recall gates and deterministic concurrency regressions separate.

## Implementation status and next validation

P0 A and P0 B are complete. Startup, removal, availability probing, metadata/file work, playback/analysis, provider teardown, and shutdown use explicit off-main admission/drain barriers. Core mutex/provider waits block instead of spinning, and legacy waveform DSP publishes outside the mutation lock only when catalog and source identities remain current. Foreground search and playback preparation now use one-active/one-newest-pending workers, request-local native cancellation, stale-publication guards, and real drain barriers. P1 C now adds measured SQ8 retrieval with selective Float32 reranking and error-bound refinement, reusable reader state, snapshot validation, and batched candidate hydration. Compact scans remain linear; unrelated-generation invalidation and representative real-CLAP/cold-storage acceptance remain open, without assuming ANN is preferable. P1 D advances semantic/acoustic refinement through schema-13 durable pending indexes. The host now uses one-file steps, portable 2:1:1 queue selection, and independent producer folder cursors so waveform backlog cannot starve search refinement. Reopen and repeated calls avoid completed-prefix scans; source changes and cleared failures re-enqueue work. Queue publication, migration, and recovery checks are documented in [Durable refinement](REFINEMENT_QUEUES.md).

Validation completed: `bash scripts/test-app-lifecycle.sh`, `bash scripts/test-window-chrome.sh`, `cd core && zig build test -Doptimize=ReleaseSafe --summary all` (75 passed, 2 skipped), and a Debug `xcodebuild` of the `WaveSearch` scheme all pass. The deterministic checks cover latest-request replacement, browse/example bounding, stale-result/error suppression, request-local cancellation, cancellation isolation, lexical-first publication, playback preparation draining, shutdown barriers, and cursor-based pending retrieval.

The remaining cancellation limit is intentional: an OS file operation or native runtime call may finish before cooperative cancellation is observed. The worker slot remains occupied until that call returns, so obsolete work cannot accumulate unboundedly.
