#!/usr/bin/env python3
"""Read-only Apple Notes mixed-content PDF exporter with vector handwriting. Python 3.9+, standard library only."""
import argparse
import contextlib
import gzip
import json
import math
import os
from pathlib import Path
import re
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import unicodedata

DEFAULT_STORE = Path.home() / "Library/Group Containers/group.com.apple.notes"
DRAWING_UTIS = {"com.apple.paper", "com.apple.drawing", "com.apple.drawing.2"}
MAX_BLOB = 256 * 1024 * 1024
IMAGE_UTIS = {"public.image", "public.png", "public.jpeg", "public.jpg", "public.heic", "public.heif",
              "public.tiff", "public.avif", "public.webp", "com.compuserve.gif", "com.microsoft.bmp"}


def readonly(path):
    connection = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
    connection.execute("PRAGMA query_only=ON")
    return connection


def fingerprint(path):
    return tuple((p.stat().st_size, p.stat().st_mtime_ns) if p.exists() else None
                 for p in (path, Path(str(path) + "-wal")))


def snapshot_db(source, destination):
    """Use SQLite's backup protocol; stable-copy fallback for WAL stores without SHM.

    The source connection is always mode=ro. All recovery, WAL application, and
    integrity checking happens in the private destination, never in Notes.
    """
    destination.parent.mkdir(parents=True, exist_ok=True)
    try:
        with contextlib.closing(readonly(source)) as src:
            src.execute("BEGIN")
            # Opening can succeed while the first read fails on a missing SHM.
            src.execute("SELECT count(*) FROM sqlite_master").fetchone()
            with contextlib.closing(sqlite3.connect(destination)) as dst:
                started = time.monotonic()
                def progress(status, remaining, total):
                    if time.monotonic() - started > 15:
                        raise sqlite3.OperationalError("Snapshot backup timed out")
                    if status not in (sqlite3.SQLITE_OK, sqlite3.SQLITE_DONE):
                        raise sqlite3.OperationalError("Notes snapshot is busy")
                src.backup(dst, pages=1024, progress=progress, sleep=0.05)
                dst.execute("PRAGMA journal_mode=DELETE")
        return
    except sqlite3.OperationalError:
        if destination.exists():
            destination.unlink()
    # macOS may forbid creating a SHM file beside a source WAL database. Copy
    # the stable DB/WAL pair, then let SQLite read/recover only that private copy.
    for _ in range(3):
        before = fingerprint(source)
        for suffix in ("", "-wal"):
            src = Path(str(source) + suffix)
            dst = Path(str(destination) + suffix)
            if src.exists():
                shutil.copyfile(src, dst)
            elif dst.exists():
                dst.unlink()
        if before == fingerprint(source):
            with contextlib.closing(sqlite3.connect(destination)) as copy:
                if copy.execute("PRAGMA quick_check").fetchone() != ("ok",):
                    raise RuntimeError("The copied drawing database failed its integrity check.")
                copy.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                copy.execute("PRAGMA journal_mode=DELETE")
            return
    raise RuntimeError("This drawing is changing during sync. Wait for Notes to finish syncing and retry.")


def varint(data, offset):
    value = shift = 0
    while offset < len(data) and shift <= 63:
        byte = data[offset]
        offset += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, offset
        shift += 7
    raise ValueError("Invalid protobuf integer")


def fields(data):
    offset = 0
    while offset < len(data):
        tag, offset = varint(data, offset)
        number, wire = tag >> 3, tag & 7
        if not number:
            raise ValueError("Invalid protobuf field")
        if wire == 0:
            value, offset = varint(data, offset)
        elif wire == 2:
            length, offset = varint(data, offset)
            end = offset + length
            if end > len(data):
                raise ValueError("Truncated protobuf")
            value, offset = data[offset:end], end
        elif wire in (1, 5):
            length = 8 if wire == 1 else 4
            value, offset = data[offset:offset + length], offset + length
            if len(value) != length:
                raise ValueError("Truncated protobuf")
        else:
            raise ValueError("Unsupported protobuf wire type")
        yield number, wire, value


def first(data, number):
    return next((v for n, w, v in fields(data) if n == number and w == 2), None)


def body_note(blob):
    if not blob:
        raise ValueError("The note body has not synced yet")
    import io
    with gzip.GzipFile(fileobj=io.BytesIO(blob)) as stream:
        data = stream.read(MAX_BLOB + 1)
    if len(data) > MAX_BLOB:
        raise ValueError("The note body exceeds the decoding limit")
    document = first(data, 2)
    note = first(document, 3) if document else None
    if note is None:
        raise ValueError("Unsupported Notes body structure")
    return note


def body_attachments(blob):
    """Only attachment references in the current body, never stale DB rows."""
    note = body_note(blob)
    result = []
    for n, w, run in fields(note):
        if n != 5 or w != 2:
            continue
        attachment = first(run, 12)
        if attachment is not None:
            identifier, uti = first(attachment, 1), first(attachment, 2)
            if identifier and uti:
                result.append((identifier.decode("utf-8"), uti.decode("utf-8")))
    return result


def scalar(data, number, default=None):
    return next((v for n, w, v in fields(data) if n == number and w == 0), default)


def float_field(data, number, default=None):
    raw = next((v for n, w, v in fields(data) if n == number and w == 5), None)
    if raw is None:
        return default
    value = struct.unpack("<f", raw)[0]
    return value if math.isfinite(value) else default


def text_style(run):
    paragraph, font, color = first(run, 2) or b"", first(run, 3) or b"", first(run, 10)
    style = scalar(paragraph, 1, -1)
    size = float_field(font, 2, {0:28, 1:22, 2:19}.get(style, 17))
    hints = scalar(run, 5, scalar(font, 3, 0))
    result = {"size": size, "bold": bool(hints & 1) or style in (0,1,2), "italic": bool(hints & 2),
              "underline": scalar(run, 6, 0) == 1, "strike": scalar(run, 7, 0) == 1,
              "alignment": scalar(paragraph, 2, 0), "indent": scalar(paragraph, 4, 0)}
    name = first(font,1)
    if name:
        result["fontName"] = name.decode("utf-8")
    elif style == 4:
        result["fontName"] = "Menlo"
    baseline = scalar(run,8,0)
    if baseline >= 1 << 63:
        baseline -= 1 << 64
    if baseline:
        result["baseline"] = 5 if baseline > 0 else -5
    if color:
        result["color"] = [min(1,max(0,float_field(color,k,1 if k == 4 else 0))) for k in range(1,5)]
    if style in (100,101,102,103):
        result["listStyle"] = style
        result["checked"] = scalar(first(paragraph,5) or b"",2,0) == 1
    return result


def body_blocks(blob):
    """Decode text runs and object markers in UTF-16 order, as Notes stores them."""
    note = body_note(blob)
    text = (first(note, 2) or b"").decode("utf-8")
    runs = [v for n,w,v in fields(note) if n == 5 and w == 2]
    if not runs:
        return [{"kind":"text", "text":text, "spans":[]}] if text.strip() else []
    if all(scalar(r,1) is None for r in runs):
        # Old marker-only documents (and compatibility fixtures) have no run
        # lengths. Never guess positions when actual typed text is present.
        markers = body_attachments(blob)
        if not text.replace("\ufffc", "").strip():
            return [{"kind":"attachment", "identifier":i, "uti":u} for i,u in markers]
        if not markers:
            return [{"kind":"text", "text":text, "spans":[]}]
        raise ValueError("Typed text and attachment positions have no valid run lengths")
    encoded = text.encode("utf-16-le")
    offset = 0
    blocks, chunks, spans = [], [], []
    units = 0
    numbers = {}
    def append_text(value, style):
        nonlocal units
        for part in value.splitlines(keepends=True):
            if style.get("listStyle") and (not chunks or chunks[-1].endswith("\n")) and part.strip():
                kind = style["listStyle"]
                if kind == 102:
                    indent = style.get("indent",0)
                    numbers[indent] = numbers.get(indent,0) + 1
                    prefix = str(numbers[indent]) + ". "
                else:
                    prefix = {100:"• ",101:"- ",103:"☑ " if style.get("checked") else "☐ "}[kind]
                part = prefix + part
            length = len(part.encode("utf-16-le")) // 2
            chunks.append(part);spans.append(dict(style,start=units,length=length));units += length
    def flush():
        nonlocal units
        value = "".join(chunks)
        if value.strip():
            # Object separators are laid out as content-block gaps; trim only
            # surrounding newlines, preserving internal spacing and indentation.
            leading = len(value) - len(value.lstrip("\r\n"))
            value = value.strip("\r\n")
            end = leading + len(value.encode("utf-16-le")) // 2
            clipped = []
            for span in spans:
                lo,hi = max(leading,span["start"]),min(end,span["start"]+span["length"])
                if hi > lo:
                    clipped.append(dict(span,start=lo-leading,length=hi-lo))
            blocks.append({"kind":"text", "text":value, "spans":clipped})
        chunks.clear();spans.clear();units=0
    for run in runs:
        length = scalar(run,1)
        if length is None or length < 0 or (offset+length)*2 > len(encoded):
            raise ValueError("Invalid text run length in Notes body")
        value = encoded[offset*2:(offset+length)*2].decode("utf-16-le")
        offset += length
        attachment = first(run,12)
        style = text_style(run)
        if attachment:
            identifier,uti = first(attachment,1),first(attachment,2)
            if not identifier or not uti:
                raise ValueError("Malformed attachment marker")
            identifier,uti = identifier.decode("utf-8"),uti.decode("utf-8")
            if uti.startswith("com.apple.notes.inlinetextattachment"):
                append_text(value.replace("\ufffc", ""),style)
            else:
                parts = value.split("\ufffc")
                if len(parts) == 1:
                    raise ValueError("Attachment marker has no object character")
                for index,part in enumerate(parts):
                    append_text(part,style)
                    if index < len(parts)-1:
                        flush();blocks.append({"kind":"attachment", "identifier":identifier, "uti":uti})
        else:
            if "\ufffc" in value:
                raise ValueError("An object character has no attachment metadata")
            append_text(value,style)
    if offset*2 != len(encoded):
        raise ValueError("Incomplete Notes text runs")
    flush()
    return blocks


@contextlib.contextmanager
def store_copy(store):
    with tempfile.TemporaryDirectory(prefix="ink-notes-") as folder:
        root = Path(folder).resolve()
        os.chmod(root, 0o700)
        (root / ".ink-export-snapshot").touch(mode=0o600)
        db = root / "NoteStore.sqlite"
        try:
            snapshot_db(store / "NoteStore.sqlite", db)
        except (OSError, sqlite3.Error) as exc:
            raise RuntimeError("Cannot read Apple Notes. Enable Full Disk Access for Ink Notes Exporter (or Terminal when using the CLI), quit and reopen it, then retry. Notes must be synced to this Mac.") from exc
        with contextlib.closing(readonly(db)) as connection:
            connection.row_factory = sqlite3.Row
            yield root, connection


def inventory(connection):
    columns = {r[1] for r in connection.execute("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)")}
    required = {"Z_PK", "Z_ENT", "ZIDENTIFIER", "ZTYPEUTI", "ZNOTE", "ZFOLDER", "ZTITLE1"}
    if not required <= columns:
        raise RuntimeError("This Notes database schema is not supported.")
    def col(name, fallback="NULL", alias="n"):
        return alias + "." + name if name in columns else fallback
    where = ["n.Z_ENT=(SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='ICNote')", "n.ZFOLDER IS NOT NULL"]
    for name in ("ZMARKEDFORDELETION", "ZISPASSWORDPROTECTED"):
        if name in columns:
            where.append("COALESCE(n." + name + ",0)=0")
    if "ZFOLDERTYPE" in columns:
        where.append("COALESCE(f.ZFOLDERTYPE,0)<>1")
    creation_columns = [col(name) for name in ("ZCREATIONDATE3", "ZCREATIONDATE1", "ZCREATIONDATE") if name in columns]
    created = "COALESCE(" + ",".join(creation_columns + ["NULL"]) + ")" if creation_columns else "NULL"
    contexts = folder_contexts(connection, columns)
    query = """SELECT n.Z_PK id, n.ZIDENTIFIER identifier, COALESCE(n.ZTITLE1,'Untitled') title,
        COALESCE(f.ZTITLE2,'Notes') folder, n.ZFOLDER folderId, d.ZDATA body, %s modified, %s created
        FROM ZICCLOUDSYNCINGOBJECT n LEFT JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK=n.ZFOLDER
        LEFT JOIN ZICNOTEDATA d ON d.ZNOTE=n.Z_PK WHERE %s ORDER BY modified DESC,n.Z_PK DESC""" % (col("ZMODIFICATIONDATE1", "0"), created, " AND ".join(where))
    attachment_rows = connection.execute("SELECT * FROM ZICCLOUDSYNCINGOBJECT WHERE ZTYPEUTI IS NOT NULL" +
        (" AND COALESCE(ZMARKEDFORDELETION,0)=0" if "ZMARKEDFORDELETION" in columns else "")).fetchall()
    attachments = {(r["ZNOTE"], r["ZIDENTIFIER"]): r for r in attachment_rows}
    notes = []
    for row in connection.execute(query):
        try:
            markers = body_attachments(row["body"])
            content = body_blocks(row["body"])
        except (ValueError, OSError, EOFError):
            continue
        drawings = [attachments[(row["id"], ident)] for ident, uti in markers
                    if uti in DRAWING_UTIS and (row["id"], ident) in attachments]
        if content:
            notes.append({"id": row["id"], "identifier": row["identifier"], "title": row["title"],
                          "folder": row["folder"], "folderId": row["folderId"],
                          "folderPath": contexts.get(row["folderId"], row["folder"]),
                          "created": row["created"] if row["created"] is not None and math.isfinite(row["created"]) else None,
                          "drawings": len(drawings), "_rows": drawings,
                          "images":sum(uti in IMAGE_UTIS for _,uti in markers),
                          "textCharacters":sum(len(b["text"]) for b in content if b["kind"] == "text"),
                          "_body":content,"_attachments":{i:attachments.get((row["id"],i)) for i,u in markers},
                          "otherAttachments":sum(uti not in DRAWING_UTIS and uti not in IMAGE_UTIS for _,uti in markers)})
    return notes


def folder_contexts(connection, columns):
    """Folder identity is its database key, never its possibly duplicated title."""
    parent = "ZPARENT" if "ZPARENT" in columns else "NULL"
    owner = "ZOWNER" if "ZOWNER" in columns else "NULL"
    rows = connection.execute("SELECT Z_PK,ZTITLE2,%s parent,%s owner FROM ZICCLOUDSYNCINGOBJECT WHERE ZTITLE2 IS NOT NULL" % (parent, owner))
    folders = {r["Z_PK"]: dict(r) for r in rows}
    account_columns = [n for n in ("ZNAME", "ZACCOUNTNAMEFORACCOUNTLISTSORTING", "ZIDENTIFIER") if n in columns]
    name = "COALESCE(" + ",".join(account_columns + ["'Account'"]) + ")"
    accounts = dict(connection.execute("SELECT Z_PK,%s FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT=(SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='ICAccount')" % name))
    result = {}
    for pk in folders:
        components, seen, current, account = [], set(), pk, None
        while current in folders and current not in seen and len(seen) < 128:
            seen.add(current)
            row = folders[current]
            components.append(row["ZTITLE2"] or "Notes")
            account = accounts.get(row["owner"], account)
            current = row["parent"]
        if account:
            components.append(account)
        result[pk] = " / ".join(reversed(components))
    return result


def list_folders(notes):
    folders = {}
    for note in notes:
        folder = folders.setdefault(note["folderId"], {"id": note["folderId"], "name": note["folder"],
                                                      "path": note["folderPath"], "notes": 0})
        folder["notes"] += 1
    return sorted(folders.values(), key=lambda f: (title_key(f["path"]), f["id"]))


def title_key(title):
    text = unicodedata.normalize("NFKD", title).casefold()
    text = "".join(c for c in text if not unicodedata.combining(c))
    return tuple((1, int(part)) if part.isdecimal() else (0, part)
                 for part in re.split(r"([0-9]+)", text))


def sorted_notes(notes, order="alphabetical"):
    def key(note):
        alpha = (title_key(note["title"]), note["id"])
        if order == "date-added":
            created = note.get("created")
            return ((created if created is not None else math.inf),) + alpha
        return alpha
    return sorted(notes, key=key)


def safe_component(value):
    if not value or not re.fullmatch(r"[A-Za-z0-9_-]+", value):
        raise RuntimeError("An attachment identifier is malformed.")
    return value


def find_bundle(store, identifier):
    identifier = safe_component(identifier)
    candidates = list((store / "Accounts").glob("*/Paper/Bundles/" + identifier + ".bundle"))
    candidates.append(store / "Paper/Bundles" / (identifier + ".bundle"))
    found = []
    for p in candidates:
        if p.is_dir():
            resolved = p.resolve()
            if not resolved.is_relative_to(store.resolve()):
                raise RuntimeError("A drawing path leaves the Notes store.")
            found.append(resolved)
    if len(found) != 1:
        raise RuntimeError("The drawing bundle is missing or ambiguous. Open the note in Notes and wait for iCloud to download it.")
    return found[0]


def copy_drawing(store, root, row, index):
    kind = "paper" if row["ZTYPEUTI"] == "com.apple.paper" else "classic"
    if kind == "paper":
        source = find_bundle(store, row["ZIDENTIFIER"])
        destination = root / (str(index) + "-" + source.name)
        snapshot_db(source / "Database/data.sqlite3", destination / "Database/data.sqlite3")
        assets = source / "Assets.bundle"
        if assets.is_dir():
            for asset in assets.rglob("*"):
                if not asset.is_file():
                    continue
                if not asset.resolve().is_relative_to(store.resolve()):
                    raise RuntimeError("A Paper asset path leaves the Notes store.")
                target = destination / "Assets.bundle" / asset.relative_to(assets)
                target.parent.mkdir(parents=True,exist_ok=True)
                shutil.copyfile(asset,target)
        path = destination
    else:
        blob = next((row[k] for k in ("ZMERGEABLEDATA1", "ZMERGEABLEDATA") if k in row.keys() and row[k]), None)
        if not blob or len(blob) > MAX_BLOB:
            raise RuntimeError("Classic drawing data is missing or exceeds the decoding limit.")
        path = root / (str(index) + ".pkdrawing")
        path.write_bytes(blob)
    return {"kind": kind, "path": str(path), "width": row["ZSIZEWIDTH"] or 0,
            "height": row["ZSIZEHEIGHT"] or 0}


def copy_media(store, root, row, connection, index):
    if "ZMEDIA" not in row.keys() or not row["ZMEDIA"]:
        raise RuntimeError("An inserted image or PDF has no locally synced media record.")
    media = connection.execute("SELECT * FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?",(row["ZMEDIA"],)).fetchone()
    if media is None:
        raise RuntimeError("The inserted media record is missing.")
    identifier = safe_component(media["ZIDENTIFIER"])
    filename = media["ZFILENAME"] if "ZFILENAME" in media.keys() else None
    if not filename or Path(filename).name != filename or "\\" in filename:
        raise RuntimeError("The media filename is missing or invalid.")
    generation = next((media[k] for k in ("ZGENERATION1","ZGENERATION") if k in media.keys() and media[k]),None)
    bases = list((store/"Accounts").glob("*/Media/"+identifier)) + [store/"Media"/identifier]
    candidates = []
    for base in bases:
        if generation:
            candidates.append(base/safe_component(generation)/filename)
        candidates.append(base/filename)
    paths = [p.resolve() for p in candidates if p.is_file()]
    paths = list(dict.fromkeys(paths))
    if len(paths) != 1 or not paths[0].is_relative_to(store.resolve()):
        raise RuntimeError("The original image or PDF is not uniquely available locally. Open the note in Notes to finish downloading it, then retry.")
    output = root/("media-"+str(index)+Path(filename).suffix)
    shutil.copyfile(paths[0],output)
    return output


def copy_content(args,root,note,connection):
    if "_body" not in note:
        return [copy_drawing(args.store,root,r,i) for i,r in enumerate(note["_rows"])]
    result = []
    for index,block in enumerate(note["_body"]):
        if block["kind"] == "text":
            result.append(dict(block,path="",width=768,height=0))
            continue
        row = note["_attachments"].get(block["identifier"])
        if row is None:
            raise RuntimeError("An attachment referenced by this note has not synced locally.")
        uti = block["uti"]
        if uti in DRAWING_UTIS:
            result.append(copy_drawing(args.store,root,row,index))
        elif uti in IMAGE_UTIS or uti in ("com.adobe.pdf","public.pdf"):
            path = copy_media(args.store,root,row,connection,index)
            result.append({"kind":"image" if uti in IMAGE_UTIS else "pdf","path":str(path),"width":768,"height":0})
        elif uti == "public.url" and "ZURLSTRING" in row.keys() and row["ZURLSTRING"]:
            result.append({"kind":"text","path":"","width":768,"height":0,"text":row["ZURLSTRING"],"spans":[]})
        else:
            raise RuntimeError("This note contains an unsupported attachment type: "+uti)
    return result


def pdf_output(args):
    output = Path(args.output).expanduser().resolve()
    if output.suffix.lower() != ".pdf":
        raise RuntimeError("The output filename must end in .pdf.")
    if output.is_relative_to(args.store.resolve()) or output.is_relative_to(DEFAULT_STORE.resolve()):
        raise RuntimeError("Refusing to write inside the Notes store.")
    if output.exists() and not args.overwrite:
        raise RuntimeError("Output already exists. Choose another path or pass --overwrite.")
    output.parent.mkdir(parents=True, exist_ok=True)
    return output


def render_options(args):
    return {"paper": args.paper, "background": args.background, "ink": args.ink,
            "margin": args.margin, "header": not args.no_header}


def native_job(args, root, request, filename="rendered.pdf", command="--render"):
    manifest = root / (filename + ".json")
    manifest.write_text(json.dumps(request), encoding="utf-8")
    generated = root / filename
    native = Path(args.native).resolve() if args.native else Path(__file__).resolve().parents[1] / "MacOS/InkNotesExporter"
    worker = subprocess.run([str(native), command, str(manifest), str(generated)],
                            capture_output=True, text=True, timeout=600)
    if worker.returncode:
        detail = worker.stdout.strip() or worker.stderr.strip()
        if worker.returncode < 0:
            detail = "The native PDF worker stopped unexpectedly. This Notes version or drawing may not be supported. No PDF was saved."
        raise RuntimeError(detail[-2000:] or "The native PDF worker failed. No PDF was saved.")
    report = json.loads(worker.stdout)
    if not generated.is_file() or generated.stat().st_size < 100:
        raise RuntimeError("The native worker did not create a valid PDF.")
    return report, generated


def commit_pdf(generated, output, overwrite=False):
    # Stage on the destination filesystem, then commit atomically. A failed
    # render or merge never replaces an existing PDF or leaves a partial export.
    fd, staged = tempfile.mkstemp(prefix=".ink-export-", suffix=".pdf", dir=output.parent)
    try:
        with os.fdopen(fd, "wb") as stream, generated.open("rb") as source:
            shutil.copyfileobj(source, stream)
            stream.flush()
            os.fsync(stream.fileno())
        if overwrite:
            os.replace(staged, output)
        else:
            os.link(staged, output)
            os.unlink(staged)
    finally:
        if os.path.exists(staged):
            os.unlink(staged)


def export_note(args, root, connection, note=None):
    if note is None:
        notes = inventory(connection)
        note = next((n for n in notes if str(n["id"]) == args.note or n["identifier"] == args.note), None)
    if note is None:
        raise RuntimeError("No unlocked, active note matches that ID. Use the list command.")
    output = pdf_output(args)
    drawings = copy_content(args,root,note,connection)
    request = {"snapshotRoot": str(root), "title": note["title"], "drawings": drawings,
               "options": render_options(args)}
    report, generated = native_job(args, root, request)
    commit_pdf(generated, output, args.overwrite)
    report.update(output=str(output), bytes=output.stat().st_size, drawings=note["drawings"] if "drawings" in note else len(drawings))
    return report


def export_folder(args, root, connection):
    notes = inventory(connection)
    folders = list_folders(notes)
    # Prefer exact numeric identity, then full path, then an unambiguous leaf.
    selected = [f for f in folders if str(f["id"]) == args.folder]
    if not selected:
        selected = [f for f in folders if f["path"].casefold() == args.folder.casefold()]
    if not selected:
        selected = [f for f in folders if f["name"].casefold() == args.folder.casefold()]
    if len(selected) != 1:
        raise RuntimeError("Folder not found or its name is ambiguous. Use a folder ID from the folders command.")
    folder = selected[0]
    notes = sorted_notes([n for n in notes if n["folderId"] == folder["id"]], args.sort)
    output = pdf_output(args)
    report = {"output": str(output), "folder": folder, "sort": args.sort,
              "dateAddedBasis": "noteCreationDate", "total": len(notes),
              "succeeded": 0, "failed": 0, "completed": False, "pages": 0, "images":0,"textCharacters":0,"strokes":0,"entries": []}
    pdfs = []
    for index, note in enumerate(notes, 1):
        entry = {"noteId": note["id"], "title": note["title"], "created": note.get("created")}
        note_pdf = root / ("note-" + str(index) + ".pdf")
        note_root = root / ("note-" + str(index))
        try:
            note_root.mkdir()
            (note_root / ".ink-export-snapshot").touch(mode=0o600)
            note_args = argparse.Namespace(**vars(args))
            note_args.note, note_args.output, note_args.overwrite = str(note["id"]), str(note_pdf), False
            result = export_note(note_args, note_root, connection, note=note)
            if args.paper == "continuous" and result["pages"] != 1:
                raise RuntimeError("Continuous export must produce exactly one page per note.")
            entry.update(pages=result["pages"], strokes=result["strokes"], warnings=result["warnings"],
                         images=result.get("images",0),textCharacters=result.get("textCharacters",0),
                         firstPage=report["pages"] + 1, lastPage=report["pages"] + result["pages"])
            report["pages"] += result["pages"]
            report["strokes"] += result["strokes"]
            report["images"] += result.get("images",0)
            report["textCharacters"] += result.get("textCharacters",0)
            report["succeeded"] += 1
            pdfs.append(str(note_pdf))
        except Exception as exc:
            raise RuntimeError("Could not export note %r: %s. No combined PDF was saved; any existing PDF was kept." % (note["title"], exc)) from exc
        finally:
            if note_root.exists():
                shutil.rmtree(note_root)
        report["entries"].append(entry)
    request = {"snapshotRoot": str(root), "title": folder["path"], "pdfs": pdfs, "options": render_options(args)}
    merged, generated = native_job(args, root, request, filename="combined.pdf", command="--merge")
    if merged["pages"] != report["pages"]:
        raise RuntimeError("The combined PDF page count did not match the notes. No PDF was saved.")
    commit_pdf(generated, output, args.overwrite)
    report["completed"] = True
    report["bytes"] = output.stat().st_size
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", type=lambda s: Path(s).expanduser(), default=DEFAULT_STORE, help="Notes container or a local copy containing NoteStore.sqlite")
    parser.add_argument("--native", help="Path to the compiled native app executable")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("list", help="List unlocked, active notes with locally synced content")
    sub.add_parser("folders", help="List source folder IDs, full paths, and note counts")
    export = sub.add_parser("export", help="Export a note's handwriting, typed text, images and PDFs in body order")
    export.add_argument("--note", required=True, help="Numeric note ID or Notes UUID from list")
    export.add_argument("--overwrite", action="store_true")
    bulk = sub.add_parser("export-folder", help="Export a folder's notes into one ordered PDF; Continuous uses one page per note")
    bulk.add_argument("--folder", required=True, help="Folder ID, full path, or unambiguous name from folders")
    bulk.add_argument("--sort", choices=["alphabetical", "date-added"], default="alphabetical")
    bulk.add_argument("--overwrite", action="store_true")
    for command in (export, bulk):
        command.add_argument("--output", required=True, help="PDF filename")
        command.add_argument("--paper", choices=["continuous", "a4", "letter"], default="continuous")
        command.add_argument("--background", default="#1C1C1E")
        command.add_argument("--ink", choices=["dark", "original"], default="dark")
        command.add_argument("--margin", type=float, default=32)
        command.add_argument("--no-header", action="store_true")
    args = parser.parse_args()
    try:
        args.store = args.store.resolve()
        with store_copy(args.store) as (root, connection):
            if args.command == "list":
                result = [{k: v for k, v in n.items() if not k.startswith("_")} for n in inventory(connection)]
            elif args.command == "folders":
                result = list_folders(inventory(connection))
            elif args.command == "export-folder":
                result = export_folder(args, root, connection)
            else:
                result = export_note(args, root, connection)
        print(json.dumps(result))
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
