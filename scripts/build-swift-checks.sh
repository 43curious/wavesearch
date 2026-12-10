#!/bin/bash
# Build the headless Swift check executable (app sources plus the checks in
# Tools/HeadlessChecks.swift) once and print its path. Builds are cached by the
# hash of their inputs, so scripts run in sequence or in parallel share one.
# WS_SWIFT_CHECKS names a prebuilt executable to use instead.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${WS_SWIFT_CHECKS:-}" ]]; then
    echo "$WS_SWIFT_CHECKS"
    exit 0
fi
KIT="macos/WaveSearch/WaveSearch/WaveSearchKit.xcframework/macos-arm64_x86_64"
CORE_LIBRARY="${WS_CORE_LIBRARY:-$KIT/libwavesearch.a}"
CORE_HEADERS="${WS_CORE_HEADERS:-$KIT/Headers}"
if [[ -n "${WS_CORE_LIBRARY:-}" && -z "${WS_CORE_HEADERS:-}" ]]; then CORE_HEADERS="$PWD/core/include"; fi
SOURCES=()
for file in macos/WaveSearch/WaveSearch/*.swift; do
    [[ "$file" == */WaveSearchApp.swift ]] || SOURCES+=("$file")
done
CHECKS=(
    macos/WaveSearch/Tools/HeadlessChecks.swift
    macos/WaveSearch/Tools/AppStoreLifecycleCheck.swift
    macos/WaveSearch/Tools/PreviewPlaybackFixture.swift
    macos/WaveSearch/Tools/CLAPInstallerCheck.swift
    macos/WaveSearch/Tools/LibraryWatchCheck.swift
    macos/WaveSearch/Tools/PreviewInspectionCheck.swift
)
KEY="$( { swiftc --version 2>&1; cat "$0" "${SOURCES[@]}" "${CHECKS[@]}" "$CORE_LIBRARY" "$CORE_HEADERS"/*.h; } | shasum -a 256 | cut -c1-16)"
CACHE="${TMPDIR:-/tmp}/wavesearch-swift-checks"
OUTPUT="$CACHE/$KEY/checks"
if [[ ! -x "$OUTPUT" ]]; then
    mkdir -p "$CACHE"
    BUILD="$(mktemp -d "$CACHE/build.XXXXXX")"
    trap 'rm -rf "$BUILD"' EXIT
    # Deprecations stay warnings here: test-swift-build enforces them for the
    # product sources, and SDK updates should not block runtime checks.
    swiftc -parse-as-library -swift-version 5 -default-isolation MainActor \
        -strict-concurrency=complete -warnings-as-errors -Wwarning DeprecatedDeclaration \
        -I "$CORE_HEADERS" "$CORE_LIBRARY" -framework IOKit \
        "${SOURCES[@]}" "${CHECKS[@]}" -o "$BUILD/checks" >&2
    # Renaming the file is atomic, so a concurrent build of the same inputs
    # finishing first is harmless. Builds unused for an hour are removed.
    mkdir -p "$CACHE/$KEY"
    mv -f "$BUILD/checks" "$OUTPUT"
    find "$CACHE" -mindepth 1 -maxdepth 1 -type d ! -name "$KEY" -mmin +60 -exec rm -rf {} +
fi
echo "$OUTPUT"
