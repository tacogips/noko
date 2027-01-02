"""Holes a Lean proof must not have."""
import re

HOLE = r"\bsorry\b|\baxiom\b|\bnative_decide\b|\bunsafe\b|^\s*admit\s*$"


def find_hole(text):
    """The first placeholder or unchecked step in text, or None."""
    found = re.search(HOLE, text, re.M)
    return found.group(0).strip() if found else None
