<p align="center">
  <img src="Assets/InkPort.svg" width="112" alt="InkPort pencil and export arrow">
</p>

<h1 align="center">InkPort</h1>

Export an Apple Note or a whole folder to **one PDF** on macOS. Handwriting is saved as vector strokes with native PencilKit and modern Paper canvas support.

InkPort works entirely locally by reading your Apple Notes library, and unlike the default export options, handwriting is not rasterized into lower quality images.

![InkPort previewing a trigonometry note with a hand-drawn unit circle on slate paper](Assets/InkPort-preview.png)

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="#export-a-pdf">Export a PDF</a> ·
  <a href="#command-line">Command line</a> ·
  <a href="#development">Development</a>
</p>

## Features

- **Handwriting and drawing** is saved as vectors.
- **Mixed content** preserves the order of handwriting, selectable text, tables, images and attached PDFs.
- **Bulk export** allows exporting multiple notes in a folder into a single PDF .
- **Live preview** shows how your note will look on continuous, A4 or Letter pages with a light or dark background.
- **Automatic compression** shrinks PDF files when it can, preserving vector strokes.

## Get started

You need **macOS 14 or later** and Apple’s Command Line Tools. InkPort uses the Python 3 interpreter they provide.

> [!NOTE]
> Notes with images or text boxes inside modern Paper canvases need **macOS 27** and a build made with the macOS 27 SDK or newer. Full disk access is required to read the stored apple notes.

1. Run `xcode-select --install` in Terminal if you need the Command Line Tools.
2. If you have the [macOS release ZIP](https://github.com/truedodo/inkport/releases), unzip it and move **InkPort.app** to Applications. To build from source, run `./build.sh` in the repository folder.
3. Open **InkPort.app** and click **Open Full Disk Access**. Add and enable InkPort under **System Settings → Privacy & Security → Full Disk Access**.
4. Quit and reopen InkPort.

## Export a PDF

**One note:** Search or browse the sidebar and select a note, then click **Export PDF** to save it.

**A folder:** Select a folder from **All folders** and click **Export Folder**.

| Choose       | Best for            | Page layout                                           |
| ------------ | ------------------- | ----------------------------------------------------- |
| Continuous   | Scrolling on screen | One note occupies one page, with variable page sizes. |
| A4 or Letter | Printing            | Long notes are broken down into multiple pages.       |

Choose a background with the **color swatches** and toggle contrast and page numbers.

## Command line

Build the app first and grant **Terminal** Full Disk Access. From the repository folder, run:

```sh
./export-notes list
./export-notes folders
```

Replace the example IDs with values from the commands above.

```sh
./export-notes export --note 42 --paper a4 --output "Lecture.pdf"
./export-notes export-folder --folder 7 --sort date-added --output "Course.pdf"
```

Notes accept a numeric ID or UUID. Folders accept an ID, full path, or unique name. Commands print JSON to stdout. Errors go to stderr and return a nonzero exit code.

<details>
<summary>Export options and copied libraries</summary>

| Option | Values and defaults |
| --- | --- |
| `--paper` | `continuous` (default), `a4`, `letter` |
| `--sort` | `alphabetical` (default) or `date-added` for folders |
| `--background` | Six-digit hex color, default `'#1C1C1E'` |
| `--ink` | `dark` (default) adapts contrast. `original` preserves stored colors. |
| `--margin` | Margin in points, default `32` |
| `--no-header` | Hide titles and page numbers |
| `--overwrite` | Allow replacement of an existing PDF after a successful export |

To use a copied Notes container, put `--store` **before** the command. Keep `NoteStore.sqlite`, its WAL files, and the original account, media, and drawing folders together.

```sh
./export-notes --store "/path/to/notes-copy" list
```

</details>

## Development

Run the build before the full suite so integration tests use the current app. Tests use synthetic notes and require no Full Disk Access.

```sh
./build.sh
./test.sh
codesign --verify --deep --strict InkPort.app
```


For Python-only changes, run `/usr/bin/python3 -B -m unittest discover -s Tests -v`. Rebuild before testing the GUI because the app bundles a copy of the Python script.

| Area                                   | Start here                                                                                |
| -------------------------------------- | ----------------------------------------------------------------------------------------- |
| SwiftUI and PDF preview                | [App.swift](Source/App.swift)                                                             |
| Notes decoding, CLI, and folder export | [exporter.py](Source/exporter.py)                                                         |
| Vector ink, pagination, and PDF output | [Renderer.swift](Source/Renderer.swift) · [MixedContent.swift](Source/MixedContent.swift) |
| Modern Paper canvases                  | [PaperReader.swift](Source/PaperReader.swift) · [NotesBridge.m](Source/NotesBridge.m)     |

For implementation details and test coverage, see [AGENTS.md](AGENTS.md). See [third-party notices](THIRD_PARTY_NOTICES.txt).
