import gzip
import sys
import hashlib
import importlib.util
import json
from pathlib import Path
import sqlite3
import struct
import tempfile
import unittest
from unittest import mock
from types import SimpleNamespace

SOURCE = Path(__file__).resolve().parents[1] / "Source/exporter.py"
spec = importlib.util.spec_from_file_location("exporter", SOURCE)
exporter = importlib.util.module_from_spec(spec)
sys.path.insert(0, str(SOURCE.parent))
spec.loader.exec_module(exporter)
import compact
sys.path.pop(0)


class TableAndCompactTests(unittest.TestCase):
    def test_table_order_and_blank_cell(self):
        from bulk_integration import table_fixture
        self.assertEqual(exporter.table_rows(table_fixture()), [["Course", "Room"], ["Math", ""]])

    def test_path_rounding_preserves_text_and_transforms(self):
        prefix = b"BT (1.234 5.678 m) Tj ET q 2 0 0 2 0 0 cm 1.234 5.678 m Q "
        self.assertEqual(compact._reduce(prefix + b"1.234 5.678 l"), prefix + b"1.23 5.68 l")

    def test_compact_quartz_offsets_and_stream_length(self):
        import io
        import zlib
        paths = b"".join(b"%d.12345 5.6789 l " % n for n in range(1000))
        packed = zlib.compress(paths, 0)
        data = b"%PDF-1.4\n"
        page = len(data)
        data += b"1 0 obj\n<< /Type /Page /Contents 2 0 R >>\nendobj\n"
        stream = len(data)
        data += b"2 0 obj\n<< /Length %d /Filter /FlateDecode >>\nstream\n" % len(packed)
        data += packed + b"\nendstream\nendobj\n"
        xref = len(data)
        data += b"xref\n0 3\n0000000000 65535 f \n%010d 00000 n \n%010d 00000 n \n" % (page, stream)
        data += b"trailer\n<< /Size 3 >>\nstartxref\n%d\n%%%%EOF\n" % xref
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.pdf"
            source.write_bytes(data)
            output = io.BytesIO()
            self.assertTrue(compact.compact_pdf(source, output))
            result = output.getvalue()
            offset = int(result.split(b"startxref\n")[1].splitlines()[0])
            self.assertTrue(result[offset:].startswith(b"xref\n"))
            length = int(result.split(b"/Length ")[1].split()[0])
            compressed = result.split(b"\nstream\n")[1].split(b"\nendstream")[0]
            self.assertEqual(length, len(compressed))
            self.assertEqual(zlib.decompress(compressed), paths.replace(b".12345", b".12").replace(b".6789", b".68"))

    def test_unsupported_pdf_keeps_original_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            src, dst = (Path(directory) / name for name in ("src.pdf", "dst.pdf"))
            src.write_bytes(b"%PDF-1.7 unsupported")
            exporter.commit_pdf(src, dst)
            self.assertEqual(src.read_bytes(), dst.read_bytes())


def vi(n):
    b = bytearray()
    while n > 127:
        b.append((n & 127) | 128)
        n >>= 7
    b.append(n)
    return bytes(b)


def field(n, b):
    return vi(n * 8 + 2) + vi(len(b)) + b


def body(identifiers):
    runs = b"".join(field(5, field(12, field(1, name.encode()) + field(2, b"com.apple.paper"))) for name in identifiers)
    return gzip.compress(field(2, field(3, field(2, b"\xef\xbf\xbc") + runs)))


def mixed_body(parts):
    text="".join(p[0] for p in parts)
    runs=[]
    for value,attributes,attachment in parts:
        run=vi(8)+vi(len(value.encode("utf-16-le"))//2)+attributes
        if attachment:
            run+=field(12,field(1,attachment[0].encode())+field(2,attachment[1].encode()))
        runs.append(field(5,run))
    return gzip.compress(field(2,field(3,field(2,text.encode())+b"".join(runs))))


class ExportTests(unittest.TestCase):
    def test_body_order_and_deleted_attachment_exclusion(self):
        with tempfile.TemporaryDirectory() as d:
            db = Path(d) / "notes.sqlite"
            c = sqlite3.connect(db)
            c.executescript("""
                CREATE TABLE Z_PRIMARYKEY(Z_ENT INTEGER,Z_NAME TEXT);
                INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote');
                CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK INTEGER,Z_ENT INTEGER,ZIDENTIFIER TEXT,ZTYPEUTI TEXT,ZNOTE INTEGER,ZFOLDER INTEGER,ZTITLE1 TEXT,ZTITLE2 TEXT,ZFOLDERTYPE INTEGER,ZMARKEDFORDELETION INTEGER,ZISPASSWORDPROTECTED INTEGER,ZMODIFICATIONDATE1 REAL);
                CREATE TABLE ZICNOTEDATA(ZNOTE INTEGER,ZDATA BLOB);
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZTITLE2) VALUES(10,'Folder');
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZTITLE1) VALUES(1,1,'note',10,'Test');
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZTITLE1,ZISPASSWORDPROTECTED) VALUES(2,1,'locked',10,'Locked',1);
            """)
            for pk, ident in [(20, "first"), (21, "second"), (22, "stale")]:
                c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZNOTE,ZTYPEUTI) VALUES(?,?,1,'com.apple.paper')", (pk, ident))
            c.execute("INSERT INTO ZICNOTEDATA VALUES(1,?)", (body(["second", "first"]),))
            c.execute("INSERT INTO ZICNOTEDATA VALUES(2,?)", (body(["first"]),))
            c.commit()
            c.row_factory = sqlite3.Row
            notes = exporter.inventory(c)
            self.assertEqual(len(notes), 1)
            self.assertEqual([r["ZIDENTIFIER"] for r in notes[0]["_rows"]], ["second", "first"])
            c.close()

    def test_snapshot_includes_wal_and_leaves_source_unchanged(self):
        with tempfile.TemporaryDirectory() as d:
            source, copy = Path(d) / "live.sqlite", Path(d) / "copy.sqlite"
            c = sqlite3.connect(source)
            c.execute("PRAGMA journal_mode=WAL")
            c.execute("CREATE TABLE t(v)")
            c.execute("INSERT INTO t VALUES('committed in WAL')")
            c.commit()
            def hashes():
                return [hashlib.sha256(p.read_bytes()).hexdigest() for p in (source, Path(str(source) + "-wal"))]
            before = hashes()
            exporter.snapshot_db(source, copy)
            with sqlite3.connect(copy) as copied:
                self.assertEqual(copied.execute("SELECT v FROM t").fetchone()[0], "committed in WAL")
                self.assertEqual(copied.execute("PRAGMA journal_mode").fetchone()[0], "delete")
            self.assertEqual(hashes(), before)
            with exporter.readonly(source) as ro:
                with self.assertRaises(sqlite3.OperationalError):
                    ro.execute("DELETE FROM t")
            c.close()

    def test_missing_shm_source_is_read_from_stable_copy(self):
        with tempfile.TemporaryDirectory() as d:
            source = Path(d) / "live.sqlite"
            c = sqlite3.connect(source)
            c.execute("PRAGMA journal_mode=WAL")
            c.execute("CREATE TABLE t(v)")
            c.execute("INSERT INTO t VALUES(42)")
            c.commit()
            # Preserve the pair without a SHM, as some Notes bundles are stored.
            raw = Path(d) / "raw.sqlite"
            raw.write_bytes(source.read_bytes())
            Path(str(raw) + "-wal").write_bytes(Path(str(source) + "-wal").read_bytes())
            exporter.snapshot_db(raw, Path(d) / "copy.sqlite")
            self.assertFalse(Path(str(raw) + "-shm").exists())
            with sqlite3.connect(Path(d) / "copy.sqlite") as copied:
                self.assertEqual(copied.execute("SELECT v FROM t").fetchone(), (42,))
            c.close()

    def test_inventory_pins_wal_snapshot_and_releases_before_render(self):
        with tempfile.TemporaryDirectory() as d:
            store = Path(d)
            root = store / "snapshot"
            root.mkdir()
            with sqlite3.connect(store / "NoteStore.sqlite") as writer:
                writer.execute("PRAGMA journal_mode=WAL")
                writer.execute("CREATE TABLE t(v)")
                writer.execute("INSERT INTO t VALUES(1)")
                writer.commit()
                with exporter.open_inventory(store, root) as reader:
                    writer.execute("UPDATE t SET v=2")
                    writer.commit()
                    self.assertEqual(reader.execute("SELECT v FROM t").fetchone()[0], 1)
                    with self.assertRaises(sqlite3.OperationalError):
                        reader.execute("DELETE FROM t")
                    exporter.collect_assets(reader, [], root)
                    self.assertFalse(reader.in_transaction)
                    self.assertEqual(reader.execute("SELECT v FROM t").fetchone()[0], 2)
                self.assertFalse((root / "NoteStore.sqlite").exists())
            writer.close()

    def test_inventory_does_not_create_missing_wal_sidecars(self):
        with tempfile.TemporaryDirectory() as d:
            store = Path(d)
            root = store / "snapshot"
            root.mkdir()
            source = store / "NoteStore.sqlite"
            writer = sqlite3.connect(source)
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("CREATE TABLE t(v)")
            writer.execute("INSERT INTO t VALUES(42)")
            writer.commit()
            writer.close()
            before = set(store.iterdir())
            with exporter.open_inventory(store, root) as reader:
                self.assertEqual(reader.execute("SELECT v FROM t").fetchone()[0], 42)
            self.assertEqual(set(store.iterdir()), before)

    def test_missing_store_reports_notes_access_error(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(RuntimeError, "^Cannot read Apple Notes"):
                with exporter.open_inventory(Path(d), Path(d)):
                    self.fail("Missing Notes database opened")

    def test_truncated_body_is_rejected(self):
        with self.assertRaises((ValueError, EOFError, OSError)):
            exporter.body_attachments(b"not a note")
        with self.assertRaises(ValueError):
            list(exporter.fields(b"\x12\x20missing"))

    def test_identifier_cannot_escape_store(self):
        for invalid in ("../x", "a/b", "", "x\\y"):
            with self.assertRaises(RuntimeError):
                exporter.safe_component(invalid)

    def test_backup_timeout_falls_back_to_stable_copy(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);source=root/"source.sqlite";destination=root/"snapshot.sqlite"
            c=sqlite3.connect(source);c.execute("CREATE TABLE t(v)");c.execute("INSERT INTO t VALUES(42)");c.commit();c.close()
            before=source.read_bytes()
            with mock.patch.object(exporter.time,"monotonic",side_effect=[0,16]):
                exporter.snapshot_db(source,destination)
            with sqlite3.connect(destination) as copy:
                self.assertEqual(copy.execute("SELECT v FROM t").fetchone(),(42,))
            self.assertEqual(source.read_bytes(),before)

    def test_decoder_failure_does_not_replace_existing_pdf(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            store = root / "store"
            store.mkdir()
            output = root / "existing.pdf"
            output.write_bytes(b"original PDF content")
            args = SimpleNamespace(note="1", output=str(output), overwrite=True, store=store,
                                   paper="a4", background="#1C1C1E", ink="dark", margin=32,
                                   no_header=False, native=str(root / "native"))
            note = {"id": 1, "identifier": "test", "title": "Test", "_rows": [], "otherAttachments": 0}
            failed = SimpleNamespace(returncode=1, stdout="", stderr="unsupported drawing")
            with mock.patch.object(exporter, "inventory", return_value=[note]), mock.patch.object(exporter.subprocess, "run", return_value=failed):
                with self.assertRaisesRegex(RuntimeError, "unsupported drawing"):
                    exporter.export_note(args, root, None)
            self.assertEqual(output.read_bytes(), b"original PDF content")

    def test_output_inside_store_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            store = Path(d)
            args = SimpleNamespace(note="1", output=str(store / "forbidden.pdf"), overwrite=True, store=store)
            note = {"id": 1, "identifier": "test"}
            with mock.patch.object(exporter, "inventory", return_value=[note]):
                with self.assertRaisesRegex(RuntimeError, "Refusing to write"):
                    exporter.export_note(args, store, None)
            self.assertFalse((store / "forbidden.pdf").exists())


class BulkExportTests(unittest.TestCase):
    def notes(self):
        def note(pk, title, created, folder=10, path="iCloud / Math"):
            return {"id": pk, "identifier": str(pk), "title": title, "created": created,
                    "folderId": folder, "folder": "Math", "folderPath": path,
                    "_rows": [], "drawings": 1, "otherAttachments": 0}
        return [note(1, "Algebra 10", 10), note(2, "álgebra 2", 30),
                note(3, "ALGEBRA 1", 20), note(4, "Child note", 1, 11, "iCloud / Math / Child"),
                note(5, "Other account", 0, 20, "On My Mac / Math")]

    def args(self, root, order="alphabetical", folder="10"):
        return SimpleNamespace(store=root / "store", output=str(root / "folder.pdf"), folder=folder,
                               sort=order, native=None, paper="continuous", background="#1C1C1E",
                               ink="dark", margin=32, no_header=False, overwrite=False)

    def native(self, args, root, request, filename="rendered.pdf", command="--render"):
        generated = root / filename
        if command == "--merge":
            self.assertEqual(request["pages"], sum(request["partPages"]))
            self.assertEqual(len(request["pdfs"]), len(request["partPages"]))
            generated.write_bytes(b"combined PDF")
            return {"pages": request["pages"]}, generated
        self.assertEqual(command, "--render-batch")
        for item in request["notes"]:
            self.assertTrue((Path(item["snapshotRoot"]) / ".ink-export-snapshot").is_file())
        entries = [{"pages": 1, "strokes": 5, "warnings": []} for _ in request["notes"]]
        generated.write_text(json.dumps([item["title"] for item in request["notes"]]))
        return {"pages": len(entries), "notes": entries}, generated

    def test_natural_alphabetical_and_creation_date_order(self):
        notes = self.notes()[:3]
        self.assertEqual([n["id"] for n in exporter.sorted_notes(notes)], [3, 2, 1])
        self.assertEqual([n["id"] for n in exporter.sorted_notes(notes, "date-added")], [1, 3, 2])
        notes[0]["created"] = None
        self.assertEqual([n["id"] for n in exporter.sorted_notes(notes, "date-added")], [3, 2, 1])

    def test_folder_identity_and_one_combined_pdf(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with mock.patch.object(exporter, "inventory", return_value=self.notes()), mock.patch.object(exporter, "native_job", side_effect=self.native) as worker:
                result = exporter.export_folder(self.args(root), root, None)
            self.assertEqual(result["succeeded"], 3)
            self.assertEqual([e["noteId"] for e in result["entries"]], [3, 2, 1])
            self.assertEqual([(e["firstPage"],e["lastPage"]) for e in result["entries"]], [(1,1),(2,2),(3,3)])
            self.assertTrue(result["completed"])
            self.assertEqual(result["pages"], 3)
            self.assertEqual(json.loads((root / "folder.pdf").read_text()),
                             [e["title"] for e in result["entries"]])
            worker.assert_called_once()
            self.assertTrue(worker.call_args.args[2]["direct"])
            self.assertFalse(list(root.glob("batch-*")))
            self.assertFalse((root / "Export report.json").exists())

    def test_folder_parts_keep_manifest_order(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            notes = [dict(self.notes()[0], id=i, title="Note %d" % i) for i in reversed(range(19))]
            def native(args, work, request, filename="rendered.pdf", command="--render"):
                if command == "--merge":
                    self.assertGreater(len(request["pdfs"]), 1)
                    titles = [t for path in request["pdfs"] for t in json.loads(Path(path).read_text())]
                    self.assertEqual(titles, ["Note %d" % i for i in range(19)])
                else:
                    self.assertFalse(request["direct"])
                return self.native(args, work, request, filename, command)
            with mock.patch.object(exporter, "inventory", return_value=notes), \
                    mock.patch.object(exporter, "native_job", side_effect=native) as worker:
                report = exporter.export_folder(self.args(root), root, None)
            self.assertEqual(worker.call_args.kwargs["command"], "--merge")
            self.assertEqual(report["pages"], 19)
            self.assertEqual(report["strokes"], 95)

    def test_incomplete_batch_is_never_published(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def incomplete(*args, **kwargs):
                report, path = self.native(*args, **kwargs)
                report["notes"].pop()
                return report, path
            with mock.patch.object(exporter, "inventory", return_value=self.notes()), \
                    mock.patch.object(exporter, "native_job", side_effect=incomplete):
                with self.assertRaisesRegex(RuntimeError, "incomplete folder batch"):
                    exporter.export_folder(self.args(root), root, None)
            self.assertFalse((root / "folder.pdf").exists())

    def test_failed_note_does_not_publish_partial_or_replace_pdf(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = self.args(root)
            args.overwrite = True
            Path(args.output).write_bytes(b"original PDF")
            def render(args, note_root, note, connection):
                if note["id"] == 2:
                    raise RuntimeError("unsupported drawing")
                return {}
            with mock.patch.object(exporter, "inventory", return_value=self.notes()), mock.patch.object(exporter, "note_request", side_effect=render), mock.patch.object(exporter, "native_job") as merge:
                with self.assertRaisesRegex(RuntimeError, "No combined PDF was saved"):
                    exporter.export_folder(args, root, None)
                merge.assert_not_called()
            self.assertEqual(Path(args.output).read_bytes(), b"original PDF")

    def test_bulk_does_not_overwrite_existing_pdf_without_flag(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            existing = root / "folder.pdf"
            existing.write_bytes(b"original")
            with mock.patch.object(exporter, "inventory", return_value=self.notes()), mock.patch.object(exporter, "native_job") as render:
                with self.assertRaisesRegex(RuntimeError, "already exists"):
                    exporter.export_folder(self.args(root), root, None)
                render.assert_not_called()
            self.assertEqual(existing.read_bytes(), b"original")

    def test_ambiguous_folder_name_requires_id(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with mock.patch.object(exporter, "inventory", return_value=self.notes()):
                with self.assertRaisesRegex(RuntimeError, "ambiguous"):
                    exporter.export_folder(self.args(root, folder="Math"), root, None)
            self.assertFalse((root / "folder.pdf").exists())

    def test_folder_output_must_be_pdf(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = self.args(root)
            args.output = str(root / "directory")
            with mock.patch.object(exporter, "inventory", return_value=self.notes()):
                with self.assertRaisesRegex(RuntimeError, "end in .pdf"):
                    exporter.export_folder(args, root, None)
            self.assertFalse(Path(args.output).exists())

    def test_merge_failure_keeps_existing_pdf(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = self.args(root)
            args.overwrite = True
            Path(args.output).write_bytes(b"original PDF")
            args.paper = "letter"
            def failure(*a, **kw):
                if kw["command"] == "--merge":
                    raise RuntimeError("merge failed")
                return self.native(*a, **kw)
            with mock.patch.object(exporter, "inventory", return_value=self.notes()), \
                    mock.patch.object(exporter, "native_job", side_effect=failure):
                with self.assertRaisesRegex(RuntimeError, "merge failed"):
                    exporter.export_folder(args, root, None)
            self.assertEqual(Path(args.output).read_bytes(), b"original PDF")

    def test_wrong_merged_page_count_is_not_committed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = self.args(root)
            args.paper = "a4"
            def wrong_merge(*a, **kw):
                report, generated = self.native(*a, **kw)
                if kw["command"] == "--merge":
                    report["pages"] -= 1
                return report, generated
            with mock.patch.object(exporter, "inventory", return_value=self.notes()), \
                    mock.patch.object(exporter, "native_job", side_effect=wrong_merge):
                with self.assertRaisesRegex(RuntimeError, "page count"):
                    exporter.export_folder(args, root, None)
            self.assertFalse((root / "folder.pdf").exists())

    def test_folder_paths_keep_account_and_nested_hierarchy(self):
        c = sqlite3.connect(":memory:")
        c.row_factory = sqlite3.Row
        c.executescript("""
            CREATE TABLE Z_PRIMARYKEY(Z_ENT,Z_NAME);
            INSERT INTO Z_PRIMARYKEY VALUES(2,'ICAccount');
            CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZTITLE2,ZPARENT,ZOWNER,ZNAME,ZIDENTIFIER);
            INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES(1,2,NULL,NULL,NULL,'iCloud','account');
            INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES(10,3,'Math',NULL,1,NULL,'math');
            INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES(11,3,'Algebra',10,NULL,NULL,'algebra');
        """)
        columns = {r[1] for r in c.execute("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)")}
        paths = exporter.folder_contexts(c, columns)
        self.assertEqual(paths[11], "iCloud / Math / Algebra")
        c.close()


class MixedContentTests(unittest.TestCase):
    def test_summary_preserves_text_and_markers_without_style_spans(self):
        style = field(2, vi(8) + vi(102)) + field(3, field(1, b"Menlo"))
        blob = mixed_body([("First🙂\r\nSecond\n", style, None),
                           ("\ufffc", b"", ("image", "public.png")),
                           ("\nAfter\n", b"", None)])
        full = exporter.body_blocks(blob)
        self.assertEqual(full[0]["spans"][0]["fontName"], "Menlo")
        self.assertEqual(full[0]["text"], "1. First🙂\r\n2. Second")
        for block in full:
            if block["kind"] == "text":
                block["spans"] = []
        self.assertEqual(exporter.body_blocks(blob, summary=True), full)

    def test_targeted_inventory_and_staged_classic_media(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            store = root / "store"
            image = store / "Media/image-id/gen/file.png"
            image.parent.mkdir(parents=True)
            image.write_bytes(b"original image")
            connection = sqlite3.connect(":memory:")
            self.addCleanup(connection.close)
            connection.row_factory = sqlite3.Row
            connection.executescript("""
                CREATE TABLE Z_PRIMARYKEY(Z_ENT,Z_NAME);
                INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote');
                CREATE TABLE ZICCLOUDSYNCINGOBJECT(
                    Z_PK INTEGER PRIMARY KEY,Z_ENT,ZIDENTIFIER,ZTYPEUTI,ZNOTE,ZFOLDER INTEGER,
                    ZTITLE1,ZTITLE2,ZPARENT,ZMEDIA,ZFILENAME,ZGENERATION,ZMERGEABLEDATA1,ZMERGEABLEDATA
                );
                CREATE TABLE ZICNOTEDATA(ZNOTE,ZDATA);
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZTITLE2,ZPARENT)
                    VALUES(10,'Root',NULL),(11,'A / B',10),(12,'Other',10);
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER)
                    VALUES(1,1,'note',11),(2,1,'other',12);
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZNOTE,ZTYPEUTI,ZMERGEABLEDATA1,ZMERGEABLEDATA)
                    VALUES(20,'ink',1,'com.apple.drawing.2',X'',X'1234'),
                          (21,'stale',1,'com.apple.drawing.2',X'FFFF',NULL);
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZNOTE,ZTYPEUTI,ZMEDIA)
                    VALUES(22,'image',1,'public.png',23);
                INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZFILENAME,ZGENERATION)
                    VALUES(23,'image-id','file.png','gen');
            """)
            payload = mixed_body([("\ufffc", b"", ("ink", "com.apple.drawing.2")),
                                  ("\ufffc", b"", ("image", "public.png"))])
            connection.executemany("INSERT INTO ZICNOTEDATA VALUES(?,?)", [(1, payload), (2, body(["other"]))])
            connection.commit()
            connection.execute("BEGIN")
            with mock.patch.object(exporter, "body_blocks", wraps=exporter.body_blocks) as decode:
                for selector in ({"note_id": "note"}, {"note_id": "1"}, {"folder": "11"},
                                 {"folder": "a / b"}, {"folder": "ROOT / A / B"}):
                    notes = exporter.inventory(connection, **selector)
                    self.assertEqual([n["id"] for n in notes], [1])
                self.assertEqual(decode.call_count, 5)
            summary = exporter.inventory(connection, note_id="note", summary=True)
            self.assertEqual(summary[0]["drawings"], 1)
            self.assertEqual(summary[0]["images"], 1)
            self.assertFalse(any(k.startswith("_") for k in summary[0]))
            exporter.collect_assets(connection, notes, root)
            self.assertEqual(len(list(root.glob("*.pkdrawing"))), 1)
            self.assertFalse(connection.in_transaction)
            content = exporter.copy_content(SimpleNamespace(store=store), root, notes[0], None)
            self.assertEqual([Path(block["path"]).read_bytes() for block in content],
                             [b"\x12\x34", b"original image"])

    def test_utf16_text_and_images_keep_original_order_and_style(self):
        blob=mixed_body([("Lead🙂\n",vi(40)+vi(1),None),("\ufffc",b"",("ink","com.apple.drawing.2")),
            ("\nBetween\n",b"",None),("\ufffc",b"",("image","public.png")),("\nEnd",b"",None)])
        blocks=exporter.body_blocks(blob)
        self.assertEqual([b["kind"] for b in blocks],["text","attachment","text","attachment","text"])
        self.assertEqual([b["text"] for b in blocks if b["kind"]=="text"],["Lead🙂","Between","End"])
        self.assertTrue(blocks[0]["spans"][0]["bold"])
        self.assertEqual(blocks[0]["spans"][0]["length"],6)
        self.assertEqual(blocks[3]["identifier"],"image")

    def test_copy_content_interleaves_text_ink_and_original_media(self):
        blob=mixed_body([("Before\n",b"",None),("\ufffc",b"",("ink","com.apple.drawing.2")),
            ("\nMiddle\n",b"",None),("\ufffc",b"",("image","public.png")),("\nAfter",b"",None)])
        note={"_body":exporter.body_blocks(blob),"_attachments":{"ink":{},"image":{}}}
        with mock.patch.object(exporter,"copy_drawing",return_value={"kind":"classic"}),mock.patch.object(exporter,"copy_media",return_value=Path("image.png")):
            content=exporter.copy_content(SimpleNamespace(store=Path("store")),Path("snapshot"),note,None)
        self.assertEqual([b["kind"] for b in content],["text","classic","text","image","text"])

    def test_incomplete_utf16_runs_are_rejected(self):
        run=vi(8)+vi(1)
        malformed=gzip.compress(field(2,field(3,field(2,"Two".encode())+field(5,run))))
        with self.assertRaisesRegex(ValueError,"Incomplete"):
            exporter.body_blocks(malformed)

    def test_numbered_list_text_is_retained(self):
        style=field(2,vi(8)+vi(102))
        blocks=exporter.body_blocks(mixed_body([("First\n",style,None),("Second",style,None)]))
        self.assertEqual(blocks[0]["text"],"1. First\n2. Second")

    def test_typed_only_note_is_in_inventory(self):
        c=sqlite3.connect(":memory:");c.row_factory=sqlite3.Row
        c.executescript("""
          CREATE TABLE Z_PRIMARYKEY(Z_ENT,Z_NAME);
          INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote');
          CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZTYPEUTI,ZNOTE,ZFOLDER,ZTITLE1,ZTITLE2);
          CREATE TABLE ZICNOTEDATA(ZNOTE,ZDATA);
          INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES(10,2,'folder',NULL,NULL,NULL,NULL,'Typed');
          INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES(1,1,'note',NULL,NULL,10,'Text only',NULL);
        """)
        c.execute("INSERT INTO ZICNOTEDATA VALUES(1,?)",(mixed_body([("Typed only",b"",None)]),))
        notes=exporter.inventory(c)
        self.assertEqual(len(notes),1);self.assertEqual(notes[0]["drawings"],0)
        self.assertEqual(notes[0]["textCharacters"],10)
        c.close()

    def test_paper_snapshot_includes_original_assets(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);store=root/"store";source=store/"Paper/Bundles/test.bundle"
            (source/"Database").mkdir(parents=True);(source/"Assets.bundle").mkdir()
            c=sqlite3.connect(source/"Database/data.sqlite3");c.execute("CREATE TABLE t(v)");c.close()
            asset=source/"Assets.bundle/hash=";asset.write_bytes(b"original image asset")
            copied=root/"snapshot";copied.mkdir()
            result=exporter.copy_drawing(store,copied,{"ZTYPEUTI":"com.apple.paper","ZIDENTIFIER":"test","ZSIZEWIDTH":768,"ZSIZEHEIGHT":300},0)
            self.assertEqual((Path(result["path"])/"Assets.bundle/hash=").read_bytes(),asset.read_bytes())

    def test_media_is_copied_from_original_generation(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);store=root/"store";source=store/"Accounts/account/Media/media-id/1_gen/figure.png"
            source.parent.mkdir(parents=True);source.write_bytes(b"full resolution original")
            c=sqlite3.connect(":memory:");c.row_factory=sqlite3.Row
            c.execute("CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZFILENAME,ZGENERATION1)")
            c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES(1,'media-id','figure.png','1_gen')")
            destination=root/"snapshot";destination.mkdir()
            copied=exporter.copy_media(store,destination,{"ZMEDIA":1},c,0)
            self.assertEqual(copied.read_bytes(),source.read_bytes())
            source.unlink()
            with self.assertRaisesRegex(RuntimeError,"original image or PDF"):
                exporter.copy_media(store,destination,{"ZMEDIA":1},c,1)
            c.close()


if __name__ == "__main__":
    unittest.main()
