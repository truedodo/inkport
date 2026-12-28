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
import zlib
from concurrent.futures import ThreadPoolExecutor

DEFAULT_STORE = Path.home() / "Library/Group Containers/group.com.apple.notes"
DRAWING_UTIS = {"com.apple.paper", "com.apple.drawing", "com.apple.drawing.2"}
PDF_UTIS = {"com.adobe.pdf", "public.pdf"}
MAX_BLOB = 256 * 1024 * 1024
IMAGE_UTIS = {"public.image", "public.png", "public.jpeg", "public.jpg", "public.heic", "public.heif",
              "public.tiff", "public.avif", "public.webp", "com.compuserve.gif", "com.microsoft.bmp"}
NOTES_ACCESS_ERROR = ("Cannot read Apple Notes. Enable Full Disk Access for Ink Notes Exporter "
                      "(or Terminal when using the CLI), quit and reopen it, then retry. "
                      "Notes must be synced to this Mac.")


def readonly(path):
    connection = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
    try:
        connection.execute("PRAGMA query_only=ON")
    except sqlite3.Error:
        connection.close()
        raise
    return connection


def source_reader(path):
    # SQLite can create WAL and SHM files even with mode=ro. If the database
    # uses WAL and either sidecar is absent, recover a private copy instead.
    with path.open("rb") as stream:
        header = stream.read(20)
    if 2 in header[18:20] and not all(Path(str(path) + suffix).is_file()
                                     for suffix in ("-wal", "-shm")):
        raise sqlite3.OperationalError("Missing WAL sidecar")
    connection = readonly(path)
    try:
        connection.execute("BEGIN")
        connection.execute("SELECT count(*) FROM sqlite_master").fetchone()
    except sqlite3.Error:
        connection.close()
        raise
    return connection


def fingerprint(path):
    def stamp(p):
        try:
            stat = p.stat()
        except FileNotFoundError:
            return None
        return stat.st_ino, stat.st_size, stat.st_mtime_ns
    return tuple(stamp(Path(str(path) + suffix)) for suffix in ("", "-wal", "-journal"))


def snapshot_db(source, destination):
    """Use SQLite's backup protocol; stable-copy fallback for WAL stores without SHM.

    The source connection is always mode=ro. All recovery, WAL application, and
    integrity checking happens in the private destination, never in Notes.
    """
    destination.parent.mkdir(parents=True, exist_ok=True)
    try:
        with contextlib.closing(source_reader(source)) as src:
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
    # Copy the database and its recovery files, never the transient SHM index.
    copy_stable_db(source, destination)


def copy_stable_db(source, destination):
    for _ in range(3):
        before = fingerprint(source)
        try:
            for suffix in ("", "-wal", "-journal"):
                src = Path(str(source) + suffix)
                dst = Path(str(destination) + suffix)
                if src.exists():
                    shutil.copyfile(src, dst)
                elif dst.exists():
                    dst.unlink()
        except FileNotFoundError:
            if before != fingerprint(source):
                continue
            raise
        if before[0] is not None and before == fingerprint(source):
            with contextlib.closing(sqlite3.connect(destination)) as copy:
                if copy.execute("PRAGMA quick_check").fetchone() != ("ok",):
                    raise RuntimeError("The copied database failed its integrity check.")
                copy.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                copy.execute("PRAGMA journal_mode=DELETE")
            return
    raise RuntimeError("The database is changing during sync. Wait for Notes to finish syncing and retry.")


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
    return attachment_markers(r for n, w, r in fields(body_note(blob)) if n == 5 and w == 2)


def attachment_markers(runs):
    return [decode_marker(attachment) for run in runs
            if (attachment := first(run, 12)) is not None]


def decode_marker(attachment):
    identifier, uti = first(attachment, 1), first(attachment, 2)
    if not identifier or not uti:
        raise ValueError("Malformed attachment marker")
    return identifier.decode("utf-8"), uti.decode("utf-8")


def attributes(data):
    """Read each style field once, using its first occurrence for each wire type."""
    result = {}
    for number, wire, value in fields(data):
        result.setdefault((number, wire), value)
    return result


def float_field(values, number, default):
    raw = values.get((number, 5))
    if raw is None:
        return default
    value = struct.unpack("<f", raw)[0]
    return value if math.isfinite(value) else default


def text_style(run, summary):
    paragraph = attributes(run.get((2, 2), b""))
    style = paragraph.get((1, 0), -1)
    result = {}
    if style in (100,101,102,103):
        result["listStyle"] = style
        result["indent"] = paragraph.get((4, 0), 0)
        result["checked"] = attributes(paragraph.get((5, 2), b"")).get((2, 0)) == 1
    font = attributes(run.get((3, 2), b""))
    color = attributes(run.get((10, 2), b""))
    name = font.get((1, 2))
    if name:
        result["fontName"] = name.decode("utf-8")
    elif style == 4:
        result["fontName"] = "Menlo"
    if summary:
        return result
    size = float_field(font, 2, {0:28, 1:22, 2:19}.get(style, 17))
    hints = run.get((5, 0), font.get((3, 0), 0))
    result.update(size=size, bold=bool(hints & 1) or style in (0,1,2), italic=bool(hints & 2),
                  underline=run.get((6, 0)) == 1, strike=run.get((7, 0)) == 1,
                  alignment=paragraph.get((2, 0), 0), indent=paragraph.get((4, 0), 0))
    baseline = run.get((8, 0), 0)
    if baseline >= 1 << 63:
        baseline -= 1 << 64
    if baseline:
        result["baseline"] = 5 if baseline > 0 else -5
    if color:
        result["color"] = [min(1,max(0,float_field(color,k,1 if k == 4 else 0))) for k in range(1,5)]
    return result


def body_blocks(blob, *, summary=False):
    """Decode text runs and object markers in UTF-16 order, as Notes stores them."""
    note = body_note(blob)
    text = (first(note, 2) or b"").decode("utf-8")
    runs = [v for n,w,v in fields(note) if n == 5 and w == 2]
    if not runs:
        if "\ufffc" in text:
            raise ValueError("An object character has no attachment metadata")
        return [{"kind":"text", "text":text, "spans":[]}] if text.strip() else []
    if all(not any(n == 1 and w == 0 for n, w, _ in fields(r)) for r in runs):
        # Old marker-only documents (and compatibility fixtures) have no run
        # lengths. Never guess positions when actual typed text is present.
        markers = attachment_markers(runs)
        if not text.replace("\ufffc", "").strip():
            return [{"kind":"attachment", "identifier":i, "uti":u} for i,u in markers]
        if not markers and "\ufffc" not in text:
            return [{"kind":"text", "text":text, "spans":[]}]
        raise ValueError("Typed text and attachment positions have no valid run lengths")
    encoded = text.encode("utf-16-le")
    offset = 0
    blocks, chunks, spans = [], [], []
    units = 0
    numbers = {}
    def append_text(value, style):
        nonlocal units
        if not value:
            return
        if summary and "listStyle" not in style:
            chunks.append(value)
            return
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
            chunks.append(part)
            if not summary:
                length = len(part.encode("utf-16-le")) // 2
                spans.append(dict(style, start=units, length=length))
                units += length
    def flush():
        nonlocal units
        value = "".join(chunks)
        if value.strip():
            # Object separators are laid out as content-block gaps; trim only
            # surrounding newlines, preserving internal spacing and indentation.
            leading = len(value) - len(value.lstrip("\r\n"))
            end = units - (len(value) - len(value.rstrip("\r\n")))
            value = value.strip("\r\n")
            clipped = []
            for span in spans:
                lo,hi = max(leading,span["start"]),min(end,span["start"]+span["length"])
                if hi > lo:
                    clipped.append(dict(span,start=lo-leading,length=hi-lo))
            blocks.append({"kind":"text", "text":value, "spans":clipped})
        chunks.clear();spans.clear();units=0
    for raw_run in runs:
        run = attributes(raw_run)
        length = run.get((1, 0))
        if length is None or length < 0 or (offset+length)*2 > len(encoded):
            raise ValueError("Invalid text run length in Notes body")
        value = encoded[offset*2:(offset+length)*2].decode("utf-16-le")
        offset += length
        attachment = run.get((12, 2))
        style = text_style(run, summary) if value != "\ufffc" else {}
        if attachment is not None:
            identifier, uti = decode_marker(attachment)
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
def open_inventory(store, root):
    """Pin a read-only SQLite snapshot only while collecting the export plan."""
    source = store / "NoteStore.sqlite"
    try:
        try:
            connection = source_reader(source)
        except sqlite3.OperationalError:
            db = root / "NoteStore.sqlite"
            copy_stable_db(source, db)
            connection = readonly(db)
    except (OSError, sqlite3.Error, RuntimeError) as exc:
        raise RuntimeError(NOTES_ACCESS_ERROR) from exc
    with contextlib.closing(connection):
        connection.row_factory = sqlite3.Row
        try:
            yield connection
        except sqlite3.Error as exc:
            raise RuntimeError(NOTES_ACCESS_ERROR) from exc


def numeric_id(value):
    if value.isascii() and value.isdecimal() and len(value) <= 19:
        number = int(value)
        if number <= (1 << 63) - 1 and str(number) == value:
            return number
    return None


def inventory(connection, *, note_id=None, folder=None, summary=False):
    columns = {r[1] for r in connection.execute("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)")}
    required = {"Z_PK", "Z_ENT", "ZIDENTIFIER", "ZTYPEUTI", "ZNOTE", "ZFOLDER", "ZTITLE1", "ZTITLE2"}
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
    contexts = folder_contexts(connection, columns, match=folder)
    parameters = []
    if note_id is not None:
        pk = numeric_id(note_id)
        if pk is not None:
            where.append("(n.Z_PK=? OR n.ZIDENTIFIER=?)")
            parameters.extend([pk, note_id])
        else:
            where.append("n.ZIDENTIFIER=?")
            parameters.append(note_id)
    if folder is not None:
        # Keep name/path matches as candidates for numeric names and ambiguous
        # leaves. Final selection still uses active, decodable notes only.
        candidates = list(contexts)
        if len(candidates) < 900:
            matches = []
            if candidates:
                matches.append("n.ZFOLDER IN (%s)" % ",".join("?" for _ in candidates))
                parameters.extend(candidates)
            if folder.casefold() == "notes":
                matches.append("f.ZTITLE2 IS NULL")
            elif (pk := numeric_id(folder)) is not None:
                matches.append("n.ZFOLDER=?")
                parameters.append(pk)
            if not matches:
                return []
            where.append("(" + " OR ".join(matches) + ")")
    query = """SELECT n.Z_PK id, n.ZIDENTIFIER identifier, COALESCE(n.ZTITLE1,'Untitled') title,
        COALESCE(f.ZTITLE2,'Notes') folder, n.ZFOLDER folderId, d.ZDATA body, %s modified, %s created
        FROM ZICCLOUDSYNCINGOBJECT n LEFT JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK=n.ZFOLDER
        LEFT JOIN ZICNOTEDATA d ON d.ZNOTE=n.Z_PK WHERE %s ORDER BY modified DESC,n.Z_PK DESC""" % (col("ZMODIFICATIONDATE1", "0"), created, " AND ".join(where))
    # Never SELECT * here. Sync objects can contain large unrelated blobs,
    # including previews and obsolete versions of classic drawings.
    notes, references = [], {}
    for row in connection.execute(query, parameters):
        try:
            content = body_blocks(row["body"], summary=summary)
        except (ValueError, OSError, EOFError, zlib.error):
            continue
        if not content:
            continue
        markers = [(b["identifier"], b["uti"]) for b in content if b["kind"] == "attachment"]
        note = {"id": row["id"], "identifier": row["identifier"], "title": row["title"],
                "folder": row["folder"], "folderId": row["folderId"],
                "folderPath": contexts.get(row["folderId"], row["folder"]),
                "created": row["created"] if row["created"] is not None and math.isfinite(row["created"]) else None,
                "images": sum(uti in IMAGE_UTIS for _, uti in markers),
                "textCharacters": sum(len(b["text"]) for b in content if b["kind"] == "text"),
                "otherAttachments": sum(uti not in DRAWING_UTIS and uti not in IMAGE_UTIS for _, uti in markers)}
        if not summary:
            note["_body"] = content
        if markers:
            references[row["id"]] = markers
        notes.append(note)

    attachments = {}
    wanted = {pk: {identifier for identifier, _ in markers} for pk, markers in references.items()}
    ids = list(references)
    projection = ["Z_PK", "ZNOTE", "ZIDENTIFIER", "ZTYPEUTI"]
    if not summary:
        projection += [col(k) + " AS " + k for k in ("ZMEDIA", "ZSIZEWIDTH", "ZSIZEHEIGHT", "ZURLSTRING")]
    active = " AND COALESCE(ZMARKEDFORDELETION,0)=0" if "ZMARKEDFORDELETION" in columns else ""
    for start in range(0, len(ids), 900):
        batch = ids[start:start+900]
        sql = "SELECT %s FROM ZICCLOUDSYNCINGOBJECT n WHERE ZTYPEUTI IS NOT NULL AND ZNOTE IN (%s)" % (
            ",".join(projection), ",".join("?" for _ in batch))
        for row in connection.execute(sql + active, batch):
            if row["ZIDENTIFIER"] in wanted.get(row["ZNOTE"], ()):
                attachments[row["ZNOTE"], row["ZIDENTIFIER"]] = row

    for note in notes:
        pk = note["id"]
        markers = references.get(pk, ())
        rows = {i: attachments.get((pk, i)) for i, _ in markers}
        drawings = [rows[i] for i, uti in markers if uti in DRAWING_UTIS and rows[i] is not None]
        note["drawings"] = len(drawings)
        if not summary:
            note.update(_rows=drawings, _attachments=rows)
    return notes


def collect_assets(connection, notes, root):
    """Fetch only selected originals, then release the WAL reader before rendering."""
    if connection is None:
        return
    columns = {r[1] for r in connection.execute("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)")}
    blobs = ["NULLIF(" + k + ", X'')" for k in ("ZMERGEABLEDATA1", "ZMERGEABLEDATA") if k in columns]
    drawing_sql = ("SELECT COALESCE(" + ",".join(blobs + ["NULL"]) +
                   ") FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?")
    media = [k for k in ("ZIDENTIFIER", "ZFILENAME", "ZGENERATION1", "ZGENERATION") if k in columns]
    media_sql = "SELECT " + ",".join(media) + " FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?"
    for note in notes:
        for key, row in note["_attachments"].items():
            if row is None:
                continue
            item = dict(row)
            if row["ZTYPEUTI"] in DRAWING_UTIS and row["ZTYPEUTI"] != "com.apple.paper":
                blob = connection.execute(drawing_sql, (row["Z_PK"],)).fetchone()[0]
                if blob and len(blob) <= MAX_BLOB:
                    path = root / ("drawing-" + str(row["Z_PK"]) + ".pkdrawing")
                    path.write_bytes(blob)
                    item["_path"] = path
                del blob
            if row["ZMEDIA"]:
                item["_media"] = connection.execute(media_sql, (row["ZMEDIA"],)).fetchone()
            note["_attachments"][key] = item
    connection.rollback()


def folder_contexts(connection, columns, *, match=None):
    """Folder identity is its database key, never its possibly duplicated title."""
    parent = "ZPARENT" if "ZPARENT" in columns else "NULL"
    owner = "ZOWNER" if "ZOWNER" in columns else "NULL"
    rows = connection.execute("SELECT Z_PK,ZTITLE2,%s parent,%s owner FROM ZICCLOUDSYNCINGOBJECT WHERE ZTITLE2 IS NOT NULL" % (parent, owner))
    folders = {r["Z_PK"]: dict(r) for r in rows}
    account_columns = [n for n in ("ZNAME", "ZACCOUNTNAMEFORACCOUNTLISTSORTING", "ZIDENTIFIER") if n in columns]
    name = "COALESCE(" + ",".join(account_columns + ["'Account'"]) + ")"
    accounts = dict(connection.execute("SELECT Z_PK,%s FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT=(SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='ICAccount')" % name))
    result = {}
    target = match.casefold() if match is not None else None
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
        path = " / ".join(reversed(components))
        if target is None or str(pk) == match or target in (path.casefold(), folders[pk]["ZTITLE2"].casefold()):
            result[pk] = path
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
    elif "_path" in row.keys():
        path = root / (str(index) + ".pkdrawing")
        os.link(row["_path"], path)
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
    media = row["_media"] if "_media" in row.keys() else None
    if "_media" not in row.keys() and connection is not None:
        media = connection.execute("SELECT * FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?", (row["ZMEDIA"],)).fetchone()
    if media is None:
        raise RuntimeError("The inserted media record is missing.")
    identifier = safe_component(media["ZIDENTIFIER"])
    filename = media["ZFILENAME"] if "ZFILENAME" in media.keys() else None
    if not isinstance(filename, str) or not filename or Path(filename).name != filename or "\\" in filename or "\0" in filename:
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
        elif uti in IMAGE_UTIS or uti in PDF_UTIS:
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
    manifest.write_text(json.dumps(request, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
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
        notes = inventory(connection, note_id=args.note)
        note = next((n for n in notes if str(n["id"]) == args.note or n["identifier"] == args.note), None)
    if note is None:
        raise RuntimeError("No unlocked, active note matches that ID. Use the list command.")
    output = pdf_output(args)
    collect_assets(connection, [note], root)
    drawings = copy_content(args,root,note,connection)
    intermediate = getattr(args, "intermediate", False)
    request = {"snapshotRoot": str(root), "title": note["title"], "drawings": drawings,
               "options": render_options(args), "folderPart": intermediate}
    report, generated = native_job(args, root, request)
    if intermediate:
        os.replace(generated, output)
    else:
        commit_pdf(generated, output, args.overwrite)
    report.update(output=str(output), bytes=output.stat().st_size, drawings=note["drawings"] if "drawings" in note else len(drawings))
    return report


def export_folder(args, root, connection):
    notes = inventory(connection, folder=args.folder)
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
    collect_assets(connection, notes, root)
    pdfs = []

    def render(index, note):
        note_pdf = root / ("note-" + str(index) + ".pdf")
        note_root = root / ("note-" + str(index))
        try:
            note_root.mkdir()
            (note_root / ".ink-export-snapshot").touch(mode=0o600)
            note_args = argparse.Namespace(**vars(args))
            note_args.note, note_args.output, note_args.overwrite = str(note["id"]), str(note_pdf), False
            note_args.intermediate = True
            result = export_note(note_args, note_root, None, note=note)
            if args.paper == "continuous" and result["pages"] != 1:
                raise RuntimeError("Continuous export must produce exactly one page per note.")
            return note_pdf, result
        except Exception as exc:
            raise RuntimeError("Could not export note %r: %s. No combined PDF was saved; any existing PDF was kept." % (note["title"], exc)) from exc
        finally:
            if note_root.exists():
                shutil.rmtree(note_root)
    # At most two isolated renderers. Consume in sorted order regardless of
    # completion order, and stop scheduling work after the first failure.
    with ThreadPoolExecutor(max_workers=2) as pool:
        pending = [pool.submit(render, i + 1, note) for i, note in enumerate(notes[:2])]
        for i, note in enumerate(notes):
            note_pdf, result = pending.pop(0).result()
            if i + 2 < len(notes):
                pending.append(pool.submit(render, i + 3, notes[i + 2]))
            entry = {"noteId": note["id"], "title": note["title"], "created": note.get("created")}
            entry.update(pages=result["pages"], strokes=result["strokes"], warnings=result["warnings"],
                         images=result.get("images",0),textCharacters=result.get("textCharacters",0),
                         firstPage=report["pages"] + 1, lastPage=report["pages"] + result["pages"])
            report["pages"] += result["pages"]
            report["strokes"] += result["strokes"]
            report["images"] += result.get("images",0)
            report["textCharacters"] += result.get("textCharacters",0)
            report["succeeded"] += 1
            pdfs.append(str(note_pdf))
            report["entries"].append(entry)
    request = {"snapshotRoot": str(root), "title": folder["path"], "pdfs": pdfs, "pages": report["pages"], "options": render_options(args)}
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
        with tempfile.TemporaryDirectory(prefix="ink-notes-") as folder:
            root = Path(folder).resolve()
            (root / ".ink-export-snapshot").touch(mode=0o600)
            with open_inventory(args.store, root) as connection:
                if args.command == "list":
                    result = inventory(connection, summary=True)
                elif args.command == "folders":
                    result = list_folders(inventory(connection, summary=True))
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
