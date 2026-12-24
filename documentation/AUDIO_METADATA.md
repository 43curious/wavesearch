# Indexed audio metadata

Issue [#2](https://github.com/43curious/wavesearch/issues/2) moves WAV metadata
discovery to a bounded sparse walk in every scan mode and caches validated
technical metadata for browsing. Schema 16 adds `files.description`, a third
Unicode FTS column, and the nullable `file_audio_metadata` table. Existing C
results and function signatures retain their layouts.

## Discovery and text

The scanner shares one source descriptor and a 64 KiB prefix across metadata,
header validation and hashing. It seeks over PCM and unknown chunks, including
odd-byte padding, rather than reading a 2 MiB PCM prefix for normal discovery.
Fast scans read at most 256 KiB of recognized metadata payload; normal/deep scans
allow 2 MiB. There is a separate 65,536-chunk ceiling (at most 512 KiB of chunk
headers). Technical-header discovery also has a bounded positional-read count.
Cancellation is checked between chunks and source reads. Hash policy, complete
move-proof reads, and atomic snapshot publication remain independent of these
metadata budgets.

The parser handles RIFF/RIFX/RF64 WAV `bext`, `iXML`, `_PMX`, and `LIST/INFO`
chunks before or after PCM. Sony Wave64 (`.w64`) files use the same chunk
readers: their GUID chunk IDs map back to the RIFF FOURCCs, with 64-bit sizes
and 8-byte alignment (`core/src/wave64.zig`). One chunk walker
(`core/src/wav_chunks.zig`) serves both this parser and the PCM decoder; a scan
walks each WAV's chunks once and reads the technical header from the `fmt `
and `data` chunks that walk found, walking again only when it stopped early.
BWF description, originator,
originator reference and coding history are searchable; origination date/time
and the binary time-reference/version/UMID data are not, and an originator
reference that is only a machine value (the same rule as XML below) is skipped.
`iXML`/XMP character data preserves valid UTF-8, including numeric entities and
CDATA. Tag names, namespace declarations, unrecognized attributes, comments,
declarations and external entity content are excluded. Unknown/private XML
element values remain searchable, except machine values in non-descriptive
elements: 8+ characters made only of digits, hex letters and separators
(UUIDs, timecodes, dates, sample counts) stay out of search text. There is no
DTD expansion or external-resource access, and nesting is capped at 32 levels.
This is a bounded text extractor, not a validating XML implementation. Invalid
UTF-8 bytes separate words. BOM-identified UTF-16LE/BE XML is decoded before
markup extraction, including surrogate pairs; malformed/odd code units make that
payload limited without indexing its markup. UTF-32 and other declared encodings
are not transcoded. Byte order follows [XML's BOM rules](https://www.w3.org/TR/xml/#sec-guessing);
this remains a text extractor rather than an encoding-declaration validator.
UTF-16 conversion checks cancellation periodically and uses scratch space
proportional to the already budgeted payload (UTF-8 output is at most 1.5 times
its UTF-16 byte length). Payload/read ceilings and DTD/entity restrictions stay
in force.

BWF description, LIST `INAM`/`ICMT`/`ISBJ`/`IKEY`, and XML
`DESCRIPTION`/`BWF_DESCRIPTION`/`NOTE`/`NOTES`/`COMMENT`/`TITLE`/`SUBJECT`/`KEYWORDS`
also populate the separate descriptive field (including descendants and
namespace-qualified tags). All extracted text remains in general search text.
The same curated descriptive local names, plus `LOGCOMMENT`, are recognized in
quoted attribute values, including self-closing RDF nodes and UTF-16 payloads.
Namespace prefixes do not change that field recognition; namespace declarations
and unrelated attributes remain excluded. Entity decoding follows the same
bounded character-data rules, without external expansion. Malformed attribute
syntax marks the result limited while later readable elements remain usable.
This handles RDF's [property attribute form](https://www.w3.org/TR/REC-rdf-syntax/#section-Syntax-property-attributes)
and Adobe's [Dynamic Media log comments](https://developer.adobe.com/xmp/docs/xmp-namespaces/xmp-dm/);
it does not validate XML namespace bindings or the complete XMP data model.
The third FTS column has BM25 weight 2 alongside general text/name weights 1.
Exact filenames and filename prefixes retain the existing higher ranking classes.
This is a modest field preference, not held-out real-library relevance evidence.

Field interpretation follows the [EBU BWF specification](https://tech.ebu.ch/publications/tech3285/)
and Gallery's [iXML object examples](https://www.gallery.co.uk/ixml/iXML_Example.html).
Metadata-limit/truncation state is observable through the C API; a malformed
metadata block does not prevent filename indexing. Metadata-walk/hash I/O errors
and cancellation still abort publication. Budgets may omit later metadata, so a
limited result must not be represented as a complete description.

## Technical cache and lifecycle

The core reuses canonical validated WAV/RF64/Wave64/AIFF/AIFC headers for channel count,
sample rate, valid bit depth, PCM/float encoding and duration. It does not decode
sample data to obtain these fields. Unsupported encodings, invalid headers and
unknown values remain NULL; there are no invented sample rates or channel counts.
Unsupported formats can still use the host's bounded AVFoundation fallback.

Compressed files get duration and technical headers from a few bounded reads,
also without decoding: FLAC `STREAMINFO`; Ogg Vorbis/Opus identification
headers plus the granule of the final page (searched within the last 65,307
bytes; Opus subtracts pre-skip at 48 kHz); MP4/M4A `mdhd` and the first
`stsd` audio sample entry of the first `soun` track; and MP3 Xing/Info or VBRI
frame counts, otherwise constant-bitrate arithmetic up to any ID3v1 footer. MP3
frame sync is trusted only for `.mp3` paths or after an ID3v2 tag, and needs a
second consistent frame header. Bit depth is recorded only for lossless codecs
(FLAC, ALAC, PCM); lossy formats keep it NULL. Unrecognized headers leave
duration 0 and fields NULL.

The macOS metadata worker stats a source before/after lookup, compares catalog
hash/size/mtime with that signature, and uses complete known technical fields
without opening AVAudioFile. A mismatched or missing record falls back to native
inspection. Existing admission/drain, 32-worker ceiling and 256-entry memory
cache remain in force. Stats themselves are still filesystem work; this change
avoids repeated source-header inspection, not all source access.

Source hash/size/mtime updates invalidate persisted technical metadata and
descriptive text. Successful scans replace them in the same transaction as the
rest of the folder snapshot. Verified moves preserve file IDs and publish fresh
metadata for the new path; root reconnects retain metadata for unchanged sources.
Unchanged-file size/mtime reuse remains a heuristic; use Deep Re-index to detect
edits deliberately preserving both stats.

Migration retains existing IDs, search text and analysis, rebuilds the Unicode
and trigram indexes once, and initially leaves technical records absent. The next scan refreshes
each legacy row once even if its stats match, then resumes unchanged-file reuse.
No audio files are opened during migration. Older binaries reject schema 16;
keep a compatible backup. Backup/restore and integrity checks include the new
table, columns and invalidation triggers.

`WS_CAP_FILE_METADATA` advertises `ws_file_metadata_v1`. It copies a versioned
64-byte `WSFileMetadata` with a known-fields mask, limit flag and source identity.
The lookup performs catalog I/O only: 1 found, 0 unavailable, -1 error, unchanged
output on 0/-1. Unknown fields have no mask bit and a zero output value. The
limit flag concerns descriptive discovery independently of known technical
fields. See [C API ownership and lifecycle](C_API.md).

## Validation and measurements

Core fixtures cover metadata before/after 20 MiB PCM, unknown/odd chunks,
multilingual values, XML entities/CDATA/private fields, excluded markup/binary
noise, bounded nesting/payloads, cancellation, unknown formats, source changes,
schema-15 migration, C output/layout compatibility and description ranking.
The bounded audio mutation campaign exercises prefix/sparse WAV and compressed
metadata readers, including ID3 Unicode and continued Ogg comment packets.
Existing lexical and hybrid quality fixtures remain at nDCG@10 1.0;
these are controlled synthetic judgments, not real-library acceptance.

The focused 20 MiB WAV fixture reads 866 bytes for sparse metadata, versus
2,097,152 bytes for the old prefix reader (which misses the tail description).
Hashing is excluded from that comparison. A paired run on 2026-10-19 compared
commit `65872e3` with schema 16 using the same generated benchmark driver:

| 32 generated WAVs, normal scan | Before | Schema 16 |
| --- | ---: | ---: |
| Initial scan | 53.909 ms | 48.735 ms |
| Changed-mtime scan | 69.082 ms | 66.043 ms |
| Unchanged scan | 23.462 ms | 19.752 ms |
| Initial/changed reader bytes | 69,206,272 | 4,196,576 |
| Unchanged reader bytes | 0 | 0 |
| Logical catalog bytes | 966,656 | 983,040 |
| Process peak RSS | 33,275,904 | 29,999,104 |

This single warm pair uses zero PCM and tail XML on internal storage, with no
models, inference or UI publication. Read counters include shared prefixes,
metadata, technical headers and normal sampled hashes; they are not physical
disk-I/O counters. The 94% reader-byte reduction does not establish representative
real-library latency, cold/removable-storage performance or percentile results.

Reproduce with disposable paths (count is capped at 256):

```bash
make check-core
make check-linux                # Compile only; native Linux execution still needed
make check
cd core
zig build optimization-bench -Doptimize=safe -- metadata-scan /tmp/ws-metadata.sqlite 32
```

The Swift watcher check also exercises real indexed metadata, proves zero native
inspections for a catalog hit, forces fallback after a physical source change,
and resumes catalog use after re-indexing. `make check` now passes the app build,
core, headless and native window/Settings checks in this host's desktop session.
Earlier Xcode/audio-service failures are recorded in
[host capability validation](CI.md#local-reproduction).
Native Linux execution and real-library browsing latency remain unverified; the
[real-library acceptance task](REAL_LIBRARY_ACCEPTANCE.md) is deferred until Jon
provides a corpus.

## Compressed descriptions and UCS categories (schema 17)

MP3 ID3v2.2/2.3/2.4 text frames and comments support ISO-8859-1, UTF-16 with BOM,
UTF-16BE and UTF-8. FLAC Vorbis-comment blocks and Ogg Vorbis/Opus comment packets
use UTF-8. Duplicate fields contribute all values. These are bounded metadata
extractors, not audio decoders or complete container validators (Ogg CRCs are
not verified). M4A `moov/udta/meta/ilst` text atoms are read without touching
`mdat`; compressed/encrypted ID3 frames and compressed v2.2 tags are not
extracted. ID3v2.3/2.4 grouping identifiers are skipped
before decoding text. For v2.4, optional synchsafe data-length indicators must
match the actual encoded text payload after format prefixes and unsynchronisation
are removed, before character transcoding. Frame/tag-level v2.4 unsynchronisation
applies before those prefixes are interpreted, while traversal retains each
physical frame length. Declared
DLI values never become allocation sizes. Missing/invalid prefixes or mismatched
lengths are malformed; unsupported format flags remain limited and do not stop
later supported frames from being read. Unsupported ID3 representations
set the existing metadata-limit flag; missing tags leave fields unknown.

For whole-tag unsynchronisation in ID3v2.2/2.3, the parser reads the physical tag
body within the metadata budget, removes inserted bytes in place, and parses
frame sizes against the recovered body. This path may read embedded artwork as
part of the tag body. It skips oversized tags with a metadata-limit flag.
Per-frame limits still apply, and tags without whole-tag unsynchronisation
continue to skip artwork by length. [ID3v2.2 specification](https://id3.org/id3v2-00),
[ID3v2.3 specification](https://id3.org/id3v2.3.0).

MP3 files without an ID3v2 header also support the fixed 128-byte ID3v1/1.1
footer. Title/comment populate descriptions; artist/album join general search
text. Fields stop at NUL padding, trim spaces and decode as Latin-1 (legacy
tags have no encoding declaration). Track/genre bytes and year are not indexed.
ID3v2 remains authoritative whenever its header is present, including limited
or malformed tags; stale trailing tags do not supplement it. Other filename
formats never use this footer fallback. Discovery reads only a 10-byte prefix
and 128-byte footer without traversing audio; the footer consumes the text
budget and cancellation/errors follow the existing reader contract.

Payload budgets remain 256 KiB/2 MiB for fast/normal and deep scans. Individual
text fields are capped at 64 KiB and ID3 frames/FLAC blocks/comment counts at
4,096. ID3 APIC and FLAC picture blocks are skipped by length. FLAC comments
inspect at most 128 bytes of each field name before skipping base64 artwork;
large ignored values do not consume the text budget. Ogg reassembles at most
one budget-sized packet across up to 1,024 sequential pages of one logical
stream. A comment packet exceeding that budget is limited rather than loaded
fully. Malformed lengths never become allocations proportional to declared
sizes, and cancellation/I/O errors still abort publication.

Descriptive fields are TITLE, DESCRIPTION, COMMENT, KEYWORDS, SUBJECT, NOTES and
FXNAME. Other searchable fields are ARTIST, ALBUM, GENRE, CATEGORY, SUBCATEGORY,
CATID, DESIGNER, LIBRARY, VENDOR, SOURCE, LOCATION, RECORDIST, MANUFACTURER,
MICROPHONE, CREATORID, SOURCEID and USERCATEGORY. Vorbis and ID3 TXXX keys accept
case-insensitive `SM_`, `ASWG_` or namespace prefixes. This supports explicit
Soundminer/ASWG-style text carried in these standard containers; it does not
claim to parse proprietary Soundminer binary metadata. WAV XML also recognizes
FXNAME/ASWG_FXNAME/SM_DESCRIPTION as descriptive values.

The bundled UCS 8.2.1 table is an exact allowlist. Only the filename's initial
CatID, ending at `_` or the optional `-UserCategory` before `_`, establishes a
structured category. The prefix matches case-insensitively (`airblow_` and
`AIRBLOW_` both mean `AIRBlow`), except bare all-caps IDs such as `TEST`, `MIX`
or `RAIN`, which are common filename words and must match exactly. `cat:`
filters ignore case. Arbitrary CATEGORY/CATID tag text remains searchable and
does not override filename classification. Unknown/misspelled IDs stay NULL;
filenames and source media are never rewritten. Recognized English category
and subcategory text joins the descriptive search field with its existing
weight 2; exact names retain priority. Taxonomy indices and provenance are
recorded in [the data notes](../core/src/data/README.md).

The native UCS Categories menu lists categories actually indexed in the selected
library (or all libraries), with per-subcategory counts. Choosing one inserts
`cat:AIRBlow`, for example. This can be combined with text and duration filters;
contradictory or unknown CatIDs match nothing. Filters apply inside SQL before
lexical/vector top-k limits. Acoustic example searches retain their own mode.
`WS_CAP_UCS_CATEGORIES` exposes catalog-only facet and per-file APIs; no original
C result layouts change. See [the C contract](C_API.md).

Schema 17 adds a nullable integer category and its index, plus a metadata
extraction-version column. Older records refresh once on scan, including their
category and compressed descriptions; unchanged-file reuse resumes afterward.
Migration opens no sources, retains analysis/IDs, and supports schema-16 backups.
Category rows count missing sources until their library is reconciled.
Extraction version 3 refreshes pre-ID3v1 records once on their next scan without
changing the database schema or discarding existing analysis. Later unchanged
scans resume metadata reuse. Extraction version 4 similarly refreshes older XML
records once to recover UTF-16 descriptions. Existing source IDs and analysis
remain available. Extraction version 5 refreshes previously skipped grouped/DLI
ID3 text on the next scan, retaining the same identity and analysis rules.
Extraction version 6 refreshes older rows once to recover descriptive XML
attributes and `LOGCOMMENT` values. This also retains IDs and existing analysis,
without changing the schema or source audio. Extraction version 7 refreshes
older rows once to recover whole-tag unsynchronised ID3v2.2/2.3 descriptions.
Extraction version 8 refreshes older rows once to add compressed durations and
technical headers and to drop XML machine values from search text. Version 9
refreshes them once more to classify lowercase or uppercase UCS filename
prefixes, version 10 to drop BWF origination dates/times and numeric
originator references from search text, and version 11 to refresh `search_text`
and `duration_ms` on unchanged files that were previously stamped without
updating those derived columns (preserving IDs and source-bound analysis; later
unchanged scans resume row reuse).

Fixtures cover 6 MiB artwork preceding text, duplicate/missing/malformed fields,
Unicode/UTF-16, Ogg page continuation, cancellation, vendor keys, recognized and
unknown IDs, migration, C outputs, and combined lexical/vector facets. Direct
metadata reads were 132 bytes for a 6,291,588-byte MP3 and 304 bytes for a
6,291,603-byte FLAC, excluding shared prefixes and hashing. The four-file
synthetic catalog occupied 999,424 logical bytes before optional analysis;
this is a whole-catalog cost, not a per-file or real-library estimate.
The existing 26-query lexical and 24-query hybrid judgments remain separate
controlled relevance checks; real-library held-out UCS judgments and cold/removable
storage acceptance remain outstanding.

Specifications: [ID3v2.3](https://id3.org/id3v2.3.0),
[ID3v1/1.1 footer layout](https://id3.org/ID3v1),
[ID3v2.4 structure](https://id3.org/id3v2.4.0-structure),
[ID3v2.4 frames](https://id3.org/id3v2.4.0-frames), and
[Xiph Vorbis comments](https://xiph.org/vorbis/doc/v-comment.html).

## Editing metadata

**Edit Metadata…** is the only feature that changes source files, and only after
the user confirms it. `wav_edit.zig` writes these places in little-endian RIFF
and RF64 files:

| Field | iXML | Other |
| --- | --- | --- |
| Description | `USER/DESCRIPTION`, `BEXT/BWF_DESCRIPTION` when present | `bext` description (first 256 bytes), `ICMT` |
| FX name | `USER/FXNAME`, `ASWG/fxName` | `INAM` |
| UCS category | `USER/CATID`, `CATEGORY`, `SUBCATEGORY` and their `ASWG` names | |
| Keywords | `USER/KEYWORDS` | `IKEY` |
| Notes, library | `USER/NOTES`, `USER/LIBRARY` and `ASWG` | |
| Creator, source | `ASWG/creatorId`, `ASWG/sourceId` and `USER` | |

`LIST INFO` entries are updated only where the file already has them. A file
without `bext` gains one when its description is set.

New chunks are appended and flushed first. The container size then takes them in,
and only afterwards are the replaced chunks renamed to `JUNK`. Audio keeps its
position and bytes, and an interruption leaves a readable file. Repeated edits
therefore leave a few kilobytes of `JUNK` behind. AIFF, Wave64, RIFX and
compressed files are refused, as are files with bytes after their container,
UTF-16 or malformed iXML, and files that no longer match their indexed identity.
There is no undo; keep backups of irreplaceable recordings.

`file_edit.zig` updates the catalog row in the same step. The file keeps its ID,
favourites, tags, embeddings, fingerprint and waveform. A UCS rename
(`CatID_FXName_CreatorID_SourceID`) stays in the same folder, never replaces
another file, and takes the parts that have no metadata from the present name.
Projects that refer to a renamed file by path must be relinked in their editor.
