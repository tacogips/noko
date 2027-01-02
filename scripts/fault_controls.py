"""Deliberate faults: when they run, and whether they still match their source.

A fault control changes our own program, model or proof on purpose and requires
the check to notice. It runs with ODIN_CHECK_CONTROLS=1 and in the release
check. A test that gives bad input to the unchanged program is no control: it
always runs and never asks here.
"""
import functools
from pathlib import Path
import sys

import check_modes

ROOT = Path(__file__).resolve().parents[1]
SOME = 0  # as a count: at least once


class AnchorError(Exception):
    """At least one fault control no longer matches its source."""


def _text(path):
    """A file, or the production Odin files below a folder."""
    if not path.is_dir():
        return path.read_text()
    files = [item for item in sorted(path.rglob("*.odin")) if not item.name.endswith("_test.odin")]
    return "\n".join(item.read_text() for item in files)


def defines(switch, names, *folders):
    """Rows for `-define:SWITCH=name` faults: the switch and every name occur in the
    production Odin code of one of the folders. Folders are relative to the root."""
    return [(f"{switch}={name}", folders, (f"#config({switch},", f'"{name}"'), SOME) for name in names]


def anchors(table, root=ROOT):
    """Check every row (name, file, text[, count]) and return their number.

    `file` and `text` may be tuples: every text is counted in all the files
    together. Count is 1 when left out. Raises AnchorError with all problems."""
    root, sources, names, failures, count = Path(root), {}, set(), [], 0
    for name, file, text, *given in table:
        count += 1
        expected = given[0] if given else 1
        files = file if isinstance(file, tuple) else (file,)
        texts = text if isinstance(text, tuple) else (text,)
        if name in names:
            failures.append(f"fault control {name}: duplicate name")
        names.add(name)
        if not files or not texts or not all(texts) or expected < 0:
            failures.append(f"fault control {name}: no file, empty text or negative count")
            continue
        for item in files:
            if item not in sources:
                try:
                    sources[item] = _text(root / item)
                except OSError as error:
                    sources[item] = error
        unread = [item for item in files if isinstance(sources[item], OSError)]
        if unread:
            failures += [f"fault control {name}: cannot read {item}: {sources[item].strerror}" for item in unread]
            continue
        for part in texts:
            found = sum(sources[item].count(part) for item in files)
            if not (found if expected == SOME else found == expected):
                wish = "at least once" if expected == SOME else f"{expected} times"
                failures.append(f"fault control {name}: {part!r} occurs {found} times in "
                                f"{', '.join(map(str, files))}, expected {wish}")
    if not count:
        failures.append("fault control table is empty")
    if failures:
        raise AnchorError("\n".join(failures))
    return count


def wanted(task, table, root=ROOT, *, command=None):
    """Check the anchors in every run; say what is left out when controls are off."""
    count = anchors(table, root)
    enabled = check_modes.controls()
    if not enabled:
        command = command or f"mise run {task}"
        print(f"{task}: {count} fault controls left out; run them with "
              f"{check_modes.CONTROLS}=1 {command}", flush=True)
    return enabled


def adapt(path, before, after):
    """Change a private copy so that a REAL test can run or observe it, in every run.

    Never for a fault: scripts/control_rule.py refuses a call from a function or
    file that is named after a mutant, mutation, control, fault or defect."""
    text = Path(path).read_text()
    if text.count(before) != 1:
        raise AnchorError(f"{path}: {before!r} occurs {text.count(before)} times, expected 1")
    Path(path).write_text(text.replace(before, after))


_rehearsals = []  # one list of refused starts for each rehearsal that runs now
_STARTS = ("subprocess.Popen", "os.system", "os.exec", "os.fork", "os.forkpty", "os.posix_spawn", "os.spawn",
           "pty.spawn")
_watched = False


class Started(BaseException):
    """A rehearsal started a process. No `except Exception` can swallow it."""


def _watch(event, arguments):
    if _rehearsals and event in _STARTS:
        _rehearsals[-1].append(f"{event} {arguments[:1]!r}")
        raise Started(_rehearsals[-1][-1])


def rehearsal(function):
    """Mark a test of a check's own judgements: it uses the fault tables with
    scripted output and runs in every run, with controls on and off.

    While it runs, every start of a process is an error, in all threads, also
    when the function catches it. So it cannot build or run a fault, and
    scripts/control_rule.py needs no question there. It returns nothing, so it
    hands no changed program to a later step. Never call it beside other work."""
    @functools.wraps(function)
    def run(*arguments, **named):
        global _watched
        if not _watched:
            sys.addaudithook(_watch)
            _watched = True
        refused = []
        _rehearsals.append(refused)
        try:
            result = function(*arguments, **named)
        finally:
            _rehearsals.remove(refused)
            if refused:
                raise Started(f"{function.__name__} is a rehearsal but started a process: " + "; ".join(refused))
        if result is not None:
            raise AnchorError(f"{function.__name__} is a rehearsal and must return nothing")
    return run


def main():
    """Validate a shell-owned table before the shell guard."""
    import argparse

    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("task")
    subcommands = parser.add_subparsers(dest="kind", required=True)
    defined = subcommands.add_parser("define")
    defined.add_argument("switch")
    defined.add_argument("folder")
    defined.add_argument("cases", nargs="+", help="name or name:witness")
    defined.add_argument("--also", action="append", default=[], help="additional production source folder")
    edited = subcommands.add_parser("edit")
    edited.add_argument("name")
    edited.add_argument("file")
    edited.add_argument("text")
    args = parser.parse_args()
    if args.kind == "define":
        names = (case.partition(":")[0] for case in args.cases)
        rows = defines(args.switch, names, args.folder, *args.also)
    else:
        rows = [(args.name, args.file, args.text)]
    wanted(args.task, rows)


if __name__ == "__main__":
    main()
