#!/bin/sh
set -eu

# Explicit, opt-in CLI installer. The native Settings installer uses the same
# pinned artifacts; normal builds and tests never download models or runtimes.
if [ "$#" -gt 1 ]; then
    echo "Usage: $0 [INSTALL_PARENT_DIRECTORY]" >&2
    echo "Downloads about 800 MB and installs an additional ONNX Runtime archive." >&2
    exit 2
fi

UNAME_S=$(uname -s)
UNAME_M=$(uname -m)

if [ "$#" -eq 1 ]; then
    DEST=$1
elif [ "$UNAME_S" = Darwin ]; then
    # WaveSearch is sandboxed; its writable/readable Application Support lives
    # inside the app container. The app auto-discovers this default location.
    DEST="$HOME/Library/Containers/eus.castro.wavesearch/Data/Library/Application Support/WaveSearch"
elif [ -n "${LOCALAPPDATA:-}" ]; then
    DEST="$LOCALAPPDATA/WaveSearch"
else
    DEST="${XDG_DATA_HOME:-$HOME/.local/share}/wavesearch"
fi
BUNDLE="$DEST/wavesearch-clap"
if [ -e "$BUNDLE" ]; then
    echo "Refusing to replace existing $BUNDLE" >&2
    exit 1
fi
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }

ORT_VERSION=1.32.0
ORT_FORMAT=tgz
case "$UNAME_S:$UNAME_M" in
    Darwin:arm64)
        ORT_ARCHIVE="onnxruntime-osx-arm64-$ORT_VERSION.tgz"
        ORT_SHA256=8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043
        ORT_DIR="onnxruntime-osx-arm64-$ORT_VERSION"
        ORT_LIBRARY=lib/libonnxruntime.dylib
        ;;
    Linux:x86_64)
        ORT_ARCHIVE="onnxruntime-linux-x64-$ORT_VERSION.tgz"
        ORT_SHA256=bb169b7e374731730d2ae406fb39de7be4b315f413a9132efe896261c31bb503
        ORT_DIR="onnxruntime-linux-x64-$ORT_VERSION"
        ORT_LIBRARY=lib/libonnxruntime.so
        ;;
    Linux:aarch64|Linux:arm64)
        ORT_ARCHIVE="onnxruntime-linux-aarch64-$ORT_VERSION.tgz"
        ORT_SHA256=81a46251dd90da4122f4b9ceb4433f836fbc79ee1eddffca7c09033af81a1939
        ORT_DIR="onnxruntime-linux-aarch64-$ORT_VERSION"
        ORT_LIBRARY=lib/libonnxruntime.so
        ;;
    MINGW*:x86_64|MSYS*:x86_64|CYGWIN*:x86_64)
        ORT_ARCHIVE="onnxruntime-win-x64-$ORT_VERSION.zip"
        ORT_SHA256=aaa1d04fcf86bd31e84b90bc0cbde80e632bd0720dcc5d8ba05c4fe45c09d127
        ORT_DIR="onnxruntime-win-x64-$ORT_VERSION"
        ORT_LIBRARY=lib/onnxruntime.dll
        ORT_FORMAT=zip
        ;;
    MINGW*:aarch64|MINGW*:arm64|MSYS*:aarch64|MSYS*:arm64|CYGWIN*:aarch64|CYGWIN*:arm64)
        ORT_ARCHIVE="onnxruntime-win-arm64-$ORT_VERSION.zip"
        ORT_SHA256=5eacf4eb3bee0cc99e280ddef563c90c561de61b1e08809fe648922326e3ce50
        ORT_DIR="onnxruntime-win-arm64-$ORT_VERSION"
        ORT_LIBRARY=lib/onnxruntime.dll
        ORT_FORMAT=zip
        ;;
    Darwin:x86_64)
        # Microsoft stopped building ONNX Runtime for Intel Macs after 1.23.2.
        ORT_VERSION=1.23.2
        ORT_ARCHIVE="onnxruntime-osx-x86_64-$ORT_VERSION.tgz"
        ORT_SHA256=d10359e16347b57d9959f7e80a225a5b4a66ed7d7e007274a15cae86836485a6
        ORT_DIR="onnxruntime-osx-x86_64-$ORT_VERSION"
        ORT_LIBRARY=lib/libonnxruntime.dylib
        ;;
    *)
        echo "Unsupported platform: $UNAME_S $UNAME_M (supported: macOS arm64/x86_64, Linux x86_64/aarch64, Windows x86_64/arm64)" >&2
        exit 1
        ;;
esac

if [ "$ORT_FORMAT" = tgz ]; then
    command -v tar >/dev/null 2>&1 || { echo "tar is required" >&2; exit 1; }
elif ! command -v unzip >/dev/null 2>&1 && ! command -v tar >/dev/null 2>&1; then
    echo "unzip or tar is required" >&2
    exit 1
fi

SHA_TOOL=
if command -v shasum >/dev/null 2>&1; then
    SHA_TOOL=shasum
elif command -v sha256sum >/dev/null 2>&1; then
    SHA_TOOL=sha256sum
else
    echo "shasum or sha256sum is required" >&2
    exit 1
fi

mkdir -p "$DEST"
STAGE=$(mktemp -d "$DEST/.wavesearch-clap.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT HUP INT TERM
MODEL="$STAGE/model"
mkdir -p "$MODEL"
HF_REV=d4d4372c9894b975ec118589b4f4328103796e15
HF_BASE="https://huggingface.co/muzaiten/clap-htsat-base-onnx/resolve/$HF_REV"
ORT_URL="https://github.com/microsoft/onnxruntime/releases/download/v$ORT_VERSION/$ORT_ARCHIVE"

verify() {
    expected=$1
    file=$2
    if [ "$SHA_TOOL" = shasum ]; then
        actual=$(shasum -a 256 "$file" | cut -d ' ' -f 1)
    else
        actual=$(sha256sum "$file" | cut -d ' ' -f 1)
    fi
    if [ "$actual" != "$expected" ]; then
        echo "SHA-256 mismatch for $file" >&2
        echo "expected $expected" >&2
        echo "actual   $actual" >&2
        exit 1
    fi
}

download() {
    url=$1
    expected=$2
    output=$3
    partial="$output.partial"
    echo "Downloading $(basename "$output")..."
    curl --fail --location --retry 3 --proto '=https' --tlsv1.2 "$url" -o "$partial"
    verify "$expected" "$partial"
    mv "$partial" "$output"
}

download "$HF_BASE/manifest.json" 520b7ae740d9b634680c1f1af0735ca227b2fc80c9c33c006f53f1b8242ea83e "$MODEL/manifest.json"
download "$HF_BASE/audio.onnx" 9533ed823c150fb13c91ecd7359aa3bff1aa6da7b44099a21ccea10c0adba2d6 "$MODEL/audio.onnx"
download "$HF_BASE/text.onnx" 069e323e309284ae9aca6587b884afcd38f943fa1cba260823f4673b18f09a26 "$MODEL/text.onnx"
download "$HF_BASE/tokenizer.json" 2bb1a22cfbe25b8e5a232b7fc4d7fc5073923b45724a5f813b00811bb6620f66 "$MODEL/tokenizer.json"
download "$ORT_URL" "$ORT_SHA256" "$STAGE/$ORT_ARCHIVE"

if [ "$ORT_FORMAT" = tgz ]; then
    tar -xzf "$STAGE/$ORT_ARCHIVE" -C "$STAGE"
elif command -v unzip >/dev/null 2>&1; then
    unzip -q "$STAGE/$ORT_ARCHIVE" -d "$STAGE"
else
    tar -xf "$STAGE/$ORT_ARCHIVE" -C "$STAGE"
fi
rm "$STAGE/$ORT_ARCHIVE"
[ -f "$STAGE/$ORT_DIR/$ORT_LIBRARY" ] || { echo "ONNX Runtime archive layout did not match the pinned contract" >&2; exit 1; }

# STAGE is on the destination filesystem, so this final rename is atomic.
mv "$STAGE" "$BUNDLE"
trap - EXIT HUP INT TERM

echo "Installed verified CLAP model and ONNX Runtime $ORT_VERSION in $BUNDLE"
if [ "$UNAME_S" = Darwin ] && [ "$#" -eq 0 ]; then
    echo "WaveSearch will auto-discover this container installation on its next launch."
else
    echo "Set:"
    echo "export WS_CLAP_MODEL_DIR='$BUNDLE/model'"
    echo "export WS_ORT_LIBRARY='$BUNDLE/$ORT_DIR/$ORT_LIBRARY'"
    echo "export WS_CLAP_THREADS=1"
fi
