#!/bin/bash
# Build the Qt desktop app for this Linux or Windows host, run its self-check from
# the packaged files, and write the packages to dist/desktop. Never publishes.
# Usage: package-desktop.sh [MAJOR.MINOR.PATCH]. Needs the pinned Zig (ZIG=), CMake, a C++ compiler and Qt (QT_ROOT_DIR=).
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
: "${ZIG:?Set ZIG to the pinned compiler}"
: "${QT_ROOT_DIR:?Set QT_ROOT_DIR to a Qt 6.10 or later kit}"
version="${1:-0.0.1}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Version must be MAJOR.MINOR.PATCH" >&2; exit 1; }
test "$("$ZIG" version)" = "$(tr -d '[:space:]' < .zig-version)" || { echo "Use the pinned Zig toolchain" >&2; exit 1; }

arch="$(uname -m)"
case "$(uname -s)" in
    Linux) system=linux; target="$arch-linux-gnu.2.34" ;;
    MINGW*|MSYS*|CYGWIN*) system=windows; arch=x86_64; target=x86_64-windows-gnu; root="$(pwd -W)" ;;
    *) echo "Package Linux on Linux and Windows on Windows. macOS uses scripts/release-macos.py." >&2; exit 1 ;;
esac

build="$root/build/desktop"
output="$root/dist/desktop"
stage="$build/stage"
rm -rf "$stage" "$output"
mkdir -p "$build" "$output"

# An explicit target also selects a baseline CPU, so packages run on other machines.
(cd core && "$ZIG" build shared-lib -Doptimize=safe -Dtarget="$target" --prefix "$build/core")

configure=(-S desktop -B "$build/app" "-DCMAKE_PREFIX_PATH=$QT_ROOT_DIR" "-DWAVESEARCH_VERSION=$version")
if [ "$system" = windows ]; then
    configure+=(-A x64 "-DWAVESEARCH_CORE_LIBRARY=$build/core/lib/wavesearch.lib" "-DWAVESEARCH_CORE_RUNTIME=$build/core/bin/wavesearch.dll")
else
    configure+=(-G Ninja -DCMAKE_BUILD_TYPE=Release "-DWAVESEARCH_CORE_LIBRARY=$build/core/lib/libwavesearch.so"
        "-DWAVESEARCH_CORE_RUNTIME=$build/core/lib/libwavesearch.so")
fi
cmake "${configure[@]}"
cmake --build "$build/app" --config Release --parallel
PATH="$PWD/build/desktop/core/bin:$PATH" ctest --test-dir "$build/app" -C Release --output-on-failure --parallel 2
cmake --install "$build/app" --config Release --prefix "$stage"

# The packaged app must work without this build tree or Qt installation. The
# offscreen platform needs no display.
fonts=""
if [ "$system" = windows ]; then fonts=C:/Windows/Fonts; fi # Offscreen Qt finds none by itself.
self_check() {
    env -u LD_LIBRARY_PATH -u QT_PLUGIN_PATH QT_QPA_PLATFORM=offscreen \
        QT_QPA_FONTDIR="$fonts" QT_FORCE_STDERR_LOGGING=1 "$@" --self-check "$root/desktop/fixtures" --screenshot "$output/self-check-$system-$arch.png"
}

cp THIRD_PARTY_NOTICES.md "$stage/"
cp -R desktop/packaging/licenses "$stage/"
name="WaveSearch-$version-$system-$arch"

if [ "$system" = windows ]; then
    self_check "PATH=/c/Windows/System32:/c/Windows" "$stage/bin/WaveSearch.exe"
    (cd "$build" && rm -rf "$name" && mv stage "$name" && cmake -E tar cf "$output/$name.zip" --format=zip "$name" && mv "$name" stage)
    iscc="/c/Program Files (x86)/Inno Setup 6/ISCC.exe"
    MSYS2_ARG_CONV_EXCL='*' "$iscc" /Qp "/DVersion=$version" "/DSource=$(cygpath -w "$stage")" "/DOutput=$(cygpath -w "$output")" \
        "/DName=$name-setup" "$(cygpath -w "$root/desktop/packaging/wavesearch.iss")"
    installed="$build/installed"
    rm -rf "$installed"
    MSYS2_ARG_CONV_EXCL='*' "$output/$name-setup.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART "/DIR=$(cygpath -w "$installed")"
    self_check "PATH=/c/Windows/System32:/c/Windows" "$installed/bin/WaveSearch.exe"
    MSYS2_ARG_CONV_EXCL='*' "$installed/unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES
else
    # Qt's xcb plugin needs these, and many desktops do not install all of them.
    # FFmpeg needs bzip2 under a name that only Debian-based systems use.
    for library in libxcb-cursor.so.0 libxcb-icccm.so.4 libxcb-image.so.0 libxcb-keysyms.so.1 libxcb-render-util.so.0 \
        libxcb-util.so.1 libxcb-xkb.so.1 libxkbcommon.so.0 libxkbcommon-x11.so.0 libbz2.so.1.0; do
        source="$(ldconfig -p | awk -v name="$library" '$1 == name { print $NF; exit }')"
        test -n "$source" || { echo "Install the package that provides $library" >&2; exit 1; }
        cp -L "$source" "$stage/lib/$library"
        patchelf --set-rpath '$ORIGIN' "$stage/lib/$library"
    done
    test -f "$stage/plugins/platforms/libqxcb.so"
    if readelf -d "$stage/bin/WaveSearch" | grep -q 'libOpenGL'; then echo "The app must not need libOpenGL" >&2; exit 1; fi
    (cd "$build" && rm -rf "$name" && cp -a stage "$name" && cp "$root/desktop/packaging/io.github.43curious.WaveSearch.desktop" \
        "$root/desktop/packaging/wavesearch.png" "$name/" && tar -cJf "$output/$name.tar.xz" "$name")

    appdir="$build/AppDir"
    rm -rf "$appdir"
    mkdir -p "$appdir/usr/share/applications" "$appdir/usr/share/icons/hicolor/256x256/apps"
    cp -a "$stage/." "$appdir/usr/"
    cp desktop/packaging/io.github.43curious.WaveSearch.desktop "$appdir/"
    cp desktop/packaging/io.github.43curious.WaveSearch.desktop "$appdir/usr/share/applications/"
    cp desktop/packaging/wavesearch.png "$appdir/io.github.43curious.WaveSearch.png"
    cp desktop/packaging/wavesearch.png "$appdir/usr/share/icons/hicolor/256x256/apps/io.github.43curious.WaveSearch.png"
    ln -s usr/bin/WaveSearch "$appdir/AppRun"

    case "$arch" in
        x86_64) tool_sha=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
                runtime_sha=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
        aarch64) tool_sha=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158
                 runtime_sha=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
    esac
    fetch() {
        curl --fail --silent --show-error --location --retry 3 "$1" -o "$2"
        echo "$3  $2" | sha256sum --check --quiet
    }
    fetch "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-$arch.AppImage" "$build/appimagetool" "$tool_sha"
    fetch "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-$arch" "$build/runtime" "$runtime_sha"
    chmod +x "$build/appimagetool"
    ARCH="$arch" "$build/appimagetool" --appimage-extract-and-run --no-appstream --runtime-file "$build/runtime" "$appdir" "$output/$name.AppImage"
    self_check "$output/$name.AppImage" --appimage-extract-and-run
fi
(cd "$output" && sha256sum WaveSearch-* > SHA256SUMS)
ls -l "$output"
