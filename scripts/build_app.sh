#!/bin/bash
# Builds build/DualPDF.app (release, ad-hoc signed). Works with Command Line Tools only.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"

# built-in translation model runtime (llama.cpp); built once, then reused
./scripts/build_llama.sh

swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
APP="build/DualPDF.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine"
cp "$BIN_DIR/DualPDF" "$APP/Contents/MacOS/DualPDF"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp engine/pdf_engine.py engine/cjk_typeset.py "$APP/Contents/Resources/engine/"
cp vendor/bin/llama-server "$APP/Contents/MacOS/llama-server"
cp Resources/Credits.html "$APP/Contents/Resources/"

# licences of what is inside the app, and of what it downloads
{
    echo "DualPDF 使用的第三方软件"
    echo
    echo "不在应用包内，第一次翻译时从官方来源下载："
    echo "  PyMuPDF    AGPL-3.0 或 Artifex 商业许可   https://github.com/pymupdf/PyMuPDF"
    echo "  fontTools  MIT                           https://github.com/fonttools/fonttools"
    echo "  Hy-MT3     Apache-2.0                    https://huggingface.co/tencent"
    echo
    echo "在应用包内：llama.cpp（llama-server）和它包含的库"
    for f in vendor/llama.cpp/LICENSE vendor/llama.cpp/licenses/* vendor/llama.cpp/vendor/*/LICENSE*; do
        [ -f "$f" ] || continue
        printf '\n\n==== %s ====\n\n' "${f#vendor/}"
        cat "$f"
    done
} > "$APP/Contents/Resources/Licenses.txt"

# app icon, rendered from the SwiftUI logo
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
"$BIN_DIR/DualPDF" --render-icon "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP/Contents/MacOS/llama-server"
codesign --force --deep --sign - "$APP"
echo "✅ Built $APP"
echo "   Run:      open $APP"
echo "   Install:  cp -R $APP /Applications/"
