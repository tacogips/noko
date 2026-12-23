"""Synthetic PDF builder for the pdfinspect checks.

Offsets, lengths and checksums are computed here, independently of the Odin
reader. Everything is deterministic and built in memory.
"""
import zlib


def hex_string(text, utf16=True):
    """A PDF hex string. With utf16 the text is UTF-16BE with a byte order mark."""
    raw = (b"\xfe\xff" + text.encode("utf-16-be", "surrogatepass")) if utf16 else text
    return b"<" + raw.hex().upper().encode() + b">"


def literal(text):
    """A PDF literal string for printable ASCII."""
    data = text.encode("ascii")
    for ch in (b"\\", b"(", b")"):
        data = data.replace(ch, b"\\" + ch)
    return b"(" + data + b")"


class Doc:
    def __init__(self):
        self.buf = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
        self.offsets = {}
        self.count = 0

    def new(self):
        self.count += 1
        return self.count

    def obj(self, num, body):
        self.offsets[num] = len(self.buf)
        self.buf += b"%d 0 obj\n" % num + body + b"\nendobj\n"

    def stream(self, num, dictionary, data, declared=None):
        length = len(data) if declared is None else declared
        self.offsets[num] = len(self.buf)
        self.buf += b"%d 0 obj\n<< " % num + dictionary + b" /Length %d >>\nstream\n" % length
        self.buf += data + b"\nendstream\nendobj\n"

    def finish(self, size=None, trailer=b"", shift=None, gens=None):
        size = size or (self.count + 1)
        xref = len(self.buf)
        out = bytearray(self.buf)
        out += b"xref\n0 %d\n" % size
        out += b"0000000000 65535 f \n"
        for n in range(1, size):
            if n in self.offsets:
                off = self.offsets[n] + (shift or {}).get(n, 0)
                out += b"%010d %05d n \n" % (off, (gens or {}).get(n, 0))
            else:
                out += b"0000000000 00000 f \n"
        out += b"trailer\n<< /Size %d /Root 1 0 R " % size + trailer + b" >>\n"
        out += b"startxref\n%d\n%%%%EOF\n" % xref
        return bytes(out)


def encode(data, flate):
    return zlib.compress(data, 6) if flate else data


def build(pages=1, images=(), uses=None, tree=(), nested=False, annot_files=None, links=None,
          extra_page=b"", extra_catalog=b"", trailer=b"", shift=None, gens=None, size=None,
          content_extra=b"", content=b"q Q", raw_annots=None, raw_catalog_names=None):
    """Build one document and the independent expectation of its inventory.

    images: dicts with w, h, cs ("gray" or "rgb"), data, flate and optional extra.
    uses: for each page a list of (resource name, image index).
    tree: dicts with key, f, uf, data, flate, subtype, size (bool) for the name tree.
    annot_files: for each page a list of dicts like tree entries (no key).
    links: for each page a list of target page indexes for internal links.
    """
    d = Doc()
    cat = d.new()
    root = d.new()
    page_ids = [d.new() for _ in range(pages)]
    content_ids = [d.new() for _ in range(pages)]
    image_ids = [d.new() for _ in images]
    uses = uses or [[] for _ in range(pages)]
    annot_files = annot_files or [[] for _ in range(pages)]
    links = links or [[] for _ in range(pages)]
    meta = {"image_ids": image_ids, "attachments": [], "images": []}

    def attachment(entry, source, key=None):
        spec = d.new()
        stream = d.new()
        stored = entry.get("stored") or encode(entry["data"], entry.get("flate", False))
        names = entry.get("spec_extra", b"")
        if entry.get("f") is not None:
            names += b" /F " + entry["f"]
        if entry.get("uf") is not None:
            names += b" /UF " + entry["uf"]
        d.obj(spec, b"<< /Type /Filespec" + names + b" /EF << /F %d 0 R >> >>" % stream)
        dictionary = b"/Type /EmbeddedFile"
        if entry.get("subtype"):
            dictionary += b" /Subtype /" + entry["subtype"]
        if entry.get("size", True):
            dictionary += b" /Params << /Size %d >>" % len(entry["data"])
        if entry.get("flate"):
            dictionary += b" /Filter /FlateDecode"
        d.stream(stream, dictionary, stored, entry.get("declared"))
        meta["attachments"].append({
            "source": source, "data": entry["data"], "encoded": len(stored),
            "flate": bool(entry.get("flate")), "name": entry["expect"],
            "subtype": entry.get("expect_subtype"),
        })
        return spec

    # Name tree first so tree rows come before annotation rows.
    names_part = b""
    if tree:
        specs = []
        for entry in tree:
            specs.append((entry["key"], attachment(entry, "tree")))
        body = lambda items: b"[" + b" ".join(k + b" %d 0 R" % s for k, s in items) + b"]"
        if nested:
            half = max(1, len(specs) // 2)
            parts = [specs[:half], specs[half:]]
            leaves = []
            for part in parts:
                if not part:
                    continue
                leaf = d.new()
                lo, hi = part[0][0], part[-1][0]
                d.obj(leaf, b"<< /Names " + body(part) + b" /Limits [" + lo + b" " + hi + b"] >>")
                leaves.append(leaf)
            tree_root = d.new()
            d.obj(tree_root, b"<< /Kids [" + b" ".join(b"%d 0 R" % x for x in leaves) + b"] >>")
            names_part = b" /Names << /EmbeddedFiles %d 0 R >>" % tree_root
        else:
            names_part = b" /Names << /EmbeddedFiles << /Names " + body(specs) + b" >> >>"
    if raw_catalog_names is not None:
        names_part = raw_catalog_names

    for index, spec in enumerate(images):
        comps = 1 if spec["cs"] == "gray" else 3
        assert len(spec["data"]) == spec["w"] * spec["h"] * comps or spec.get("bad_length")
        stored = encode(spec["data"], spec.get("flate", False))
        dictionary = b"/Type /XObject /Subtype /Image /Width %d /Height %d /BitsPerComponent 8" % (
            spec["w"], spec["h"])
        dictionary += b" /ColorSpace /" + (b"DeviceGray" if spec["cs"] == "gray" else b"DeviceRGB")
        if spec.get("flate"):
            dictionary += b" /Filter /FlateDecode"
        dictionary += spec.get("extra", b"")
        d.stream(image_ids[index], dictionary, stored)
        meta["images"].append({"stored": len(stored), "spec": spec})

    d.obj(cat, b"<< /Type /Catalog /Pages %d 0 R" % root + names_part + extra_catalog + b" >>")
    kids = b" ".join(b"%d 0 R" % p for p in page_ids)
    d.obj(root, b"<< /Type /Pages /Kids [" + kids + b"] /Count %d >>" % pages)
    meta["page_rows"] = []
    for p in range(pages):
        res = b""
        if uses[p]:
            res = b" /Resources << /XObject << " + b" ".join(
                b"/" + n + b" %d 0 R" % image_ids[i] for n, i in uses[p]) + b" >> >>"
        annots = []
        for entry in annot_files[p]:
            spec = attachment(entry, "annotation")
            a = d.new()
            d.obj(a, b"<< /Type /Annot /Subtype /FileAttachment /Rect [10 10 30 30] /FS %d 0 R /Name /PushPin >>" % spec)
            annots.append(a)
        for target in links[p]:
            a = d.new()
            d.obj(a, b"<< /Type /Annot /Subtype /Link /Rect [0 0 50 20] /Border [0 0 0] /Dest [%d 0 R /Fit] >>" % page_ids[target])
            annots.append(a)
        for body in (raw_annots or {}).get(p, []):
            a = d.new()
            d.obj(a, body)
            annots.append(a)
        annot_part = b""
        if annots:
            annot_part = b" /Annots [" + b" ".join(b"%d 0 R" % a for a in annots) + b"]"
        d.obj(page_ids[p], b"<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Contents %d 0 R" % (
            root, content_ids[p]) + res + annot_part + extra_page + b" >>")
        d.stream(content_ids[p], content_extra, content)
        for name, i in uses[p]:
            meta["page_rows"].append((p + 1, name, i))
    pdf = d.finish(size=size, trailer=trailer, shift=shift, gens=gens)
    return pdf, meta
