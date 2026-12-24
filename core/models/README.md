# CLAP model backend

WaveSearch supports the pinned `muzaiten/clap-htsat-base-onnx` pack through a
dynamically loaded ONNX Runtime. Neither models nor ONNX Runtime are committed,
bundled, or downloaded automatically. Normal builds and tests need neither.

## Explicit installation

On a Mac, use **Settings → General → Optional semantic search**. In the Linux
and Windows app, use **Library → Semantic Search…** ([below](#linux-and-windows-app)).
Review the linked model/runtime terms, then choose **Agree and download**.
The native installer shows per-file download progress, verifies the same pinned
SHA-256 values as the CLI, and unpacks only the verified runtime archive.
It runs network, hashing, extraction and filesystem work off-main. Cancel waits
for actual work and staging cleanup; retry starts a fresh download rather than
resuming partial bytes. Startup only checks whether the installation exists.

Model files download directly from the pinned Hugging Face revision and runtime
files from Microsoft's pinned GitHub release. No audio is uploaded. The sandbox
has outgoing-network permission for this explicitly invoked flow. Allow 1.5 GB
of free disk space for staging. Intel Macs get ONNX Runtime 1.23.2, the last
release Microsoft built for them; Apple silicon gets 1.32.0.

Before staging a download or repair, the native installer checks the destination
volume for the advertised 1.5 GB (1,500,000,000-byte) free-space allowance. It
requests Foundation's [important-use volume capacity](https://developer.apple.com/documentation/foundation/urlresourcevalues/volumeavailablecapacityforimportantusage),
with ordinary available capacity as a fallback. A known lower value produces a
localized retry message before any artifact download or staging directory.
Existing valid installations are verified without this check. Unknown capacity
uses the normal checked-write path; the preflight does not reserve space, so
later write failures still clean staging and preserve the previous bundle.
The app's `PrivacyInfo.xcprivacy` declares the disk-space preflight purpose
using Apple's [E174.1 reason](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype).

**Verify or repair installation** first hashes existing model files, checks the
runtime, and skips downloads when valid. Native installs record the extracted
library's SHA-256 in `runtime.sha256`; CLI installs without this receipt check
runtime presence and defer compatibility validation to provider loading.
Repairs stage a full replacement on the destination filesystem, then atomically
exchange directories. The previous bundle is retained as
`wavesearch-clap.previous-<UUID>` beside the installation; remove it manually
when no longer needed. A failed download/verification leaves the old bundle
untouched. A process crash may leave a hidden `.wavesearch-clap-<UUID>` staging
directory; it is never discovered as an active model pack.

Provider loading continues to follow the background refinement policy; Fast
only leaves it unloaded. **Retry semantic provider** retries a failed load
without redownloading. Configuration through `WS_CLAP_MODEL_DIR` and
`WS_ORT_LIBRARY` still takes precedence over the default installation. Loading
failure is shown in Settings and lexical search remains usable. Shutdown cancels
and drains installation work before closing the core. Catalog/library recovery
does not own or delete installed model bundles.

For terminal installation, review and explicitly run:

```sh
./scripts/install-clap-model.sh
# macOS defaults to WaveSearch's sandbox container and is auto-discovered.
# Pass an explicit directory to use environment-variable configuration instead.
```

Supported pinned runtime platforms are macOS arm64/x86_64, Linux x86_64/aarch64,
and Windows x86_64/arm64. Downloads use a pinned Hugging Face commit and ONNX
Runtime 1.32.0 (1.23.2 on Intel Macs), verify hardcoded
SHA-256 values, stage on the destination filesystem, and atomically rename the
completed installation.

Native verification opens artifacts and runtime receipts nonblocking and checks
the opened target's type and size before reading. Regular-file symlinks remain
supported. Pipes, devices and directories cause verification to fail promptly.
A special file in an existing model bundle can be repaired through verified
staging and atomic replacement, which retains the old bundle.
Chunked hashing still enforces byte limits if a file grows after opening.
The privacy manifest declares app-container metadata access (`C617.1`) under
Apple's [file metadata API reasons](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype).

On 2026-12-24 the Intel runtime, run through Rosetta on an Apple silicon Mac,
indexed 24 ESC-50 clips with the real model and returned exactly the rankings of
the arm64 1.32.0 runtime for five English and Spanish queries. A physical Intel
Mac has not been tested.

### Linux and Windows app

**Library → Semantic Search…** shows the terms, downloads the same pinned files
over HTTPS, checks each SHA-256 while nothing else is in place, unpacks the
runtime with the system's `tar`, and renames the finished folder to
`wavesearch-clap` in the data directory. Closing the dialog leaves the download
running; quitting cancels it and removes its staging folder. **Verify or Repair**
hashes the model files and keeps a replaced installation as
`wavesearch-clap.previous-<UUID>`. The analysis thread, which holds the loaded
model, is stopped during installation. Linux needs the system's OpenSSL 3 for the
download. The app's `--self-check` installs, rejects and repairs a small stand-in
from local files, and checks that secure downloads are available in the package.

### Runtime download availability

The macOS Settings installer, the desktop installer and `scripts/install-clap-model.sh` pin
official **ONNX Runtime** release archives from Microsoft GitHub. The bridge asks
for C API version 23, which every runtime since 1.23 provides and which already
has every call it makes:

- macOS arm64: `onnxruntime-osx-arm64-1.32.0.tgz` (38,721,388 bytes)
- macOS x86_64: `onnxruntime-osx-x86_64-1.23.2.tgz` (11,676,322 bytes)
- Linux x86_64: `onnxruntime-linux-x64-1.32.0.tgz` (13,425,244 bytes)
- Linux aarch64: `onnxruntime-linux-aarch64-1.32.0.tgz` (11,167,120 bytes)
- Windows x86_64: `onnxruntime-win-x64-1.32.0.zip` (96,945,131 bytes)
- Windows arm64: `onnxruntime-win-arm64-1.32.0.zip` (97,544,700 bytes)

If GitHub releases are ever temporarily unavailable (as happened on 2026-12-06
with `v1.29.0`), Microsoft's official PyPI wheels for `onnxruntime==1.32.0`
provide an alternative source for manual `WS_ORT_LIBRARY` setup (for example
`onnxruntime-1.32.0-cp313-cp313-macosx_14_0_arm64.whl`, SHA-256
`27bf5dad46355a8a435c9c4e1556464d99ca834ea44e0f452909712068b8821b`, containing
`onnxruntime/capi/libonnxruntime.1.32.0.dylib`).

The current model/runtime disk sizes are approximately:

- `audio.onnx`: 285,177,239 bytes (272 MiB)
- `text.onnx`: 501,450,229 bytes (478 MiB)
- `tokenizer.json`: 3,558,642 bytes (3.4 MiB)
- ONNX Runtime macOS arm64 archive: 38,721,388 bytes (37 MiB)
- complete model pack: 790,186,924 bytes (about 754 MiB)

See `THIRD_PARTY_NOTICES.md` before installing.

`bash scripts/test-clap-installer.sh` from the repository root uses tiny local
fixtures and injected downloads; it never downloads models/runtime. It covers
absent/corrupt/partial artifacts, network failure and retry, cancellation/drain,
unsupported platforms, low-space rejection/retry and unknown-capacity handling,
regular symlinks, special-file rejection, atomic repair of model files and
runtime receipts with retained backups,
CLI pin compatibility,
and lexical search after a real provider-load failure. It is included in
`make check-macos-headless`. Like the lifecycle/policy/watcher scripts, it supports
`WS_CORE_LIBRARY` and `WS_CORE_HEADERS` overrides.

The fixture checks do not establish successful real-model download/inference,
desktop interaction, or runtime loading in a signed hardened release. That last
acceptance depends on the release configuration in
[#11](https://github.com/43curious/wavesearch/issues/11). Use `make check` for the
app build and desktop checks; headless/native validation scope is documented in
[the CI reference](../../documentation/CI.md). No library-validation bypass or
hardened-runtime exception is added by this installer.

The separate [Developer ID release policy](../../documentation/RELEASING.md)
disables library validation for the signed host process so it can load the
opt-in third-party runtime. It preserves sandboxing and Hardened Runtime;
models/runtime remain outside the default DMG. Real provider loading in that
signed distribution still requires acceptance on a supported Mac.

## Runtime contract

`manifest.json` must have `format_version=1`, `vector_dimension=512`, nonempty
model/checkpoint/feature revision fields, and exactly `audio.onnx`, `text.onnx`,
and `tokenizer.json` entries with byte size and lowercase SHA-256. WaveSearch
streams and verifies every artifact before parsing/loading it. The immutable DB
model identity hashes the model/checkpoint/revision and all artifact identities.

The macOS app auto-discovers the installer's default container location. For
custom locations or Linux hosts, set:

```sh
export WS_ORT_LIBRARY=/absolute/path/to/libonnxruntime.dylib # .so on Linux
export WS_CLAP_MODEL_DIR=/absolute/path/to/model
export WS_CLAP_THREADS=2 # optional; defaults to 2 in the app
```

The separately downloaded runtime is supported for local/developer and direct
distribution builds. It is not an App Store-compatible executable-code delivery
mechanism; an App Store release must bundle and sign ONNX Runtime with the app.
The published text model declares a fixed 77-token input although its graph
accepts any length. The core opens it from a private in-memory copy-on-write
mapping whose two declared lengths are left open, and pads queries to a multiple
of eight tokens; vectors stay bit-identical and the verified file is never
changed. A model laid out differently is opened as it is, with 77 tokens.

If configuration is absent, loading fails, or query inference fails, normal
lexical search remains available. After loading, existing pending files are
indexed resumably in the background. Long recordings use up to five uniformly
spaced 10-second CLAP windows (including start and end); individually normalized
window vectors are mean-pooled and normalized again. The pooling revision is
part of model identity, so older center-window embeddings are never mixed. The core decodes **WAV and uncompressed AIFF/AIFC**. Hosts with other decoders
can enable [host-decoded refinement](../../documentation/C_API.md#host-decoded-refinement),
which renders identical CLAP windows from their PCM; the macOS app does this
with AVFoundation for MP3, AAC, FLAC and other formats it can read. Without it,
or when the host cannot decode a file, other formats are recorded as failures;
there are no placeholder embeddings. Optional host decoders can also provide
finite interleaved PCM for search-by-example through the additive C ABI.

An opt-in [coverage experiment](../../documentation/SEMANTIC_COVERAGE_EXPERIMENT.md)
compares that baseline with bounded timestamped segments and energy-aware
selection. Experimental vectors stay outside persistent catalogs; the default
representation and its identity remain unchanged.

## C provider flow

- `ws_clap_load(runtime_library_path, model_dir, intra_op_threads)` verifies,
  loads, registers, and activates the pack.
- `ws_clap_index_pending(folder_id, max_files)` resumes pending WAV work in
  bounded batches; `-1` means all folders and `0` means no file limit.
- `ws_search` automatically runs hybrid text retrieval while loaded. A query
  with Spanish words is embedded as an English prompt (`spanish_prompts.zig`);
  English queries are embedded unchanged.
- `ws_clap_unload()` drains active query/audio references safely.
- `ws_semantic_status` reports embedded, pending, failed, and provider state.

The compiled audio and tokenizer implementation revisions are included in the
model identity, so preprocessing changes force a fresh semantic generation.
Only deterministic unsupported/corrupt audio failures are persisted; transient
I/O/runtime/database failures remain pending for retry. Schema 13 uses
[durable pending queues](../../documentation/REFINEMENT_QUEUES.md) across bounded
calls and reopen; registering a new model creates independent pending work.
