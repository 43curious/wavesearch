# Performance and acceptance benchmarks

See [streaming extraction, lossless storage, and byte verification](INDEXING_STORAGE_IDENTITIES.md)
for the schema-14 follow-up, reproducible benchmark modes, measured memory/read
bytes/payload/compaction costs, and synthetic-versus-real acceptance limits.

Benchmarks are explicit developer operations. Normal builds and tests never
generate large corpora or download fixtures.

## Packed semantic blocks (schema 19)

[Packed SQ8 blocks](history/SEMANTIC_RETRIEVAL_BENCHMARK.md#packed-sq8-blocks-schema-19-2026-12-06)
reduce unfiltered 100K-vector SQ8 retrieval from 22.6–49.7 ms to 7.5–12.9 ms
p50, and 1M clustered vectors to 72.4 ms p50, with recall@20 unchanged at 1.0.
Reproduce with `scripts/benchmark-semantic.sh 100000`.

Integer scoring of the same blocks (2026-12-24) took a further 7.3–7.4 ms to
5.8–6.0 ms p50 in alternating runs over 100K clustered vectors, with recall@20
still 1.0; about half of the remainder is reading the blocks.

## Acoustic library benchmark

`zig build optimization-bench -Doptimize=safe -- acoustic-corpus /tmp/ws-acoustic.sqlite N`
builds N sounds in memory from the WAVs of the caller-owned folder
`/tmp/ws-acoustic.sqlite.audio`: each mixes two clips, and every tenth is a trimmed
copy of the one before. It fingerprints and publishes them, runs find-similar, and
prints a digest of every ranking. On 2026-12-24, 400 sounds mixed from 250 ESC-50
clips on an Apple M5 Pro gave the same digest before and after the vote index
(per-file times are for the last fifth of the files):

| | Before | After |
| --- | ---: | ---: |
| Extraction per 5 s clip | 2.7 ms | 1.2 ms |
| Publication per file | 234 ms | 7.5 ms |
| Find similar p50 / p95 | 269 / 492 ms | 13 / 21 ms |

Extraction of one 60 s fixture went from 37 ms to 18 ms. A 3,000-file run on the
new code took 12–20 ms per publication and 17 ms p50; the old code was too slow to
pair at that size. Mixes share far more landmarks than unrelated recordings, so this
is a hard case; a library with little overlap was faster before and gains less.

## Semantic scale (500k–2M vectors)

The [semantic scale follow-up](history/SEMANTIC_RETRIEVAL_BENCHMARK.md#large-corpus-follow-up-2026-10-30)
records current synthetic retrieval, lexical/hybrid core search, startup, hydration,
RSS, disk, build and transactional update measurements. It keeps real inference,
UI publication and controlled cold/removable storage as separate acceptance gates.
The opt-in script accepts a fourth distribution argument (`all`, `uniform`,
`clustered` or `dense`) and honors `ZIG`; normal checks only compile the harness.

## Parallel scan inspection

`WS_INDEX_PARALLEL` cut a 10,000-file first scan from 9.2–22.0 s to 2.6–2.8 s
with four workers on one host whose per-open cost was unusually high; unchanged
rescans stayed at 55–59 ms. See the
[dated record and its limits](history/SEARCH_OPTIMIZATION_RESULTS.md#parallel-scan-inspection-2026-12-11).
Reproduce with `zig build optimization-bench -Doptimize=safe -- scan /tmp/ws-scan.sqlite 10000 4`
from `core/`; the last argument is the worker count.

## Model-free CLAP preprocessing

`zig build optimization-bench -Doptimize=safe -- clap-windows /tmp/fixture N`
renders the CLAP input windows of the caller-owned `/tmp/fixture.wav` N times
without a model and prints the elapsed time and a digest of every window, so
preprocessing changes can be checked for both speed and identical output. On
2026-12-11, five passes over a 290 s 44.1 kHz stereo file (25 windows) took
267–279 ms after window buffers were reused and source positions stepped
exactly, against 300–311 ms before, with the same digest.

## Audio metadata (schema 16)

The [schema-16 metadata follow-up](AUDIO_METADATA.md#validation-and-measurements)
records a paired 32-WAV scan with byte counters, catalog/RSS costs and warm-storage
limits. Reproduce with `zig build optimization-bench -Doptimize=safe -- metadata-scan /tmp/ws-metadata.sqlite 32`
from `core/`; the generated corpus and catalog are disposable.

## Refinement queue discovery (schema 13)

`make check-core` measures 16-file queue discovery over 1,600 synthetic files
at 0%, 50%, and 99% completion, including reopen. It reports SQLite VM steps and
mean elapsed time over 30 calls; VM work is the deterministic regression gate.
See [the queue contract, baseline, and limits](REFINEMENT_QUEUES.md).

## Search optimization comparison (schema 12)

The [compact-staging and filtered-retrieval follow-up](history/SEARCH_OPTIMIZATION_RESULTS.md#compact-scan-staging-and-filtered-retrieval-2026-10-11)
records paired local measurements and limits. Reproduce staging separately from
filesystem work, using new disposable paths:

```sh
cd core
zig build optimization-bench -Doptimize=safe -- stage /tmp/ws-stage.sqlite 10000
zig build optimization-bench -Doptimize=safe -- scan /tmp/ws-scan.sqlite 10000
```

`stage` reports allocated SQLite staging pages, staging cache page writes,
publication time, WAL file growth, and process RSS for unchanged and 10%-changed
snapshots. These are distinct from physical storage-device I/O. Semantic
`compare` now measures the automatic planner against exact; optional duration
bounds follow the query-file argument (`-` means generated queries). See the
[semantic harness](history/SEMANTIC_RETRIEVAL_BENCHMARK.md#filtered-population-selection-2026-10-11).

[Results and reproduction](history/SEARCH_OPTIMIZATION_RESULTS.md) cover
recommendations 1–9: exact-name coverage, request reuse, waveform counters,
SQLite layout, semantic/acoustic retrieval, fingerprint memory, disk-backed
scans, paginated browsing and graded ranking. Includes regressions and unrun gates.

## Million-file metadata benchmark

Run:

```sh
cd core
zig build perf -- 1000000 ../.perf/million.sqlite
```

The harness creates one million deterministic file rows through the production
schema and FTS triggers, then measures 30 warm runs for exact lexical search,
typo/trigram search and first-page folder listing. ReleaseSafe budgets are:

| Measurement | Budget |
|---|---:|
| Exact search p95 | <= 100 ms |
| Typo/trigram search p95 | <= 250 ms |
| Folder page p95 | <= 100 ms |
| Process peak RSS | <= 512 MiB |

Reference host: Apple M5 Pro, 24 GiB RAM, macOS 26.5.2 arm64, Zig 0.16.0,
ReleaseSafe, local SSD.

```text
corpus=1000000 schema=10 db_bytes=590340096 peak_rss_bytes=402046976 index_s=45.520
exact_ms p50=56.286 p95=61.978
typo_ms p50=108.861 p95=133.030
folder_ms p50=0.229 p95=2.396
waveform60s_ms p50=33.031 p95=34.701
```

The waveform line timed the RMS preview that [ABI 2](C_API.md#changes-in-abi-2)
removed; the gate below measures its replacement.

All defined budgets passed. ONNX Runtime/model memory is intentionally excluded
from this dependency-free metadata benchmark. Semantic retrieval now streams
SQLite vector rows through one dimension-sized decode buffer and a K-sized
result set, avoiding the previous all-vector process snapshot.

## macOS waveform latency gate

Run the schema-v10 sparse-overview and SQLite-tier gate against any
AVFoundation-readable fixture:

```sh
./scripts/benchmark-waveforms.sh /path/to/long-recording.wav
```

The harness runs preview/cache paths 30 times and duration-dependent exact paths
`WS_WAVEFORM_BENCH_RUNS` times (default 5). It fails when uncached first waveform
p95 exceeds 50 ms or SQLite tier p95 exceeds 16 ms. It requires the analyzer's
WVT3 tiers to be byte-identical to the frozen schema-v10 Swift reference and
reports exact envelope,
selected exact+LUFS, background universal, and real-time factor. On 2026-12-06,
the vectorized Zig analyzer replaced the Swift/vDSP one. Same-session warm runs
on a generated 181 s 48 kHz 24-bit stereo WAV:

| Path (p50) | Swift/vDSP | Zig before | Zig vectorized |
| --- | ---: | ---: | ---: |
| Exact envelope | 9.8 ms | — | 11.2 ms |
| Selected exact+LUFS | 35.0 ms | 78.2 ms | 34.6 ms |
| Background 512+LUFS | 34.9 ms | — | 34.3 ms |

Before removal, both backends produced identical μ-law tiers and LUFS/sample
peak within `0.000001`. A 2 s 44.1 kHz mono WAV takes 0.9 ms to its exact
envelope and 1.3 ms for exact+LUFS.

On the same 181-second WAV, the pre-vDSP scalar envelope-plus-loudness baseline
was 68.391 ms p50; the vectorized path is 40.752 ms p50 (40.4% lower). The old
75 ms per-file coordinator delay was also replaced by cooperative eight-file
bursts, which removes the dominant queue overhead for tiny effects.

Set `WS_WAVEFORM_BENCH_RUNS=N` to control duration-dependent repetitions. Set
`WS_WAVEFORM_MAPPED_PARITY=1` to require mapped PCM and AVFoundation outputs to
match; `WS_ENABLE_MAPPED_PCM=1` benchmarks the mapped reader as the active path.
The latter remains opt-in because AVFoundation was faster on current warm-cache
WAV measurements.

This gate measures CPU/warm-storage behavior; a separate real-library cold-drive
run is still required for device seek and contention characterization.

## Portable waveform throughput

Run the dependency-free streaming analyzer gate on macOS or Linux:

```sh
cd core
zig build waveform-bench
```

It streams a deterministic 60-second, 48 kHz stereo Float32 signal in bounded
32,768-frame chunks and fails above 250 ms in ReleaseSafe. `zig build test` also
compiles and runs `core/src/waveform_abi_test.c`, whose static layout assertions
and lifecycle calls verify the public C header against the linked library. The Apple M5 Pro
reference run completed in `20.631 ms` (`2908x` real time; `38.881 ms` before
vectorization). Cross-compilation is
also verified with `zig build lib -Dtarget=x86_64-linux-gnu` and
`-Dtarget=aarch64-linux-gnu`.

## Refinement policy check

```sh
./scripts/test-refinement-policy.sh
```

This dependency-free Swift check verifies the persisted mode fallback and the
Fast only, Balanced idle/AC, Complete, foreground activity, scan, memory
pressure, missing-library, and explicit-pause admission rules. Core tests also
verify that additive `ws_cancel_refinement()` does not cancel an active metadata
scan.

## Vector microbenchmark

```sh
cd core
zig build bench -- 10000
```

This isolates exact SIMD cosine/top-K behavior. It is useful for small regression
checks; the million-file benchmark is the operational acceptance run.

## Semantic relevance

See `core/models/RELEVANCE.md` for the pinned 40-clip opaque-name ESC-50
acceptance set and its top-1/recall@5/MRR results.
