"""The one place that decides which compile modes a check runs.

Optimized builds are for the release check only: ODIN_CHECK_RELEASE=1 runs both
modes, unset or empty compiles with -o:none only, anything else is an error.
The shell form of the same contract is scripts/check-modes.sh.
"""

import os
import sys
from pathlib import Path

VARIABLE = "ODIN_CHECK_RELEASE"
CONTROLS = "ODIN_CHECK_CONTROLS"
ROOT = Path(__file__).resolve().parents[1]


def _flag(name):
    value = os.environ.get(name, "")
    if value not in ("", "1"):
        print(f"{name} must be 1, or unset or empty, got '{value}'", file=sys.stderr)
        raise SystemExit(2)
    return value == "1"


def release():
    return _flag(VARIABLE)


def controls():
    """Whether deliberate faults run: on request and in the release check."""
    releasing, requested = release(), _flag(CONTROLS)  # both are always checked
    return requested or releasing


def _optimized(entry):
    label = entry if isinstance(entry, str) else entry[0]
    return label in ("speed", "-o:speed") or label.endswith("-speed")


def select(entries):
    """Release: the same object. Default: the same type without the optimized entries."""
    labels = list(entries)
    if not any(_optimized(entry) for entry in labels):
        raise ValueError(f"select() takes a table with an optimized entry, got {entries!r}")
    kept = [entry for entry in labels if not _optimized(entry)]
    if not kept:
        raise ValueError(f"select() would leave nothing to run: {entries!r}")
    if release():
        return entries
    if isinstance(entries, dict):
        return type(entries)((key, entries[key]) for key in kept)
    return type(entries)(kept)


def tool():
    """Mode for a tool, replay, fixture or mutant that is built once."""
    return "-o:speed" if release() else "-o:none"


def plain():
    """Flags for a command that names no mode of its own."""
    return [] if release() else ["-o:none"]


def last(checked="none"):
    """Label of the last mode that runs."""
    return "speed" if release() else checked


def path(builds, label):
    """An optimized build as a child argument: empty in the default run."""
    return builds[label] if release() else ""


def given(entries):
    """For child scripts: drop entries that received no binary (all paths are "")."""
    mapping = isinstance(entries, dict)
    kept = []
    for entry in entries.items() if mapping else entries:
        if isinstance(entry, (str, os.PathLike)):
            paths = [entry]
        elif mapping:
            paths = list(entry[1]) if isinstance(entry[1], (tuple, list)) else [entry[1]]
        else:
            paths = list(entry[1:])
        empty = [str(item) == "" for item in paths]
        if all(empty):
            continue
        if any(empty):
            raise ValueError(f"entry mixes empty and nonempty paths: {entry!r}")
        kept.append(entry)
    if not kept:
        raise ValueError(f"no binary to check in {entries!r}")
    return type(entries)(kept)


def noko():
    """The noko command that checks run."""
    return ROOT / (".raven/bin/noko" if release() else ".raven/check/noko")


def describe(ran=None):
    """"1 mode (none)" or "2 modes (none, speed)", from the modes that ran."""
    modes = list(select(("none", "speed")) if ran is None else ran)
    if not modes:
        raise ValueError("no mode ran")
    return f"{len(modes)} mode{'s' if len(modes) > 1 else ''} ({', '.join(modes)})"
