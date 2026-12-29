"""Compact Quartz page streams while preserving the original PDF objects."""
import mmap
import re
import zlib


def _check(condition):
    if not condition:
        raise ValueError("Unsupported Quartz PDF")


# Quartz uses whitespace-separated operators and simple literal strings.
# Consume strings and comments before looking for graphics state changes.
_controls = re.compile(
    rb"\((?:\\.|[^()\\])*\)|<[0-9a-fA-F\s]*>|%[^\r\n]*|"
    rb"[()<>]|(?<!\S)(?:BT|ET|q|Q|cm|BI)(?!\S)", re.S)
_number = rb"[+-]?(?:\d*\.\d+|\d+)\s+"
_paths = re.compile(
    rb"(?<!\S)(?:" + _number * 6 + rb"c|" + _number * 2 + rb"[ml])(?!\S)")
_decimal = re.compile(rb"[+-]?\d*\.\d{3,}")


def _round(match):
    return (b"%.2f" % float(match[0])).rstrip(b"0").rstrip(b".")


def _path(match):
    return _decimal.sub(_round, match[0])


def _reduce(data):
    stack = []
    transformed = in_text = False
    parts = []
    start = 0
    for match in _controls.finditer(data):
        token = match[0]
        _check(token not in (b"BI", b"(", b")", b"<", b">"))
        if not transformed and not in_text:
            parts.append(_paths.sub(_path, data[start:match.start()]))
        else:
            parts.append(data[start:match.start()])
        parts.append(token)
        start = match.end()
        if token == b"BT":
            _check(not in_text)
            in_text = True
        elif token == b"ET":
            _check(in_text)
            in_text = False
        elif token == b"q":
            stack.append(transformed)
        elif token == b"Q":
            transformed = stack.pop()
        elif token == b"cm":
            transformed = True
    _check(not stack and not in_text and not transformed)
    parts.append(_paths.sub(_path, data[start:]))
    return b"".join(parts)


def _compact(data, output):
    end = re.search(rb"startxref\s+(\d+)\s+%%EOF\s*\Z", data)
    _check(end and data[:5] == b"%PDF-")
    xref = int(end[1])
    header = re.match(rb"xref\n0 (\d+)\n0000000000 65535 f \n", data[xref:])
    _check(header)
    count = int(header[1])
    table = xref + header.end()
    trailer = table + 20 * (count - 1)
    _check(1 < count and trailer < end.start())
    tail = data[trailer:end.start()]
    _check(tail.startswith(b"trailer") and not re.search(rb"/(?:Prev|Encrypt|XRefStm)\b", tail))
    offsets = {}
    for number in range(1, count):
        entry = data[table:table + 20]
        _check(re.fullmatch(rb"\d{10} 00000 n \n", entry))
        offsets[number] = int(entry[:10])
        table += 20
    order = sorted(offsets, key=offsets.get)
    output.write(data[:offsets[order[0]]])
    streams = set()
    objects = {}
    for number, stop in zip(order, [offsets[n] for n in order[1:]] + [xref]):
        obj = data[offsets[number]:stop]
        _check(obj.startswith(b"%d 0 obj\n" % number) and obj.rstrip().endswith(b"endobj"))
        objects[number] = (offsets[number], stop)
        if b"\nstream\n" not in obj and re.search(rb"/Type\s+/Page\b", obj):
            ref = re.search(rb"/Contents\s+(\d+)\s+0\s+R\b", obj)
            _check(ref)
            streams.add(int(ref[1]))
    _check(streams and streams.issubset(objects))
    for number in order:
        offsets[number] = output.tell()
        begin, end_offset = objects.pop(number)
        obj = data[begin:end_offset]
        if number in streams:
            stream = re.match(rb"\d+ 0 obj\n<<\s*/Length\s+(\d+)\s+/Filter\s+/FlateDecode\s*>>\nstream\n", obj)
            _check(stream)
            stop = stream.end() + int(stream[1])
            _check(re.fullmatch(rb"\s*endstream\s+endobj\s*", obj[stop:]))
            decoder = zlib.decompressobj()
            raw = decoder.decompress(obj[stream.end():stop], 64 * 1024 * 1024)
            _check(decoder.eof and not decoder.unused_data)
            try:
                reduced = _reduce(raw)
            except (ValueError, IndexError, OverflowError):
                # Inline images, nested strings or unfamiliar graphics state.
                # Preserve this page verbatim and continue with the others.
                output.write(obj)
                continue
            compressed = zlib.compress(reduced, 6)
            del reduced, raw
            if len(compressed) >= int(stream[1]):
                output.write(obj)
                continue
            output.write(obj[:stream.start(1)])
            output.write(str(len(compressed)).encode())
            output.write(obj[stream.end(1):stream.end()])
            output.write(compressed)
            output.write(obj[stop:])
        else:
            output.write(obj)
    position = output.tell()
    output.write(data[xref:xref + header.end()])
    for number in range(1, count):
        output.write(b"%010d 00000 n \n" % offsets[number])
    output.write(tail)
    output.write(b"startxref\n%d\n%%%%EOF\n" % position)


def compact_pdf(source_path, output):
    """Write a smaller PDF to an empty staging file, or reset it for copying."""
    try:
        with open(source_path, "rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
            _compact(data, output)
            if output.tell() < len(data):
                return True
    except (ValueError, IndexError, OverflowError, zlib.error):
        pass
    output.seek(0)
    output.truncate()
    return False
