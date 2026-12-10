#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Honors WS_CORE_LIBRARY/WS_CORE_HEADERS; see build-swift-checks.sh.
CHECKS="$(bash scripts/build-swift-checks.sh)"
"$CHECKS" preview-inspection "$@"
