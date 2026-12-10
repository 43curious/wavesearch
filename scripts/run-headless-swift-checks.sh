#!/bin/bash
# Run the independent headless Swift compilation and runtime checks in parallel,
# buffering each script's output so logs remain readable in deterministic order.
set -euo pipefail
cd "$(dirname "$0")/.."

LOGS="$(mktemp -d "${TMPDIR:-/tmp}/wavesearch-runtime-logs.XXXXXX")"
trap 'rm -rf "$LOGS"' EXIT
# Build the shared check executable once before the scripts run in parallel.
WS_SWIFT_CHECKS="$(bash scripts/build-swift-checks.sh)"
export WS_SWIFT_CHECKS

SCRIPTS=(
    scripts/test-swift-build.sh
    scripts/test-localization.sh
    scripts/test-preview-inspection.sh
    scripts/test-refinement-policy.sh
    scripts/test-clap-installer.sh
    scripts/test-library-watching.sh
    scripts/test-app-lifecycle.sh
)

PIDS=()
for i in "${!SCRIPTS[@]}"; do
    bash "${SCRIPTS[$i]}" >"$LOGS/$i.log" 2>&1 &
    PIDS+=("$!")
done

FAILED=0
for i in "${!SCRIPTS[@]}"; do
    if wait "${PIDS[$i]}"; then
        echo "=== PASS: ${SCRIPTS[$i]} ==="
        cat "$LOGS/$i.log"
    else
        echo "=== FAIL: ${SCRIPTS[$i]} ===" >&2
        cat "$LOGS/$i.log" >&2
        FAILED=1
    fi
done

exit "$FAILED"
