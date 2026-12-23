#ifndef WAVESEARCH_H
#define WAVESEARCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Process-wide C ABI contract (independent of app/schema/model versions).
// Check equality before ws_init, then require the capability bits your host uses.
// Additive symbols/capabilities keep this version; incompatible changes bump it.
// Existing layouts and signatures remain fixed; new layouts use new entry points.
#define WS_ABI_VERSION 1u
#define WS_CAP_QUERY_CANCELLATION (UINT64_C(1) << 0)
#define WS_CAP_WAVEFORM_V1        (UINT64_C(1) << 1)
#define WS_CAP_EXTERNAL_SEMANTIC  (UINT64_C(1) << 2)
#define WS_CAP_CLAP              (UINT64_C(1) << 3)
#define WS_CAP_EXACT_DUPLICATES  (UINT64_C(1) << 4)
#define WS_CAP_FINGERPRINT_REPACK (UINT64_C(1) << 5)
#define WS_CAP_FILE_METADATA     (UINT64_C(1) << 7)
#define WS_CAP_UCS_CATEGORIES    (UINT64_C(1) << 8)
#define WS_CAP_SPECTRUM          (UINT64_C(1) << 10)
#define WS_CAP_PORTABLE_SELECTS  (UINT64_C(1) << 9)
#define WS_CAP_SELECTS_REMOVE    (UINT64_C(1) << 11)
#define WS_CAP_SELECTS_RENAME    (UINT64_C(1) << 12)
#define WS_CAP_FILE_LOOKUP       (UINT64_C(1) << 6)
#define WS_CAP_HOST_AUDIO        (UINT64_C(1) << 13)
#define WS_CAP_SUBTREE_SCAN      (UINT64_C(1) << 14)
#define WS_CAP_REFINEMENT_POLICY (UINT64_C(1) << 15)
#define WS_CAP_CORE_FORMATS      (UINT64_C(1) << 16)
#define WS_CAP_PARALLEL_SCAN     (UINT64_C(1) << 17)
#define WS_CAP_LONG_PATHS        (UINT64_C(1) << 18)
#define WS_CAP_ENGINE_HANDLE     (UINT64_C(1) << 19)
// Allocation-free, thread-safe, valid before init and after deinit. Capabilities
// describe compiled APIs, not model installation, provider loading or DB state.
// Ignore unknown bits. WS_CAP_CLAP never promises a model/runtime is available.
uint32_t ws_abi_version(void);

// Shared-library symbol visibility for DLL/DSO builds (define WS_SHARED when
// consuming a dynamic build, and WS_BUILDING_SHARED when building it). Static
// library consumers leave WS_SHARED undefined and get plain declarations.
#if defined(_WIN32) && defined(WS_SHARED)
#  if defined(WS_BUILDING_SHARED)
#    define WS_API __declspec(dllexport)
#  else
#    define WS_API __declspec(dllimport)
#  endif
#elif defined(WS_SHARED) && (defined(__clang__) || defined(__GNUC__))
#  define WS_API __attribute__((visibility("default")))
#else
#  define WS_API
#endif

// Superseded entry points keep working within this ABI version, but compilers
// warn on use; each names its replacement. See "Superseded entry points" in
// documentation/C_API.md. Define WS_ALLOW_SUPERSEDED to silence the warnings.
#if !defined(WS_ALLOW_SUPERSEDED) && (defined(__clang__) || defined(__GNUC__))
#define WS_SUPERSEDED(replacement) __attribute__((deprecated("use " replacement)))
#elif !defined(WS_ALLOW_SUPERSEDED) && defined(_MSC_VER)
#define WS_SUPERSEDED(replacement) __declspec(deprecated("use " replacement))
#else
#define WS_SUPERSEDED(replacement)
#endif
uint64_t ws_capabilities(void);

// WS_CAP_CORE_FORMATS: 1 when the core decodes path's format itself (by its
// extension, ASCII case-insensitive); 0 when the host must supply decoded PCM
// or the extension is not scanned. Pure, allocation-free, valid before ws_init.
int ws_core_decodes_path(const char *path);

// Host contract (full API-family details: documentation/C_API.md):
// - Calls are synchronous; dispatch filesystem/DB/DSP/inference work off the UI
//   thread. No callbacks or host executors are invoked by this API.
// - One process-global catalog/provider. Serialize init/deinit/restore with ALL
//   catalog/provider work: stop admission, cancel, join actual calls, then close.
//   Cancellation/status are not drain barriers. Internal locks do not replace
//   host lifecycle coordination or bound queued work.
// - Inputs and output storage belong to the caller and must remain valid for
//   the entire call. Inputs are borrowed only for the call; outputs are copies.
//   Never share writable buffers concurrently or free library handles yourself.
// - Query/analyzer/result handles have the explicit destroy functions below.
//   Join users AND cancellers before destruction. Immutable results allow
//   concurrent readers; query/analyzer calls on one handle must be sequential.
// - Zero-initialize structs. Set struct_size to sizeof(the declared type).
//   Status/work/identity outputs accept >= sizeof and write only that type;
//   their version is output. WSExampleResult arrays require exact element size.
//   Waveform config/PCM/info require exact size AND the declared input version.
// - Strings are NUL-terminated UTF-8 byte strings. Fixed output string arrays
//   are copies, may be truncated, and do not provide a long-path guarantee.
//   Read result arrays only through the returned count; discard on failure.

// A single search result
typedef struct {
    int  file_id;
    int  folder_id;
    char path[1024];
    char name[256];
    int  duration_ms;
    int64_t content_hash; // opaque identity; negative values are provisional or sampled, not exact duplicate proof
} WSResult;

// Catalog-only UCS facets; unknown names have no category. Counts do not stat
// physical sources. Entries are ordered by CatID and contain copied strings.
#define WS_CATEGORY_VERSION 1u
typedef struct {
    uint32_t struct_size, version, index, file_count;
    char cat_id[16], category[64], subcategory[64], taxonomy_version[16];
} WSCategory;
// folder_id=-1 means all libraries, max_categories<=753. Exact array element
// sizes required. Returns count, -1 error. Discard output on error.
int ws_category_list_v1(int folder_id, WSCategory *out, int max_categories);
// Returns 1 known, 0 unknown/missing, -1 error; unchanged output on 0/-1.
int ws_file_category_v1(int file_id, WSCategory *out);
// Existing search APIs accept cat:CatID, alone or with text/duration filters.

typedef struct WSQueryRequest WSQueryRequest;

#define WS_SELECTS_FAVOURITE 0u
#define WS_SELECTS_TAG 1u
#define WS_SELECTS_COLLECTION 2u
typedef struct {
    uint32_t struct_size, version, imported, merged, unresolved, conflicts;
} WSSelectsImportReport;
// Owned version-1 UTF-8 JSON snapshot (<=16 MiB); NULL on error. Free exactly
// once with the paired free call. Snapshot remains valid after catalog close.
char *ws_selects_export_v1(void);
void ws_selects_json_free_v1(char *json);
// Merge only: union tags/ranges/favourites, retain unresolved/conflicting refs.
// Input length excludes NUL. Unknown versions/fields or invalid input abort all.
int ws_selects_import_v1(const char *json, uint64_t length, WSSelectsImportReport *out);
// Once per catalog, migrate a JSON array of legacy favourite paths (including
// missing paths). Repeated calls do nothing; catalog backups retain this flag.
int ws_selects_seed_favourites_v1(const char *json, uint64_t length);
// Edit one indexed file. name required for tags/collections (1..128 UTF-8 bytes).
// start/end=-1 means whole file; ranges only for collections, 0<=start<end<=INT32_MAX.
// enabled must be 0/1. All edits return 0 success, -1 error; no source file I/O.
int ws_selects_edit_v1(int file_id, uint32_t kind, const char *name,
                      int64_t start_ms, int64_t end_ms, int enabled);
// WS_CAP_SELECTS_RENAME: rename a tag/collection across all saved references.
// Names are byte-exact, non-empty UTF-8 (1..128 bytes). Existing destination
// names merge; distinct ranges survive. Same/absent names are successful no-ops.
// 0 success, -1 error; atomic catalog-only edit, including unresolved references.
int ws_selects_rename_v1(uint32_t kind, const char *old_name, const char *new_name);
// Explicitly bind a missing reference to an indexed file, merging annotations.
int ws_selects_relink_v1(const char *source_id, int file_id);
// WS_CAP_SELECTS_REMOVE: remove one saved reference and all its annotations.
// Never removes indexed files, analysis or source media. 0 success, -1 error
// (including an invalid/absent reference ID); no source file I/O.
int ws_selects_remove_reference_v1(const char *source_id);
// ID-ordered keyset pages of existing files. Missing refs remain in JSON.
// folder=-1 all, after_id=0 first page, max<=1000; query handle required.
int ws_selects_list_v1(WSQueryRequest *request, uint32_t kind, const char *name,
                      int folder_id, int after_id, WSResult *out, int max_results);

#define WS_SEMANTIC_STATUS_VERSION 2u

// Versioned semantic indexing status. Before calling ws_semantic_status,
// initialize struct_size to sizeof(WSSemanticStatus). The library rejects
// smaller callers instead of writing past their allocation.
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int      active;
    uint32_t dimension;
    int64_t  model_id;
    int64_t  generation;
    int64_t  embedded_count;
    int64_t  pending_count;
    char     model_key[128];
    int64_t  failed_count;
    int      provider_loaded;
} WSSemanticStatus;

#define WS_ACOUSTIC_STATUS_VERSION 1u
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int64_t indexed_count;
    int64_t pending_count;
    int64_t failed_count;
} WSAcousticStatus;

#define WS_EXAMPLE_RESULT_VERSION 1u
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    WSResult result;
    uint64_t fused_score;
    uint32_t fingerprint_score_ppm;
    uint32_t fingerprint_votes;
    int32_t offset_ms;
    int32_t embedding_rank; // -1 when CLAP was unavailable/not ranked
    int64_t acoustic_group_id;
} WSExampleResult;

#define WS_ACOUSTIC_GROUP_VERSION 1u
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int file_id;
    uint32_t member_count;
    int64_t group_id;
    uint32_t confidence_ppm;
    uint32_t reserved;
} WSAcousticGroup;

#define WS_OPERATION_STATUS_VERSION 1u
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int active;
    int cancel_requested;
    int deep;
    int folder_id;
    uint64_t discovered_count;
    uint64_t completed_operations;
    uint64_t cancelled_operations;
    uint64_t failed_operations;
} WSOperationStatus;

#define WS_INTEGRITY_REPORT_VERSION 1u
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    uint32_t checks_run;
    uint32_t errors_found;
    uint32_t schema_version;
    uint32_t reserved;
} WSIntegrityReport;

#define WS_INTEGRITY_FULL 1u
#define WS_INDEX_DEEP 1u
// Fast searchable snapshot: bounded content sampling instead of full reads for
// ordinary sound-effect files. Acoustic and semantic refinement remain exact.
#define WS_INDEX_FAST 2u
// WS_CAP_PARALLEL_SCAN: inspect changed files (open, metadata, hashing) on four
// worker threads. Use it for storage that serves concurrent reads well, such as
// SSDs; it multiplies random reads on a hard drive. Publication is unchanged.
#define WS_INDEX_PARALLEL 4u

// Initialize the library. db_path is the path to the SQLite file (created if missing).
int  ws_init(const char *db_path);
void ws_deinit(void);

// WS_CAP_ENGINE_HANDLE: opaque engine lifecycle handle wrapping the core
// catalog/provider lifecycle for multiplatform hosts while preserving ABI-1
// compatibility. Only one handle may hold an open catalog at a time in ABI 1;
// opening a second returns -1 ("EngineAlreadyOpen"). Destroy closes an open
// handle automatically; NULL destroy is harmless.
typedef struct WSEngine WSEngine;
WSEngine *ws_engine_create_v1(void);
int ws_engine_open_v1(WSEngine *engine, const char *db_path);
int ws_engine_close_v1(WSEngine *engine);
void ws_engine_destroy_v1(WSEngine *engine);

// Index a folder. folder_id is your integer identifier for this folder.
// Runs synchronously — call from a background thread.
WS_SUPERSEDED("ws_index_folder_ex")
int  ws_index_folder(int folder_id, const char *path);

// Extended index operation. WS_INDEX_DEEP bypasses size/mtime reuse and hashes
// every byte. The live index is published atomically only after a complete scan.
int ws_index_folder_ex(int folder_id, const char *path, uint32_t flags);

// WS_CAP_SUBTREE_SCAN: rescan only relative_dirs (1...256 directories below
// path, no "." / ".." / empty components) and publish atomically like
// ws_index_folder_ex. Indexed files elsewhere are kept as if unchanged; moves
// are proven within the rescanned directories. A missing directory removes its
// files. A library with no indexed files is walked whole. flags: 0 or
// WS_INDEX_FAST, optionally with WS_INDEX_PARALLEL. Use a full scan after lost
// events or for root-level changes.
int ws_index_subtrees_v1(int folder_id, const char *path,
                         const char *const *relative_dirs, uint32_t count,
                         uint32_t flags);

// Cooperative cancellation can be requested from another thread without
// waiting for the indexing mutation lock. Returns 1 when an operation was active.
int ws_cancel_indexing(void);
// Cancel only derived acoustic/semantic refinement, leaving a filesystem scan
// active. Returns 1 when derived work was active.
int ws_cancel_refinement(void);
int ws_operation_status(WSOperationStatus *out);

#define WS_REFINEMENT_QUEUE_WAVEFORM 1u
#define WS_REFINEMENT_QUEUE_ACOUSTIC 2u
#define WS_REFINEMENT_QUEUE_SEMANTIC 4u
// Nonblocking, allocation-free 2:1:1 queue selection. Initialize *cursor to 0
// and retain it across admitted steps. ready_mask combines the constants above;
// return one ready queue or 0 if none are ready (unknown bits are ignored).
// A continuously ready queue gets a turn within four selections. Hosts enforce
// admission, backoff, cancellation/draining, and one-file step limits. This is
// a step-count bound, not a wall-clock guarantee. Caller owns/synchronizes cursor.
// Does not require ws_init; a null cursor returns 0.
uint32_t ws_refinement_next_queue(uint32_t *cursor, uint32_t ready_mask);

// WS_CAP_REFINEMENT_POLICY: portable admission policy, sliding-window ETA
// estimator, and unified queue-status snapshot shared across all frontends.
#define WS_REFINEMENT_POLICY_VERSION 1u
#define WS_REFINEMENT_MODE_FAST_ONLY 0u
#define WS_REFINEMENT_MODE_BALANCED  1u
#define WS_REFINEMENT_MODE_COMPLETE  2u

#define WS_REFINEMENT_FLAG_USER_PAUSED           (1u << 0)
#define WS_REFINEMENT_FLAG_METADATA_SCANNING     (1u << 1)
#define WS_REFINEMENT_FLAG_SEARCHING             (1u << 2)
#define WS_REFINEMENT_FLAG_PLAYING               (1u << 3)
#define WS_REFINEMENT_FLAG_SELECTED_ANALYSIS     (1u << 4)
#define WS_REFINEMENT_FLAG_THERMAL_CONSTRAINED   (1u << 5)
#define WS_REFINEMENT_FLAG_MEMORY_CONSTRAINED    (1u << 6)
#define WS_REFINEMENT_FLAG_LOW_POWER_MODE        (1u << 7)
#define WS_REFINEMENT_FLAG_ON_BATTERY            (1u << 8)
#define WS_REFINEMENT_FLAG_HAS_AVAILABLE_LIBRARY (1u << 9)

#define WS_REFINEMENT_BLOCKER_NONE                0u
#define WS_REFINEMENT_BLOCKER_FAST_ONLY           1u
#define WS_REFINEMENT_BLOCKER_USER_PAUSED         2u
#define WS_REFINEMENT_BLOCKER_METADATA_SCAN       3u
#define WS_REFINEMENT_BLOCKER_SEARCH              4u
#define WS_REFINEMENT_BLOCKER_PLAYBACK            5u
#define WS_REFINEMENT_BLOCKER_SELECTED_ANALYSIS   6u
#define WS_REFINEMENT_BLOCKER_THERMAL_PRESSURE    7u
#define WS_REFINEMENT_BLOCKER_MEMORY_PRESSURE     8u
#define WS_REFINEMENT_BLOCKER_LOW_POWER_MODE      9u
#define WS_REFINEMENT_BLOCKER_BATTERY_POWER      10u
#define WS_REFINEMENT_BLOCKER_WAITING_FOR_IDLE   11u
#define WS_REFINEMENT_BLOCKER_NO_LIBRARIES       12u

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    uint32_t mode;
    uint32_t flags;
    double idle_seconds;
} WSRefinementPolicyInput;

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    uint32_t blocker;
    uint32_t idle_seconds_remaining;
} WSRefinementPolicyDecision;

// Allocation-free, thread-safe, valid before ws_init. Returns 0 or -1 on
// invalid arguments/size/version/mode.
int ws_refinement_policy_evaluate_v1(const WSRefinementPolicyInput *input,
                                     WSRefinementPolicyDecision *out);

typedef struct WSRefinementEstimator WSRefinementEstimator;
WSRefinementEstimator *ws_refinement_estimator_create(void);
void ws_refinement_estimator_destroy(WSRefinementEstimator *estimator);
void ws_refinement_estimator_record(WSRefinementEstimator *estimator,
                                    uint32_t queue, int64_t items,
                                    double seconds);
// Returns 1 when an estimate is ready, 0 while learning (<3 samples), or -1 on
// invalid arguments.
int ws_refinement_estimator_seconds_per_item(
    const WSRefinementEstimator *estimator, uint32_t queue,
    double *out_seconds_per_item);

// Shared per-queue deferral/backoff scheduler using monotonic millisecond
// timestamps. Not thread-safe: use from one coordinator isolation domain.
typedef struct WSRefinementSchedule WSRefinementSchedule;
WSRefinementSchedule *ws_refinement_schedule_create_v1(void);
void ws_refinement_schedule_destroy_v1(WSRefinementSchedule *schedule);
uint32_t ws_refinement_schedule_next_v1(WSRefinementSchedule *schedule,
                                        uint32_t ready_mask, int64_t now_ms);
void ws_refinement_schedule_defer_v1(WSRefinementSchedule *schedule,
                                     uint32_t queue, int64_t until_ms);
uint32_t ws_refinement_schedule_deferred_mask_v1(
    const WSRefinementSchedule *schedule, int64_t now_ms);
// Pass queue_mask=0 to clear all queue deferrals.
void ws_refinement_schedule_reset_v1(WSRefinementSchedule *schedule,
                                     uint32_t queue_mask);

#define WS_REFINEMENT_STATUS_VERSION 1u
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int64_t waveform_ready;
    int64_t waveform_pending;
    int64_t waveform_failed;
    int64_t acoustic_ready;
    int64_t acoustic_pending;
    int64_t acoustic_failed;
    int64_t semantic_ready;
    int64_t semantic_pending;
    int64_t semantic_failed;
    uint32_t waveform_work_pending;
    uint32_t semantic_available;
} WSRefinementStatus;

// Single-call unified refinement queue status across waveforms, acoustic
// fingerprints, and semantic embeddings, read under one catalog lock.
// Returns 0 or -1 on error.
int ws_refinement_status_v1(WSRefinementStatus *out);

// Run SQLite, foreign-key, FTS, vector, and fingerprint consistency checks.
int ws_integrity_check(uint32_t flags, WSIntegrityReport *out);

// Online SQLite backup/recovery; safe with WAL and concurrent readers.
int ws_backup_create(const char *destination);
int ws_backup_restore(const char *source);
// Create a checked 16 KiB-page copy at a NEW path. Does not rewrite the live DB.
// Retain the original/backup before restoring this copy (temporary disk needed).
int ws_backup_compact(const char *destination);

// How many files are indexed for this folder.
int  ws_folder_count(int folder_id);

// Remove a folder's files and all derived FTS/semantic/cache rows atomically.
int  ws_remove_folder(int folder_id);

// Search. folder_id = -1 to search all folders.
// Writes up to max_results WSResult structs into out.
// Returns count written, or -1 on error.
WS_SUPERSEDED("ws_search_v2")
int  ws_search(const char *query, int folder_id, WSResult *out, int max_results);

// Request-local cancellation for synchronous worker-thread calls. Create before
// dispatch; cancellation is sticky, thread-safe, and independent of other
// requests, legacy searches, scans, and refinement. Use a fresh handle for each
// logical query (it may be reused sequentially for lexical then hybrid stages).
// Do not execute two calls concurrently on one handle. Destroy only AFTER all
// calls and cancellers finish. NULL cancel/destroy are harmless.
// v2 calls return WS_QUERY_CANCELLED on cancellation; discard the output buffer.
// Native inference/OS calls may finish before cancellation is observed. Copy
// ws_last_error_message() on the calling worker immediately after a failure.
// Drain all calls before ws_deinit(); cancellation is not a drain barrier.
#define WS_QUERY_CANCELLED (-2)
#define WS_SEARCH_HYBRID 0u
#define WS_SEARCH_LEXICAL_ONLY 1u
WSQueryRequest *ws_query_create(void);
void ws_query_cancel(WSQueryRequest *request);
void ws_query_destroy(WSQueryRequest *request);
// Whether optional semantic refinement is currently useful for this query.
// Duration-only/invalid queries and an unloaded provider return 0.
int ws_search_needs_refinement(const char *query);
// The handle retains a bounded lexical stage for reuse by a sequential hybrid
// call with the same query/folder. Catalog mutation invalidates that stage.
int ws_search_v2(WSQueryRequest *request, const char *query, int folder_id,
                 WSResult *out, int max_results, uint32_t flags);
// Live keyset pages (<=1000 rows): null/0 starts, last name/ID continues.
// Uses the same NOCASE name + ID order as listing. Restart after catalog changes.
int ws_list_folder_page_v2(WSQueryRequest *request, int folder_id,
                           const char *after_name, int after_id,
                           WSResult *out, int max_results);
int ws_list_folder_v2(WSQueryRequest *request, int folder_id,
                      WSResult *out, int max_results);
int ws_search_by_example_v2(WSQueryRequest *request, const char *path, int folder_id,
                            WSExampleResult *out, int max_results);
int ws_search_by_example_pcm_v2(WSQueryRequest *request, const float *samples,
                                uint64_t frames, uint32_t channels, uint32_t sample_rate,
                                int folder_id, WSExampleResult *out, int max_results);
// Search by catalog file ID using stored fingerprint and/or active semantic
// embedding without decoding source audio. Returns result count (>= 0),
// WS_EXAMPLE_NOT_ANALYZED (-3) when neither analysis is stored yet,
// WS_QUERY_CANCELLED (-2) on cancellation, or -1 on error.
#define WS_EXAMPLE_NOT_ANALYZED (-3)
int ws_search_by_example_id_v1(WSQueryRequest *request, int file_id, int folder_id,
                               WSExampleResult *out, int max_results);

// Load/unload the verified CLAP model pack and dynamically loaded ONNX Runtime.
// No model or runtime is downloaded by the library.
int  ws_clap_load(const char *runtime_library_path, const char *model_dir,
                  int intra_op_threads);
void ws_clap_unload(void);

// Embed pending WAV files for the loaded provider. folder_id=-1 selects all;
// max_files=0 means all pending files. Returns successful embeddings or -1.
WS_SUPERSEDED("ws_clap_index_pending_v2")
int ws_clap_index_pending(int folder_id, int max_files);
// Race-free scheduler variant: obtain an epoch immediately before dispatch.
// If refinement is cancelled before this call registers, it returns Cancelled.
uint64_t ws_refinement_generation(void);
int ws_clap_index_pending_v2(int folder_id, int max_files,
                             uint64_t expected_generation);

// Register (or select) a versioned external semantic model. model_key is the
// provider-defined model-pack identity. Vectors use normalized f32le-l2-v1.
int ws_semantic_model_set(const char *model_key, int dimension);

// Store a normalized audio embedding for the active model. content_hash must
// match the currently indexed file, preventing stale provider output.
int ws_semantic_embedding_upsert(int file_id, int64_t content_hash,
                                 const float *vector, int dimension);

// Hybrid lexical/semantic search using a normalized text embedding supplied by
// an external provider. If no model is active, this falls back to lexical-only.
int ws_search_with_embedding(const char *query, const float *query_vector,
                             int dimension, int folder_id, WSResult *out,
                             int max_results);

// Read active model identity, generation, embedded/pending/failed counts, and
// whether the built-in CLAP provider is loaded. out->struct_size must be set.
int ws_semantic_status(WSSemanticStatus *out);

// List all files in a folder sorted alphabetically. folder_id must be valid (not -1).
// Writes up to max_results WSResult structs into out.
// Returns count written, or -1 on error.
WS_SUPERSEDED("ws_list_folder_page_v2")
int  ws_list_folder(int folder_id, WSResult *out, int max_results);

#define WS_FILE_METADATA_CHANNELS (1u << 0)
#define WS_FILE_METADATA_SAMPLE_RATE (1u << 1)
#define WS_FILE_METADATA_BIT_DEPTH (1u << 2)
#define WS_FILE_METADATA_ENCODING (1u << 3)
#define WS_FILE_METADATA_LIMITED (1u << 0)
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int file_id;
    uint32_t known_fields; // Unset fields are unknown; their output value is zero.
    uint32_t flags;
    uint32_t channels;
    uint32_t sample_rate;
    uint32_t bit_depth;
    uint32_t encoding; // 1 = integer PCM, 3 = IEEE float.
    uint32_t reserved;
    int64_t content_hash;
    int64_t file_size;
    int64_t mtime_ns;
} WSFileMetadata;
// Catalog-only lookup: 1 found, 0 unavailable, -1 invalid/error. Set struct_size.
// Output is unchanged on 0/-1. Check identity against the current source before
// displaying cached data; this function performs no source I/O. LIMITED marks
// budget-limited/malformed descriptive metadata, independently of known fields.
int ws_file_metadata_v1(int file_id, WSFileMetadata *out);

// Copy a committed result by stable ID or exact catalog path. Returns 1 when
// found, 0 when absent, -1 on error; out is unchanged when absent or on error.
int ws_file_lookup_v1(int file_id, WSResult *out);
int ws_file_lookup_path_v1(const char *path, WSResult *out);

// WS_CAP_LONG_PATHS: copy the full NUL-terminated UTF-8 path for file_id
// without the 1024-byte WSResult truncation limit. Sets *out_required to the
// byte length including the trailing NUL when found (0 when absent).
// Call with out_buf=NULL, capacity=0 to query the required length.
// Returns 1 when copied, 0 when absent, -2 when capacity < *out_required
// (*out_required is still populated), or -1 on error.
int ws_file_path_v1(int file_id, char *out_buf, uint64_t capacity,
                    uint64_t *out_required);

// Generate/resume robust WAV acoustic fingerprints. max_files=0 means all.
WS_SUPERSEDED("ws_acoustic_index_pending_v2")
int ws_acoustic_index_pending(int folder_id, int max_files);
int ws_acoustic_index_pending_v2(int folder_id, int max_files,
                                 uint64_t expected_generation);

// Read fingerprint indexing status. out->struct_size must be set.
int ws_acoustic_status(WSAcousticStatus *out);

// Find near-duplicates and semantic neighbors for a WAV example path.
// Every out[i].struct_size must equal sizeof(WSExampleResult).
WS_SUPERSEDED("ws_search_by_example_v2")
int ws_search_by_example(const char *path, int folder_id,
                         WSExampleResult *out, int max_results);

// Search from host-decoded finite interleaved float PCM. This enables optional
// MP3/FLAC/AAC decoders without coupling the portable core to a codec library.
WS_SUPERSEDED("ws_search_by_example_pcm_v2")
int ws_search_by_example_pcm(const float *samples, uint64_t frames,
                             uint32_t channels, uint32_t sample_rate,
                             int folder_id, WSExampleResult *out,
                             int max_results);

// Resolve robust duplicate-family information for one indexed file.
// out->struct_size must be initialized to sizeof(WSAcousticGroup).
int ws_acoustic_group(int file_id, WSAcousticGroup *out);

// Rebuild dirty duplicate-family groups even if offline folders still have
// pending fingerprints. Returns 1 if rebuilt, 0 if already clean, -1 on error.
int ws_acoustic_flush_groups_v1(void);

// Bounded Hann-windowed 1024-point spectrum, bins 0..512 (DC through Nyquist).
// Borrow 1..32 planar channels of 1..1024 finite Float32 frames; shorter input
// is zero padded. Return the maximum channel amplitude per bin in dBFS,
// clamped to [-100, 0]. No phase-canceling channel downmix. Output capacity >=513.
// 0 success, -1 invalid input/allocation failure (output unchanged). No catalog
// needed; independent calls may run concurrently. Inputs/output must not overlap.
int ws_spectrum_column_v1(const float *const *planes, uint32_t channels,
                          uint32_t frames, float *out_db, uint32_t capacity);

// Generate waveform data for a file.
// Writes num_points float32 RMS values (0.0–1.0) into out_samples.
int  ws_waveform(const char *path, float *out_samples, int num_points);

// Opaque versioned waveform-analysis cache. Size returns zero on a miss.
// Blobs are bounded to 64 MiB; their source signature is caller-validated.
int64_t ws_waveform_cache_size(const char *path);
int ws_waveform_cache_load(const char *path, uint8_t *out_bytes, uint64_t capacity);
int ws_waveform_cache_store(const char *path, const uint8_t *bytes, uint64_t size);

#define WS_WAVEFORM_TIER_UNIVERSAL 1u
#define WS_WAVEFORM_TIER_DETAILED 2u

// Versioned streaming Float32 PCM analyzer. Decoding remains a host adapter;
// the portable core owns authoritative extrema, loudness, μ-law tiers and WVT3.
#define WS_WAVEFORM_ANALYZER_ABI_VERSION 1u
#define WS_WAVEFORM_PCM_BUFFER_VERSION 1u
#define WS_WAVEFORM_RESULT_INFO_VERSION 1u
#define WS_WAVEFORM_ANALYZER_VERSION 3u
#define WS_WAVEFORM_CODEC_VERSION 3u
#define WS_WAVEFORM_MAX_CHANNELS 256u
#define WS_WAVEFORM_MAX_PUSH_FRAMES 32768u
#define WS_WAVEFORM_MAX_LEVELS 4u
#define WS_WAVEFORM_MIN_LOUDNESS_SAMPLE_RATE 8000u

#define WS_WAVEFORM_PURPOSE_DETAILED_4096 1u
#define WS_WAVEFORM_PURPOSE_UNIVERSAL_512 2u
#define WS_WAVEFORM_ANALYZE_LOUDNESS 1u
// Explicit speaker-layout flags (mutually exclusive):
// - CHANNEL_MASK: config.reserved[0] holds a WAVEFORMATEXTENSIBLE speaker bitmask
//   with popcount == channel_count; ITU-R BS.1770 weights follow speaker roles.
// - UNKNOWN_LAYOUT: independent/unknown multichannel layout; all channels carry
//   uniform loudness weight 1.0 (channel 4 is not discarded as LFE).
#define WS_WAVEFORM_ANALYZE_CHANNEL_MASK (1u << 1)
#define WS_WAVEFORM_ANALYZE_UNKNOWN_LAYOUT (1u << 2)

#define WS_SPEAKER_FRONT_LEFT UINT64_C(0x0001)
#define WS_SPEAKER_FRONT_RIGHT UINT64_C(0x0002)
#define WS_SPEAKER_FRONT_CENTER UINT64_C(0x0004)
#define WS_SPEAKER_LOW_FREQUENCY UINT64_C(0x0008)
#define WS_SPEAKER_BACK_LEFT UINT64_C(0x0010)
#define WS_SPEAKER_BACK_RIGHT UINT64_C(0x0020)
#define WS_SPEAKER_SIDE_LEFT UINT64_C(0x0200)
#define WS_SPEAKER_SIDE_RIGHT UINT64_C(0x0400)

#define WS_WAVEFORM_BACKEND_AUTO 0u
#define WS_WAVEFORM_BACKEND_PORTABLE 1u
#define WS_WAVEFORM_BACKEND_ACCELERATE 2u

#define WS_PCM_LAYOUT_PLANAR 1u
#define WS_PCM_LAYOUT_INTERLEAVED 2u

#define WS_WAVEFORM_RESULT_LOUDNESS_COMPLETE 1u
#define WS_WAVEFORM_RESULT_LUFS_VALID 2u
#define WS_WAVEFORM_RESULT_SAMPLE_PEAK_VALID 4u
#define WS_WAVEFORM_RESULT_UNIVERSAL_AVAILABLE 8u
#define WS_WAVEFORM_RESULT_DETAILED_AVAILABLE 16u

#define WS_WAVEFORM_OK 0
#define WS_WAVEFORM_ERROR_INVALID_ARGUMENT -100
#define WS_WAVEFORM_ERROR_UNSUPPORTED_VERSION -101
#define WS_WAVEFORM_ERROR_INVALID_STATE -102
#define WS_WAVEFORM_ERROR_UNSUPPORTED_BACKEND -103
#define WS_WAVEFORM_ERROR_OUT_OF_MEMORY -104
#define WS_WAVEFORM_ERROR_CANCELLED -105
#define WS_WAVEFORM_ERROR_FRAME_COUNT_MISMATCH -106
#define WS_WAVEFORM_ERROR_BUFFER_TOO_SMALL -107
#define WS_WAVEFORM_ERROR_CORRUPT_WVT3 -108

// Opaque handles are allocated and released by libwavesearch.
typedef struct WSWaveformAnalyzer WSWaveformAnalyzer;
typedef struct WSWaveformResult WSWaveformResult;

// Every versioned input must be zero-initialized, then populated with the
// exact struct_size and version constants declared here. sample_rate may be
// 1...768000 Hz for extrema-only analysis; loudness requires at least 8000 Hz.
// total_frames is authoritative and must be completely supplied before finish.
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    uint32_t purpose;
    uint32_t flags;
    uint32_t backend;
    uint32_t reserved0;
    double sample_rate;
    uint64_t total_frames;
    uint32_t channel_count;
    uint32_t reserved1;
    int64_t source_file_size;
    int64_t source_mtime_ns;
    int64_t source_content_hash;
    uint64_t reserved[2];
} WSWaveformAnalyzerConfig;

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    uint32_t layout;
    uint32_t channel_count;
    uint64_t frame_count;
    const float *interleaved;
    const float *const *planes;
    uint64_t reserved[2];
} WSWaveformPCMBuffer;

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    uint32_t analyzer_version;
    uint32_t codec_version;
    uint32_t purpose;
    uint32_t resolved_backend;
    uint32_t flags;
    uint32_t level_count;
    double sample_rate;
    uint64_t frame_count;
    uint32_t source_channel_count;
    uint32_t rendered_channel_count;
    uint32_t level_bucket_counts[WS_WAVEFORM_MAX_LEVELS];
    int64_t source_file_size;
    int64_t source_mtime_ns;
    int64_t source_content_hash;
    double integrated_lufs;
    double sample_peak_dbfs;
    uint64_t reserved[2];
} WSWaveformResultInfo;

typedef struct {
    float minimum;
    float maximum;
} WSWaveformPeak;

// The analyzer copies samples during push; PCM pointers need only remain valid
// for that call. create/push/finish are single-threaded. cancel is safe from a
// second thread; the caller must join that thread before destroy. finish may be
// called once and transfers a separately-owned result through out_result.
int ws_waveform_analyzer_create_v1(const WSWaveformAnalyzerConfig *config,
                                   WSWaveformAnalyzer **out_analyzer);
int ws_waveform_analyzer_push_v1(WSWaveformAnalyzer *analyzer,
                                 const WSWaveformPCMBuffer *buffer);
int ws_waveform_analyzer_cancel(WSWaveformAnalyzer *analyzer);
int ws_waveform_analyzer_finish_v1(WSWaveformAnalyzer *analyzer,
                                   WSWaveformResult **out_result);
void ws_waveform_analyzer_destroy(WSWaveformAnalyzer *analyzer);

// Create a canonical core result from one host-accelerated highest level.
// peaks are channel-major and copied during the call. BACKEND_ACCELERATE is a
// host-result identity; analyzer_create itself implements AUTO/PORTABLE only.
// Result handles are immutable and may be read concurrently, but each handle
// must be destroyed exactly once after all readers finish.
int ws_waveform_result_create_v1(const WSWaveformResultInfo *info,
                                 const WSWaveformPeak *peaks,
                                 uint64_t peak_count,
                                 WSWaveformResult **out_result);
int ws_waveform_result_info_v1(const WSWaveformResult *result,
                               WSWaveformResultInfo *out_info);
// For copy/serialize, a NULL output with capacity 0 is a successful size query
// written to required. Otherwise capacity is measured in peaks/bytes.
int ws_waveform_result_copy_level_v1(const WSWaveformResult *result,
                                     uint32_t level_index,
                                     WSWaveformPeak *out_peaks,
                                     uint64_t capacity,
                                     uint64_t *required);
int ws_waveform_result_serialize_wvt3_v1(const WSWaveformResult *result,
                                         uint32_t tier,
                                         uint8_t *out_bytes,
                                         uint64_t capacity,
                                         uint64_t *required);
int ws_waveform_result_deserialize_wvt3_v1(const uint8_t *bytes,
                                           uint64_t size,
                                           WSWaveformResult **out_result);
void ws_waveform_result_destroy(WSWaveformResult *result);
#define WS_WAVEFORM_WORK_VERSION 1u
#define WS_WAVEFORM_WORK_CLAIM_VERSION 2u
#define WS_WAVEFORM_CACHE_STATUS_VERSION 1u

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int file_id;
    uint32_t reserved;
    int64_t content_hash;
    int64_t file_size;
    int64_t mtime_ns;
    char path[1024];
} WSWaveformWorkItem;

// Lease-bearing v2 claim. Use renew during long analysis and release when a
// cache hit made analysis unnecessary. V1 remains ABI-compatible for callers
// that complete through tier-store or work-fail within the default lease.
typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int file_id;
    uint32_t reserved;
    int64_t content_hash;
    int64_t file_size;
    int64_t mtime_ns;
    uint64_t claim_token;
    int64_t claim_until_ns;
    char path[1024];
} WSWaveformWorkClaim;

// Host-decoded refinement for formats the core cannot parse (MP3, AAC, FLAC,
// Ogg, ...). Once enabled, core refinement leaves those files pending instead
// of recording them as unsupported, and earlier such failures are retried.
// The host lists one file at a time, decodes it once, and streams interleaved
// Float32 PCM; the core derives the same fingerprint and CLAP input as for
// WAV/AIFF and publishes both. See documentation/C_API.md.
#define WS_HOST_AUDIO_ITEM_VERSION 1
#define WS_HOST_AUDIO_FINGERPRINT 1u
#define WS_HOST_AUDIO_SEMANTIC 2u

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int file_id;
    uint32_t needs;
    int64_t content_hash;
    char path[1024];
} WSHostAudioItem;

typedef struct WSHostAudioSession WSHostAudioSession;

int ws_host_audio_set_enabled(int enabled);
// 1 with the next pending file after after_file_id, 0 when none, -1 on error.
int ws_host_audio_next(int folder_id, int after_file_id, WSHostAudioItem *out);
// NULL on error. Needs semantic only while a provider is loaded.
WSHostAudioSession *ws_host_audio_begin(int file_id, int64_t content_hash,
                                        uint32_t needs, int64_t frames,
                                        uint32_t channels, uint32_t sample_rate);
// 0; -2 when frames exceed the declared length (cancel and retry with the
// counted length); -1 on any other error (cancel the session).
int ws_host_audio_push(WSHostAudioSession *session, const float *interleaved,
                       int64_t frames);
// Publishes and frees the session: published WS_HOST_AUDIO_* bits, -2 when
// fewer frames than declared arrived, or -1.
int ws_host_audio_finish(WSHostAudioSession *session,
                         uint64_t expected_generation);
void ws_host_audio_cancel(WSHostAudioSession *session);
// Records a file the host cannot decode; it is not retried until it changes.
int ws_host_audio_fail(int file_id, int64_t content_hash, uint32_t needs,
                       const char *detail);

typedef struct {
    uint32_t struct_size;
    uint32_t version;
    int64_t universal_count;
    int64_t detailed_count;
    int64_t pending_count;
    int64_t failed_count;
    int64_t universal_bytes;
    int64_t detailed_bytes;
    int64_t detailed_budget_bytes;
} WSWaveformCacheStatus;

// Schema-v10 exact waveform tiers. Blobs are opaque and caller-versioned.
// Refresh fills only unknown legacy (-1) size/mtime identity fields.
int ws_waveform_identity_refresh(int file_id, int64_t content_hash,
                                 int64_t file_size, int64_t mtime_ns);
int64_t ws_waveform_tier_size(int file_id, uint32_t tier);
int ws_waveform_tier_load(int file_id, uint32_t tier,
                          uint8_t *out_bytes, uint64_t capacity);
int ws_waveform_tiers_store(int file_id, int64_t content_hash,
                            int64_t file_size, int64_t mtime_ns,
                            uint32_t codec_version,
                            const uint8_t *universal, uint64_t universal_size,
                            const uint8_t *detailed, uint64_t detailed_size);
int ws_waveform_tier_touch(int file_id, uint32_t tier);
WS_SUPERSEDED("ws_waveform_work_claim_v2")
int ws_waveform_work_claim(WSWaveformWorkItem *out);
int ws_waveform_work_claim_v2(WSWaveformWorkClaim *out);
int ws_waveform_work_renew(int file_id, uint64_t claim_token);
int ws_waveform_work_release(int file_id, uint64_t claim_token);
int ws_waveform_work_pending(void);
WS_SUPERSEDED("ws_waveform_work_fail_v2")
int ws_waveform_work_fail(int file_id, int64_t content_hash,
                          int64_t file_size, int64_t mtime_ns,
                          int permanent, const char *detail);
int ws_waveform_work_fail_v2(int file_id, int64_t content_hash,
                             int64_t file_size, int64_t mtime_ns,
                             uint64_t claim_token, int permanent,
                             const char *detail);
int ws_waveform_cache_status(WSWaveformCacheStatus *out);
int ws_waveform_cache_set_detailed_budget(int64_t bytes);
// Delete all waveform tiers, legacy analyses/peaks, and failure state, and reset
// pending work. Drain waveform producers first; clear host memory caches after.
// Keeps indexed files, acoustic/semantic refinements, and the detailed budget.
// Freed SQLite pages are reused; this does not vacuum the database.
int ws_waveform_cache_clear(void);

// Returns the count only for current full-hash identities whose complete bytes
// verify equal. Provisional, sampled, historical/unknown or ambiguous groups
// return 0; source/cancellation/DB failures return -1. Includes the source itself.
// This may read whole files: call off the UI thread and drain before shutdown.
int ws_duplicate_count(int64_t content_hash);

#define WS_FILE_IDENTITY_VERSION 1u
#define WS_IDENTITY_UNKNOWN 0u
#define WS_IDENTITY_FAST_PROVISIONAL 1u
#define WS_IDENTITY_SAMPLED 2u
#define WS_IDENTITY_FULL 3u
#define WS_HASH_UNKNOWN 0u
#define WS_HASH_WYHASH_SIZE_LE64_V1 1u
typedef struct {
    uint32_t struct_size, version;
    int file_id;
    uint32_t kind, algorithm, reserved;
    int64_t content_hash, file_size, mtime_ns;
} WSFileIdentity;
// Indexed hash strength/algorithm; historical rows stay unknown until rescanned.
// Full hashing is a candidate identity, not proof against a hash collision.
int ws_file_identity_v1(int file_id, WSFileIdentity *out);

#define WS_DUPLICATE_VERIFICATION_VERSION 1u
typedef struct {
    uint32_t struct_size, version;
    int file_id;
    uint32_t candidate_count, verified_count, reserved;
    uint64_t source_bytes_read;
} WSDuplicateVerification;
// Request-local complete-byte verification of same hash/kind/algorithm/size
// candidates, including fast/sampled identities. Includes the source itself.
// No catalog mutation or cross-file analysis sharing. Constant scratch memory,
// potentially large I/O; invoke off-main and drain before releasing file access.
// Returns 0, -1 on failure, or WS_QUERY_CANCELLED; discard out on failure/cancel.
int ws_duplicate_verify_v1(WSQueryRequest *request, int file_id,
                            WSDuplicateVerification *out);

#define WS_FINGERPRINT_STORAGE_RESULT_VERSION 1u
typedef struct {
    uint32_t struct_size, version, processed_count, reserved;
    uint64_t bytes_before, bytes_after;
} WSFingerprintStorageResult;
// Explicit resumable lossless repack, max_files=1..1024, one row at a time.
// Completed rows stay committed if a later row fails/cancels. No PCM decoding,
// model/algorithm change, or posting/group rebuild. Freed pages remain reusable;
// ws_backup_compact can create a smaller physical copy at a NEW path.
// Returns 0, -1, or WS_QUERY_CANCELLED; discard out on failure/cancellation.
int ws_fingerprint_storage_repack_v1(WSQueryRequest *request, int max_files,
                                      WSFingerprintStorageResult *out);

// Borrowed thread-local NUL-terminated diagnostic (never free). Copy immediately
// on the failing worker: the next failure on that thread overwrites it; success
// need not clear it. Invalid after the thread exits. Not an error-code protocol.
const char *ws_last_error_message(void);

#ifdef __cplusplus
}
#endif

#endif // WAVESEARCH_H
