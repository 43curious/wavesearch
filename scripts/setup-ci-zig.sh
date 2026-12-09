#!/bin/bash
# Shared CI setup: use only the checkout's exact, checksum-verified toolchain.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?GitHub Actions RUNNER_TEMP is required}"
: "${GITHUB_PATH:?GitHub Actions GITHUB_PATH is required}"
: "${GITHUB_ENV:?GitHub Actions GITHUB_ENV is required}"
version="$(cat .zig-version)"
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) platform=x86_64-linux ;;
    Darwin/arm64) platform=aarch64-macos ;;
    Darwin/x86_64) platform=x86_64-macos ;;
    *) echo "Unsupported runner platform" >&2; exit 1 ;;
esac
archive="$RUNNER_TEMP/zig.tar.xz"
cache_dir="${WS_ZIG_CACHE_DIR:-}"
cached_archive="$cache_dir/zig-$version-$platform.tar.xz"
cached_checksum="$cache_dir/zig-$version-$platform.sha256"

use_cached=0
if [ -n "$cache_dir" ] && [ -f "$cached_archive" ] && [ -f "$cached_checksum" ]; then
    checksum="$(cat "$cached_checksum")"
    if echo "$checksum  $cached_archive" | shasum -a 256 --check >/dev/null 2>&1; then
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
    echo "$checksum  $archive" | shasum -a 256 --check
    if [ -n "$cache_dir" ]; then
        mkdir -p "$cache_dir"
        cp "$archive" "$cached_archive"
        printf '%s\n' "$checksum" > "$cached_checksum"
    fi
fi

mkdir -p "$RUNNER_TEMP/wavesearch-zig"
tar -xJf "$archive" --strip-components=1 -C "$RUNNER_TEMP/wavesearch-zig"
test "$("$RUNNER_TEMP/wavesearch-zig/zig" version)" = "$version"
# Keep the verified executable even when native build scripts extend PATH.
echo "ZIG=$RUNNER_TEMP/wavesearch-zig/zig" >> "$GITHUB_ENV"
echo "$RUNNER_TEMP/wavesearch-zig" >> "$GITHUB_PATH"
