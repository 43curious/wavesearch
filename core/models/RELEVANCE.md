# CLAP relevance acceptance

For the opt-in comparison of five-window mean pooling, timestamped segments,
and energy-rise window selection, see the
[long-recording coverage experiment](../../documentation/SEMANTIC_COVERAGE_EXPERIMENT.md).
It has separate tuning/held-out judgments, negative-query and localization
metrics, and a dependency-free window-planning mode. It does not change the
application's default representation or establish a new relevance result.

WaveSearch's Phase 2 relevance gate uses a pinned subset of the
[ESC-50 dataset](https://github.com/karolpiczak/ESC-50), commit
`33c8ce9eb2cf0b1c2f8bcf322eb349b6be34dbb6`. ESC-50 is distributed under
CC BY-NC 3.0; the fixture installer preserves its license and a manifest with
each original filename and SHA-256 digest. Fixtures are opt-in and are not
included in WaveSearch distributions.

## Method

`scripts/install-relevance-fixtures.sh` selects the first clip from each of the
five official folds for eight sound-effect categories: dog, rain, sea waves,
footsteps, helicopter, chainsaw, clock tick, and crackling fire. It renames all
40 files to opaque `clip-NNN.wav` names before indexing, preventing lexical
filename overlap from satisfying the test.

The `zig build relevance` harness indexes and embeds every clip with the pinned
CLAP model pack, searches each natural-language category, and measures the first
relevant result among the top five, plus graded nDCG@10 over ten results.
ESC-50 acceptance requires top1 >= 0.80, recall@5 >= 0.75, MRR@5 >= 0.50 and
mean nDCG@10 >= 0.75. Existing deterministic tests separately require exact lexical
filename/stem matches to remain ahead of semantic-only results in hybrid search.

## Reproduce

```sh
./scripts/install-relevance-fixtures.sh
cd core
zig build relevance -- \
  "$WS_ORT_LIBRARY" "$WS_CLAP_MODEL_DIR" \
  ../.relevance/esc50/audio ../.relevance/esc50/labels.tsv
```

## Graded catalog judgments

Supply an optional fifth argument after `LABELS_TSV`: a TSV with
`query<TAB>filename<TAB>grade` (integer 0–3), no header. Comment lines start with
`#`; filenames must occur in labels. Unjudged results score zero. This mode
requires mean nDCG@10 >= 0.75 and reports per-query ranks/grades and top1,
recall@5 and MRR@5. Duration filters are excluded from the inferred text.

The dependency-free `zig build optimization-bench -- quality NEW_DB 1` uses
`core/src/fixtures/search-quality.json`: 15 descriptors, 24 graded queries and
imperfect controlled 8-D vectors. Its nDCG >=0.95 gate exercises retrieval and
fusion, not CLAP inference. Measured baseline 0.793313 → schema-12 1.000000;
see [results and limits](../../documentation/history/SEARCH_OPTIMIZATION_RESULTS.md).
The updated real inference gate was not rerun: runtime/model artifacts were
unavailable. The pinned result below is historical, not a new validation.

## Bilingual queries (2026-12-06)

The CLAP text encoder is English-only. `spanish_prompts.zig` turns a query with
Spanish words into an English prompt; its vocabulary was written as general
sound-effect terms and frozen before this evaluation. The held-out set covers
all 50 ESC-50 categories (first clip of each fold, 250 opaque clips) with one
English and one Spanish query per category, written after the vocabulary and
kept in `core/src/fixtures/esc50-bilingual-queries.tsv`. Many Spanish queries
use words outside the vocabulary (for example *mugiendo*, *serrucho*, *váter*).

| Queries | top1 | recall@5 | MRR@5 | nDCG@10 |
| --- | ---: | ---: | ---: | ---: |
| English | 0.900 | 0.980 | 0.935 | 0.890 |
| Spanish, embedded as typed | 0.380 | 0.660 | 0.484 | 0.440 |
| Spanish, English prompts | 0.860 | 0.920 | 0.890 | 0.845 |

English results were identical with and without the translation. Seven of the
50 Spanish queries scored lower than when embedded as typed. The largest drops
came from a lost plural (*grillos* → "cricket", 1.00 → 0.72) and an unknown
verb next to a known noun (*verter agua* → "verter water", 0.50 → 0.00).
Vocabulary changes should be checked against new held-out judgments rather than
tuned on these. Measured with the PyPI ONNX Runtime 1.29.0 build (see the
[model setup](README.md#runtime-download-availability)). Reproduce with:

```sh
./scripts/install-relevance-fixtures.sh .relevance/esc50-all all
cd core
for lang in en es; do
  zig build relevance -Doptimize=safe -- "$WS_ORT_LIBRARY" "$WS_CLAP_MODEL_DIR" \
    ../.relevance/esc50-all/audio ../.relevance/esc50-all/labels.tsv \
    ../.relevance/esc50-all/judgments-$lang.tsv
done
```

## Pinned backend result

On macOS arm64 with ONNX Runtime 1.29.0 and the verified
`muzaiten/clap-htsat-base-onnx` pack:

```text
clips=40
categories=8
top1=1.000
recall@5=1.000
mrr@5=1.000
```

All eight queries returned a correctly labelled opaque clip at rank 1. The
installer and inference are network-independent after artifacts are present;
macOS arm64 and Linux x86_64 library builds are validated separately.
