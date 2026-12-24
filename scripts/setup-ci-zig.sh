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

checksum="$(tr -d '\r' < "$checksums_file" | awk -v v="$version" -v p="$platform" '$1 == v && $2 == p { print tolower($3); exit }')"
if [ -z "$checksum" ]; then
    echo "No pinned SHA-256 for Zig $version $platform in .zig-checksums" >&2
    exit 1
fi

name="zig-$platform-$version.$ext"
archive="$RUNNER_TEMP/$name"
cache_dir="${WS_ZIG_CACHE_DIR:-}"
cached_archive="$cache_dir/$name"

# Only the repo-pinned digest is trusted, so neither a mutable cache nor a
# mirror can supply a different compiler.
if [ -n "$cache_dir" ] && [ -f "$cached_archive" ] && verify_sha256 "$checksum" "$cached_archive"; then
    archive="$cached_archive"
else
    # Community mirrors from https://ziglang.org/download/community-mirrors.txt.
    # ziglang.org has no uptime guarantee and asks automation to prefer them.
    downloaded=0
    for base in https://pkg.earth/zig https://pkg.hexops.org/zig https://zig.linus.dev/zig \
        https://zig.squirl.dev "https://ziglang.org/download/$version"; do
        echo "Downloading $base/$name"
        if curl --fail --silent --show-error --location --connect-timeout 10 --max-time 240 \
            --speed-limit 100000 --speed-time 20 --proto '=https' --tlsv1.2 "$base/$name" -o "$archive" &&
            verify_sha256 "$checksum" "$archive"; then
            downloaded=1
            break
        fi
    done
    if [ "$downloaded" -eq 0 ]; then
        echo "No source provided a verified Zig $version archive" >&2
        exit 1
    fi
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
