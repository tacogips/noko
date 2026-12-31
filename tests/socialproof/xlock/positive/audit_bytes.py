#!/usr/bin/env python3
"""Compare the actual literal tree and local proof anchors with checkout bytes."""
import argparse
import hashlib
import json
from pathlib import Path
import re


HERE = Path(__file__).resolve().parent
CONSTRUCTORS = {
    "Expr.slot", "Expr.str", "Expr.int", "Expr.bool", "Expr.group", "Expr.ite", "Expr.bin",
    "Expr.not", "Expr.list", "Expr.set", "Expr.contains", "Expr.quant", "Expr.length",
    "Expr.nth", "Expr.replaceAt", "Expr.field", "Expr.record", "Expr.block", "Expr.andBlock",
    "Expr.guard", "Expr.assignState", "Expr.assignInput", "Expr.allBlock", "Expr.call",
    "Entry.make", "Block.body", "Block.bind", "Ref.slot", ".nil", ".cons",
    ".strEq", ".strNe", ".intEq", ".intNe", ".boolEq", ".le", ".lt", ".ge", ".gt", ".sub",
    ".conj", ".disj", ".implies", ".int", ".str", ".bool", ".result", ".caller",
    ".state", ".input", ".action", ".list", ".set", "none", "some", "true", "false",
}
BODY_TOKEN = re.compile(r'"(?:[^"\\]|\\.)*"|[A-Za-z_.][A-Za-z_.0-9]*|-?\d+|[(),\[\]]|\s+')


def audit_derivations(code, ledger):
    begin = "-- BEGIN GENERATED DERIVATIONS"
    end = "-- END GENERATED DERIVATIONS"
    before, generated = code.split(begin, 1)
    generated, after = generated.split(end, 1)
    trusted_before = "\n\n".join([
        (HERE / "Kernel.lean.in").read_text(),
        "namespace XAcquisition",
        (HERE / "Source.lean.in").read_text(),
        "",
    ])
    trusted_after = "\n\nend XAcquisition\n\n" + (HERE / "Proofs.lean.in").read_text() + "\n"
    if before != trusted_before or after != trusted_after:
        raise ValueError("certificate support or proof text differs from reviewed templates")
    # Audit the factored action bodies under exactly the inline constructor rules.
    parts = {}
    for match in re.finditer(r"^def (part_\w+) : (?:Expr|Block) [^\n]+ :=\n  (.+)$",
                             generated, re.MULTILINE):
        part, body = match.groups()
        if part in parts:
            raise ValueError(f"duplicate action part {part}")
        parts[part] = body
    previous = set()
    for match in re.finditer(r'^def q_(\w+) : Decl [^\n]+ :=\n  ⟨("(?:[^"\\]|\\.)*"), (.+)⟩$',
                             generated, re.MULTILINE):
        name, label, body = match.groups()
        if json.loads(label) != name or name in previous or name not in ledger["spans"]:
            raise ValueError(f"wrong declaration identity for {name}")
        if name in {"flock", "validate"}:
            for suffix in ("value", "rest"):
                part = f"part_{name}_{suffix}"
                if part not in parts or len(re.findall(rf"\b{part}\b", body)) != 1:
                    raise ValueError(f"wrong action part binding for {name}")
                body = re.sub(rf"\b{part}\b", lambda _: parts.pop(part), body)
        refs = set()
        at = 0
        while at < len(body):
            token_match = BODY_TOKEN.match(body, at)
            if token_match is None:
                raise ValueError(f"unexpected Lean syntax in {name}")
            token = token_match[0]
            at = token_match.end()
            if token.isspace() or token.startswith('"') or re.fullmatch(r"-?\d+|[(),\[\]]", token):
                continue
            if token in CONSTRUCTORS or re.fullmatch(r"Fields\.(caller|input|result|state)_\w+", token):
                continue
            if token.startswith("q_") and token[2:] in previous:
                refs.add(token[2:])
                continue
            raise ValueError(f"unapproved rule or unresolved declaration {token!r} in {name}")
        if refs != set(ledger["spans"][name]["references"]):
            raise ValueError(f"wrong dependency ledger for {name}")
        previous.add(name)
    actual = set(re.findall(r"^def q_(\w+) :", generated, re.MULTILINE))
    expected = set(ledger["spans"]) - {"module", "Result", "Caller", "State", "Input", "state", "input"}
    if parts or previous != actual or previous != expected:
        raise ValueError("missing typed derivation")
    # Only the reviewed definition and theorem forms may appear at this layer.
    top_level = (
        r"(?:def (?:q_\w+|part_(?:flock|validate)_(?:value|rest)|bytes_\d+|sourceBytes|tokens_\d+) "
        r"|theorem (?:lex_\d+|span_\w+|checked_\w+|uniqueSelectedNames) "
        r"|#print axioms checked_\w+$)"
    )
    for line in generated.splitlines():
        if line and not line.startswith("  ") and not re.match(top_level, line):
            raise ValueError("unexpected top-level syntax in generated derivations")


def audit(source, certificate, coverage):
    raw = source.read_bytes()
    code = certificate.read_text()
    ledger = json.loads(coverage.read_text())
    if ledger["bytes"] != len(raw) or ledger["sourceSha256"] != hashlib.sha256(raw).hexdigest():
        raise ValueError("source differs from coverage inputs")
    audit_derivations(code, ledger)
    literals = re.findall(r"^def bytes_(\d+) : String := (.+)$", code, re.MULTILINE)
    if not literals or len(literals) != ledger["chunks"]:
        raise ValueError("wrong literal chunk count")
    keys = [int(key) for key, _ in literals]
    if keys != list(range(len(keys))):
        raise ValueError("literal chunk IDs must be contiguous and unique")
    chunks = [json.loads(value).encode("ascii") for _, value in literals]
    tree = re.search(r"^def sourceBytes : ByteTree :=\n  (.+)$", code, re.MULTILINE)
    if not tree:
        raise ValueError("missing literal tree")
    if [int(key) for key in re.findall(r"ByteTree.leaf bytes_(\d+)", tree[1])] != keys:
        raise ValueError("literal tree order differs from literal order")
    if any(not chunk or len(chunk) > 256 or not chunk.endswith(b"\n") for chunk in chunks):
        raise ValueError("invalid literal chunk boundary")
    if b"".join(chunks) != raw:
        raise ValueError("embedded bytes differ from source")
    offsets = [0]
    for chunk in chunks:
        offsets.append(offsets[-1] + len(chunk))
    line_offsets = [0]
    for line in raw.splitlines(keepends=True):
        line_offsets.append(line_offsets[-1] + len(line))
    names_in_code = re.findall(r"^theorem checked_([A-Za-z_0-9]+) :", code, re.MULTILINE)
    if names_in_code != list(ledger["spans"]):
        raise ValueError("checked span ledger order differs from declarations")
    for name, row in ledger["spans"].items():
        first, last = row["lines"]
        start, end = row["bytes"]
        ids = row["chunks"]
        if not start < end or not ids or ids != list(range(ids[0], ids[-1] + 1)):
            raise ValueError(f"invalid chunk sequence for {name}")
        if [offsets[ids[0]], offsets[ids[-1] + 1]] != [start, end]:
            raise ValueError(f"wrong chunk anchors for {name}")
        if [line_offsets[first - 1], line_offsets[last]] != [start, end]:
            raise ValueError(f"wrong line anchors for {name}")
        span = re.search(rf"^theorem span_{name} : LexSpan {start} {end} (.+) :=$",
                         code, re.MULTILINE)
        if not span or [int(i) for i in re.findall(r"bytes_(\d+)", span[1])] != ids:
            raise ValueError(f"wrong literal references in the span theorem for {name}")
        if [int(i) for i in re.findall(r"tokens_(\d+)", span[1])] != ids:
            raise ValueError(f"wrong token references in the span theorem for {name}")
    print(f"{len(raw)} bytes, {len(chunks)} chunks, {len(names_in_code)} anchored spans")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("source", type=Path)
    p.add_argument("certificate", type=Path)
    p.add_argument("coverage", type=Path)
    args = p.parse_args()
    audit(args.source, args.certificate, args.coverage)


if __name__ == "__main__":
    main()
