#!/bin/bash
# Build a clean universal app and verify the exact archive for GitHub Releases.
set -euo pipefail
cd "$(dirname "$0")"
DIST="$PWD/dist"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/inkport-release.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export INK_BUILD_DIR="$WORK/build"

# Isolate the release from local app resources and previous build products.
mkdir "$WORK/project"
cp -R Source Assets Tests build.sh test.sh THIRD_PARTY_NOTICES.txt "$WORK/project/"
cd "$WORK/project"
APP="InkPort.app"
BIN="$APP/Contents/MacOS"
for arch in x86_64 arm64; do
    INK_ARCH="$arch" ./build.sh
    mv "$APP" "$WORK/$arch.app"
done

ditto "$WORK/arm64.app" "$APP"
cp THIRD_PARTY_NOTICES.txt "$APP/Contents/Resources/"
for tool in InkPort InkPaperReader; do
    if [[ "$tool" == InkPaperReader && ! -e "$BIN/$tool" ]]; then
        continue
    fi
    xcrun lipo -create "$WORK/arm64.app/Contents/MacOS/$tool" \
        "$WORK/x86_64.app/Contents/MacOS/$tool" -output "$BIN/$tool"
    case "$(xcrun lipo -archs "$BIN/$tool")" in
        "arm64 x86_64"|"x86_64 arm64") ;;
        *) echo "Missing architecture in $tool" >&2; exit 1 ;;
    esac
done
if [[ -f "$BIN/InkPaperReader" ]]; then
    codesign --force --sign - "$BIN/InkPaperReader"
fi
codesign --force --sign - "$APP"

VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
ZIP="InkPort-$VERSION-macOS-universal.zip"
ditto -c -k --norsrc --keepParent "$APP" "$ZIP"
mv "$APP" "$WORK/before-zip.app"
ditto -x -k "$ZIP" .
codesign --verify --deep --strict "$APP"
./test.sh
shasum -a 256 "$ZIP" > "$ZIP.sha256"
mkdir -p "$DIST"
mv "$ZIP" "$ZIP.sha256" "$DIST/"
echo "Release files in $DIST"
