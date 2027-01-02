#!/usr/bin/env python3
"""No model name in production Odin sources or in the speed binary.

    names_check.py                  scan odin/**/*.odin
    names_check.py --mutants DIR    four inserted names must each be reported
    names_check.py --binary FILE    the removed names must not be in FILE
"""

from __future__ import annotations

import pathlib
import re
import shutil
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]

FAMILY = re.compile(
    r"(?<![a-z])(claude|opus|sonnet|haiku|fable|gpt|gemini|composer|grok|llama|qwen|deepseek|mistral|muse)"
    r"((?:[-_][a-z]+){0,3})[-_]?[0-9]",
    re.I,
)
SHORT = re.compile(r"\bo[0-9](-[a-z]+)?\b")

# Quota window keys of a wire format, not model names.
ALLOWED = {
    ("odin/agentquota/decode_gemini.odin", "gemini-5h"),
    ("odin/agentquota/probe.odin", "gemini-5h"),
}

SKIPPED_DIRS = {"tests", "consumer", "integration", "acpreplay"}

# The names this change removed from production code.
REMOVED = (
    "claude-sonnet-5-6",
    "claude-sonnet-5-5",
    "gpt-6.3-astra",
    "gemini-4-neon",
    "opus-5.5",
    "opus-5.5-medium",
)


def production_files(root: pathlib.Path):
    for path in sorted((root / "odin").rglob("*.odin")):
        parts = path.relative_to(root).parts[:-1]
        if path.name.endswith("_test.odin"):
            continue
        if any(p in SKIPPED_DIRS or p.startswith("replay") or p.endswith("_replay") for p in parts):
            continue
        yield path


TOKEN = re.compile(
    r"""(?P<line>//[^\n]*)
      | (?P<block>/\*)
      | (?P<string>"(?:\\.|[^"\\\n])*")
      | (?P<raw>`[^`]*`)
      | (?P<rune>'(?:\\[^\n]+?|[^'\\\n])')
      | (?P<plus>\+)
      | (?P<space>\s+)
      | (?P<other>.)""",
    re.S | re.X,
)


def tokens(source: str):
    """(kind, text, line) of every comment and string. Constant strings joined
    by + come out as one string."""
    at = 0
    line = 1
    pending = None  # [text, line]
    plus = False
    while at < len(source):
        match = TOKEN.match(source, at)
        kind = match.lastgroup
        text = match.group()
        end = match.end()
        if kind == "block":
            depth = 1
            while depth and end < len(source):
                if source.startswith("/*", end):
                    depth, end = depth + 1, end + 2
                elif source.startswith("*/", end):
                    depth, end = depth - 1, end + 2
                else:
                    end += 1
            text = source[at:end]
        if kind in ("line", "block"):
            yield "comment", text, line
        elif kind in ("string", "raw"):
            body = text[1:-1]
            if pending is not None and plus:
                pending[0] += body
            else:
                if pending is not None:
                    yield "string", pending[0], pending[1]
                pending = [body, line]
            plus = False
        elif kind == "plus":
            plus = pending is not None
        elif kind != "space":
            if pending is not None:
                yield "string", pending[0], pending[1]
                pending = None
            plus = False
        line += text.count("\n")
        at = end
    if pending is not None:
        yield "string", pending[0], pending[1]


def scan(root: pathlib.Path):
    """(failures, used allowances)"""
    failures, used = [], set()
    for path in production_files(root):
        name = path.relative_to(root).as_posix()
        for kind, text, line in tokens(path.read_text(encoding="utf-8")):
            if kind == "string":
                # Only the exact key is taken out. The rest is still checked.
                for file, key in ALLOWED:
                    if file == name and key in text:
                        used.add((file, key))
                        text = text.replace(key, "")
            found = FAMILY.search(text)
            if found is None and kind == "string":
                found = SHORT.search(text)
            if found is not None:
                failures.append((name, line, found.group()))
    return failures, used


def check_tree() -> int:
    failures, used = scan(ROOT)
    for name, line, found in failures:
        print(f"{name}:{line}: model name {found!r}")
    for name, text in sorted(ALLOWED - used):
        print(f"{name}: unused allowance {text!r}")
    if failures or used != ALLOWED:
        return 1
    print("names check passed")
    return 0


def check_mutants(work: pathlib.Path) -> int:
    mutants = {
        "string": ("odin/providers/zz_mutant.odin", 'package providers\nZZ :: "claude-sonnet-9"\n'),
        "raw": ("odin/adapter/zz_mutant.odin", "package adapter\nZZ :: `use gpt-9 here`\n"),
        "split": ("odin/runhost/zz_mutant.odin", 'package runhost\nZZ :: "gemi" +\n\t"ni-9-pro"\n'),
        "package": ("odin/zz_new_package/mutant.odin", 'package zz_new_package\nZZ :: "o3-mini"\n'),
    }
    for label, (target, source) in mutants.items():
        tree = work / label
        if tree.exists():
            raise SystemExit(f"{tree} already exists")
        for path in production_files(ROOT):
            copy = tree / path.relative_to(ROOT)
            copy.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, copy)
        if scan(tree)[0]:
            raise SystemExit(f"{label}: the unmutated copy is not clean")
        mutant = tree / target
        mutant.parent.mkdir(parents=True, exist_ok=True)
        mutant.write_text(source, encoding="utf-8")
        reported = {name for name, _, _ in scan(tree)[0]}
        if reported != {target}:
            raise SystemExit(f"{label}: reported {sorted(reported)}, expected {target}")
        print(f"names mutant {label}: reported")
    return 0


def check_binary(binary: pathlib.Path) -> int:
    data = binary.read_bytes()
    found = [name for name in REMOVED if name.encode() in data]
    if found:
        print(f"{binary}: contains {found}")
        return 1
    print("binary names check passed")
    return 0


def main(argv: list[str]) -> int:
    if not argv:
        return check_tree()
    if len(argv) == 2 and argv[0] == "--mutants":
        return check_mutants(pathlib.Path(argv[1]))
    if len(argv) == 2 and argv[0] == "--binary":
        return check_binary(pathlib.Path(argv[1]))
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
