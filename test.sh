#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PYTHONDONTWRITEBYTECODE=1
/usr/bin/python3 -m unittest discover -s Tests -v
BUILD="${INK_BUILD_DIR:-${TMPDIR:-/tmp}/inkport-build}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
mkdir -p "$BUILD/cache"
export CLANG_MODULE_CACHE_PATH="$BUILD/cache"
xcrun clang -fobjc-arc -O2 -isysroot "$SDK" -mmacosx-version-min=14.0 \
    -c Source/NotesBridge.m -o "$BUILD/NotesBridge.o"
# PencilKit stores drawing state using the main bundle identifier.
cat > "$BUILD/fixtures.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.inknotes.exporter.fixtures</string>
</dict></plist>
PLIST
xcrun swiftc -O -parse-as-library -sdk "$SDK" -target "$(uname -m)-apple-macosx14.0" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$BUILD/fixtures.plist" \
    -framework AppKit -framework CoreData -framework PencilKit \
    -import-objc-header Source/NotesBridge.h "$BUILD/NotesBridge.o" \
    Source/DarkColors.swift Source/Renderer.swift Source/MixedContent.swift Tests/Fixtures.swift -o "$BUILD/native-fixtures"
"$BUILD/native-fixtures" "$BUILD/geometry-fixture"
echo "Synthetic PDF: $BUILD/geometry-fixture/geometry.pdf"
APP="$PWD/InkPort.app/Contents/MacOS/InkPort"
if [ -x "$APP" ]; then
    /usr/bin/python3 Tests/bulk_integration.py --native "$APP" --drawing "$BUILD/geometry-fixture/fixture.pkdrawing" --preview-output "$BUILD/combined-folder-fixture.pdf" --mixed-preview-output "$BUILD/mixed-folder-fixture.pdf"
else
    echo "Build the app with ./build.sh to enable the bulk PDF integration test."
fi

PAPER_READER="$PWD/InkPort.app/Contents/MacOS/InkPaperReader"
if [ -x "$PAPER_READER" ] && [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]; then
    PAPER_FIXTURE="$BUILD/paper-fragment-fixture"
    "$PAPER_READER" --make-fixture "$PAPER_FIXTURE"
    /usr/bin/python3 - "$PAPER_READER" "$PAPER_FIXTURE" <<'PY'
import json
from pathlib import Path
import subprocess
import sys

reader, directory = sys.argv[1:]
root = Path(directory)
reports = {}
for paper in ("continuous", "a4"):
    settings = root / f"{paper}.json"
    settings.write_text(json.dumps(dict(paper=paper, background="#1C1C1E", ink="dark", margin=32, header=True)))
    result = subprocess.check_output([
        reader, "--render-markup", str(root / "mixed.paper"), str(root),
        str(settings), str(root / f"{paper}.pdf"),
    ])
    reports[paper] = json.loads(result)

whole = reports["continuous"]
paginated = reports["a4"]
assert len(whole["fragments"]) == 1 and len(paginated["fragments"]) > 1
assert whole["bounds"] == paginated["bounds"]
assert whole["fragments"][0]["breaks"] == [
    mark for part in paginated["fragments"] for mark in part["breaks"]
]
for key, count in [("strokes", 2), ("textCharacters", len("Canvas typed label"))]:
    assert whole["fragments"][0][key] == sum(part[key] for part in paginated["fragments"]) == count
print("Paper fragment fixture passed: ordered marks, full canvas bounds, vector ink and text counts.")
PY
fi
