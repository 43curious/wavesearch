#!/bin/bash
# Shared CI setup: use only the checkout's exact, checksum-verified toolchain.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?GitHub Actions RUNNER_TEMP is required}"
: "${GITHUB_PATH:?GitHub Actions GITHUB_PATH is required}"
: "${GITHUB_ENV:?GitHub Actions GITHUB_ENV is required}"
version="$(cat .zig-version)"
ext=tar.xz
exe=zig
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) platform=x86_64-linux ;;
    Linux/aarch64) platform=aarch64-linux ;;
    Darwin/arm64) platform=aarch64-macos ;;
    Darwin/x86_64) platform=x86_64-macos ;;
    MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64) platform=x86_64-windows; ext=zip; exe=zig.exe ;;
    *) echo "Unsupported runner platform" >&2; exit 1 ;;
esac

verify_sha256() {
    python3 - "$1" "$2" <<'PY'
import hashlib, sys
expected, path = sys.argv[1].strip().lower(), sys.argv[2]
h = hashlib.sha256()
with open(path, "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
if h.hexdigest() != expected:
    raise SystemExit(f"SHA-256 mismatch for {path}")
PY
}

archive="$RUNNER_TEMP/zig.$ext"
cache_dir="${WS_ZIG_CACHE_DIR:-}"
cached_archive="$cache_dir/zig-$version-$platform.$ext"
cached_checksum="$cache_dir/zig-$version-$platform.sha256"

use_cached=0
if [ -n "$cache_dir" ] && [ -f "$cached_archive" ] && [ -f "$cached_checksum" ]; then
    checksum="$(cat "$cached_checksum")"
    if verify_sha256 "$checksum" "$cached_archive" >/dev/null 2>&1; then
        archive="$cached_archive"
        use_cached=1
    fi
fi

if [ "$use_cached" -eq 0 ]; then
    curl --fail --silent --show-error --location --retry 3 \
        https://ziglang.org/download/index.json -o "$RUNNER_TEMP/zig-index.json"
    python3 - "$version" "$platform" "$RUNNER_TEMP/zig-index.json" > "$RUNNER_TEMP/zig-release.txt" <<'PY'
import json, sys
with open(sys.argv[3]) as source:
    release = json.load(source)[sys.argv[1]][sys.argv[2]]
print(release["tarball"], release["shasum"])
PY
    read -r url checksum < "$RUNNER_TEMP/zig-release.txt"
    curl --fail --silent --show-error --location --retry 3 \
        "$url" -o "$archive"
    verify_sha256 "$checksum" "$archive"
    if [ -n "$cache_dir" ]; then
        mkdir -p "$cache_dir"
        cp "$archive" "$cached_archive"
        printf '%s\n' "$checksum" > "$cached_checksum"
    fi
fi

mkdir -p "$RUNNER_TEMP/wavesearch-zig"
if [ "$ext" = "zip" ]; then
    python3 - "$archive" "$RUNNER_TEMP/wavesearch-zig" <<'PY'
import os, sys, zipfile
archive_path, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(archive_path) as zf:
    for info in zf.infolist():
        parts = info.filename.split("/", 1)
        if len(parts) < 2 or not parts[1]:
            continue
        target = os.path.join(dest, parts[1])
        if info.is_dir():
            os.makedirs(target, exist_ok=True)
        else:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with zf.open(info) as src, open(target, "wb") as out:
                out.write(src.read())
PY
else
    tar -xJf "$archive" --strip-components=1 -C "$RUNNER_TEMP/wavesearch-zig"
fi
test "$("$RUNNER_TEMP/wavesearch-zig/$exe" version)" = "$version"
# Keep the verified executable even when native build scripts extend PATH.
echo "ZIG=$RUNNER_TEMP/wavesearch-zig/$exe" >> "$GITHUB_ENV"
echo "$RUNNER_TEMP/wavesearch-zig" >> "$GITHUB_PATH"
