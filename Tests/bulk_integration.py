"""End-to-end bulk export using synthetic Notes metadata and native ink fixtures."""
import argparse
import gzip
import json
from pathlib import Path
import sqlite3
import subprocess
import shutil
import sys
import tempfile


def field(number, value):
    def vi(n):
        result = bytearray()
        while n > 127:
            result.append((n & 127) | 128)
            n >>= 7
        result.append(n)
        return bytes(result)
    return vi(number * 8 + 2) + vi(len(value)) + value


def table_fixture():
    """Two rows with indirect UUIDs, a blank cell and reversed storage order."""
    def number(tag, value):
        return bytes([tag * 8, value])

    def prop(key, value):
        return field(3, number(1, key) + field(2, value))

    def pair(a, b):
        return field(1, field(1, number(6, a)) + field(2, number(6, b)))

    def axis(start):
        ids = b"".join(field(2, number(1, i) + field(2, bytes([start+i])*16)) for i in range(2))
        links = pair(start+4, start+8) + pair(start+5, start+9)
        return field(16, field(1, field(1, ids) + field(2, links)))

    objects = [
        field(13, number(1, 0) + b"".join(prop(i, number(6, i+1)) for i in range(3))),
        axis(0), axis(2), field(6, pair(11, 13) + pair(10, 12)),
    ]
    objects.extend(field(13, number(1, 1) + prop(3, number(2, i))) for i in range(8))
    objects.extend([field(6, pair(9, 15) + pair(8, 14)), field(6, pair(8, 16))])
    objects.extend(field(10, field(2, text)) for text in [b"Course", b"Math", b"Room"])
    data = b"".join(field(3, obj) for obj in objects)
    data += b"".join(field(4, key) for key in [b"crRows", b"crColumns", b"cellColumns", b"UUIDIndex"])
    data += field(5, b"com.apple.notes.ICTable") + field(5, b"com.apple.CRDT.NSUUID")
    data += b"".join(field(6, bytes([i])*16) for i in range(8))
    return gzip.compress(field(2, field(3, data)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", required=True, type=Path)
    parser.add_argument("--drawing", required=True, type=Path)
    parser.add_argument("--preview-output", type=Path)
    parser.add_argument("--mixed-preview-output", type=Path)
    args = parser.parse_args()
    script = Path(__file__).resolve().parents[1] / "Source/exporter.py"
    ink = args.drawing.read_bytes()
    with tempfile.TemporaryDirectory(prefix="ink-bulk-integration-") as directory:
        root = Path(directory)
        store = root / "store"
        store.mkdir()
        c = sqlite3.connect(store / "NoteStore.sqlite")
        c.executescript("""
            CREATE TABLE Z_PRIMARYKEY(Z_ENT INTEGER,Z_NAME TEXT);
            INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote'),(2,'ICAccount'),(3,'ICFolder');
            CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK INTEGER PRIMARY KEY,Z_ENT INTEGER,ZIDENTIFIER TEXT,
              ZTYPEUTI TEXT,ZNOTE INTEGER,ZFOLDER INTEGER,ZTITLE1 TEXT,ZTITLE2 TEXT,ZNAME TEXT,
              ZPARENT INTEGER,ZOWNER INTEGER,ZFOLDERTYPE INTEGER,ZMARKEDFORDELETION INTEGER,
              ZISPASSWORDPROTECTED INTEGER,ZMODIFICATIONDATE1 REAL,ZCREATIONDATE3 REAL,
              ZSIZEWIDTH REAL,ZSIZEHEIGHT REAL,ZMERGEABLEDATA1 BLOB,ZMEDIA INTEGER,ZFILENAME TEXT,ZGENERATION1 TEXT);
            CREATE TABLE ZICNOTEDATA(ZNOTE INTEGER,ZDATA BLOB);
            INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZNAME) VALUES(100,2,'Test account');
            INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZTITLE2,ZOWNER) VALUES(10,3,'Lectures',100);
        """)
        def add_note(pk, title, created, blob):
            ident = "drawing-%d" % pk
            ids = [ident, ident + "-second"] if pk == 1 else [ident]
            markers = b"".join(field(5, field(12, field(1, i.encode()) + field(2, b"com.apple.drawing.2"))) for i in ids)
            body = gzip.compress(field(2, field(3, field(2, b"\xef\xbf\xbc") + markers)))
            c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZTITLE1,ZCREATIONDATE3) VALUES(?,1,?,10,?,?)", (pk, "note-%d" % pk, title, created))
            c.execute("INSERT INTO ZICNOTEDATA VALUES(?,?)", (pk, body))
            for index, identifier in enumerate(ids):
                c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZTYPEUTI,ZNOTE,ZSIZEWIDTH,ZSIZEHEIGHT,ZMERGEABLEDATA1) VALUES(?,?,'com.apple.drawing.2',?,400,400,?)", (pk + 1000 + index * 1000, identifier, pk, blob))
            c.commit()
        for pk, title, created in [(1, "Lecture 10", 10), (2, "lecture 2", 30), (3, "Lecture 1", 20)]:
            add_note(pk, title, created, ink)
        def command(*arguments):
            return subprocess.run([sys.executable, str(script), "--store", str(store), "--native", str(args.native.resolve())] + list(arguments), capture_output=True, text=True)
        folders = command("folders")
        assert folders.returncode == 0, folders.stderr
        assert json.loads(folders.stdout)[0]["path"] == "Test account / Lectures"
        exports = root / "exports"
        exports.mkdir()
        for name, order, flags, pages in [("alphabetical", [3, 2, 1], [], 3), ("date", [1, 3, 2], ["--sort", "date-added"], 3), ("a4", [3, 2, 1], ["--paper", "a4"], 3), ("letter", [3, 2, 1], ["--paper", "letter"], 3)]:
            destination = exports / (name + ".pdf")
            process = command("export-folder", "--folder", "10", "--output", str(destination), *flags)
            assert process.returncode == 0, process.stderr
            report = json.loads(process.stdout)
            assert report["completed"] and report["succeeded"] == 3 and not report["failed"]
            assert report["pages"] == pages
            assert [e["noteId"] for e in report["entries"]] == order
            assert destination.read_bytes().startswith(b"%PDF")
            next_page = 1
            for entry in report["entries"]:
                assert entry["strokes"] == (10 if entry["noteId"] == 1 else 5)
                assert entry["firstPage"] == next_page
                if name != "a4":
                    assert entry["pages"] == 1 and entry["firstPage"] == entry["lastPage"]
                next_page = entry["lastPage"] + 1
            assert next_page == pages + 1
        assert len(list(exports.iterdir())) == 4, "Only one output PDF per folder export, with no sidecar report"
        if args.preview_output:
            args.preview_output.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(exports / "alphabetical.pdf", args.preview_output)
        # Force multiple batches, including one note with two drawings.
        for pk in range(11, 20):
            add_note(pk, "Lecture %d" % pk, pk, ink)
        for paper in ("continuous", "letter"):
            output = exports / ("batch-" + paper + ".pdf")
            process = command("export-folder", "--folder", "10", "--paper", paper,
                              "--background", "#FFFFFF", "--output", str(output))
            assert process.returncode == 0, process.stderr
            report = json.loads(process.stdout)
            assert report["pages"] == 12 and report["strokes"] == 65
            assert [item["firstPage"] for item in report["entries"]] == list(range(1, 13))
        add_note(4, "Broken drawing", 40, b"invalid PencilKit data")
        existing = exports / "existing.pdf"
        existing.write_bytes(b"original PDF content")
        process = command("export-folder", "--folder", "10", "--output", str(existing), "--overwrite")
        assert process.returncode == 1, process.stderr
        assert "No combined PDF was saved" in process.stderr
        assert existing.read_bytes() == b"original PDF content"
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZTITLE2,ZOWNER) VALUES(30,3,'Mixed notes',100)")
        def run(value, marker=None, bold=False):
            length=len(value.encode('utf-16-le'))//2
            attributes=bytes([8,length])+(bytes([40,1]) if bold else b'')
            if marker:attributes+=field(12,field(1,marker[0].encode())+field(2,marker[1].encode()))
            return field(5,attributes)
        pieces=[('Typed introduction α\n',None,True),('\ufffc',('mix-ink-a','com.apple.drawing.2'),False),
                ('\nBetween ink and image\n',None,False),('\ufffc',('mix-image','public.png'),False),
                ('\nAfter image\n',None,False),('\ufffc',('mix-ink-b','com.apple.drawing.2'),False),('Closing text',None,False)]
        payload=gzip.compress(field(2,field(3,field(2,''.join(p[0] for p in pieces).encode())+b''.join(run(*p) for p in pieces))))
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZTITLE1) VALUES(5,1,'mixed-note',30,'Mixed content')")
        c.execute("INSERT INTO ZICNOTEDATA VALUES(5,?)",(payload,))
        for pk,identifier in [(3001,'mix-ink-a'),(3002,'mix-ink-b')]:
            c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZTYPEUTI,ZNOTE,ZSIZEWIDTH,ZSIZEHEIGHT,ZMERGEABLEDATA1) VALUES(?,?,'com.apple.drawing.2',5,400,400,?)",(pk,identifier,ink))
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZTYPEUTI,ZNOTE,ZMEDIA) VALUES(3003,'mix-image','public.png',5,4000)")
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZFILENAME,ZGENERATION1) VALUES(4000,'image-media','figure.png','1_generation')")
        image=store/'Accounts/test/Media/image-media/1_generation/figure.png'
        image.parent.mkdir(parents=True)
        shutil.copyfile(args.drawing.parent/'original-image.png',image)
        text='Typed-only note content'
        payload=gzip.compress(field(2,field(3,field(2,text.encode())+run(text))))
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZTITLE1) VALUES(6,1,'typed-note',30,'Typed note')")
        c.execute("INSERT INTO ZICNOTEDATA VALUES(6,?)",(payload,));c.commit()
        destination=exports/'mixed.pdf'
        process=command('export-folder','--folder','30','--output',str(destination))
        assert process.returncode==0,process.stderr
        report=json.loads(process.stdout)
        assert report['total']==2 and report['pages']==2
        assert report['strokes']==10 and report['images']==1 and report['textCharacters']>50
        assert [e['noteId'] for e in report['entries']]==[5,6]
        if args.mixed_preview_output:
            args.mixed_preview_output.parent.mkdir(parents=True,exist_ok=True)
            shutil.copyfile(destination,args.mixed_preview_output)
        # A table-only note must work in preview and in a mixed folder.
        marker = field(1, b"grid") + field(2, b"com.apple.notes.table")
        payload = gzip.compress(field(2, field(3, field(2, "\ufffc".encode()) + field(5, field(12, marker)))))
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZTITLE1) VALUES(7,1,'table-note',30,'Table')")
        c.execute("INSERT INTO ZICNOTEDATA VALUES(7,?)", (payload,))
        c.execute("INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,ZIDENTIFIER,ZTYPEUTI,ZNOTE,ZMERGEABLEDATA1) VALUES(5001,'grid','com.apple.notes.table',7,?)", (table_fixture(),))
        c.commit()
        for action, selector, key, pages in [('export', '--note', '7', 1), ('export-folder', '--folder', '30', 3)]:
            target = exports / (action + '-table.pdf')
            process = command(action, selector, key, '--output', str(target))
            assert process.returncode == 0, process.stderr
            report = json.loads(process.stdout)
            assert report['pages'] == pages and report['bytes'] == target.stat().st_size
            if pages == 1:
                assert report['textCharacters'] == 14
        c.close()
    print("Combined-folder integration passed: ordering, one Continuous page per note, A4/Letter ranges, atomic failure protection, interleaved typed text/ink/original images, and typed-only notes.")


if __name__ == "__main__":
    main()
