# WaveSearch documentation

This directory contains the implementation and operating documentation for the
current WaveSearch application.

- [Apollo-style WaveSearch systems page](handbook/wavesearch-systems.pdf) — a
  printable A4 architecture and import-workflow explainer, with an
  [editable source and verification notes](handbook/README.md).

- [Showcase page](showcase/index.html) — a product page with an in-browser demo of
  search, preview and editor imports. Its sounds and file details are synthetic; its
  app screenshots (`showcase/shots/`) show the macOS app with synthetic sounds.
  The [icon proposals](showcase/logo.html) show two candidate app icons, not yet used by the app.

## Performance and portability

- [Indexed audio metadata](AUDIO_METADATA.md) — sparse WAV text extraction,
  Unicode/descriptive ranking, technical caching, migration and measured I/O.
- [Deferred real-library acceptance](REAL_LIBRARY_ACCEPTANCE.md) — final corpus
  validation scope and prepared GitHub issue, pending Jon's real sound library.
- [Library watching and file moves](LIBRARY_RECONCILIATION.md) — full-byte move
  proofs, FSEvents reconciliation, reference preservation and acceptance limits.
- [Lexical sound vocabulary](LEXICAL_SEARCH.md) — bounded bilingual expansion,
  exact-name protection, controlled relevance results and field-weight evaluation.

- [C API compatibility and lifecycle](C_API.md) — ABI/capability negotiation,
  buffer ownership, API-family concurrency and actual-work draining for hosts.

- [Long-recording semantic coverage experiment](SEMANTIC_COVERAGE_EXPERIMENT.md)
  — opt-in segment/mean comparisons, held-out judgments, localization, costs,
  and the distinction between window coverage and real retrieval acceptance.

- [Streaming fingerprints, storage, and identity](INDEXING_STORAGE_IDENTITIES.md)
  — bounded extraction, lossless repacking, exact duplicates, migration, and measurements.
- [Durable refinement queues](REFINEMENT_QUEUES.md) — indexed semantic/acoustic
  work, publication, retries, migration, recovery, and discovery measurements.
- [Performance and portability plan](PERFORMANCE_AND_PORTABILITY_PLAN.md) — review findings linked to the GitHub issues that own them, responsiveness and resource recommendations, portable `libwavesearch` architecture, implementation status, and validation checklist.

- [Portable selects](PORTABLE_SELECTS.md) — catalog tags, collections, saved
  ranges, favourites migration, JSON merge and missing-reference identity rules.

## Audio preview and waveform

- [English/Spanish interface](LOCALIZATION.md) — native resources, plural and
  locale formatting, stable domain values and both-language acceptance.
- [Keyboard and accessibility workflows](ACCESSIBILITY.md) — focus scopes,
  shortcut help, VoiceOver semantics, keyboard editor copies and acceptance limits.
- [Waveform and audio preview system](WAVEFORM_AND_AUDIO_PREVIEW.md) — user
  behavior, architecture, rendering, export, failures, and validation.
- [Native editor import acceptance](EDITOR_IMPORT_ACCEPTANCE.md) — disposable
  fixture matrix, actual timeline/media/persistence checks and clip-reference assessment.
- [Waveform algorithm and cache reference](WAVEFORM_ALGORITHM.md) — formulas,
  sparse and exact stages, Int8 μ-law tiers, complexity, invariants, storage
  schema, C API, resumable background generation, signposts, recovery, and
  performance gates.

## Related repository documents

- [macOS activation and discovery](MACOS_INTEGRATION.md) — global shortcut
  configuration/lifecycle, native checks, and the Spotlight/Quick Look assessment.

- [Continuous integration](CI.md) — native Linux/macOS jobs, pinned tools,
  headless checks and the desktop validation that remains local.
- [Signed macOS distribution](RELEASING.md) — explicit release inputs, signing,
  notarization, DMG verification, credentials and pending real-release acceptance.

- [Acoustic search](ACOUSTIC_SEARCH.md) — acoustic similarity and
  duplicate-family behavior.
- [Operations](OPERATIONS.md) — index recovery, backup, restore, and
  operational behavior.
- [Benchmarks](BENCHMARKS.md) — indexing and search performance.

## Historical records

[`history/`](history/README.md) keeps dated measurements and audits. They
describe the code and host at the time stated; the references above describe
current behavior.

The following top-level documents cover other parts of WaveSearch:

- [`../README.md`](../README.md) — project overview and build instructions.
- [`../CHANGELOG.md`](../CHANGELOG.md) — release history beginning with `0.1_alpha`
  and subsequent unreleased changes.
- [`../AGENTS.md`](../AGENTS.md) — repository workflows and documentation
  maintenance instructions for agents.
