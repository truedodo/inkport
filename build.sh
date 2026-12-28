#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
BUILD="${INK_BUILD_DIR:-${TMPDIR:-/tmp}/ink-notes-exporter-build}"
APP="$PWD/Ink Notes Exporter.app"
mkdir -p "$BUILD/cache" "$APP/Contents/MacOS" "$APP/Contents/Resources"
export CLANG_MODULE_CACHE_PATH="$BUILD/cache"
xcrun clang -fobjc-arc -O2 -Wall -isysroot "$SDK" -mmacosx-version-min=14.0 \
    -c Source/NotesBridge.m -o "$BUILD/NotesBridge.o"
xcrun swiftc -O -parse-as-library -sdk "$SDK" -target "$(uname -m)-apple-macosx14.0" \
    -framework AppKit -framework CoreData -framework PencilKit -framework SwiftUI -framework PDFKit \
    -import-objc-header Source/NotesBridge.h "$BUILD/NotesBridge.o" Source/DarkColors.swift Source/Renderer.swift Source/MixedContent.swift Source/App.swift \
    -o "$APP/Contents/MacOS/InkNotesExporter"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
if [ "${SDK_VERSION%%.*}" -ge 27 ]; then
    xcrun swiftc -O -parse-as-library -sdk "$SDK" -target "$(uname -m)-apple-macosx27.0" \
        -F "$SDK/System/Library/PrivateFrameworks" -framework Coherence -framework PaperKit \
        -framework AppKit -framework CoreData -framework PencilKit \
        -import-objc-header Source/NotesBridge.h "$BUILD/NotesBridge.o" \
        Source/DarkColors.swift Source/Renderer.swift Source/MixedContent.swift Source/PaperReader.swift \
        -o "$APP/Contents/MacOS/InkPaperReader"
fi
cp Source/exporter.py "$APP/Contents/Resources/exporter.py"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>InkNotesExporter</string>
<key>CFBundleIdentifier</key><string>local.inknotes.exporter</string>
<key>CFBundleName</key><string>Ink Notes Exporter</string>
<key>CFBundleDisplayName</key><string>Ink Notes Exporter</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.5.0</string>
<key>CFBundleVersion</key><string>9</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
if [ -f "$APP/Contents/MacOS/InkPaperReader" ]; then codesign --force --sign - "$APP/Contents/MacOS/InkPaperReader"; fi
codesign --force --sign - "$APP"
echo "Built: $APP"
