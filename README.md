# Ink Notes Exporter

A local macOS app and command-line tool for exporting Apple Notes as PDFs with **vector handwriting, selectable typed text, and original-resolution images** on a dark background. The ready-built app is for Apple Silicon. Source is included; the build script targets the Mac on which it runs.

## Open the app

1. Open **Ink Notes Exporter.app**.
2. In **System Settings → Privacy & Security → Full Disk Access**, add **Ink Notes Exporter.app** and enable it. Quit and reopen the exporter after changing this setting. Codex's permission does not automatically apply to this separate app.
3. Select a note, choose **Continuous**, **A4**, or **US Letter**, and click **Export PDF…**. The preview updates automatically as you select notes or change settings. Use the color swatches for the background and the sliders icon for ink and header options. The bottom bar shows page position, PDF size and zoom controls. Continuous uses one page per note; A4/Letter prefer page breaks in blank spaces.

## Export a whole folder

Choose a source folder in the sidebar, select **Alphabetical** (the default) or **Date added (oldest first)**, then click **Export Folder…** and choose a PDF filename. Every supported note directly in that folder is combined into **one PDF**, in the selected order.

- **Continuous:** exactly one long page per note. Handwriting, typed text, and images belonging to the same note are stacked in body order with spacing between sections. A folder with three notes produces three pages, even if a note contains several drawing attachments.
- **A4 / US Letter:** titles, typed text, handwriting, and images flow together before page breaks are chosen. Long notes can span several pages. Each note starts on a new page, and its pages stay together.

A4 and US Letter exports include only the parts of each Paper canvas that overlap the output page. This cuts repeated PDF data while preserving stroke outlines and original image resolution.

The background, ink adaptation, margins and vector quality are preserved during merging. Optional titles identify each note, and page numbers run across the combined document. No separate per-note PDFs or report files are saved beside the final PDF.

Alphabetical ordering is case-insensitive and treats numbers naturally, such as Lecture 2 before Lecture 10. Equal titles are ordered by note ID. **Date added** uses the note's creation date, not its last edit date: Apple Notes does not expose a reliable date for when a note was moved into a folder. Oldest notes come first; unavailable dates come last, with alphabetical ordering for ties. Folder paths include their account and parent folders to distinguish folders with the same name.

Folder export includes supported unlocked notes **directly in the chosen folder**. It does not recurse into subfolders, include smart-folder query results, or limit the batch to a text search. Typed-only and image-only notes are included too. Unsupported attachment types stop the export with an explicit error.

The combined PDF is published only after every selected note renders and the vector merge succeeds. If a note fails, the export reports the note and error, publishes no incomplete PDF, and leaves any existing destination PDF untouched. Intermediate note PDFs and copied drawing databases stay in private temporary storage and are removed on normal exit, including handled errors. Source Notes data stays read-only.

The app needs Apple's Command Line Tools for `/usr/bin/python3`. They are already installed on the Mac where this was built. There are no pip packages, cloud services, uploads, account logins, or network calls in the exporter. It is locally ad-hoc signed, not notarized or distributed through the App Store.

## What it preserves

- Original decoded stroke locations, per-point nib size, order, affine transforms, and eraser masks.
- Typed paragraphs between drawings, with UTF-16 run positioning, fonts and sizes, bold/italic, colors, alignment, indentation, and basic list markers. CoreText produces selectable/searchable PDF text.
- Original images inserted into a note body or inside a Paper canvas, preserving their pixel resolution and placement. Body-image orientation metadata is applied without inverting photo colors.
- Ordinary embedded PDF pages, when Notes stores them as media attachments, remain PDF content.
- Interpolated PencilKit curves rebuilt as filled PDF outlines, including smooth round caps and dots. No PNG fallback, screenshot tracing, or OCR reconstruction.
- Readable dark-mode text and ink colors. On macOS 26+, low-contrast stored colors first use Apple's public PencilKit light/dark appearance converter. A hue-preserving lightness adjustment handles custom colors that remain too dark, targeting at least 4.5:1 contrast for opaque text/ink against the chosen background. Already-readable colors are left alone, stroke opacity is preserved, and photos are not recolored. Disable **Adapt ink and text for dark pages** (or pass `--ink original`) to keep stored colors unchanged.
- One uniform scale throughout each note, generous margins, and an optional first-page title and page numbers. Short fragments are not enlarged to fill a page. Horizontal empty space is cropped consistently across the note; each drawing's vertical empty space is trimmed.

The background defaults to Notes-like `#1C1C1E`. Black and slate are available in the app; any six-digit color is available through the CLI. A very long Continuous note is uniformly scaled down, if necessary, to stay within the portable PDF height limit of 14,400 points while remaining one page. Its ink stays vector geometry.

## Scope and limitations

The exporter supports interleaved handwriting, typed text, images, and ordinary PDF attachments. It also renders images, text boxes, and other supported graphical objects within modern Paper canvases. It does not silently replace handwriting with preview PNGs. Images themselves naturally remain raster images; the ink stays vector geometry.

Complex Notes tables, document-scan bundles, encrypted notes, and other unsupported attachment types currently produce a clear export error. A failed note leaves the existing combined PDF untouched. Very large inserted images above 100 megapixels are rejected rather than exhausting memory. Animated images use a still frame.

Pen handwriting is represented by vector geometry. Pencil grain, watercolor, marker blending, and variation in per-point opacity are approximated: the renderer uses each stroke's average opacity and a swept elliptical nib. The renderer samples at 0.75 drawing points and simplifies the contour with a tolerance of 0.06 PDF points or less. Fine strokes use a tighter tolerance. Curved end caps and eraser masks keep their original geometry.

The app handles both classic PencilKit attachments and modern `com.apple.paper` bundles. The modern reader uses unsupported Apple private APIs resolved at runtime. It was verified on macOS 27.0, including actual synced Paper handwriting. The main app targets macOS 14, but full Paper mixed-content support uses the included isolated `InkPaperReader` worker and requires macOS 27. The full reader uses a checked private storage bridge before handing the canvas to public PaperKit APIs. Older systems retain the classic/ink-only fallback where available and refuse Paper image canvases rather than omitting their images. Other OS versions have not been validated. Apple may change the private interface; missing APIs and decoder failures stop the export with an error. A separate worker process isolates a decoder crash. No failed drawing is silently replaced by its preview image.

Only unlocked, active notes with decodable current bodies are listed. Locked notes, Recently Deleted, tombstones, stale attachment rows, and undecodable bodies are excluded. Notes must be fully downloaded to this Mac; opening a missing note in Notes can finish the download. Text-only and image-only notes can export without ink. An empty or undecodable canvas fails clearly rather than producing an empty success.

## Command line

Run these from this folder. For Terminal use, enable Full Disk Access for Terminal and reopen it.

```sh
./export-notes list
./export-notes export --note 1347 --output "$PWD/my-note.pdf" --paper a4
./export-notes export --note NOTE_ID --output "$PWD/long-note.pdf" --paper continuous
./export-notes export --note NOTE_ID --output "$PWD/note.pdf" --background '#000000' --no-header
./export-notes folders
./export-notes export-folder --folder FOLDER_ID --output "$PWD/Lectures.pdf" --paper continuous
./export-notes export-folder --folder FOLDER_ID --output "$PWD/Lectures-by-date.pdf" --sort date-added
```

Use a numeric note ID or UUID from `list`; the numeric example is specific to the validation library. Output is create-only unless `--overwrite` is supplied. The app's Save dialog confirms replacement. Options also include `--ink original`, `--margin 32`, and `--paper letter`. Listing and exporting emit JSON; errors go to stderr with a nonzero exit status.

For `export-folder`, use a folder ID from `folders`, a full folder path, or an unambiguous folder name. `--sort alphabetical` and `--paper continuous` are the defaults. `--output` must be a `.pdf` filename. Use `--overwrite` to explicitly replace an existing PDF after the complete export succeeds. The app's Save dialog confirms replacement. Success emits a JSON summary containing the ordered notes and their page ranges and exits `0`; a rendering, merge, or setup failure exits `1` without committing the destination PDF.

To work with a separate local copy of the Notes container:

```sh
./export-notes --store /absolute/path/to/copied-notes-container list
```

The copy must contain `NoteStore.sqlite` and the corresponding `Accounts/.../Paper/Bundles` hierarchy, including any SQLite WAL files when it was copied. The app itself reads the default synced store; use the CLI for alternate stores.

## How access is kept read-only

The source NoteStore and drawing databases are opened with SQLite `mode=ro` and `query_only=ON`. A read transaction pins the library while the exporter collects the selected content. The transaction ends before rendering. Missing WAL sidecars trigger a private copy. Drawing snapshots use SQLite backup with the committed WAL state. A stalled backup is bounded and falls back to a stable copy rather than hanging indefinitely. Where a source drawing cannot be opened without creating an SHM file, the exporter copies a stable DB/WAL pair and performs integrity checking and recovery **on that copy**. If sync changes the files during copying, it retries and then fails clearly.

Only selected drawings are copied for export. A temporary, private directory holds their databases. The native decoder receives a synthetic attachment with an in-memory Core Data context, no persistent store, no save calls, and only snapshot paths. Within this short-lived worker, coordinated reads are restricted to the snapshot root and use direct access to immutable copies. This avoids file-coordination service requirements in sandboxed environments. Only referenced original image assets are copied into the private snapshot. Paper `Assets.bundle` files are included alongside the database, which fixes mixed-canvas decoding failures such as mac301 / Lecture-19. Raster handwriting previews are never used. Asset resolution and full-canvas rendering are isolated in a separate worker process. Temporary snapshots are removed when the command exits normally, including handled errors; a force-kill or machine crash may leave a temporary directory.

PDFs are staged and committed atomically. The exporter refuses output inside either the chosen Notes store or the default live Notes container. No changes are made to notes, folders, iCloud metadata, or originals. Full Disk Access is broader than the exporter needs; you can revoke it after use.

## Build and tests

```sh
./build.sh
./test.sh
```

`build.sh` requires Apple's Command Line Tools and Swift. The full Paper worker is built when the selected SDK is version 27 or newer. It rebuilds the app for the current architecture and ad-hoc signs it. Build caches are kept in the system temporary directory, or at `INK_BUILD_DIR` when set.

`test.sh` runs the Python tests and builds `Tests/Fixtures.swift`, which contains synthetic cases for pressure/nib taper, colors, pixel erasing, transforms, dots, whitespace pagination, and the snapshot-only native reader. It leaves a synthetic geometry PDF in the temporary build directory for inspection. When the app has been built, it also runs bulk export through the real CLI and native PDF worker using a synthetic Notes store: both orderings and isolation of a failed drawing are checked.

Version 1.5.0 is covered by 30 Python tests, native geometry/mixed-content/color fixtures, and CLI integration tests. The checks cover UTF-16 text/object order, text styles, typed-only notes, original media generations, copying Paper image assets, bounded snapshots, combined-PDF ordering, and preservation of existing output after a note or merge failure. A4/Letter regressions verify that titles share a page with short drawings and that long handwriting begins on page one, with headers enabled or disabled.

The mixed integration fixture places typed text, vector ink, an original 1200×600 image, more ink, and closing text on one Continuous page, followed by a typed-only note on a second page. Its PDF text is selectable and the original image resolution was verified. A PaperKit fixture also verifies typed canvas text. Earlier geometry checks cover eraser masks, transforms, dots, very long notes, and multi-drawing notes sharing one page.

The actual mac301 folder was verified read-only: all 49 active unlocked notes export into one 49-page Continuous PDF. Lecture-19 retains 1,837 vector strokes, its typed title, and its original 4032×3024 embedded photo. The note and mixed-content fixtures were rendered for visual review, and all combined pages were rendered and checked for blank output. This earlier live-library check predates version 1.5.0. The current build was tested with synthetic notes.

## Export performance

The exporter filters the library before decoding selected notes, runs up to two isolated note renders at a time and merges in the requested order. Quartz writes to disk and checks page counts before publication. Typed lines are drawn directly on their output pages. Upright JPEG attachments can retain their original compressed data, including embedded metadata. Other orientations are transformed at full resolution. Vector contour rounding shares the existing error tolerance.

## Format references

Apple's [PencilKit documentation](https://developer.apple.com/documentation/pencilkit) describes public stroke access. Notes body field mappings, attachment UTIs, and the distinction between classic and modern drawing storage were researched using [apple-notes-mcp](https://github.com/sweetrb/apple-notes-mcp). See `THIRD_PARTY_NOTICES.txt` for its MIT notice. The native Paper reader adapter was implemented and tested locally against the installed NotesShared framework.

## Dark-mode color regression checks

Assignment-1 and Lecture-20 previously exported their stored navy and purple colors without the appearance conversion applied by Notes. Version 1.4 applies adaptation to vector ink, typed body text, and foreground colors in Paper text boxes. Paper shape outlines are adapted too; photo pixels and shape fills are preserved. Text on a filled Paper shape uses that fill as its contrast background.

Native fixtures check the actual navy/purple values from those two notes across Notes dark, black, and slate backgrounds; verify Apple's native converted values where readable; preserve already-readable colors and original mode; retain alpha; and render colored typed text alongside colored vector strokes. The corrected actual notes were rendered and their exported colors checked for contrast.
