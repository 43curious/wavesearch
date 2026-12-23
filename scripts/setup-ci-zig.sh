#!/bin/bash
# Shared CI setup: use only the checkout's exact, checksum-verified toolchain.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?GitHub Actions RUNNER_TEMP is required}"
: "${GITHUB_PATH:?GitHub Actions GITHUB_PATH is required}"
: "${GITHUB_ENV:?GitHub Actions GITHUB_ENV is required}"
version="$(tr -d '\r\n' < .zig-version)"
checksums_file="${WS_ZIG_CHECKSUMS_FILE:-$PWD/.zig-checksums}"
ext=tar.xz
exe=zig
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) platform=x86_64-linux ;;
    Linux/aarch64|Linux/arm64) platform=aarch64-linux ;;
    Darwin/arm64) platform=aarch64-macos ;;
    Darwin/x86_64) platform=x86_64-macos ;;
    MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64) platform=x86_64-windows; ext=zip; exe=zig.exe ;;
    *) echo "Unsupported runner platform" >&2; exit 1 ;;
esac

verify_sha256() {
    python3 - "$1" "$2" <<'PY'
import hashlib, sys
expected, path = sys.argv[1].strip().lower(), sys.argv[2]
if len(expected) != 64 or any(c not in "0123456789abcdef" for c in expected):
    raise SystemExit(f"Invalid SHA-256 digest: {expected!r}")
h = hashlib.sha256()
with open(path, "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
if h.hexdigest() != expected:
    raise SystemExit(f"SHA-256 mismatch for {path}")
PY
}

pinned_checksum=""
if [ -f "$checksums_file" ]; then
    pinned_checksum="$(python3 - "$version" "$platform" "$checksums_file" <<'PY'
import sys
version, platform, path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) == 3 and parts[0] == version and parts[1] == platform:
            print(parts[2].lower())
            break
PY
)"
    pinned_checksum="$(printf '%s' "$pinned_checksum" | tr -d '\r')"
fi

archive="$RUNNER_TEMP/zig.$ext"
cache_dir="${WS_ZIG_CACHE_DIR:-}"
cached_archive="$cache_dir/zig-$version-$platform.$ext"

use_cached=0
# Never trust a checksum stored inside the mutable cache directory. A cached
# archive is only accepted when it matches the repo-pinned SHA-256 digest.
if [ -n "$cache_dir" ] && [ -n "$pinned_checksum" ] && [ -f "$cached_archive" ]; then
    if verify_sha256 "$pinned_checksum" "$cached_archive" >/dev/null 2>&1; then
        archive="$cached_archive"
        use_cached=1
    else
        echo "Cached Zig archive failed pinned SHA-256 verification; discarding." >&2
        rm -f "$cached_archive"
    fi
fi

if [ "$use_cached" -eq 0 ]; then
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 --max-time 300 --proto '=https' --tlsv1.2 \
        https://ziglang.org/download/index.json -o "$RUNNER_TEMP/zig-index.json"
    python3 - "$version" "$platform" "$RUNNER_TEMP/zig-index.json" > "$RUNNER_TEMP/zig-release.txt" <<'PY'
import json, sys
with open(sys.argv[3]) as source:
    release = json.load(source)[sys.argv[1]][sys.argv[2]]
print(release["tarball"], release["shasum"].lower())
PY
    read -r url checksum < "$RUNNER_TEMP/zig-release.txt"
    url="$(printf '%s' "$url" | tr -d '\r')"
    checksum="$(printf '%s' "$checksum" | tr -d '\r')"
    if [ -n "$pinned_checksum" ] && [ "$checksum" != "$pinned_checksum" ]; then
        echo "Upstream Zig index checksum does not match pinned .zig-checksums" >&2
        exit 1
    fi
    expected_checksum="${pinned_checksum:-$checksum}"
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 --max-time 300 --proto '=https' --tlsv1.2 \
        "$url" -o "$archive"
    verify_sha256 "$expected_checksum" "$archive"
    if [ -n "$cache_dir" ]; then
        mkdir -p "$cache_dir"
        cp "$archive" "$cached_archive"
    fi
fi

mkdir -p "$RUNNER_TEMP/wavesearch-zig"
if [ "$ext" = "zip" ]; then
    python3 - "$archive" "$RUNNER_TEMP/wavesearch-zig" <<'PY'
import os, sys, zipfile
archive_path, dest = sys.argv[1], sys.argv[2]
dest_real = os.path.realpath(dest)
with zipfile.ZipFile(archive_path) as zf:
    for info in zf.infolist():
        parts = info.filename.split("/", 1)
        if len(parts) < 2 or not parts[1]:
            continue
        target = os.path.realpath(os.path.join(dest_real, parts[1]))
        if target != dest_real and not target.startswith(dest_real + os.sep):
            raise SystemExit(f"Unsafe zip entry path: {info.filename}")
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
test "$("$RUNNER_TEMP/wavesearch-zig/$exe" version | tr -d '\r')" = "$version"
# Keep the verified executable even when native build scripts extend PATH.
echo "ZIG=$RUNNER_TEMP/wavesearch-zig/$exe" >> "$GITHUB_ENV"
echo "$RUNNER_TEMP/wavesearch-zig" >> "$GITHUB_PATH"
