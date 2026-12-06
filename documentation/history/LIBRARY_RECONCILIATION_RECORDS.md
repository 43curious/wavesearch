# Library watching and file moves: validation records

Dated measurements for the [library watching and file moves](../LIBRARY_RECONCILIATION.md)
reference. They describe the code and host at the time stated.

## Move proofs and scans (2026-10-19)

On the development host, 118 core tests passed, two optional tests skipped, and
the 3,081-case audio mutation campaign and C ABI checks passed. The
1,120,044-byte WAV fixture required 1,120,044 reader bytes once to establish its
proof. A fast rename verification read 1,382,188 bytes (complete content plus
four additional sample blocks); a mutation outside those samples was rejected
with the same read cost. Tests preserve seeded embeddings/fingerprints/tiers
without running inference; real-model inference timing was not measured.

A warm synthetic 1,000-file scan measured 395 ms initially and 161 ms unchanged,
with 8.9 MB process peak RSS. These tiny identical WAV fixtures are not a
cold-storage, real-library, or end-to-end latency result.

## Host checks (2026-11-09)

The development host runs the full app build, headless lifecycle checks and
native window/Settings checks. Older Xcode/audio-service failures are recorded in
[host capability validation](../CI.md#local-reproduction). The separate `--native`
probe passed, delivering a real disposable audio-file change.

## Directory events for subtree rescans (2026-12-06)

A probe of real FSEvents on the development host (macOS 27, APFS), with file
events enabled, reported:

| Operation | Events |
| --- | --- |
| Rename `A/sub` to `A/sub2` | Both paths, flagged as a renamed directory |
| Move `A/sub2` to `B/moved` | Both paths, flagged as a renamed directory |
| Move a folder in from outside the root | The new path, flagged as a renamed directory |
| Move a folder out of the root | The old path, flagged as a renamed directory |
| `rm -r` of a folder | Each file (removed) and the folder (renamed and removed, still directory-only) |
