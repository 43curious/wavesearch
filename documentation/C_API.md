# Embedding libwavesearch

The public contract is [wavesearch.h](../core/include/wavesearch.h). The library
is synchronous and process-global: one catalog and optional provider per process.
The native host owns worker admission, file permissions, playback and shutdown.
No API invokes host callbacks or dispatches onto a host executor.

## Compatibility negotiation

Call `ws_abi_version()` before `ws_init()` and require equality with
`WS_ABI_VERSION`. This integer identifies the C calling/layout contract, separately
from the app version, database schema, model identity and waveform codec.

Use `ws_capabilities()` to check the API families required by the host:

```c
uint64_t required = WS_CAP_QUERY_CANCELLATION | WS_CAP_WAVEFORM_V1;
if (ws_abi_version() != WS_ABI_VERSION ||
    (ws_capabilities() & required) != required) {
    /* Reject this library before opening the catalog. */
    return 1;
}
if (ws_init(database_path) != 0) {
    /* Copy ws_last_error_message() on this thread. */
    return 1;
}
```

Both queries are allocation-free, thread-safe and valid before initialization
and after shutdown. Bits describe compiled API support, are stable throughout
the process, and allow unknown bits to be ignored. They do not describe catalog
contents or runtime readiness. `WS_CAP_CLAP` means the verified provider APIs
exist; it does not imply installed models, a compatible runtime, a loaded
provider or any embeddings. Use `ws_semantic_status` after initialization for
runtime state. The other bits cover external semantic embeddings, query-local
cancellation, streaming waveform v1, exact duplicate verification and fingerprint
storage repacking, as named in the header. `WS_CAP_FILE_LOOKUP` adds committed
row lookup by stable ID or exact path; it does not imply filesystem existence.
`WS_CAP_FILE_METADATA` adds versioned technical metadata lookup without opening
source files. `WS_CAP_SUBTREE_SCAN` adds `ws_index_subtrees_v1`, which rescans
only given relative directories and publishes like `ws_index_folder_ex`; see
[subtree rescans](LIBRARY_RECONCILIATION.md#subtree-rescans).
`WS_CAP_REFINEMENT_POLICY` adds `ws_refinement_policy_evaluate_v1`,
`ws_refinement_estimator_*` throughput tracking, `ws_refinement_schedule_*_v1`
monotonic queue deferral/backoff scheduling, and the unified
`ws_refinement_status_v1` snapshot. `WS_CAP_CORE_FORMATS` adds
`ws_core_decodes_path`, which tells hosts whether the core decodes a file
itself or needs host-decoded PCM, from the core's single format table
(`core/src/audio_formats.zig`). `WS_CAP_PARALLEL_SCAN` adds the
`WS_INDEX_PARALLEL` flag for `ws_index_folder_ex` and `ws_index_subtrees_v1`:
four worker threads open, read metadata from and hash changed files while the
calling thread walks and stages, and publication is unchanged. Hosts set it
only for storage that serves concurrent reads well; the macOS app uses it for
internal volumes on Apple silicon. `WS_CAP_LONG_PATHS` adds `ws_file_path_v1`,
which copies a file's full UTF-8 path without the 1024-byte `WSResult.path`
limit (call with `out_buf = NULL, capacity = 0` to query the required length).
`WS_CAP_ENGINE_HANDLE` adds the opaque `WSEngine` lifecycle handle
(`ws_engine_create_v1`, `ws_engine_open_v1`, `ws_engine_close_v1`,
`ws_engine_destroy_v1`), enforcing single-active-catalog exclusivity while
preserving ABI-1 compatibility.

Additive functions and capability bits retain the ABI version. Existing function
signatures, struct layouts, capability-bit assignments and ownership semantics
stay fixed within that version. Incompatible layouts require new types/entry points; an incompatible
global contract requires a new ABI version. A newer optional API needs a capability
check even when the ABI version matches. Static callers must link against a
library providing every symbol they reference. A host loading a library dynamically
must first look up the negotiation symbols; if either is absent, reject it as a
legacy library without this negotiation contract. The core builds static
libraries (`zig build lib`), macOS universal XCFrameworks (`zig build xcframework`),
and shared libraries with pkg-config metadata (`zig build shared-lib`:
`libwavesearch.dylib` / `libwavesearch.so` / `wavesearch.dll` + `wavesearch.pc`).

## Superseded entry points

These ABI-1 functions remain exported and behave as before, but the header
marks them with `WS_SUPERSEDED`, so clang and GCC warn when a caller uses them.
Define `WS_ALLOW_SUPERSEDED` before including the header to silence the
warnings, for example in a deliberate compatibility test. The macOS app and the
repository's Swift checks use only the replacements. Removing these functions
would be an incompatible change that requires a new `WS_ABI_VERSION` and the
retirement of `legacy_abi_test.c`.

| Superseded | Use instead | Adds |
| --- | --- | --- |
| `ws_index_folder` | `ws_index_folder_ex` | Fast/deep modes |
| `ws_search` | `ws_search_v2` | Request cancellation, lexical-only stage |
| `ws_list_folder` | `ws_list_folder_page_v2` (or `ws_list_folder_v2`) | Keyset pages, cancellation |
| `ws_search_by_example` | `ws_search_by_example_v2` | Request cancellation |
| `ws_search_by_example_pcm` | `ws_search_by_example_pcm_v2` | Request cancellation |
| `ws_acoustic_index_pending` | `ws_acoustic_index_pending_v2` | Refinement-generation cancellation |
| `ws_clap_index_pending` | `ws_clap_index_pending_v2` | Refinement-generation cancellation |
| `ws_waveform_work_claim` | `ws_waveform_work_claim_v2` | Claim token for renew/release |
| `ws_waveform_work_fail` | `ws_waveform_work_fail_v2` | Claim-token check |

`ws_waveform` and the path-keyed `ws_waveform_cache_size/load/store` are not
marked. The app no longer calls them, but they have no exact replacement:
`ws_waveform` returns RMS values, while the streaming analyzer produces
extrema tiers.

These superseded and legacy exports live in `core/src/main_c_superseded.zig`,
which forwards to the maintained implementations in `main_c.zig`.

### Host usage matrix (ABI 1)

| Export family | macOS (`macos/`) | Linux/Windows (`desktop/`) | Notes for ABI v2 (#44) |
| --- | --- | --- | --- |
| `ws_abi_version`, `ws_capabilities`, `ws_last_error_message` | Yes | Yes | Retain |
| `ws_engine_*_v1` | Yes | Yes | Thread `WSEngine *` through all catalog/provider calls |
| `ws_init`, `ws_deinit` | Tests only | No | Retire at ABI v2 in favor of `WSEngine *` |
| `ws_index_folder_ex`, `ws_index_subtrees_v1`, `ws_cancel_*`, `ws_operation_status`, `ws_folder_count`, `ws_remove_folder` | Yes | Yes | Retain (engine-scoped) |
| `ws_query_*`, `ws_search_v2`, `ws_search_needs_refinement`, `ws_list_folder_page_v2` | Yes | Yes | Retain (engine-scoped) |
| `ws_file_lookup_*`, `ws_file_path_v1`, `ws_file_metadata_v1`, `ws_file_identity_v1`, `ws_category_list_v1`, `ws_file_category_v1` | Yes | Yes | Retain (engine-scoped) |
| `ws_selects_*_v1` | Yes | Yes | Retain (engine-scoped) |
| `ws_search_by_example_v2`, `ws_search_by_example_pcm_v2`, `ws_search_by_example_id_v1`, `ws_acoustic_*` | Yes | Yes | Retain (engine-scoped) |
| `ws_clap_*`, `ws_semantic_*`, `ws_refinement_*` | Yes | Yes | Retain (engine-scoped); `ws_search_with_embedding` kept for external embedders |
| `ws_host_audio_*` | Yes | Yes | Retain (engine-scoped) |
| `ws_waveform_analyzer_*`, `ws_waveform_result_*`, `ws_waveform_tier_*`, `ws_waveform_work_*_v2`, `ws_waveform_cache_status/clear`, `ws_spectrum_column_v1` | Yes | Yes | Retain |
| `ws_waveform`, `ws_waveform_cache_size/load/store` | No | RMS preview | Retire at ABI v2 once desktop adopts WVT3 tiers |
| `ws_backup_*`, `ws_integrity_check`, `ws_duplicate_*`, `ws_fingerprint_storage_repack_v1` | Yes | Yes | Retain (engine-scoped) |
| `WS_SUPERSEDED` exports in `main_c_superseded.zig` | No | No | Remove at ABI v2 |

The next
`WS_ABI_VERSION` removes that file, `legacy_abi_test.c`, and code only they use:
the legacy waveform identity in `catalog_waveforms.zig`, and `audio.waveform`
once the perf tool stops timing it.

Other exports the macOS app does not call are kept deliberately for other
hosts and tools: `ws_abi_version`/`ws_capabilities` (negotiation for dynamic
loaders), the external-embedding family
(`ws_semantic_model_set`, `ws_semantic_embedding_upsert`,
`ws_search_with_embedding`), duplicate and identity lookups
(`ws_duplicate_count`, `ws_duplicate_verify_v1`, `ws_file_identity_v1`,
`ws_file_category_v1`, `ws_acoustic_group`), and maintenance
(`ws_backup_compact`, `ws_fingerprint_storage_repack_v1`,
`ws_waveform_cache_set_detailed_budget`).

## Buffers, strings and errors

All input strings, vectors, PCM, serialized bytes and configuration structs are
borrowed for the duration of the call. Keep them valid and unchanged until the
call returns. The core retains copies/derived state where necessary. Caller-owned
outputs must be sufficiently sized, correctly aligned and exclusively writable.
Result structs contain copied inline strings; there are no borrowed database-row
pointers. Never pass a library handle to `free` or free a diagnostic string.

Strings use NUL-terminated UTF-8 bytes. Fixed path/name arrays can truncate by
bytes, including inside a Unicode sequence; the current API is not a lossless
long-path interface. Buffer capacities count elements for result/peak/float arrays
and bytes for serialized caches. Initialize every `WSExampleResult` element's
`struct_size`, including unused capacity. Read only the count returned by a
successful array call. Discard output on failure/cancellation unless that
function explicitly documents a size-query result.

`ws_file_lookup_v1` and `ws_file_lookup_path_v1` return 1 when found, 0 when
absent and -1 on error. They leave output unchanged on absent/error and copy
the same inline `WSResult` layout used by search. Unlike legacy search-result
truncation, these lookups reject paths/names that cannot fit losslessly in those
arrays. Inputs and output are caller-owned for the duration of the call.

Zero-initialize versioned structs and set `struct_size = sizeof(the declared
type)`. Status, work, identity, verification and storage outputs accept sizes at
least as large as their current type, write only that type and return its size
and version. Smaller callers are rejected; this is not prefix negotiation for
historically smaller status types. `WSExampleResult` array elements require an
exact size because the core indexes the array using its compiled stride.
Waveform config, PCM and result-info structs require both exact size and the
declared input version. Never pack public structs or repurpose reserved fields.
Changing a size field cannot make a smaller allocation valid.

Most catalog calls return `-1` on failure; successful counts, cache misses,
integrity findings and work claims have function-specific meanings documented
in the header. Request-aware calls additionally return `WS_QUERY_CANCELLED`
(`-2`); streaming waveform APIs use `WS_WAVEFORM_ERROR_*` codes.
`ws_last_error_message()` returns a borrowed, bounded, NUL-terminated thread-local
diagnostic. Copy it immediately on the worker that observed the failure.
Another failure on that thread overwrites it, success may leave it unchanged,
and thread exit invalidates the pointer. Diagnostic text is not a stable error
code protocol.

## API families and concurrency

`ws_file_metadata_v1` accepts an output with `struct_size >= sizeof(WSFileMetadata)`.
It returns 1 found, 0 unavailable, -1 invalid/error, leaving output unchanged on
0/-1 and preserving any larger caller tail. Known-fields bits distinguish unknown
channel count/rate/valid-bit-depth/encoding from values; unknown outputs are zero.
The limit flag describes bounded/malformed descriptive discovery independently
of known technical fields. Compare returned hash/size/mtime to the current source
before using cached values. It is a synchronous catalog call requiring normal
host admission/draining, with no source I/O. See [metadata lifecycle](AUDIO_METADATA.md).

All potentially blocking filesystem, database, decoding, DSP and inference calls
belong on workers. Internal locks protect shared state but do not provide bounded
host admission, a UI-latency guarantee, or lifecycle isolation between calls.

| Family | Initialization and lifetime | Concurrency and blocking |
| --- | --- | --- |
| ABI/capabilities; refinement queue selection | No catalog needed. Caller owns the queue cursor. | Queries are constant; synchronize each cursor in the host. |
| `ws_init`, `ws_deinit`, `ws_backup_restore` | Exclusive host lifecycle transition. `ws_init` opens/creates one SQLite catalog, replacing any previous one; it can migrate schema and unloads the provider. Restore also unloads the provider. | Stop admission and drain all catalog/provider calls before entering. Internal mutation/database locks are not a whole-host drain. |
| Scan, remove, backup-create, CLAP load/unload, model-set, acoustic/semantic refinement, cache-clear | Require the catalog. Retain source permissions until calls finish. Drain waveform producers before cache-clear and clear host memory caches afterward. | These mutations share a core mutation mutex. A scan holds it through walking/staging/publication; old snapshots remain searchable. Host should admit bounded work instead of queueing many blocked calls. |
| Search/list, semantic embeddings/status, acoustic groups/status, file identity, waveform cache/tier/work operations, integrity, backup-compact, fingerprint repack | Require the catalog. Cache/work/source identities must match current rows; work claims are leases, not owning memory handles. | Main SQLite connection has a mutex; semantic retrieval has a serialized reusable reader. Index staging/publication uses a separate connection. Multi-call sequences are not transactions. Compaction and repacking can perform substantial work without the outer mutation mutex. |
| Query handles and request-aware search/list/duplicate/repack | Create/destroy do not require a catalog. Data operations require it. One fresh handle per logical request; sequential lexical/hybrid reuse is allowed. | One operation at a time per handle, with concurrent `ws_query_cancel`. Different handles are independent; catalog/provider locks can still serialize work. Cancellation is sticky. Join calls and cancellers before destroy. NULL cancel/destroy are harmless. |
| Scan/refinement cancellation, operation status, refinement generation | No catalog needed. Generation and operation counters are process-global. | Atomic status/cancel calls do not acquire the mutation mutex. `ws_cancel_indexing` requests cancellation of scans and derived work; `ws_cancel_refinement` affects derived work only. Status snapshots are informational, not admission/drain barriers. |
| Exact duplicate verification/count | Require catalog and readable source files; no source ownership transfers. | May read complete files. Request-aware verification supports local cancellation; the legacy count has no query handle. Keep file access until return. Hash equality alone is not byte identity. |
| Legacy `ws_waveform` | Can decode without an open catalog; uses the catalog as a best-effort cache when open. | Synchronous file/DSP work runs outside the mutation lock; cache publication checks catalog/source identity. Drain it with other source/catalog work. |
| Streaming waveform analyzer | No catalog needed. `create` returns an owned analyzer; `finish` returns a separately owned immutable result. Destroy both exactly once. | Sequential create/push/finish on each analyzer; finish at most once. Concurrent cancel is allowed. Join push/finish and cancellers before destroy. PCM and plane arrays are borrowed only during push. |
| Host-decoded refinement (`ws_host_audio_*`) | Requires the catalog. `begin` returns an owned session; `finish` or `cancel` frees it exactly once. `set_enabled` is process-global. | Sequential push/finish per session; push does no catalog I/O. Next/fail/finish take the mutation mutex, and finish may run inference. Finish observes refinement cancellation through its expected generation. |
| Waveform results | No catalog needed. Create/deserialize copy input into a library-owned handle. Results outlive their analyzer and can survive catalog shutdown. | Immutable handles allow concurrent info/copy/serialize calls with separate output buffers. Join all readers before result-destroy. NULL analyzer/result destroy is harmless. |

`ws_waveform_tiers_store` can perform one complete source read to establish a
missing schema-15 move proof, including for formats decoded by the host. This
optional proof read occurs outside the SQLite mutex and cooperates with
scan/refinement cancellation; cancellation returns -1 with a diagnostic. Keep
source permissions and admitted-work lifetime until the call returns. Acoustic
and semantic producers can establish the same proof. No normal build or test
downloads a model. See [move reconciliation](LIBRARY_RECONCILIATION.md) for proof
invalidation, migration and analysis preservation.

## Host-decoded refinement

The core decodes WAV and uncompressed AIFF/AIFC itself. A host with other
decoders checks `WS_CAP_HOST_AUDIO` and calls `ws_host_audio_set_enabled(1)`
after opening each catalog. Core
acoustic/semantic refinement then leaves other formats pending instead of
recording them as unsupported, and failures that core refinement recorded for
them before are cleared so they retry.

1. `ws_host_audio_next(folder_id, after_file_id, &item)` lists the next pending
   compressed file and its `needs`: `WS_HOST_AUDIO_FINGERPRINT` and, while a
   provider is loaded, `WS_HOST_AUDIO_SEMANTIC`. Pass the last ID to skip a
   file the host cannot reach now, such as one on an offline volume.
2. `ws_host_audio_begin` declares its length, channels and integral rate.
   `ws_host_audio_push` takes interleaved finite Float32 frames in order. It
   returns -2 when frames exceed the declared length: cancel the session and
   retry with the counted length, since compressed lengths can be estimates.
3. `ws_host_audio_finish` returns the published bits, or -2 when fewer frames
   arrived. A file that changed or a provider model that changed meanwhile
   stays pending.
4. `ws_host_audio_fail` records a file the host cannot decode (code
   `host_decode`); it stays failed until its content changes.

The session downmixes and resamples exactly as the core's file readers do, so
the same PCM gives byte-identical v3 fingerprints and identical CLAP windows.
An opt-in test with the real model (run when `WS_ORT_LIBRARY` and
`WS_CLAP_MODEL_DIR` are set) checks that the stored embedding is bit-identical.
Fingerprint analysis runs during push; memory is bounded by one fingerprint
chunk plus at most five rendered CLAP windows. Files longer than the
fingerprint limit still receive embeddings and record a fingerprint failure.

Provider loading verifies files and builds sessions outside its publication lock
so lexical search can continue. Unload detaches the provider, prevents new
references and waits for existing provider references before freeing sessions.
Inference is serialized by the ONNX session mutex. This reference drain does
not drain other host filesystem/database work or pending dispatches.

## Cancel and shut down

1. Stop admitting catalog/provider/source work, including deferred preparation.
2. Cancel active query/analyzer handles and scan/refinement work as appropriate.
   Capture `ws_refinement_generation()` before dispatching deferred refinement;
   pass it to a `_v2` indexing call to reject work canceled before registration.
3. Join actual blocking calls and concurrent cancellers. An OS read or native
   inference call may finish before cancellation is observed. Keep request
   handles, input/output buffers and security-scoped file access alive throughout.
4. Destroy query/analyzer handles after their users finish. Call `ws_deinit()`
   exclusively, then release catalog/source resources. Independently owned
   waveform results can be destroyed later, after their own readers finish.

Use the same stop/drain discipline when switching catalogs or restoring a backup.
The macOS host implements it with `BlockingWorkRegistry` and
`LatestRequestWorker`; an external host must provide its own admission and join
barriers. Cancellation requests, an inactive scan status, a canceled task and
provider unload alone do not establish that all actual host work has finished.

## Validation

`make check-core` runs the existing Zig/header layout checks and compiled C ABI
contract, including pre-init negotiation, undersized-output rejection, larger
caller tail preservation, exact waveform size/version checks, handle ownership,
and a separately compiled caller with frozen original catalog declarations.
The focused C contract can also be run with
`cd core && zig build waveform-abi -Doptimize=safe`.

## UCS category facets

`WS_CAP_UCS_CATEGORIES` adds `ws_category_list_v1` and `ws_file_category_v1`.
Both perform catalog I/O only and use `WSCategory` version 1 (176 bytes).
The list accepts folder `-1` for all libraries and at most 753 entries;
initialize every array element with exact struct_size. Return is count or -1;
discard partial arrays on errors. Per-file lookup accepts a struct_size at
least 176, preserves larger tails, and returns 1 known, 0 unknown/missing or -1
error, leaving output unchanged on 0/-1. Empty lists may use NULL/zero capacity.

Outputs include the bundled taxonomy version, exact CatID, English category,
subcategory and catalog count. Index numbers are private to that taxonomy;
portable consumers should use CatID/version. Unknown names have no category.
Existing search calls accept `cat:CatID` with text/duration/folder filtering,
applied before candidate limits in lexical and hybrid vector retrieval.
See [metadata discovery and limits](AUDIO_METADATA.md).

## Portable selects

`WS_CAP_PORTABLE_SELECTS` adds the `_v1` functions declared together in the
header. `ws_selects_export_v1` returns a library-owned NUL-terminated UTF-8 JSON
copy. Free exactly once with `ws_selects_json_free_v1`; it can outlive the catalog
and must not be mutated. NULL signals an error. Imports/legacy seeding borrow a
byte buffer of explicit length (excluding NUL), at most 16 MiB. No media I/O,
folder authorization or sidecar writes occur in these calls.

Import requires `WSSelectsImportReport` (24 bytes), struct_size >= 24. Success
returns 0 and version 1 with imported/merged/unresolved/conflicts counts; failure
returns -1 and leaves output untouched. Larger caller tails remain unchanged.
Imports validate the whole document and commit all merges together. Favourites,
tags and ranges merge additively. Unknown versions/fields and over-limit unions
fail. Local `file_id` input values are ignored. Legacy favourite seeding takes a
JSON array of paths, runs once per catalog, and preserves missing paths.

Edits accept file ID, kind (favourite/tag/collection), optional name, start/end
milliseconds and enabled=0/1. Both bounds -1 mean whole file. Only collections
accept ranges; names are exact Unicode strings of 1..128 UTF-8 bytes. Relinking
binds an unresolved reference to a user-selected indexed file and unions existing
annotations. Both return 0/-1. A reference ID is a 32-character lowercase hex
string, not a catalog file ID. The source/query schema and identity/conflict
rules are described in [portable selects](PORTABLE_SELECTS.md).

`WS_CAP_SELECTS_REMOVE` advertises `ws_selects_remove_reference_v1(source_id)`.
It accepts a 32-character lowercase hexadecimal reference ID and returns 0 on
success or -1 for invalid/absent IDs or a catalog error. One atomic deletion
cascades through that reference's tags and ranges without deleting the indexed
file, analysis, media or legacy-seeding state. It performs catalog I/O only;
admit and drain it like other annotation edits. Reimporting an older document
can restore the deleted annotations; there are no deletion tombstones.

`WS_CAP_SELECTS_RENAME` advertises
`ws_selects_rename_v1(kind, old_name, new_name)`. Kind must be tag or collection;
both names are required NUL-terminated UTF-8 strings using the existing
1..128-byte name rules. Equality is byte-exact. It renames across bound and
unresolved references in all libraries, unions destination entries and preserves
distinct range/whole-file memberships, IDs and favourites. Same-name or absent
source names are successful no-ops. Return is 0 success or -1 error. A transaction
includes document-capacity validation and rolls back all writes on failure.
There is no source-media I/O. Hosts admit/drain this synchronous catalog call
like other annotation writes; the ABI version and existing layouts stay fixed.

List queries require an owned query request and support cancellation (-2),
folder=-1 (all), after_id=0 (first page), and up to 1,000 WSResult entries.
Results are ordered by increasing file ID; pass the last ID for the next page.
A collection returns each matching file once, independently of its saved ranges.
Unresolved references appear in JSON, not live result rows. Return is count,
-1 error, or -2 cancellation; discard partial output on failure. Own/drain these
calls with the same catalog and query-handle lifecycle as ordinary search.

## Bounded spectrum column

`WS_CAP_SPECTRUM` advertises `ws_spectrum_column_v1`. It needs no catalog/model
or retained handle. Borrow 1..32 non-null planar Float32 channel pointers, each
with 1..1,024 finite frames, and a separate output of capacity at least 513.
Success returns 0 and writes exactly 513 bins (DC through Nyquist, sample-rate /
1,024 spacing); failures return -1 with output unchanged and a thread-local
error. Inputs and output must not overlap. Independent calls may run concurrently;
keep buffers alive until each synchronous call returns. A call is bounded; host
cancellation occurs between calls, and actual calls must finish before teardown.

The periodic Hann window covers the submitted frame extent, then zero pads to
1,024. The maximum calibrated amplitude across channels is returned in dBFS,
clamped to −100..0, preserving opposite-phase stereo. DC/Nyquist are single-sided;
other bins receive the two-sided amplitude correction. Scratch is heap allocated.
This function neither decodes files nor implements an exhaustive spectrogram;
the host defines bounded windows and frequency/time display. See
[audio preview](WAVEFORM_AND_AUDIO_PREVIEW.md#pitch-loudness-and-spectral-inspection).
