"""Reads Odin source for the structure rules of the connector gates."""
import re

# A comment, or a string or rune literal, which is kept whole so that a "//" or
# a brace inside one is not read as code.
TOKEN = re.compile(r'''(//[^\n]*)|("(?:\\.|[^"\\\n])*"|`[^`]*`|'(?:\\.|[^'\\\n])+')''')


def code(text):
    """The source without its comments."""
    return TOKEN.sub(lambda m: "" if m[1] else m[2], text)


def procedure_lines(text, name):
    """The statements of the one top level procedure name, a stripped line each."""
    found = re.findall(rf"^{name} :: proc\b.*\{{\n((?:(?!\}}).*\n)*)\}}$", code(text), re.M)
    if len(found) != 1:
        raise ValueError(f"{name}: {len(found)} procedures")
    return [line.strip() for line in found[0].splitlines() if line.strip()]


def calls(lines):
    """The names called in the lines, in order."""
    return re.findall(r"\b([A-Za-z_]\w*(?:\.\w+)*)\s*\(", "\n".join(lines))


def altered(text, old, new):
    """text with the one place old replaced, for a control that must be refused."""
    if text.count(old) != 1 or old == new:
        raise ValueError(f"control: {old!r} is there {text.count(old)} times")
    return text.replace(old, new)
