#!/bin/bash
# Build and package the Linux Qt 6 desktop app + checksums into dist/.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-0.0.1}"
ARCH="$(uname -m)"
ZIG="${ZIG:-zig}"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/wavesearch-linux-pkg.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

echo "▶ Building libwavesearch ($ARCH)..."
(cd core && "$ZIG" build lib -Doptimize=safe)

echo "▶ Building Qt 6 desktop app..."
cmake -S desktop -B "$BUILD_DIR/cmake" -DCMAKE_BUILD_TYPE=Release \
    -DWAVESEARCH_CORE_LIBRARY="$ROOT/core/zig-out/lib/libwavesearch.a"
cmake --build "$BUILD_DIR/cmake" --parallel
ctest --test-dir "$BUILD_DIR/cmake" --output-on-failure

STAGE="$BUILD_DIR/WaveSearch-$VERSION-linux-$ARCH"
mkdir -p "$STAGE/bin" "$STAGE/share/applications"
cp "$BUILD_DIR/cmake/WaveSearch" "$STAGE/bin/WaveSearch"
cp LICENSE THIRD_PARTY_NOTICES.md "$STAGE/"
cat > "$STAGE/share/applications/wavesearch.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=WaveSearch
Comment=Fast sound effects library search and auditioning
Exec=WaveSearch
Categories=AudioVideo;Audio;
Terminal=false
EOF

OUT_DIR="$ROOT/dist/WaveSearch-$VERSION-linux-$ARCH"
mkdir -p "$OUT_DIR"
ARCHIVE="$OUT_DIR/WaveSearch-$VERSION-linux-$ARCH.tar.gz"
tar -czf "$ARCHIVE" -C "$BUILD_DIR" "WaveSearch-$VERSION-linux-$ARCH"
(cd "$OUT_DIR" && sha256sum "$(basename "$ARCHIVE")" > SHA256SUMS)
echo "✅ Packaged $ARCHIVE"
