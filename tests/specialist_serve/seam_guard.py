"""Guard of the test seams of the specialist commands.

usage: seam_guard.py [directory]

Spec_Context.specialist_test_hooks is nil in every command: only *_test.odin
files may fill it. Every other Odin file of the directory is searched for a
write through that name: a field or member assignment, a named initializer, a
multiple assignment or a taken address. Reads and comparisons pass. Comments and
literals do not count. A missing or unreadable input fails, and so does a
directory in which no production file names the hooks, because the search would
then prove nothing.
"""
from pathlib import Path
import re
import sys

SEAM = "specialist_test_hooks"
# Selectors, subscripts and dereferences below the name.
_PATH = r"(?:\s*(?:\.\s*\w+|\[[^\]]*\]|\^))*"
_ASSIGN = r"\s*(?:=(?!=)|(?:<<|>>|&~|[-+*/%|&~])=)"
# The name, alone or as the last target, followed by an assignment.
_WRITE = re.compile(r"\b" + SEAM + r"\b" + _PATH + _ASSIGN)
# The name before further targets of a multiple assignment. Only at the start of
# a statement: `{a = hooks, b = 1}` reads.
_MULTI = re.compile(
    r"(?:^|[;{])[ \t]*(?:[\w.^\[\]]+\s*,\s*)*(?:\w+\s*\^?\.\s*)*" + SEAM + r"\b" + _PATH
    + r"(?:\s*,\s*[\w.^\[\]]+)+" + _ASSIGN, re.MULTILINE)
# A single ampersand: `a && hooks` reads.
_ADDRESS = re.compile(r"(?<!&)&(?!&)\s*(?:\w+\s*\^?\.\s*)*" + SEAM + r"\b")
_SKIP = re.compile(r'//[^\n]*|/\*|"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|`[^`]*`')
_COMMENT = re.compile(r"/\*|\*/")


class Unusable(Exception):
    """The guard could not check what it is meant to check."""


def code(source):
    """source without comments and literals. Block comments nest."""
    out, at = [], 0
    while True:
        found = _SKIP.search(source, at)
        if found is None:
            out.append(source[at:])
            return "".join(out)
        out.append(source[at:found.start()])
        at = found.end()
        if found.group() == "/*":
            depth = 1
            while depth:
                mark = _COMMENT.search(source, at)
                if mark is None:
                    raise Unusable("a block comment does not end")
                depth += 1 if mark.group() == "/*" else -1
                at = mark.end()
        # A blank keeps the neighbours apart, the newlines keep the line numbers.
        out.append(" " + "\n" * source.count("\n", found.start(), at))


def writes(directory):
    """["file:line", ...] of the production writes of the seam."""
    directory = Path(directory)
    if not directory.is_dir():
        raise Unusable(f"no directory {directory}")
    files = sorted(path for path in directory.glob("*.odin") if not path.name.endswith("_test.odin"))
    found, named = [], False
    for path in files:
        text = code(path.read_text(encoding="utf-8"))
        named = named or re.search(r"\b" + SEAM + r"\b", text) is not None
        places = {m.start() + m.group().index(SEAM)
                  for pattern in (_WRITE, _MULTI, _ADDRESS) for m in pattern.finditer(text)}
        found += [f"{path.name}:{text.count(chr(10), 0, at) + 1}" for at in sorted(places)]
    if not named:
        raise Unusable(f"no production file of {directory} names {SEAM}")
    return found


def main(argv):
    found = writes(argv[1] if len(argv) > 1 else "odin/cmd/noko")
    for place in found:
        print(f"a command fills a test seam: {place}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
