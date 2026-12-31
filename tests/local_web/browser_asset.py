"""Validate the checked-in browser asset and its canonical receipt without authoring tools."""

import argparse
import base64
from dataclasses import dataclass
import hashlib
from pathlib import Path
import re
import sys

if __package__:
    from .browser_replay import ASSET, END, ROOT, START, InlineScript, reducer_source
else:
    from browser_replay import ASSET, END, ROOT, START, InlineScript, reducer_source


LIMIT = 15_360
SOURCE = ASSET.with_suffix(".src.html")
RECEIPT = ASSET.with_name("browser_asset_darwin.odin")
RECIPE = tuple(ROOT / "scripts" / "browser" / name
               for name in ("pack.cjs", "package.json", "package-lock.json"))
TAGS = set(("html head body meta title style script header main section div h1 h2 h3 "
            "p small strong span pre form label input select option button").split())
ATTRS = set(("lang charset name content class id role for type disabled size maxlength "
             "autocomplete spellcheck tabindex hidden").split())
BARE = (b"<style>", b"</style>", b"<script>", b"</script>")
RAW_TAG = re.compile(rb"</?(?:style|script)(?=[\t\n\f />]|$)", re.I)
OPEN_TAG = re.compile(
    r"""<[a-zA-Z][a-zA-Z0-9-]*(?:[\t\n\f ]+[a-zA-Z][a-zA-Z0-9_-]*"""
    r"""(?:[\t\n\f ]*=[\t\n\f ]*(?:"[^"]*"|'[^']*'|[^\t\n\f "'=<>`]+))?)*[\t\n\f ]*>"""
)
CLOSE_TAG = re.compile(r"</([a-zA-Z][a-zA-Z0-9-]*)[\t\n\f ]*>")
STRICT = re.compile(
    r"""\s*\(\s*(?:\(\s*\)\s*=>|function\s*\(\s*\))\s*\{\s*(['"])use strict\1\s*;\s*"""
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def csp(data):
    return "sha256-" + base64.b64encode(hashlib.sha256(data).digest()).decode("ascii")


def inputs(read_bytes):
    """Read each fixed checkout input and identify any I/O failure by component."""
    def read(path):
        try:
            return read_bytes(path)
        except OSError as error:
            raise ValueError(f"{path.name}: {error.strerror or type(error).__name__}") from error

    return read(SOURCE), read(ASSET), read(RECEIPT), tuple(read(path) for path in RECIPE)


class BrowserHTML(InlineScript):
    """Cross-check raw offsets against a passive HTML parse."""
    def __init__(self, html, label):
        super().__init__()
        self.label = label
        self.styles = []
        self.style = None
        self.boundaries = []
        self.context = set()
        self.html = html
        self.lines = html.split("\n")
        self.byte_offsets = [0]
        self.char_offsets = [0]
        for line in self.lines[:-1]:
            self.byte_offsets.append(self.byte_offsets[-1] + len(line.encode("utf-8")) + 1)
            self.char_offsets.append(self.char_offsets[-1] + len(line) + 1)

    def expect(self, condition, message):
        require(condition, f"{self.label}: {message}")

    def boundary(self, tag, close):
        line, column = self.getpos()
        offset = self.byte_offsets[line - 1] + len(self.lines[line - 1][:column].encode("utf-8"))
        self.boundaries.append((tag, close, offset))

    def handle_starttag(self, tag, attrs):
        self.expect(tag in TAGS and "title" not in self.context, "unexpected HTML element")
        self.expect(OPEN_TAG.fullmatch(self.get_starttag_text()), "malformed HTML opening tag")
        names = [name for name, _ in attrs]
        self.expect(len(set(names)) == len(names) and
                    all(name in ATTRS or name.startswith("aria-") for name in names),
                    "unexpected or duplicate HTML attribute")
        if "charset" in names:
            self.expect(tag == "meta" and (dict(attrs)["charset"] or "").lower() == "utf-8",
                        "unexpected document charset")
        if tag in ("title", "select"):
            self.expect(tag not in self.context, "ambiguous HTML context")
            self.context.add(tag)
        if tag in ("style", "script"):
            self.expect(not attrs and not self.context, "ambiguous raw text boundary")
            self.boundary(tag, False)
        if tag == "style":
            self.style = []
        super().handle_starttag(tag, attrs)

    def handle_endtag(self, tag):
        self.expect(tag in TAGS and ("title" not in self.context or tag == "title"),
                    "unexpected HTML closing tag")
        line, column = self.getpos()
        closing = CLOSE_TAG.match(self.html, self.char_offsets[line - 1] + column)
        self.expect(closing and closing[1].lower() == tag,
                    "malformed HTML closing tag")
        if tag in ("title", "select"):
            self.expect(tag in self.context, "unexpected HTML closing context")
            self.context.remove(tag)
        if tag in ("style", "script"):
            self.boundary(tag, True)
        if tag == "style":
            self.expect(self.style is not None, "unexpected style closing tag")
            self.styles.append("".join(self.style))
            self.style = None
        super().handle_endtag(tag)

    def handle_startendtag(self, tag, attrs):
        self.expect(False, "unexpected self-closing HTML tag")

    def handle_data(self, data):
        if self.style is not None:
            self.style.append(data)
        elif self.active is None:
            self.expect("<" not in data, "malformed or ambiguous HTML text")
        super().handle_data(data)

    def handle_comment(self, data):
        self.expect("title" not in self.context and
                    not re.search(r"--!?>|<!--|^>|^->", data), "ambiguous HTML comment")

    def handle_decl(self, decl):
        self.expect(decl == "doctype html" and "title" not in self.context,
                    "unexpected HTML declaration")

    def unknown_decl(self, data):
        self.expect(False, "unexpected HTML declaration")

    def handle_pi(self, data):
        self.expect(False, "unexpected HTML processing instruction")


@dataclass(frozen=True)
class Document:
    prefix: bytes
    suffix: bytes
    style: bytes
    script: bytes
    reducer: bytes


def document(data, label):
    try:
        html = data.decode("utf-8")
    except UnicodeError as error:
        raise ValueError(f"{label}: malformed UTF-8") from error
    require(not html.startswith("\ufeff") and "\r" not in html and "\0" not in html,
            f"{label}: BOM, CR or NUL")
    require(data.endswith(b"\n") and not data.endswith(b"\n\n"), f"{label}: expected one terminal LF")
    offsets = [tag.start() for tag in RAW_TAG.finditer(data)]
    require(len(offsets) == 4 and all(data.startswith(tag, offset) for tag, offset in zip(BARE, offsets)),
            f"{label}: expected one bare style pair followed by one bare script pair")
    style = data[offsets[0] + len(BARE[0]):offsets[1]]
    start = offsets[2] + len(BARE[2])
    script = data[start:offsets[3]]
    require(style and script and b"<!--" not in script, f"{label}: empty block or ambiguous script")
    css = re.sub(rb"/\*.*?\*/", b"", style, flags=re.S)
    require(not re.search(rb"\\|@(?!media\b)|\b(?:url|src|image|-?webkit-image-set|image-set)\s*\(",
                          css, re.I), f"{label}: external CSS resource syntax")

    parsed = BrowserHTML(html, label)
    parsed.feed(html)
    parsed.close()
    require(not parsed.context and parsed.boundaries ==
            [(tag, close, offset) for (tag, close), offset in zip(
                (("style", False), ("style", True), ("script", False), ("script", True)), offsets)] and
            parsed.styles == [style.decode("utf-8")] and parsed.scripts == [script.decode("utf-8")],
            f"{label}: parsed and raw block boundaries differ")

    first, last = START.encode("ascii"), END.encode("ascii")
    require(data.count(first) == data.count(last) == 1, f"{label}: expected exactly one pair of replay markers")
    prefix, opening, remaining = script.partition(first)
    body, closing, _ = remaining.partition(last)
    require(opening and closing and last not in prefix, f"{label}: expected ordered script replay markers")
    require(STRICT.fullmatch(prefix.decode("utf-8")), f"{label}: replay must start the script's strict IIFE")
    require(re.search(rb"\bfunction\s+reduce\s*\(\s*s\s*,\s*e\s*\)", body),
            f"{label}: missing function reduce(s,e) in replay slice")
    return Document(data[:start], data[offsets[3]:], style, script, opening + body + closing)


def receipt_lines(source_hash, recipe_hash, document_hash, reducer_hash, script_csp, style_csp):
    return (
        ("format", b"package webcli\n\n// Browser asset recipe v1\n"),
        ("source digest", f"// source-sha256 {source_hash}\n".encode("ascii")),
        ("recipe digest", f"// recipe-sha256 {recipe_hash}\n".encode("ascii")),
        ("document digest", f"// document-sha256 {document_hash}\n".encode("ascii")),
        ("reducer digest", f"// reducer-sha256 {reducer_hash}\n".encode("ascii")),
        ("script CSP", f'\n@(private)\nbrowser_script_csp :: "{script_csp}"\n'.encode("ascii")),
        ("style CSP", f'@(private)\nbrowser_style_csp :: "{style_csp}"\n'.encode("ascii")),
    )


def validate(source, packed, receipt, recipe):
    """Validate bytes from the checkout or from a separate in-memory control."""
    require(0 < len(packed) <= LIMIT, f"packed browser: {len(packed)} bytes outside 1..{LIMIT}")
    original = document(source, "browser source")
    asset = document(packed, "packed browser")
    require(asset.style == original.style, "packed browser: style differs from source")
    require(asset.prefix == original.prefix and asset.suffix == original.suffix,
            "packed browser: bytes outside script differ from source")

    metadata = {
        "source": sha256(source), "recipe": sha256("".join(map(sha256, recipe)).encode("ascii")),
        "document": sha256(packed), "reducer": sha256(asset.reducer),
    }
    at = 0
    lines = receipt_lines(metadata["source"], metadata["recipe"], metadata["document"], metadata["reducer"],
                          csp(asset.script), csp(asset.style))
    for label, expected in lines:
        require(receipt[at:at + len(expected)] == expected, f"browser receipt: {label} differs")
        at += len(expected)
    require(at == len(receipt), "browser receipt: trailing bytes")
    metadata["receipt"] = sha256(receipt)
    metadata["bytes"] = {
        "markup": len(packed) - len(asset.style) - len(asset.script),
        "style": len(asset.style),
        "script": len(asset.script),
        "document": len(packed),
        "reducer": len(asset.reducer),
        "receipt": len(receipt),
    }
    return metadata


def check():
    """Check the actual checkout and the exact reducer used by acceptance replay."""
    metadata = validate(*inputs(Path.read_bytes))
    require(sha256(reducer_source().encode("utf-8")) == metadata["reducer"],
            "packed browser: replay extractor disagrees with validated bytes")
    return metadata


def negative_controls():
    """Use a miniature document in memory, independently of the checkout files."""
    source = (b"<!doctype html>\n<meta charset=utf-8><title>Noko</title>\n"
              b"<style>body {color:black}</style>\n"
              b'<script>(()=>{"use strict";/*replay:start*/function reduce(s,e){return s;}'
              b'/*replay:end*/reduce(null,null);})();</script>\n')
    packed = source.replace(b"return s;", b"return s")
    recipe = (b"packer", b"manifest", b"lock")

    def make_receipt(src, output, files=recipe):
        parts = document(output, "fixture")
        return b"".join(data for _, data in receipt_lines(
            sha256(src), sha256("".join(map(sha256, files)).encode("ascii")),
            sha256(output), sha256(parts.reducer), csp(parts.script), csp(parts.style),
        ))

    receipt = make_receipt(source, packed)
    validate(source, packed, receipt, recipe)
    count = 0

    def rejects(expected, action, *args):
        nonlocal count
        expected_messages = (expected,) if isinstance(expected, str) else expected
        try:
            action(*args)
        except ValueError as error:
            require(str(error) in expected_messages, f"control expected {expected!r}, got {str(error)!r}")
            count += 1
        else:
            raise ValueError(f"control accepted invalid input: {expected}")

    def invalid(expected, *, src=source, output=packed, meta=receipt, files=recipe):
        rejects(expected, validate, src, output, meta, files)

    for missing in (SOURCE, ASSET, RECEIPT, *RECIPE):
        def fixture_read(path):
            if path == missing:
                raise FileNotFoundError(2, "missing fixture")
            return b"fixture"

        rejects(f"{missing.name}: missing fixture", inputs, fixture_read)

    for bad, expected in ((b"\xff", "malformed UTF-8"), (b"\xef\xbb\xbf", "BOM, CR or NUL"),
                          (b"\0", "BOM, CR or NUL")):
        invalid(f"browser source: {expected}", src=bad + source)
        invalid(f"packed browser: {expected}", output=bad + packed)
    invalid("packed browser: BOM, CR or NUL", output=packed.replace(b"\n", b"\r\n"))
    invalid("packed browser: expected one terminal LF", output=packed + b"\n")

    exact = packed.replace(b"/*replay:end*/", b" " * (LIMIT - len(packed)) + b"/*replay:end*/")
    require(validate(source, exact, make_receipt(source, exact), recipe)["bytes"]["document"] == LIMIT,
            "control rejected exact document limit")
    invalid(f"packed browser: {LIMIT + 1} bytes outside 1..{LIMIT}",
            output=exact.replace(b"/*replay:end*/", b" /*replay:end*/"))
    invalid("packed browser: 0 bytes outside 1..15360", output=b"")

    invalid("browser receipt: source digest differs",
            src=source.replace(b"return s;", b"return s;/* source-only */"))
    invalid("browser receipt: recipe digest differs", files=(*recipe[:2], b"changed lock"))
    edited = packed.replace(b"return s", b"return e")
    invalid("browser receipt: document digest differs", output=edited)
    old_reducer = document(packed, "fixture").reducer
    new_reducer = document(edited, "fixture").reducer
    refreshed = receipt.replace(sha256(packed).encode(), sha256(edited).encode())
    refreshed = refreshed.replace(sha256(old_reducer).encode(), sha256(new_reducer).encode())
    invalid("browser receipt: script CSP differs", output=edited, meta=refreshed)

    invalid("packed browser: style differs from source", output=packed.replace(b"color:black", b"color: black"))
    invalid("packed browser: bytes outside script differ from source",
            output=packed.replace(b"<title>Noko", b"<title>Changed"))
    css_token = csp(document(packed, "fixture").style).encode()
    script_token = csp(document(packed, "fixture").script).encode()
    swapped = receipt.replace(script_token, b"swap").replace(css_token, script_token).replace(b"swap", css_token)
    invalid("browser receipt: script CSP differs", meta=swapped)
    invalid("browser receipt: trailing bytes", meta=receipt + b"\n")

    pairs = "packed browser: expected one bare style pair followed by one bare script pair"
    invalid(pairs, output=packed + b"<script>0</script>\n")
    invalid(pairs, output=packed + b"<style>p{color:red}</style>\n")
    invalid(pairs, output=packed.replace(b"<script>", b"<script type=text/javascript>"))
    invalid(pairs, output=packed.replace(b"</script>", b"</SCRIPT>"))
    # HTMLParser can report the nested style as an opening tag or as title text.
    invalid(("packed browser: unexpected HTML element", "packed browser: malformed or ambiguous HTML text"),
            output=packed.replace(b"<title>Noko</title>", b"<title><style>p{}</style></title>").replace(
                b"<style>body {color:black}</style>", b""))
    for tag in (b'<img src="https://example.invalid">', b'<base href="/">', b'<link rel=stylesheet href=x>'):
        invalid("packed browser: unexpected HTML element", output=packed.replace(b"<title>", tag + b"<title>"))
    for attrs in (b" http-equiv=content-security-policy", b" onclick=x", b" style=x"):
        invalid("packed browser: unexpected or duplicate HTML attribute",
                output=packed.replace(b" charset=utf-8", b" charset=utf-8" + attrs))
    invalid("packed browser: external CSS resource syntax", output=packed.replace(b"color:black", b"background:url(x)"))

    for marker in (START, END):
        token = marker.encode()
        invalid("packed browser: expected exactly one pair of replay markers",
                output=packed.replace(token, token + token))
    reversed_markers = packed.replace(START.encode(), b"swap").replace(END.encode(), START.encode())
    invalid("packed browser: expected ordered script replay markers",
            output=reversed_markers.replace(b"swap", END.encode()))
    invalid("packed browser: replay must start the script's strict IIFE",
            output=packed.replace(b'"use strict";', b""))
    invalid("packed browser: missing function reduce(s,e) in replay slice",
            output=packed.replace(b"reduce(s,e)", b"reduce(state,event)"))
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--negative", action="store_true", help="run standalone in-memory controls")
    args = parser.parse_args()
    if args.negative:
        print(f"PASS browser asset controls: {negative_controls()} rejections and exact fit")
    else:
        metadata = check()
        for label, values in (("sha256", {key: val for key, val in metadata.items() if key != "bytes"}),
                              ("bytes", metadata["bytes"])):
            print("browser asset", label, " ".join(f"{key}={value}" for key, value in values.items()))
        print("PASS browser asset")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, OSError, ValueError) as error:
        sys.exit(f"FAIL browser asset: {error}")
