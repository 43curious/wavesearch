#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/wavesearch-lifecycle.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
cd "$ROOT"
swiftc -swift-version 5 -default-isolation MainActor \
    macos/WaveSearch/WaveSearch/LatestRequestWorker.swift \
    macos/WaveSearch/Tools/LatestRequestWorkerCheck.swift -o "$BUILD/worker-check"
"$BUILD/worker-check"
# Point WS_CORE_LIBRARY/WS_CORE_HEADERS at a freshly built native library when
# validating core changes; see build-swift-checks.sh.
CHECKS="$(bash scripts/build-swift-checks.sh)"
"$CHECKS" lifecycle "$@"
