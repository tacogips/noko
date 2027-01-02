"""Writes adapter-manifest.json: the reviewed SHA-256 of every input of check.py.

Review-time tool, not part of the gate. Run once from the repository root after
the sources, templates and cases.json were reviewed:

    python -B tests/provider_transport/loopback_tls/make_manifest.py

check.py never regenerates or rewrites the manifest; it only compares against it.
"""

from __future__ import annotations

import hashlib
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
SRC_REL = "odin/providertransport"
VENDOR_REL = "vendor/odin-http-client/odin/http"
S1_START = "native_resolve :: proc(st: ^State, host: string) -> (n: int, op: Op) {\n"
S1_END = "\n}\n"
TEMPLATES = ("harness_resolve.odin", "harness_net.odin", "harness_anchor.odin", "host_main.odin")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    inputs = {}
    for path in sorted((ROOT / SRC_REL).glob("*.odin")):
        if not path.name.endswith("_test.odin"):
            inputs[f"{SRC_REL}/{path.name}"] = digest(path)
    vendor = {f"{VENDOR_REL}/{p.name}": digest(p) for p in sorted((ROOT / VENDOR_REL).glob("*.odin"))}
    templates = {f"templates/{name}": digest(HERE / "templates" / name) for name in TEMPLATES}
    text = (ROOT / SRC_REL / "resolve_darwin.odin").read_text(encoding="utf-8")
    if text.count(S1_START) != 1:
        print("S1 anchor is not a single match", file=sys.stderr)
        return 1
    start = text.index(S1_START)
    end = text.index(S1_END, start) + len(S1_END)
    manifest = {
        "version": 1,
        "inputs": inputs,
        "vendor_http": vendor,
        "templates": templates,
        "frozen": {"cases.json": digest(HERE / "cases.json")},
        "substitution_old": {"S1": hashlib.sha256(text[start:end].encode("utf-8")).hexdigest()},
    }
    (HERE / "adapter-manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"wrote adapter-manifest.json: {len(inputs)} inputs, {len(vendor)} vendored files, {len(templates)} templates")
    return 0


if __name__ == "__main__":
    sys.exit(main())
