# Proposed GitHub issues (2026-12-06)

Prepared from a repository efficiency and design review. File each section as
a GitHub issue when convenient; section numbers are local and are not GitHub
issue numbers. Status lines record work done in this repository since drafting.

## 1. Decode each file once and give MP3/FLAC/Ogg files fingerprints and semantic embeddings

**Status:** partly implemented. [Host-decoded refinement](C_API.md#host-decoded-refinement)
decodes each compressed file once with AVFoundation for both its fingerprint and
its embedding, with byte-identical fingerprints and identical CLAP windows for
the same PCM. With the real CLAP model (2026-12-06), an opt-in test confirmed
that host-pushed PCM yields a bit-identical embedding to the core's WAV path.
Formats AVFoundation cannot open stay recorded failures; Ogg was not tested.
Still open: waveform tiers decode separately, and the core still reads WAV/AIFF
once per queue. The source-read reduction was not measured.

### Problem
Background refinement reads and decodes every file separately for each queue:
- waveforms: Swift/AVFoundation (`BackgroundRefinementCoordinator`)
- fingerprints: `fingerprint.fromFile` (core WAV/AIFF decoder)
- semantic embeddings: `clap_audio.preprocessFile` (core WAV/AIFF decoder)

The core decoders support only WAV and uncompressed AIFF/AIFC, so MP3, FLAC and Ogg files are recorded as `unsupported` fingerprint/embedding failures (`core/models/README.md`, `ACOUSTIC_SEARCH.md`). They are found by filename and metadata only, even though the host already decodes them for waveforms.

### Proposal
Add an additive C API that accepts host-decoded PCM, modeled on `ws_waveform_analyzer_push_v1`, so the core produces fingerprints and CLAP audio embeddings from the same decoded samples. Publication keeps the existing source-identity checks. Hosts own decoding, as they already do for waveforms and example search.

### Acceptance
- Compressed formats the host can decode receive fingerprints/embeddings; failures stay explicit.
- WAV/AIFF output remains byte-identical (fingerprint v3) / within existing embedding tolerance.
- Fewer source reads per refined file, measured with existing counters.

## 2. Stop background progress from invalidating the whole SwiftUI tree

**Status:** implemented. `IndexingProgress` owns scan/refinement status; only
the status button, its popover and the semantic settings section observe it.
A full `@Observable` migration of `AppStore` remains optional follow-up work.

### Problem
`AppStore` is one `ObservableObject` with ~50 `@Published` properties observed by nine views through `@EnvironmentObject`. `applyRefinementSnapshot` (`AppStore.swift`) reassigns about ten counters on every refinement step, even when their values are unchanged. Every assignment fires `objectWillChange`, so the results `List`, sidebar and player re-evaluate during indexing.

### Proposal
1. Assign only changed values (immediate win).
2. Move refinement/indexing progress into its own observable object that only the status UI observes, or migrate to `@Observable` (macOS 14+) for per-property tracking.

### Acceptance
Results list and sidebar bodies are not re-evaluated by refinement progress that they do not display; existing lifecycle/refinement checks pass.

## 3. Evaluate the CoreML execution provider for CLAP inference

**Status:** evaluated and rejected. CoreML was slower than CPU in every
configuration that compiled, and the Neural Engine changed embeddings beyond
use; see [CLAP inference experiments](history/CLAP_INFERENCE_EXPERIMENTS.md).

### Problem
`onnx_runtime.zig` creates CPU-only sessions. CLAP audio embedding is the slowest refinement queue.

### Proposal
Optionally append the CoreML execution provider (included in the pinned official `onnxruntime-osx-arm64-1.29.0` package), with CPU fallback. Treat the execution provider as part of embedding identity if outputs differ beyond tolerance, so vectors from different backends are never mixed.

### Acceptance
Measured throughput/power change on the relevance set; recall/MRR in `core/models/RELEVANCE.md` unchanged within tolerance; CPU path still works without CoreML.

## 4. Pack SQ8 semantic codes into blocks to remove per-row SQLite overhead

**Status:** implemented in schema 19 for unfiltered queries; see
[packed SQ8 blocks](history/SEMANTIC_RETRIEVAL_BENCHMARK.md#packed-sq8-blocks-schema-19-2026-12-06).
Filtered queries keep the indexed row paths; the 1-bit prefilter was not needed.

### Problem
Semantic retrieval streams one `semantic_sq8` row per file. Measured SQ8 p50 is ~58 ms at 100K vectors and 293–856 ms at 1M (`documentation/history/SEMANTIC_RETRIEVAL_BENCHMARK.md`); per-row stepping dominates.

### Proposal
Store a derived, trigger-maintained block table (e.g. ~1,024 codes per row) and score each block in one SIMD pass, keeping exact Float32 reranking and the existing bounds. Optional: a 1-bit prefilter. The block table stays derived from canonical embeddings, so no external index can become stale.

### Acceptance
`semantic-bench compare` shows lower p50/p95 with recall@K 1.0 on uniform/clustered/dense distributions; restore/integrity checks cover the new table.

## 5. Batch semantic and fingerprint refinement once decoding is shared

**Status:** measured and not adopted. Batches of 4–8 windows gained at most
about 6% per window; intra-op threads matter far more. See
[CLAP inference experiments](history/CLAP_INFERENCE_EXPERIMENTS.md#batching-and-threads).

### Problem
Refinement runs one file per step for fairness. Each CLAP call evaluates a single file's windows.

### Proposal
After issue 1, batch several files' windows per inference call while keeping cancellation and foreground admission between batches. Measure throughput versus foreground latency before changing defaults.

## 6. Remove the duplicated Swift/vDSP waveform analyzer

**Status:** implemented. The vectorized Zig analyzer matches the Swift/vDSP
timings (34.6 vs 35.0 ms exact+LUFS on a 181 s WAV), and the Swift exact
analyzer and its differential gate were removed. EBU Tech 3341 reference
signals replace the differential LUFS check. See
[benchmarks](../BENCHMARKS.md#macos-waveform-latency-gate).

### Problem
Waveform analysis exists in both Swift/Accelerate (`AudioAnalysis.swift`) and portable Zig, kept identical by differential parity tests. Swift is selected because it is ~2× faster (33 ms vs 78 ms exact+LUFS for a 181 s WAV).

### Proposal
Vectorize the Zig analyzer (`@Vector`) to close the gap, then delete the Swift implementation and its parity harness. A future Linux frontend gets the same performance.

### Acceptance
`scripts/benchmark-waveforms.sh` budgets pass on the Zig path; WVT3 output unchanged.

## 7. Split db.zig and tests.zig by domain and make the catalog an explicit object

**Status:** split implemented without behavior changes. `db.zig` (2,272 lines)
keeps the connection, schema, migrations, scan staging and lexical queries;
`catalog_waveforms`, `catalog_embeddings`, `catalog_fingerprints` and
`catalog_backup` hold the rest. Tests moved to six `tests_*.zig` files plus
`test_support.zig`. The explicit `Catalog` object remains open: modules still
share `db.zig`'s global connection and locks.

### Problem
`core/src/db.zig` (~256 KB) holds catalog, moves, waveform cache, fingerprints, semantic retrieval, backup and recovery behind module-global connections and mutexes. `core/src/tests.zig` is ~245 KB.

### Proposal
Split into catalog/waveform/acoustic/semantic/backup modules with co-located tests, and wrap the global handle/mutex state in a `Catalog` struct. No behavior change.

## 8. Replace the branching schema migration with an ordered step list

**Status:** implemented. `migration_steps` holds one step per version, applied
in one validated transaction; a test checks that the chain from each of schemas
10–18 reproduces a new catalog's schema. Released pre-10 schemas keep in-place
upgrades through one shared step, since their tests already exist and the code
is isolated; development-v10 fixups remain in the v10 step.

### Problem
`db.zig` migrations use chained conditions (`if (version != 5 and version != 6 ...)`) and tolerated `ALTER ... catch {}` blocks for development schema-10 catalogs.

### Proposal
A linear `[from_version] -> step` table applied in order inside one transaction. Decide whether alpha catalogs older than v10 still need in-place upgrades or can require re-indexing.

## 9. Consolidate legacy and versioned C API entry points

**Status:** partly implemented. Superseded functions carry compiler deprecation
warnings naming their replacements, and the Swift checks use only the current
forms; see [superseded entry points](C_API.md#superseded-entry-points). Removal
still needs an ABI-version decision and would retire `legacy_abi_test.c`.

### Problem
`wavesearch.h` exposes ~100 functions with coexisting generations (`ws_search`/`_v2`, `ws_list_folder`/`_v2`, `ws_search_by_example`/`_v2`/`_pcm_v2`, `ws_waveform_work_claim`/`_v2`, ...). The only consumer is the in-repo macOS app, which still calls some legacy forms.

### Proposal
Before a second frontend exists, migrate Swift to the newest forms and remove superseded functions in one ABI-version bump, documented in `documentation/C_API.md`.

## 10. Separate historical measurement records from current reference docs

**Status:** partly implemented. [`history/`](history/README.md) holds the search
optimization results, semantic retrieval benchmark, repository audit and library
watching validation records. Other references still mix in shorter dated
results (for example the waveform and metadata references).

### Problem
~5,400 lines of reference documentation mix current contracts with dated benchmark records and caveats, which makes current behavior harder to find.

### Proposal
Move superseded measurements to `documentation/history/` and keep each active reference focused on the current contract, linking history where it remains useful.

## 11. Make semantic search work for Spanish queries

**Status:** implemented. Spanish queries become English CLAP prompts; on a
held-out 50-category ESC-50 set, Spanish nDCG@10 rose from 0.440 to 0.845
(English 0.890). See [bilingual queries](../core/models/RELEVANCE.md#bilingual-queries-2026-12-06).

### Problem
Lexical vocabulary is bilingual, but the CLAP text encoder is English-only. Spanish queries get lexical results but weak semantic results, while the interface is localized in Spanish.

### Proposal
Map Spanish queries to English prompts before text inference (starting from `sound_vocabulary.zig` groups), evaluated with held-out bilingual judgments before shipping.

## 12. Rescan only changed subtrees after library watch events

**Status:** implemented. Watch events rescan their directories through
`ws_index_subtrees_v1`, with complete walks for root-level, overflow and
recovery cases; see [subtree rescans](LIBRARY_RECONCILIATION.md#subtree-rescans).
Catalog staging still visits every indexed row.

### Problem
Filesystem events coalesce into full-root scans (`documentation/LIBRARY_RECONCILIATION.md`). Large external libraries pay a full walk for small changes.

### Proposal
Publish subtree scans with the same atomic snapshot and move-proof guarantees, falling back to full scans when events are dropped or ambiguous.
