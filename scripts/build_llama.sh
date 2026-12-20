#!/bin/bash
# Builds llama.cpp's `llama-server` as one self-contained binary for DualPDF's
# built-in translation model. Only needs the Command Line Tools + cmake:
# Metal shaders are embedded as source and compiled by the GPU driver at runtime,
# so Xcode's offline Metal compiler is not required.
set -euo pipefail

LLAMA_TAG="${LLAMA_TAG:-b12966}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/vendor/llama.cpp"
OUT="$ROOT/vendor/bin"

if [ -x "$OUT/llama-server" ] && [ "$(cat "$OUT/.llama-tag" 2>/dev/null)" = "$LLAMA_TAG" ]; then
    echo "llama-server $LLAMA_TAG already built"
    exit 0
fi

if ! command -v cmake >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
        echo "==> Installing cmake with Homebrew"
        brew install cmake
    else
        echo "cmake is required: install Homebrew (https://brew.sh) and run 'brew install cmake'" >&2
        exit 1
    fi
fi

if [ ! -d "$SRC/.git" ] || [ "$(git -C "$SRC" describe --tags 2>/dev/null)" != "$LLAMA_TAG" ]; then
    echo "==> Fetching llama.cpp $LLAMA_TAG"
    rm -rf "$SRC"
    git clone --depth 1 --branch "$LLAMA_TAG" https://github.com/ggml-org/llama.cpp.git "$SRC"
fi

echo "==> Building llama-server (Metal, static)"
cmake -S "$SRC" -B "$SRC/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_NATIVE=OFF \
    -DGGML_BLAS=OFF \
    -DLLAMA_CURL=OFF \
    -DLLAMA_OPENSSL=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=ON >/dev/null
cmake --build "$SRC/build" --config Release --target llama-server -j "$(sysctl -n hw.ncpu)"

mkdir -p "$OUT"
cp "$SRC/build/bin/llama-server" "$OUT/llama-server"
strip -x "$OUT/llama-server" 2>/dev/null || true
echo "$LLAMA_TAG" > "$OUT/.llama-tag"

# must only link system libraries, or the app would break on other Macs
if otool -L "$OUT/llama-server" | tail -n +2 | grep -vE '^\s*(/usr/lib/|/System/Library/)'; then
    echo "llama-server links non-system libraries (see above)" >&2
    exit 1
fi
echo "✅ $OUT/llama-server ($LLAMA_TAG)"
