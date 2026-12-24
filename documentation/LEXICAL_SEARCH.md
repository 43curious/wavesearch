# Lexical sound vocabulary

An uppercase `OR` splits plain words into up to four alternatives. Each runs
the exact, FTS/vocabulary, gated trigram and typo stages, with its own gates,
into one ranked set where a row found twice keeps its best tier and BM25.

Lexical search keeps exact filename/stem matches ahead of filename prefixes,
literal matches, vocabulary expansion and typo fallback. Synonyms run in a
separate bounded retrieval pass; they do not change the indexed source text,
semantic prompts, tokenizer or the 256-candidate ceiling of the ranked list.

Results do not end there. [`search_page.zig`](../core/src/search_page.zig) serves
every match a page at a time: relevance continues after the ranked list with the
remaining full-text matches of the words, then of their synonyms, each by BM25.
Name, duration, date and sample-rate orders walk the index of that column over the
same set of files, with unknown values last. When no file has the query's words,
the typo and semantic candidates are the whole list and hosts call them closest
matches. On an Apple silicon Mac with 100,000 synthetic files
(`zig build perf -- 100000`), any page of a word in every file took about 70 ms
(90 ms by relevance beyond the ranked list), and any page of the whole catalog
under 4 ms.

[`sound_vocabulary.zig`](../core/src/sound_vocabulary.zig) defines small symmetric
groups for whoosh/woosh/swoosh/swish/passby, impact/hit and their existing
associations, sfx/fx, ambience, risers, descents, drones, footsteps, rain, wind,
doors, barks and explosions. Spanish equivalents include golpe/impacto,
ambiente, subida/ascenso, descenso, zumbido, paso, lluvia, viento, puerta,
ladrido and explosión. Only listed plurals expand; no general stemming is
applied. Lookup folds Spanish accented letters and ASCII case while preserving
the original query for SQLite's Unicode tokenization.

Broad previous associations such as drone → bed/tone/ambience, riser → build,
and downer → drop/fall are excluded: a mattress, construction work or a water
drop need not be the requested sound. Exact queries for those words still work.
Query expansion remains capped at 1,024 bytes and falls back to a literal term
when its complete vocabulary group cannot fit.

## Controlled evaluation

The fixed [lexical judgments](../core/src/fixtures/lexical-quality.json) were
written before changing the vocabulary: 20 named/opaque descriptor records and
26 queries with mixed languages, explicit plurals, accented uppercase, camel
case, exact filenames, duration constraints and unrelated-word negatives.
They are constructed controls, **not independent human judgments on real audio**.
On the production model-free search path:

| Configuration | Mean nDCG@10 | Relevant-result recall@10 | Unjudged returned results |
| --- | ---: | ---: | ---: |
| Previous vocabulary | 0.493825 | 0.555556 | 4 |
| Symmetric bilingual vocabulary | 1.000000 | 1.000000 | 0 |
| Bilingual vocabulary, 4× filename BM25 weight | 1.000000 | 1.000000 | 0 |

The filename-weight experiment changes only its disposable catalog's FTS rank
configuration. It provides no improvement on this small set. The experiment
predated schema 16, which now gives [structured descriptive text](AUDIO_METADATA.md)
its own BM25 weight while retaining exact-filename priority. The filename-weight
experiment retains that description weight. These controls cannot establish that weights or stemming
would improve a representative library. Camel-case compounds retain the
existing split behavior; arbitrary concatenated words are not segmented.

The existing 24-query controlled hybrid ranking fixture also remains in normal
tests. Neither fixture demonstrates bilingual CLAP relevance; the separate
[bilingual CLAP evaluation](../core/models/RELEVANCE.md#bilingual-queries-2026-12-06)
covers Spanish prompts for semantic search. Independent
held-out library judgments, including ambiguous words and unlisted inflections,
remain necessary before broader expansion or a field-weighting change.

Reproduce from `core/` using new disposable database paths:

```bash
zig build optimization-bench -Doptimize=safe -- lexical-quality /tmp/ws-lexical.sqlite
zig build optimization-bench -Doptimize=safe -- lexical-name-weight /tmp/ws-lexical-weight.sqlite
```

Both commands refuse an existing database and remove their generated catalog.
`make check-core` runs the lexical quality gate, group symmetry/lookup checks,
existing query bounds and hybrid quality controls without models.
