# InkPort

A local macOS app and CLI that export Apple Notes to PDF. Read README.md for supported content, CLI flags, and OS limitations. Keep processing local and the source library read-only.

## Build and verify

Run from the repository root on macOS with Apple Command Line Tools installed.

```sh
/usr/bin/python3 -B -m unittest discover -s Tests -v
./build.sh
./test.sh
codesign --verify --deep --strict "InkPort.app"
```

- The first command is the fast Python-only check. The full suite repeats it and runs Swift fixtures, CLI folder integration, and the Paper fixture when supported.
- Build before integration testing. The suite uses the existing app executable and can skip integration checks if it is absent. Check the output for each suite.
- The main app targets macOS 14. Building the full Paper worker requires SDK 27 or newer. Running it requires macOS 27 or newer. The build targets the current architecture and signs locally.
- Set `INK_BUILD_DIR` to isolate caches and fixtures. The app bundle still builds in the repository root. Edit `Source/` only for application code. The ignored bundle contains generated binaries and a copied Python script. Rebuild after Python edits too.
- Tests use synthetic data. No Full Disk Access is needed for them. For manual CLI checks, pass an explicit `--store` before the subcommand. Omitting it targets the live library. Keep real notes, snapshots, exports, and identifying logs out of Git.

The editable app icon is `Assets/InkPort.svg`. The build uses AppKit and `iconutil` to generate the ICNS. Keep the original bundle identifier `local.inknotes.exporter` for continuity.

## Follow an export

1. `Source/App.swift` contains the SwiftUI interface, PDFKit preview, and native worker entry points. `Exporter.run` launches the bundled Python script. The `export-notes` shell wrapper uses the source script and the built native executable.
2. `Source/exporter.py` reads SQLite, decodes gzipped Notes protobuf bodies, resolves current attachments, stages selected assets, invokes workers, and publishes the final file. Python uses the standard library.
3. `Source/Renderer.swift` handles PencilKit outlines, layout, page breaks, drawing, and PDF merging. `MixedContent.swift` prepares CoreText lines, images, embedded PDFs, and Paper fragments. `DarkColors.swift` adapts ink and text colors.
4. `PaperReader.swift` runs in the isolated InkPaperReader process. `NotesBridge.m` and its header adapt private Apple storage APIs. Treat runtime symbols and memory layouts as OS-sensitive. Keep failures explicit and preserve worker isolation.

Python and Swift exchange JSON. Keep stdout machine-readable and diagnostics on stderr. Update both sides and their tests when changing manifest keys, report fields, or CLI arguments. Use `runWorker` to drain both pipes concurrently.

## Preserve these behaviors

- Use read-only SQLite connections and a consistent inventory transaction. Release it before rendering. Recover missing WAL sidecars only on private copies. Native decoders receive snapshot paths. Never write outputs inside the selected or live Notes store.
- Resolve attachments from the current body in UTF-16 run order. Exclude locked and deleted notes. Missing or unsupported content must fail clearly. Never substitute a raster preview for handwriting.
- Keep handwriting vector-based, including masks, transforms, pressure, and opacity. Contour simplification and rounding share a maximum error budget of 0.06 PDF points, with tighter bounds for fine strokes.
- Draw selectable text line by line. Preserve image resolution, orientation, and color. Eligible upright JPEGs retain their compressed stream and may include original metadata.
- Continuous uses one page per note. A4 and Letter flow all blocks together, favor whitespace for breaks, and start each note on a new page. Folder export includes direct members regardless of search. Keep sorted order and global page numbering even when workers finish out of order.
- Publish only after successful rendering and page-count validation. Preserve existing destinations on failure and create-only behavior without `--overwrite`. Keep temporary files private and clean them up.
- Keep the interface compact. Use recognizable symbols with tooltips and accessibility labels. Keep access errors separate from export errors. Discard stale preview results after selection or settings changes.

## Where to add coverage

- `Tests/test_exporter.py` covers decoding, inventory, SQLite snapshots, selection, and failed publication.
- `Tests/Fixtures.swift` checks geometry, colors, pagination, text extraction, JPEG preservation, and rotation.
- `Tests/bulk_integration.py` exercises the CLI and native workers against a synthetic library. The Paper fragment check lives in `test.sh`.

For performance changes, compare the same synthetic inputs and settings across builds. Record median elapsed time, PDF bytes, and page counts. Verify text extraction, image fidelity, and ink geometry alongside size. The automated suite does not exercise the interactive GUI or a live synced Paper library. State which checks actually ran.
