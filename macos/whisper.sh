#!/bin/bash
# Fetches whisper.cpp at a pinned release and builds it as static libraries
# with Metal (shaders embedded, compiled at run time, so the Command Line Tools
# suffice). Installs headers and libraries to build/whisper; a no-op once built.
# Then prints the swiftc flags that link it (relative to macos/).
set -euo pipefail
cd "$(dirname "$0")"

VERSION=v1.9.6
SHA256=7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445
# One build per architecture, so a Rosetta shell does not link the arm64 archives.
ARCH=$(uname -m)
PREFIX=$PWD/build/whisper-$ARCH
FLAGS="-import-objc-header Sources/WhisperBridge.h -Xcc -Ibuild/whisper-$ARCH/include -Lbuild/whisper-$ARCH/lib
    -lwhisper -lggml -lggml-base -lggml-cpu -lggml-metal -lggml-blas -lc++
    -framework Accelerate -framework Metal -framework Foundation"
if [ -f "$PREFIX/$VERSION" ]; then echo $FLAGS; exit 0; fi

# build.sh and check.sh may start this at the same time; one builds, the other waits.
LOCK=build/whisper-$ARCH.lock
mkdir -p build
until mkdir "$LOCK" 2>/dev/null; do
    echo "Waiting for another whisper.cpp build (remove $LOCK if none is running)..." >&2
    sleep 2
done
trap 'rmdir "$LOCK"' EXIT
if [ -f "$PREFIX/$VERSION" ]; then echo $FLAGS; exit 0; fi

SRC=build/vendor/whisper.cpp-$VERSION-$ARCH
rm -rf "$SRC" "$PREFIX"
mkdir -p "$SRC"
echo "Building whisper.cpp $VERSION (once)..." >&2
curl -fsSL -o "$SRC.tar.gz" "https://github.com/ggml-org/whisper.cpp/archive/refs/tags/$VERSION.tar.gz"
echo "$SHA256  $SRC.tar.gz" | shasum -a 256 -c --quiet
# IDE metadata in the tarball is skipped; it is not needed and some sandboxes refuse it.
tar xzf "$SRC.tar.gz" --strip-components 1 --exclude '*/.idea/*' -C "$SRC"
rm "$SRC.tar.gz"

cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BLAS=ON -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF \
    -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_INSTALL_PREFIX="$PREFIX" > "$SRC.log" 2>&1
cmake --build "$SRC/build" -j "$(sysctl -n hw.ncpu 2>/dev/null || echo 8)" >> "$SRC.log" 2>&1
cmake --install "$SRC/build" >> "$SRC.log" 2>&1
touch "$PREFIX/$VERSION"
echo $FLAGS
