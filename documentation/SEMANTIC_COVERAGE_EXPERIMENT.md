# Long-recording semantic coverage experiment

This is the opt-in experiment for [issue #6](https://github.com/43curious/wavesearch/issues/6).
The application's semantic representation remains five-window normalized mean
pooling. Segment scoring is evaluated separately before changing indexing,
storage, fusion, or the public C API.

## Representations

All methods use the verified CLAP pack and canonical 48 kHz mono, ten-second
waveforms, including short-source repetition/zero padding and the int16
compatibility round-trip. All methods keep one vector for sources up to ten
seconds. Float audio retains whole-file finite-sample validation, including
samples outside selected windows.

| Method | Long-recording windows | Recording score | Localization |
| --- | --- | --- | --- |
| `mean5` | Up to five uniform windows, including beginning/end | Canonical normalized mean cosine | Unavailable |
| `uniform16` | Up to sixteen uniform windows, including beginning/end | Maximum individual window cosine | Earliest best window |
| `events16` | Up to eight uniform anchors, plus up to eight energy-rise windows | Maximum individual window cosine | Earliest best window |

`mean5` calls the same pooling implementation as production indexing. The
experiment performs exact Float32 scoring and returns one hit per recording.
More segments cannot occupy multiple result slots, but taking a maximum can
still increase false positives. The existing 0.05 semantic confidence floor
is fixed for this comparison; the experiment does not tune fusion/confidence.
These are semantic-only comparisons, not end-to-end hybrid ranking results.
Existing hybrid tests continue to protect exact filename/stem matches.

Uniform windows are contiguous or overlapping up to 160 seconds, then have
gaps. Event-aware planning uses at least quarter-second energy bins, capped
at 4096, and a complete mono source pass. It selects the strongest positive
energy rises, centers windows on the selected bins, and excludes starts less
than five seconds from an existing start. Silent/steady sources can retain
only the coverage anchors. Sources up to fifty seconds use uniform planning
without the extra energy pass. Energy rises are an event-selection hypothesis:
quiet events, continuous changes, and noisy backgrounds may defeat it.

Audio decoding stays bounded by native sample rate, the ten-second window,
and fixed decode buffers, rather than recording length. Energy analysis adds
8192 Float32 samples, 64 KiB of source scratch, and at most 4096 Float64 bins.
The evaluator retains at most sixteen vectors per asset and accepts at most
2048 files. Per-file output reports duration, inference count, vector count,
payload bytes, and indexing time. Canonical vectors use 2048 bytes per asset;
timestamped segments use 2064 bytes each, up to 33,024 bytes per asset. These
are vector/timestamp payload sizes, **not measured SQLite disk overhead**.

Each method prints a representation identity derived from the verified pack's
model key and its versioned representation revision. Alternatives stay in
memory; provider registration uses a disposable in-memory database. No
experimental vectors enter a persistent catalog. A future production change
must include its representation revision in the actual model identity and
provide atomic source-validated storage/retrieval and queue integration.

## Input and evaluation

Create a JSON corpus containing `files` and `queries`:

```json
{
  "files": [
    {"id": "a", "path": "audio/a.wav", "group": "recording-a", "split": "held_out"},
    {"id": "b", "path": "audio/b.wav", "group": "recording-b", "split": "held_out"}
  ],
  "queries": [
    {
      "id": "bark",
      "text": "a dog barking",
      "split": "held_out",
      "judgments": [
        {"file_id": "a", "grade": 3, "interval": {"start_ms": 30000, "end_ms": 35000}},
        {"file_id": "b", "grade": 0}
      ]
    }
  ]
}
```

Paths are relative to the supplied audio root. Built-in WAV and uncompressed
AIFF/AIFC decoding is supported. A file's `group` identifies its original
recording and all transforms/near duplicates. Groups cannot cross `tuning`
and `held_out` splits. The evaluator rejects duplicate IDs/paths, unknown
judgments, duplicate judgments, split leakage, and intervals outside decoded
media. At least one held-out query is required.

Every query must explicitly grade every file in its split, from 0 (irrelevant)
to 3 (highly relevant). This prevents unjudged results being counted as known
false positives. A query whose judgments are all zero is negative. Do not
infer absent sounds or professional relevance grades from filenames alone.
Use human judgments for ambiguous descriptions, synonyms, multilingual
metadata/text, short transients, negatives, and near duplicates. The harness
uses query text and audio only; metadata/fusion evaluation remains separate.

Per-query and per-split reports include nDCG@10, recall@10 (fraction of all
positive assets returned, rather than the historical first-hit measure),
false-positive counts/fraction among returned hits, and negative-query hit
rate. Means for nDCG/recall exclude negative queries. Localization reports
the fraction of annotated positive assets returned with an overlapping best
window and mean interval intersection-over-union. Missed assets contribute
zero; annotations without a retrieved timestamp contribute zero. Mean pooling
has no localization output, so its zero localization score means unavailable.
Synonymous queries can repeat annotations; localization totals are over
query/asset judgments, not unique events.

The harness reports actual decode/inference/indexing wall time and process
peak RSS. Query inference is excluded from indexing time. In `all` mode,
methods execute sequentially and peak RSS is cumulative; inference caches,
source caches, and backend initialization can affect later methods. Use
separate processes per method and repeat runs for comparable resource costs.
There is no quality pass/fail threshold for these experimental alternatives.

## Reproduce using installed fixtures

The fixture preparer never downloads or replaces data. It verifies source
SHA-256 values from the installed ESC-50 manifest and preserves the dataset
license and derived-source provenance. Its new destination must not exist.

```sh
python3 scripts/prepare-coverage-fixtures.py \
  .relevance/esc50 .relevance/coverage --folds 1 3

cd core
# Window reachability and planned costs; no models/runtime required.
zig build coverage-relevance -- plan \
  ../.relevance/coverage ../.relevance/coverage/corpus.json

# Actual CLAP inference; requires an explicitly installed model/runtime.
zig build coverage-relevance -- \
  "$WS_ORT_LIBRARY" "$WS_CLAP_MODEL_DIR" \
  ../.relevance/coverage ../.relevance/coverage/corpus.json all
```

Omit `--folds` to use all five installed folds. Folds 1–2 are tuning; folds
3–5 are held out. Each fold produces a five-second dog control, 60/180/300
second rain backgrounds with one five-second dog insertion at 30 seconds,
and a gain-scaled near duplicate of the 300-second recording. Source clips
never cross splits. Generated category grades and English/synonym/Spanish
queries are provisional controlled judgments, not professional-library
acceptance. The helicopter query is a constructed negative.

## Planning results

On 2026-10-12, planning mode ran on the installed ESC-50 folds 1 and 3,
using ten controlled recordings (about 142 MiB of generated fixture data).
Corpus JSON SHA-256:
`306423cabb561010e4d6efbf6276d50c5fc33ec667effe79ab3d6e3173765244`.

| Method | Annotated window reachability | Planned audio inferences | Vector/timestamp payload | Planning wall time |
| --- | --- | --- | --- | --- |
| `mean5` | 40% | 42 | 20,480 bytes | 11.6 ms |
| `uniform16` | 60% | 110 | 227,040 bytes | 6.3 ms |
| `events16` | 100% | 110 | 227,040 bytes | 639.4 ms |

The 180-second event falls between baseline windows; the 300-second event
also falls between sixteen uniform windows. Energy-rise selection reaches
both on these deliberately constructed cases. This demonstrates the remaining
gap in merely increasing uniform sampling, not a recognition/ranking gain.
The baseline/uniform planning timings mostly measure opening/parsing sources;
they exclude waveform decoding and inference. Event planning includes its
complete source pass. These are one sequential warm run on macOS arm64,
not statistically comparable indexing benchmarks. Peak process RSS across
planning methods was about 2.7 MiB; the model/runtime were not loaded.

Per-recording costs in that fixture are:

| Duration | Mean inferences / payload bytes | Uniform segment inferences / payload bytes | Event segment inferences / payload bytes |
| --- | --- | --- | --- |
| 5 seconds | 1 / 2048 | 1 / 2064 | 1 / 2064 |
| 60 seconds | 5 / 2048 | 6 / 12,384 | 6 / 12,384 |
| 180 seconds | 5 / 2048 | 16 / 33,024 | 16 / 33,024 |
| 300 seconds | 5 / 2048 | 16 / 33,024 | 16 / 33,024 |

All inference counts and payload sizes in this section are planned, not executed or
persisted. The next section measures them.

Dependency-free tests exercise canonical window parity, energy bin averaging,
event selection between baseline windows, bounded plans, mean dilution,
best-window timestamps, split leakage, negative metrics, and interval IoU.
Normal core checks also compile the evaluation executable without loading or
downloading optional artifacts.

## Inference results

On 2026-12-24 the harness ran real CLAP inference on all five installed ESC-50
folds: 25 recordings and 10 queries, with folds 1–2 for tuning and 3–5 held out.
Corpus JSON SHA-256:
`156c490294c406fc89ed2669778886af12143a78d720bd68aca75d2ed5af9d56`. Each method ran
once in its own process, on macOS arm64 with ONNX Runtime 1.32.0 and two threads.
Nothing was tuned on either split.

| Held-out, semantic only | `mean5` | `uniform16` | `events16` |
| --- | --- | --- | --- |
| Mean nDCG@10 (4 positive queries) | 0.885 | 0.983 | 0.980 |
| Mean recall@10 (at most 0.708 here) | 0.525 | 0.708 | 0.708 |
| “a dog barking” nDCG / recall | 0.877 / 0.467 | 0.943 / 0.667 | 0.920 / 0.667 |
| “canine barks” nDCG / recall | 0.877 / 0.467 | 0.987 / 0.667 | 1.000 / 0.667 |
| “un perro ladrando” nDCG / recall | 0.784 / 0.333 | 1.000 / 0.667 | 1.000 / 0.667 |
| “steady rain falling” nDCG / recall | 1.000 / 0.833 | 1.000 / 0.833 | 1.000 / 0.833 |
| Wrong results for “a helicopter rotor” | 8 | 10 | 10 |
| Events located / mean interval IoU | — | 58% / 0.335 | 67% / 0.383 |

Dog events returned in the first ten results, over the three dog queries:

| Recording length | `mean5` | `uniform16` | `events16` |
| --- | --- | --- | --- |
| 5 seconds | 9 of 9 | 9 of 9 | 9 of 9 |
| 60 seconds | 3 of 9 | 9 of 9 | 6 of 9 |
| 180 seconds | 2 of 9 | 8 of 9 | 3 of 9 |
| 300 seconds | 5 of 18 | 4 of 18 | 12 of 18 |

Only ten of the fifteen dog recordings fit in the results, so these rows show which
lengths win the places, not separate recall figures.

| Cost | `mean5` | `uniform16` | `events16` |
| --- | --- | --- | --- |
| Indexing, 5 s / 60 s | 104 / 375 ms | 103 / 449 ms | 106 / 468 ms |
| Indexing, 180 s / 300 s | 374 / 373 ms | 1198 / 1205 ms | 1243 / 1259 ms |
| Inferences, all 25 files | 105 | 275 | 275 |
| Vector/timestamp payload | 51,200 bytes | 567,600 bytes | 567,600 bytes |
| Peak process RSS | 1255 MB | 1263 MB | 1262 MB |

Scoring segments recovers short events that the mean dilutes, and can point at
them. It costs about 2.6 times the inferences and 11 times the vector payload for
this mix of lengths, 3.2 to 3.4 times the indexing time for recordings of three minutes or
more, and no meaningful memory. It also makes the unrelated query match more
recordings with higher cosines, because a maximum over sixteen windows gives noise
more chances to pass the fixed 0.05 floor.

**Current decision:** production keeps the five-window mean. The gain is clear but
the corpus cannot show its price: every held-out recording contains a dog, so dog
queries have no possible false positive, and the single negative query already
gets worse. The next experiment needs independently judged professional recordings
with distractors, a confidence floor calibrated on tuning data, and a comparison of
full hybrid ranking. If those hold, `events16` is the candidate for recordings over
about a minute: it matches `uniform16` on ranking and locates more events.

These are controlled category judgments, not professional-library acceptance.
Before promoting a representation, report held-out quality and costs by recording
length, retain a frozen held-out report and preserve exact filename protection.
[Issue #6](https://github.com/43curious/wavesearch/issues/6) stays open for that
real-data acceptance.
