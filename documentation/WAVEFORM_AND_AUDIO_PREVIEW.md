# Waveform and audio preview system

## 1. Purpose

The WaveSearch macOS preview is designed to make a selected sound immediately
understandable and usable without opening an editor. It provides:

- Full-track mono or stereo min/max waveform envelopes.
- A bounded instant overview followed by one exact-envelope-plus-LUFS pass.
- A playback-progress color and visible playhead.
- Click-to-seek behavior.
- Mouse selection of a temporary range.
- Native drag-and-drop of that selected range into applications such as
  DaVinci Resolve.
- Versioned memory and SQLite caches.

The complete recording is always visible. The current UI has no waveform zoom,
scrolling, timeline ruler, or permanent in/out points. Preview ranges are shared
between the waveform, keyboard marks and player, and reset when files change.

## 2. User interaction

### Playback and playhead

The bottom playback controls start and pause the native preview transport. Mono
and stereo sources use AVAudioEngine with independent time/pitch processing and
a final peak limiter. Unsupported graph formats or unavailable Audio Units fall
back to AVAudioPlayer with pitch disabled. While playback is active,
`PlayerController` samples source time every 40 ms and
publishes a normalized progress value from `0` through `1`.

The waveform displays progress in two ways:

1. The portion already played receives the played-waveform color.
2. A 1.5-point white vertical playhead is drawn over both mono and stereo lanes.

The line is kept just inside the Canvas edge at the beginning and end, so it
remains visible at both `0%` and `100%`. Updating the playhead never starts audio
analysis again.

**Return** and double-click playback start at the active range's in point (zero
without a range) and stop at its out point. **Space** pauses/resumes. Requests
made while the selected source is preparing wait for that preparation; pausing
revokes queued playback. Latest-request admission and generation checks prevent
superseded preparations from starting audio. A preparation failure clears queued
play intent.

The **i**/**o** keys set range boundaries at
the displayed playhead. Setting an in point past the previous out resets out to
the end; setting out before in resets in to zero. Clicking outside the range
restores full source auditioning. **Up/Down** and **j/k** navigate results. Preview keys are
limited to results focus in the main window and leave text editing and native
control keys intact. Escape moves from search to results, then back to search.
**Help → Keyboard Shortcuts** opens the command reference.

There is no separate seek slider or in/out buttons; the other preview controls
share a column to the right of the waveform. For VoiceOver the waveform is
adjustable (one-second seeks), offers in/out/clear-range actions, and exposes
time, range and availability values. **Copy for Editor** (**Command–Shift–C**) provides the same original or
exported URL as a drag, including selected-range trimming only in Copy mode.
It rejects publication after selection replacement or a library-generation
change. See [accessibility workflows and acceptance limits](ACCESSIBILITY.md).

**Export…** (**Command–E**, **Ctrl+E**) renders with each host's preview engine
and writes through the core's WAV writer (`ws_export_*_v1`,
`core/src/wav_export.zig`). The Mac renders offline through the preview's pitch
unit, trims its latency and converts sample rates with Apple's mastering
converter; speed and pitch need mono or stereo. The desktop app uses its own
WSOLA stretch and limits speed or pitch changes to about 23 minutes of 48 kHz
stereo. The writer adds fades (raised cosine, up to 30 s), dithers 16-bit output,
switches to RF64 beyond 4 GiB, counts clipped samples and refuses to replace a
file. It copies `bext`, `iXML`, XMP, ID3 and `LIST INFO` from RIFF and RF64
sources, moves the time reference to the exported start and new sample rate,
clears the UMID and measured loudness, and leaves out markers and loops. Other
source formats export without metadata. The Mac's loudness levelling and the
volume slider affect only the preview.

**Insert in DaVinci Resolve / REAPER** (**Command–Shift–T**, **Ctrl+Shift+T** on
Linux and Windows) runs the script from `ws_timeline_script_v1` with the editor's
own interpreter. Resolve's is `fuscript`, which reaches Resolve Studio over the
local network interface, so the sandboxed app needs no extra entitlement. The
script rounds ranges to timeline frames, uses the first unlocked audio track of
the sound's channel format that is free for the whole insertion, and adds a track
when there is none. `fuscript` can stop without printing anything, so hosts treat
missing output as a failure. REAPER opens its script and reports nothing back.
Pro Tools is not supported: its scripting SDK requires accepting Avid's licence.

**Settings → General → Audio preview → Autoplay selected sounds** is off by
default and persists independently of preview volume. When enabled, selection
starts playback only after the newest source is prepared. Turning autoplay off
cancels pending playback requested by the preference. Explicit play commands
issued during preparation still start when the source is ready. The panel's **Loop**
and **Rate** controls are session settings, retained across selected files. Rates
are 0.5×, 0.75×, 1×, 1.5× and 2×. These controls never modify sources or rendered
exports. The existing h/l shuttle remains available and explicit rate selection
ends shuttling.

The engine reschedules whole-file loops at EOF; the fallback uses AVAudioPlayer's
loop count. Engine loops are not guaranteed gapless. Selected-range stop and
loop boundaries are checked on the 40 ms progress timer; they are approximate
preview boundaries, not sample-accurate or guaranteed gapless loops. Main-thread
scheduling can delay a tick, and higher rates increase the audible overshoot.
Selected-range exports still use the exact frame-boundary rules below.

### Pitch, loudness and spectral inspection

**Pitch** adjusts preview by −12 through +12 semitones, independently of the
0.5×–2× rate setting. The native engine streams the source through
AVAudioUnitTimePitch and a peak limiter; it does not retain full decoded PCM.
Pitch, rate and looping are session settings. Mono/stereo sources supported by
the native graph can use pitch. Multichannel sources and unavailable Audio Units
retain AVAudioPlayer playback with the Pitch picker disabled, unless
[one channel](#one-channel-alone) plays alone. Changing pitch
never changes source files, selected ranges, copied originals or PCM24 exports.
Native pickers/buttons retain Tab/arrow/VoiceOver operation.

Stereo pitch uses the native unit with spectral coherence (peak locking)
disabled. On macOS 26.5.2 the default peak locking left a perfectly
opposite-phase stereo tone unshifted; disabling it restored the requested pitch
in both channels. Mono retains the default processing. Non-coherent stereo can
sound more phasey or reverberant than Apple's default; real-library listening
acceptance remains necessary. The graph still streams the original channels
through the same rate control and final peak limiter.

The panel displays integrated **LUFS** and **dBFS sample peak** from the existing
whole-file analysis before preview effects/volume. It explicitly shows analyzing
or unknown states; unavailable/silent numeric values appear as a dash. Sample
peak is not a true-peak measurement, nor a post-effect loudness meter.

**Spectrogram** is opt-in and follows the original source and temporary range.
It displays 1..256 evenly spaced windows, each at most 1,024 source frames, with
no reads beyond the selected frame extent. Each column is a periodic Hann-windowed
1,024-point FFT, zero-padded for shorter ranges; amplitudes are calibrated in dBFS
with a −100..0 dB display clamp. It takes the maximum channel magnitude instead
of mixing opposite-phase channels to silence. Frequency is linear, DC at the
bottom and Nyquist at the top; time proceeds left to right. White is louder.
Visible axes label DC, half Nyquist and Nyquist, and the source range's start,
midpoint and end. Center guides align the frequency and time midpoints; clocks
and frequencies follow the interface locale. The accessibility summary describes
the range, linear frequency direction and amplitude scale as one element.
Sparse windows can miss events between windows; this is an inspection overview,
not an exact continuous STFT. Higher sample rates also increase bin spacing.

The canonical spectrum calculation lives in Zig; AVFoundation decoding, file
permissions and display live in macOS. The host supports up to 32 decoded
channels, keeps one 256×513 grayscale raster (131,328 bytes), no disk cache, and
one 1,024-frame decode buffer (at most 128 KiB of PCM). FFT scratch is about
20 KiB on the heap. At most 262,144 frames per channel are requested, independent
of recording length; codecs may perform additional internal seeking/decoding.
The latest-request worker retains one active and one newest waiting request.
Replacement/closing the panel cancels between native reads/FFT calls; shutdown
awaits actual work through both the worker and BlockingWorkRegistry. Source
signature changes reject publication. Audio does not wait for spectrum work.

`bash scripts/test-preview-inspection.sh` checks real WAV decoding, range
isolation, opposite-phase stereo, raster bounds, replacement and actual drain.
When Apple Audio Units are available it also checks offline-rendered pitch
frequency, independent rate, finite/clamped output, seek and stop. Add
`--native-pitch` to require DSP rather than accept an explicit skip. On the
2026-10-21 host, every queried required Audio Unit was absent; AVAudioPlayerNode
initialization raised an Objective-C exception even in offline mode. Product
construction now checks availability before initialization.
On macOS 26.5.2 (25F84), native offline checks now pass for mono, same-phase
stereo and opposite-phase stereo after configuring stereo peak locking as
described above. The generated 750 Hz tones render at 1,500 Hz with +12 semitones
and half speed, and the opposite-phase tone also renders at 375 Hz with −12
semitones and double speed. Both channels must produce the requested frequency,
remain finite/bounded, retain the independent source rate and support seek/stop;
source bytes must remain unchanged. This establishes native synthetic DSP
coverage for [issue #23](https://github.com/43curious/wavesearch/issues/23),
separately from spectrum and controlled transport checks. Real-library sound
quality, compressed-format pitch behavior, audible loop transitions and actual
VoiceOver speech still require acceptance.
A first generated two-second stereo WAV request for its first second produced
94 columns in about 6.7 ms on this host. This is a synthetic, single-request
spectrum timing, not physical first-audio or cold/removable-drive latency. The
older warm AVAudioPlayer timing below predates the pitch transport and is not
acceptance for the new engine.

### One channel alone

**Channel** appears for sounds with two or more channels and plays one of them
in mono, at its own level and with the whole file's loudness gain, so channels
compare fairly. The position, range, rate and pitch stay. A new sound starts
with all channels, because the same number is another microphone in another file.

Names come from the core's `ws_channel_names_v1`: iXML `TRACK_LIST` names by
interleave index, then the speakers of the WAVE channel mask, otherwise a
number. Formats other than WAV show numbers.

- macOS streams the file through a matrix mixer ahead of the pitch unit, so solo
  also gives multichannel sounds a working **Pitch**. Starting solo prepares a
  second player while the first keeps playing; changing between channels then
  only moves the mixer's crosspoint.
- Linux and Windows play a rendered copy, as they do for pitch. Sounds longer
  than about 11 minutes at 48 kHz return to all channels with a message.

**Export…** writes the channel that is playing as a mono WAV, without the
source's track list. Editor imports, drags and the waveform always use every
channel of the file.

### Seeking

A click in an unselected area, or mouse movement there shorter than three
points, is treated as a seek. It:

- Clears the current temporary selection, if any.
- Converts the horizontal mouse coordinate to a fraction of the full track.
- Sets the transport source time to `duration × fraction`.

A click inside an existing selection leaves it intact so the next movement can
unambiguously begin a selected-range file drag.

### Selecting a range

Press in an unselected part of the waveform and drag at least three points.
The start and current pointer positions become an ordered closed range. A
translucent blue rectangle shows that range. Dragging from either direction is
supported.

Starting another selection outside the current range replaces the old range.
Selections are temporary player state; they are not saved to SQLite and are cleared
when the selected source file changes.

### Dragging a selected range

Selection and file dragging are deliberately separate gestures:

1. First drag over an unselected area to create a range.
2. Release the mouse.
3. Press inside the highlighted range and drag again.

The second drag starts a native AppKit `NSDraggingSession` with an existing file
URL. **Settings → General → Importing into editors** defaults to **Keep the files
in place**: the URL references the full original in its library location, and
the editor handles trimming and its own media copies. **Copy files to Exports**
renders a selected range as a WAV off the UI thread; a full-range drag copies
the original file unchanged. Result-row drags use the same preference.
Editors such as DaVinci Resolve need a file URL rather than a Finder-only file
promise. Keep the mouse button held while a copy or clip is prepared; releasing
it or closing the view cancels preparation instead of starting a stale drag.

A drag beginning inside the selection imports according to that preference. A drag beginning
outside it creates a replacement selection instead. This decision is made from
the mouse-down position, so the selection cannot accidentally turn into an
export halfway through the first gesture.

## 3. Selected-range export

With **Copy files to Exports** enabled, a trimmed exported file is named:

```text
<original-name>-selection-<UUID>.wav
```

Before starting a trimmed file drag, WaveSearch:

1. Opens the source through `AVAudioFile` as non-interleaved Float32 PCM.
2. Converts the normalized range to source-frame boundaries.
3. Uses the lower frame boundary for the start and a rounded-up boundary for
   the end.
4. Guarantees at least one output frame.
5. Seeks directly to the first selected source frame.
6. Reads and writes in 32,768-frame chunks.
7. Produces a 24-bit integer PCM WAV for editor interoperability.

The export preserves source sample rate and channel count. Compressed sources
such as AAC or FLAC are decoded to PCM; the selected result is not re-encoded to
a lossy codec. Stereo channel independence is retained.

The export helper removes partial output if reading, writing, or cancellation
fails. Completed clips live in Application Support's `WaveSearch/Exports`
directory, not a temporary cache. They are never automatically pruned: a Resolve
project may reference those files directly. Copy used clips into the project's
media folder (or use the editor's media-management tools) before manually
removing exports. Storage therefore grows with exported selections.

## 4. Analysis pipeline

### Source decoding

All formats readable by the installed AVFoundation stack use `AVAudioFile` by
default with Float32 non-interleaved 32,768-frame buffers and cancellation
checks between chunks. A bounds-checked mapped PCM reader supports integer
8/16/24/32-bit WAV/AIFF plus Float32 WAV behind `WS_ENABLE_MAPPED_PCM=1`.
Unsupported, compressed, symlinked, or ambiguous layouts fall back to
AVFoundation. It remains opt-in because warm-cache AVFoundation decoding is
currently faster; the direct path is retained for cold external-drive testing.

The analyzer never retains the complete decoded PCM recording. Only aggregate
waveform buckets and loudness state remain in memory.

A decoder that ends before its authoritative client-frame extent causes
analysis to fail. WaveSearch does not fill an unexpectedly truncated tail with
fabricated silence.

### Stage 0: bounded instant overview

The repository first checks reconstructed memory, then the detailed and universal
v10 tiers in one detached lookup. A tier hit decodes no source PCM. If no tier exists and the
source exceeds 131,072 frames, `AudioAnalyzer.preview(...)` decodes eight
uniformly distributed 2,048-frame windows—at most 16,384 frames regardless of
source duration. Eight segments per window provide 64 real PCM anchors per
channel, interpolated into a provisional 256-bucket overview.

The provisional overview may omit an unsampled transient. It is never persisted.
The loading indicator disappears when this usable overview appears.

### Stage 1: exact waveform and loudness completion

For files at or below 131,072 frames, the first stage scans exact extrema without
K-weighting and publishes them immediately; a loudness-only refinement follows.
Long selected files retain one fused full-source pass after their provisional or
universal view is visible. In each 32,768-frame chunk it:

- Aggregates Float32 min/max values into at most 4,096 buckets for the first two
  channels.
- Runs K-weighting and energy accumulation for every source channel.
- Tracks sample peak before display clamping.

The libwavesearch streaming analyzer performs exact bucket-run extrema, sample
peak, cascaded Double-precision K-weighting, and segment energy with vectorized
loops, as fast as the former Swift/vDSP analyzer it replaced (see
[benchmarks](BENCHMARKS.md#macos-waveform-latency-gate)). Compatible
selected callers join one task. A selected request cancels an incompatible 512-only background
pass instead of running two decoders concurrently.

After EOF, the result passes through libwavesearch's canonical result path.
Zig μ-law-quantizes peaks to Int8, constructs exact 512/1,024/2,048/4,096 tiers,
and immediately reconstructs display values. Selected work reduces a
512-bucket universal level from detailed extrema. Background work aggregates
directly into one 512-bucket level and does not construct discarded detail
levels. Zig also serializes/deserializes WVT3: the host serializes the tiers to
store straight from the analyzer's result handle, without rebuilding a result
from display peaks. Only loudness-complete universal plus optional detailed
blobs are committed atomically.

### Cache-hit path

A detailed hit provides 512/1,024/2,048/4,096 levels derived in memory. A
universal hit provides an exact 512-bucket view and complete loudness immediately,
then selected-file detailed generation may continue. Neither path shows a
spinner after its first result.

## 5. Min/max waveform representation

### Bucket generation

For each rendered channel and bucket, WaveSearch stores:

```text
minimum = smallest finite PCM sample in the bucket
maximum = largest finite PCM sample in the bucket
```

Non-finite decoded samples are treated as zero. This is an envelope, not RMS,
average amplitude, or every-Nth-sample point sampling. Positive and negative
transients are preserved.

The exact detailed bucket count is `min(source frames, 4,096)`. Files shorter
than 512 frames never receive fabricated buckets. The exact universal target is
`min(detailed buckets, 512)`.

### Lower levels

Only one universal and one detailed level are persisted. Detailed cache hits
derive 512, 1,024, and 2,048 levels in memory by minimum-of-minima and
maximum-of-maxima reduction. No averaging occurs, so transients survive every
level.

### Channels

- Mono uses one centered lane.
- Stereo uses aligned `L` and `R` lanes.
- Sources with more than two channels display the first two channels.
- Loudness analysis still consumes every decoded source channel.

## 6. Rendering

`WaveformView` uses asynchronously rendered SwiftUI `Canvas` layers: a base
envelope and a played-color copy, each drawn once per source, render level and
color. Playback only widens a mask over the played copy, so the playhead never
rebuilds envelope paths. `PlayerController.position` publishes the playhead
separately from the rest of the player state. Neither `WaveformView`, its
interaction layer nor the timeline observes it: only the playhead line, the
played-copy mask, the time labels and the waveform's accessibility value (a
modifier, which leaves the waveform content untouched) follow each tick. Player
state those leaves display is passed in as inputs so they refresh while paused.

For the current Canvas width, `WaveformData.level(forPixelWidth:)` chooses the
smallest level with roughly 1.15 buckets per visible point. Because the complete
track is always visible, the visible fraction is always `1`.

Each lane contains:

- A subtle zero-amplitude center line.
- A coherent filled min/max envelope.
- A light outline.
- A played-color envelope masked at playback progress.

After the channels are rendered, the white playhead is drawn on top. The
selection rectangle is drawn behind the waveform, preventing it from obscuring
transient shape or the playhead.

Window resizing may select another cached level, but it does not decode or
reanalyze audio.

## 7. Loudness matching

WaveSearch computes a BS.1770-style integrated loudness estimate for sample
rates of at least 8 kHz using:

- Sample-rate-derived K-weighting filters.
- 100 ms energy segments.
- 400 ms windows stepped every 100 ms.
- A `-70 LUFS` absolute gate.
- A relative gate 10 LU below preliminary integrated loudness.
- Frame-weighted handling for effects shorter than a complete 400 ms block.

Digital silence has no integrated LUFS value and is never boosted.

Preview playback targets `-18 LUFS`. Requested normalization is:

- Limited to `-18 dB ... +18 dB`.
- Reduced when necessary to keep the measured sample peak below `-1 dBFS`.
- Multiplied independently by the user’s persisted volume setting.
- Applied with a short fade when analysis arrives or volume changes.

The pitch-capable graph applies gain above unity at the peak limiter's input.
The player node applies attenuation, including mute. The AVAudioPlayer fallback
uses its native volume control, whose nominal range ends at unity. Native offline
checks render a tone through the graph to verify boost, limiting and fades back
to attenuation.

The peak constraint uses decoded sample peak, not an oversampled standards-grade
true-peak meter.

## 8. Source identity and invalidation

Before analysis, WaveSearch captures a `WaveformSourceSignature` containing:

- Standardized source path.
- File byte size.
- Nanosecond modification time.
- WaveSearch content hash or provisional content identity.
- Audio analyzer revision.

After decoding, the signature is captured again. A mismatch rejects the result,
which prevents publication when a source changes during analysis.

The current analyzer revision is `3` and WVT3 codec version is `3`. The Zig
ownership migration retains these revisions because canonical WVT3 bytes remain
byte-for-byte compatible. When the portable analyzer replaced the Swift/vDSP
one, both produced identical tiers and LUFS/sample peak within 0.000001. Revision changes invalidate older analysis automatically.

## 9. Memory and SQLite cache

### Memory and coalescing

`AudioAnalysisRepository` is an actor with an eight-entry reconstructed detailed
LRU and an in-flight exact-task map keyed by complete source identity. Foreground
selection and background universal generation await one shared authoritative
decode instead of opening the same file twice.

### SQLite schema v10

`waveform_tiers` stores a required exact 512-bucket universal WVT3 blob and an
optional exact up-to-4,096-bucket detailed WVT3 blob. `waveform_cache_state`
stores the 256 MiB default detailed budget, bounded to 512 MiB, plus the durable
cursor, scan-complete bit, and global tokenized work lease. `waveform_failures`
prevents unsupported files from blocking resumable work.

Detailed cache is capped by bytes and 10,000 recent files. Access touches drive
deterministic LRU eviction. Universal tiers remain while files are indexed.
Source identity changes invalidate both tiers atomically.

WVT3 stores one μ-law Int8 level plus tier/analyzer identity, source identity,
sample/frame/channel metadata, LUFS, sample peak, and checksum. It deliberately
does not store absolute source paths or redundant lower levels. Provisional or
loudness-incomplete values cannot encode.

The additive schema-v10 C ABI is documented in
[`WAVEFORM_CACHE_V10.md`](WAVEFORM_ALGORITHM.md). Legacy waveform APIs remain
unchanged for binary compatibility but are not used by the product preview.

## 10. Concurrency and cancellation

- `PlayerController` is main-actor isolated.
- Source signature capture, sparse overview generation, and exact+LUFS
  generation run in detached tasks.
- Selected sparse/exact stages use user-initiated priority.
- Universal library backfill and SQLite cache I/O use background/utility
  priority.
- A five-minute cross-process claim is renewed every minute; cancellation
  releases it and a crash becomes reclaimable after lease expiry.
- `AudioAnalysisRepository` serializes cache state through actor isolation.
- Selecting another file cancels the previous subscription; an exact producer
  continues only while another foreground/background consumer still needs it.
- An analysis result is published only when the current file still matches.
- The `WaveformView` is keyed by file identity so a selection cannot leak to a
  newly selected source.

Playback loading and waveform analysis are independent. A waveform failure does
not prevent native playback of a readable source, and playback does not
wait for LUFS refinement.

## 11. Failure behavior

| Failure | Behavior |
|---|---|
| Source cannot be opened by AVFoundation | Waveform remains unavailable; playback may independently report the same limitation. |
| Source changes during analysis | Result is discarded. |
| User changes files | The old subscription is cancelled and cannot publish into the new file; an unshared producer is cancelled at its next chunk check. |
| Cache is stale or malformed | Cache is ignored and regenerated. |
| Decoder ends early | Analysis fails rather than showing a false silent tail. |
| Sparse overview succeeds but exact+LUFS scan fails | The provisional overview remains visible for the current selection. |
| Universal cache is valid but detailed generation fails | The exact universal view and cached normalization remain usable. |
| Copy/selected-range export fails | Drag preparation reports the error and removes incomplete output. |
| Drag preparation is abandoned | Preparation is cancelled, incomplete output is removed, and no stale drag starts. Completed exports remain persistent. |

## 12. Supported formats

Waveform analysis and range export accept formats that `AVAudioFile` can decode
on the running macOS version. Validation currently covers WAV, AIFF, AAC/M4A,
and FLAC, including mono, stereo, silence, transients, speech, dense material,
short clips, and multi-minute recordings. Schema-v10 tests additionally cover
atomic tier storage, stale identity rejection, detailed eviction, exclusive
lease claims, stale-token rejection, resumable pending work, early development
v10 recovery, and v9 migration.

Optional formats remain dependent on AVFoundation’s installed decoder support.
The selected-range output is always PCM WAV for predictable interchange.

## 13. Validation

The app lifecycle check always exercises the real preview controller through a
controlled transport clock: blocked/rapid replacement, Return during preparation,
cancellation by pause, selected-range stopping/looping, full-file looping, 2×
preview, rejected playback starts, autoplay preference persistence and shutdown
draining. It repeats the playback scenario with disposable silent WAVs and the real
native pitch transport only with `--native-audio`; otherwise it prints an
explicit skip. `bash scripts/test-app-lifecycle.sh --preview-only --native-audio`
requires native playback and fails if output is unavailable. A controlled-clock
pass does not establish native output, audible latency or device behavior.
The native window check
injects Up/Down, i/o, Return and Space events and verifies that search text entry
does not trigger preview commands.

External-example checks compare core WAV search with native CAF decoding and
PCM search. CAF uses ALAC when CoreAudio lists both codecs and PCM otherwise,
with an explicit ALAC skip. Both paths retain stereo decoding, cancellation,
matching, replacement and invalid-drop coverage. Unicode paths and symlinks to
regular audio files remain usable; directories and named pipes are rejected
on the search worker before either decoder opens them. Use
`bash scripts/test-app-lifecycle.sh --native-audio --native-codecs --native-pasteboard`
on a working Mac for required native output, compressed-example and pasteboard
acceptance. Drag checks always inspect the real writer's file-URL payload and
verify exported bytes/frame counts; native pasteboard round trips are explicitly
skipped when an independent system string write fails.

A run of five warm generated one-second WAV selections measured
31.5 ms p50 and 42.5 ms p95 from selection to the native `play()` handoff, including
2 ms readiness polling. This is not a measurement of physical first-audio output
or cold/removable-storage performance. `FileSelected` and `PreviewStarted`
signposts support tracing those workflows; representative cold-drive and audible
latency acceptance remains unverified. Hover audition and neighbour prefetch are
not enabled without those measurements, avoiding extra speculative file reads.

The implementation has been checked with:

- Digital silence.
- Quiet and loud tones with different LUFS values.
- Positive and negative narrow transients.
- Percussive material.
- Dense stereo music.
- Independent left and right channel content.
- Files shorter than 256 frames.
- A 181-second recording.
- AIFF speech.
- AAC/M4A and FLAC sources.
- Cache encode/decode round trips.
- Checksum corruption rejection.
- SQLite reopening.
- Source-mtime invalidation.
- Exact selected-range frame count and stereo WAV export.
- Native `NSFilePromiseProvider` fulfillment.

The macOS target is also built through Xcode with strict Swift concurrency
checking and exercised with a runtime smoke launch.

## 14. Main implementation files

| File | Responsibility |
|---|---|
| `macos/WaveSearch/WaveSearch/AudioAnalysis.swift` | Waveform model types, sequential PCM readers, bounded sparse overview. |
| `macos/WaveSearch/WaveSearch/ZigWaveformAnalysis.swift` | Streams PCM through the libwavesearch analyzer; WVT3 tier serialization and decoding. |
| `macos/WaveSearch/WaveSearch/AudioAnalysisRepository.swift` | Staged publication, tier lookup, in-flight coalescing, admission/drain, atomic persistence. |
| `macos/WaveSearch/WaveSearch/BackgroundRefinementCoordinator.swift` | Resumable one-file universal backfill and pause policy. |
| `macos/WaveSearch/WaveSearch/WaveformSignposts.swift` | Points-of-Interest latency and queue instrumentation. |
| `macos/WaveSearch/WaveSearch/WaveformView.swift` | Canvas rendering, playhead, selection display, AppKit pointer and drag session. |
| `macos/WaveSearch/WaveSearch/AudioClipExport.swift` | Original-file URLs, persistent whole-file copies, and selected-range PCM24 WAV rendering. |
| `macos/WaveSearch/WaveSearch/PlayerPanel.swift` | Native transport control, progress timer, staged publication, LUFS gain, panel integration. |
| `core/include/wavesearch.h` | Public opaque waveform-cache C ABI. |
| `core/src/main_c.zig` | C ABI validation and error translation. |
| `core/src/catalog_waveforms.zig` | Schema-v10 two-tier cache, work/failure state and budget/LRU. Schema, migration and integrity remain in `db_migrations.zig` and `catalog_backup.zig`. |

## 15. Current limitations

- The complete track is always fitted; sample-level zoom editing is not offered.
- Only the first two channels are drawn.
- Selection has no draggable edge handles or numeric time fields.
- Selection is temporary and is not restored after changing files or relaunching.
- Selected-range loops use a UI timer and can overshoot or introduce a gap;
  whole-source loops use native playback. Cold-drive first-audio latency has not
  been established by the generated-fixture check.
- Partial selections in Copy mode export as PCM24 WAV; whole-file copies preserve
  the source container. Keep-in-place drags supply the full original file.
- Loudness protection uses sample peak rather than oversampled true peak.
- Rendering uses SwiftUI Canvas rather than a custom Metal waveform renderer.

For actual editor timeline acceptance and optional clip-reference assessment,
see [the interoperability matrix](EDITOR_IMPORT_ACCEPTANCE.md).
