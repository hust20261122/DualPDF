#!/bin/bash
# Makes the release: tests, builds, checks the app and packs dist/DualPDF-<version>.dmg.
# The version is the one in Resources/Info.plist.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
APP="build/DualPDF.app"
DMG="dist/DualPDF-$VERSION.dmg"

./scripts/test.sh
./scripts/build_app.sh

echo "— 检查应用包"
codesign --verify --deep --strict "$APP"
for f in MacOS/DualPDF MacOS/llama-server Resources/engine/pdf_engine.py Resources/engine/cjk_typeset.py \
         Resources/AppIcon.icns Resources/Credits.html Resources/Licenses.txt; do
    [ -s "$APP/Contents/$f" ] || { echo "❌ 缺少 $f"; exit 1; }
done
# only system libraries: anything else would be missing on other Macs
for b in DualPDF llama-server; do
    if otool -L "$APP/Contents/MacOS/$b" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/Library/)'; then
        echo "❌ $b 依赖系统以外的库"; exit 1
    fi
done

echo "— 打包 $DMG"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp Resources/安装说明.txt "$STAGE/"
mkdir -p dist
hdiutil create -quiet -ov -volname "DualPDF $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
hdiutil verify -quiet "$DMG"
(cd dist && shasum -a 256 "DualPDF-$VERSION.dmg" > "DualPDF-$VERSION.dmg.sha256")
echo "✅ $DMG（$(du -h "$DMG" | cut -f1 | tr -d ' ')）"
cat "$DMG.sha256"
