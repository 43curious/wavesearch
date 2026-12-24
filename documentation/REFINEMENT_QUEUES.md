# Durable semantic and acoustic refinement

Schema 13 stores unfinished work in `pending_embeddings` and
`pending_fingerprints`. Each row identifies a file, its folder, and a registered
semantic model or fingerprint algorithm revision. A bounded call reads these
indexes directly instead of scanning completed catalog rows. Existing C APIs
retain their caller-selected batch sizes; the desktop hosts use steps of
`WS_REFINEMENT_STEP_FILES` (four) files, so that queue selection and foreground
admission happen between small groups of files.

## Fair background scheduling

`core/src/refinement_schedule.zig` owns a small allocation-free weighted
selector, exported through `ws_refinement_schedule_next_v1`. Hosts keep
a cursor initialized to zero, supply a ready-queue bitmask, and execute the
selected step after applying foreground/system admission rules. The sequence
weights waveforms twice as much as acoustic or semantic work (2:1:1), skips
unavailable queues, and gives every continuously ready queue a turn within
four selections. It neither opens the catalog nor requires an open engine.

The macOS host keeps separate folder cursors for acoustic and semantic work.
One shared cursor with alternating queues could otherwise send acoustic work
only to one of two folders and semantic work only to the other. Missing-drive
backoff, optional model availability, and Fast only/Balanced/Complete admission
continue to determine readiness. One step runs at a time. Within an acoustic or
semantic step the core analyzes up to four files at once, on at most half of the
CPU's threads (`core/src/workers.zig`), and joins them before returning, so the
existing policy watchdog still cancels a step and stop still waits for all of its
work. Waveform backfill and host-decoded files stay one at a time.

macOS runs these steps at utility rather than background priority. Background
priority confined inference to the slowest cores for about the same CPU time per
file; see [the measurements](history/CLAP_INFERENCE_EXPERIMENTS.md#concurrent-files-and-priority-2026-12-24).
Fingerprint publications are serialized: two duplicates published at the same
time would each miss the other.

This is fairness by completed step, not equal CPU time or a wall-clock deadline.
Long source reads, fingerprint neighbor verification, group rebuilding, and
native inference can still delay the next turn. Four-file steps amortize
status/discovery calls less than 16-file batches. Neither the host nor the core
adjusts concurrency by guessing the storage type. Decode sharing,
storage-specific tuning, session lifetime/threading, and quantized model packs
remain experiments requiring independent profiling and opt-in model acceptance.

Core tests exercise all readiness combinations and the four-selection progress
bound. Native checks cover the C bridge, independent two-folder rotation, actual
acoustic publication while universal waveform work remains pending, playback
pause, and draining. Run `make check`, or use `WS_CORE_LIBRARY` and
`WS_CORE_HEADERS` with the refinement-policy/lifecycle scripts after rebuilding
the core. These deterministic checks do not measure real CLAP inference, power,
idle wakeups, or warm/cold/removable/network-storage throughput and p95 latency.

## Native processing estimates

The macOS indexing popover estimates each queue independently from a bounded
window of its last 20 completed steps, divided by the files in each. Three samples are required
before showing throughput and approximate remaining active processing time.
Samples use monotonic elapsed time around actual work, including decode,
storage, inference and publication. Successful files and published terminal
failures resolve pending items; empty polls, transient failures, and cancelled
steps do not contribute. Provider loading can be included in the first semantic
step. Estimates restart from unknown when the coordinator restarts.

Paused time, polling sleeps and time spent on other producers are excluded.
Policy blockers, missing-drive backoff and unavailable semantic providers
suspend the affected estimate. Backlog changes update the remaining-work
calculation without treating additions/removals as measured processing.
Durations use coarse minute/hour rounding rather than a per-second countdown.
Variable file lengths and changing storage/inference costs make these recent
observations approximate, rather than completion deadlines. In particular,
Balanced may wait indefinitely for idle/AC conditions. Scheduling, queue
fairness and work admission remain unchanged.

`scripts/test-refinement-policy.sh` checks warm-up, bounded adaptation, queue
isolation, changing pending counts, suspended display and session reset. The
lifecycle check exercises one real bounded step, playback interruption and drain.
These checks do not calibrate estimates against representative long recordings,
slow drives or real CLAP inference.

## Publication and retries

Selecting a row leaves it pending. SQLite triggers remove it only when matching
analysis or a terminal failure is published. Cancellation, process interruption,
or a transient error before publication therefore leaves work available to the
next call, including after reopen. Cancellation does not undo completed files.

Catalog additions enqueue work for registered revisions. Source changes
invalidate existing analysis and failures and enqueue the changed identity.
Moving a file without changing its source preserves analysis. Folder changes
update pending scope; file/folder deletion cascades pending rows. Registering a
new model or algorithm creates its own queue without consuming another
revision's work. Deleting a result or clearing a persisted failure re-enqueues
the file when no matching result or terminal failure remains. This preserves
the existing retry policy; it does not add a new user-facing retry command.

The triggers run in the transactions that update canonical files, results, and
failures. Semantic publication checks source identity within its write
transaction. Acoustic refinement commits its fingerprint, selector postings,
and verified edges together: failed edge publication rolls back the result and
keeps the file pending. Existing dirty acoustic groups are rebuilt when the
operation drains. Decoding, fingerprint computation, neighbor verification, and
model inference happen outside these write transactions.

## Storage and recovery

Both pending tables use `WITHOUT ROWID` composite primary keys for
revision/file traversal, revision/folder/file indexes for scoped traversal, and
file indexes for efficient deletion. These rows and indexes add storage and
write overhead proportional to unfinished files across registered revisions;
this change does not compress analysis payloads. Completed work releases queue
rows, although SQLite retains freed pages for reuse.

Migration builds queues atomically from canonical identities, results, and
failures, preserving existing analysis. Backfill and new-revision registration
each inspect the catalog once; this can delay readiness for a large library.
Normal batch selection performs indexed traversal plus file lookups.

Restore rebuilds derived queues from canonical backup data before publishing the
restored catalog. Full integrity checks verify queue completeness and identity;
compaction also checks consistency. The current schema is 14; older binaries reject it. Use a
compatible backup when returning to an older binary. See
[operations and recovery](OPERATIONS.md).

## Validation and performance scope

Run `make check-core`. Focused tests cover bounded calls, reopen, cancellation,
changed sources, relocation, revision isolation, retry, folder deletion,
schema-12 migration, backup/restore, and rollback on edge publication failure.

The original regression used 512 synthetic files and 16-file calls. Before this
change, SQLite VM steps per discovery call rose from 458 to 8,890 for semantic
work and from 458 to 14,346 for acoustic work after 496 files completed. With
indexed queues both calls used 159 steps at the beginning and end.

The current regression uses 1,600 synthetic files, measures 30 discovery calls
at 0%, 50%, and 99% completion, and reopens before the final measurement. It
prints VM steps and mean elapsed microseconds for each queue. The deterministic
gate requires work at later stages to stay within twice the initial work;
elapsed time is diagnostic rather than a flaky test threshold.

On the local macOS arm64 host with the pinned Zig 0.17.0 compiler in `safe`
mode, the run measured:

| Completion | Semantic VM steps | Acoustic VM steps | Semantic mean µs | Acoustic mean µs |
| --- | ---: | ---: | ---: | ---: |
| 0% | 159 | 159 | 13 | 12 |
| 50% | 159 | 159 | 14 | 11 |
| 99% (after reopen) | 159 | 159 | 7 | 7 |

These measurements exercise production database discovery, with synthetic
embeddings and terminal acoustic failures. They exclude decoding, inference,
real-audio relevance, cold-storage contention, and end-to-end indexing
throughput. They do not establish million-file migration or storage budgets.
