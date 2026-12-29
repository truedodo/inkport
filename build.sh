#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
BUILD="${INK_BUILD_DIR:-${TMPDIR:-/tmp}/inkport-build}"
APP="$PWD/InkPort.app"
ARCH="${INK_ARCH:-$(uname -m)}"
mkdir -p "$BUILD/cache" "$APP/Contents/MacOS" "$APP/Contents/Resources"
export CLANG_MODULE_CACHE_PATH="$BUILD/cache"
xcrun clang -arch "$ARCH" -fobjc-arc -O2 -Wall -isysroot "$SDK" -mmacosx-version-min=14.0 \
    -c Source/NotesBridge.m -o "$BUILD/NotesBridge.o"
xcrun swiftc -O -parse-as-library -sdk "$SDK" -target "${ARCH}-apple-macosx14.0" \
    -framework AppKit -framework CoreData -framework PencilKit -framework SwiftUI -framework PDFKit \
    -import-objc-header Source/NotesBridge.h "$BUILD/NotesBridge.o" Source/DarkColors.swift Source/Renderer.swift Source/MixedContent.swift Source/App.swift \
    -o "$APP/Contents/MacOS/InkPort"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
if [ "${SDK_VERSION%%.*}" -ge 27 ]; then
    xcrun swiftc -O -parse-as-library -sdk "$SDK" -target "${ARCH}-apple-macosx27.0" \
        -F "$SDK/System/Library/PrivateFrameworks" -framework Coherence -framework PaperKit \
        -framework AppKit -framework CoreData -framework PencilKit \
        -import-objc-header Source/NotesBridge.h "$BUILD/NotesBridge.o" \
        Source/DarkColors.swift Source/Renderer.swift Source/MixedContent.swift Source/PaperReader.swift \
        -o "$APP/Contents/MacOS/InkPaperReader"
fi
xcrun swift Assets/BuildIcon.swift Assets/InkPort.svg "$BUILD/InkPort.iconset"
iconutil -c icns "$BUILD/InkPort.iconset" -o "$APP/Contents/Resources/InkPort.icns"
cp Source/exporter.py Source/compact.py "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>InkPort</string>
<key>CFBundleIdentifier</key><string>local.inknotes.exporter</string>
<key>CFBundleIconFile</key><string>InkPort.icns</string>
<key>CFBundleName</key><string>InkPort</string>
<key>CFBundleDisplayName</key><string>InkPort</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.5.0</string>
<key>CFBundleVersion</key><string>10</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
if [ -f "$APP/Contents/MacOS/InkPaperReader" ]; then codesign --force --sign - "$APP/Contents/MacOS/InkPaperReader"; fi
codesign --force --sign - "$APP"
echo "Built: $APP"
