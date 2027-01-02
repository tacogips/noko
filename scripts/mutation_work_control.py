#!/usr/bin/env python3
"""A parent swapped while a work directory is claimed must not move the claim.

Between the validation of a parent and its use it is renamed aside and a link to
a private sentinel directory takes its name. Nothing may be created behind the
link and the claim must not succeed.

A close that releases its descriptor and then reports failure must refuse the
claim too, with every descriptor closed once and none tried twice.

Everything stays in a fresh directory below TMPDIR, which is not removed here."""
import os
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mutation_work  # noqa: E402
import odin_paths  # noqa: E402


def claimed(path):
    try:
        return mutation_work.claim_work(path)
    except SystemExit:
        return None


def close_fault(private, root, case, matches, after):
    """One claim in which one chosen close fails after it released its number.

    `matches` counts which open selects the descriptor whose close fails: the
    `after`th open it accepts, either the opened one or the one it was opened in.
    """
    parent = private / case / "one" / "two"
    parent.mkdir(parents=True)
    real_open, real_close = os.open, os.close
    live, acquired, retried, hit = {}, [], [], []
    seen, target = [0], [None]

    def opening(path, flags, *args, **kwargs):
        fd = real_open(path, flags, *args, **kwargs)
        # A number comes back after a close, so each open is its own record.
        record = {"name": os.fspath(path), "closes": 0}
        acquired.append(record)
        live[fd] = record
        chosen = matches(root, os.fspath(path), kwargs.get("dir_fd"), live)
        if chosen is not None:
            seen[0] += 1
            if seen[0] == after:
                target[0] = chosen
        return fd

    def closing(fd):
        record = live.pop(fd, None)
        # Noted before the real call, which raises on a released number.
        if record is None:
            retried.append(fd)
        else:
            record["closes"] += 1
        real_close(fd)
        if record is not None and record is target[0] and not hit:
            hit.append(True)
            raise OSError("injected close failure")

    failures = []
    os.open, os.close = opening, closing
    try:
        try:
            if claimed(parent / "claim") is not None:
                failures.append("the claim succeeded")
        except OSError as error:
            failures.append("the claim raised instead of refusing: %s" % error)
    finally:
        os.open, os.close = real_open, real_close
    if not hit:
        failures.append("the fault was never reached")
    if os.path.lexists(parent / "claim"):
        failures.append("the leaf was created")
    if retried:
        failures.append("released numbers were closed again: %s" % retried)
    wrong = [(r["name"], r["closes"]) for r in acquired if r["closes"] != 1]
    if wrong:
        failures.append("descriptors not closed exactly once: %s" % wrong)
    for fd in live:
        real_close(fd)
    return ["%s: %s" % (case, failure) for failure in failures]


def the_root(root, name, dir_fd, live):
    """The root itself, chosen once a child has been opened below it."""
    if dir_fd is not None and live[dir_fd]["name"] == root:
        return live[dir_fd]
    return None


def parent_of(part):
    """The descriptor in which `part` is opened during the descent."""
    def matches(root, name, dir_fd, live):
        return live[dir_fd] if name == part and dir_fd is not None else None
    return matches


def main():
    base = Path(tempfile.mkdtemp()).resolve()
    saved_root = os.environ.get("ODIN_BUILD_ROOT")
    real_open, real_mkdir = os.open, os.mkdir
    failures = []
    try:
        (base / "physical").mkdir()
        (base / "linked").symlink_to(base / "physical")
        os.environ["ODIN_BUILD_ROOT"] = str(base / "linked")
        private = odin_paths.build_dir(mutation_work.ROOT) / "run.swap"
        private.mkdir()

        # Both spellings of the configured root still claim.
        for name, root in (("physical", private), ("logical", odin_paths.logical_build_dir(mutation_work.ROOT) / "run.swap")):
            made = claimed(root / name)
            if made != private / name or not (private / name).is_dir():
                failures.append("the %s spelling was refused" % name)

        for moment in ("open", "mkdir"):
            parent = private / moment / "parent"
            parent.mkdir(parents=True)
            sentinel = base / ("sentinel-" + moment)
            sentinel.mkdir()
            swapped = []

            def swap():
                if not swapped:
                    swapped.append(True)
                    parent.rename(parent.with_name("moved"))
                    parent.symlink_to(sentinel)

            def opening(path, flags, *args, **kwargs):
                if moment == "open" and path == "parent" and kwargs.get("dir_fd") is not None:
                    swap()
                return real_open(path, flags, *args, **kwargs)

            def making(path, *args, **kwargs):
                if moment == "mkdir" and Path(path).name == "claim":
                    swap()
                return real_mkdir(path, *args, **kwargs)

            os.open, os.mkdir = opening, making
            try:
                made = claimed(parent / "claim")
            finally:
                os.open, os.mkdir = real_open, real_mkdir
            if not swapped:
                failures.append("%s: the parent was never swapped" % moment)
            if made is not None:
                failures.append("%s: a claim through a swapped parent succeeded" % moment)
            if os.listdir(sentinel):
                failures.append("%s: the claim was redirected behind the link" % moment)

        root = str(base / "physical")
        # The claim holds the build directory first and then resolves the
        # logical spelling, which opens the root a second time.
        for case, after in (("root-close-held", 1), ("root-close-logical", 2)):
            failures += close_fault(private, root, case, the_root, after)
        # Each handoff of the descent: run.swap, the case, one and two.
        for number, part in enumerate(("run.swap", None, "one", "two")):
            case = "handoff-%d" % number
            failures += close_fault(private, root, case, parent_of(part or case), 1)
    finally:
        os.open, os.mkdir = real_open, real_mkdir
        if saved_root is None:
            os.environ.pop("ODIN_BUILD_ROOT", None)
        else:
            os.environ["ODIN_BUILD_ROOT"] = saved_root
    for failure in failures:
        print("FAIL " + failure)
    print("work claim control: %d failures" % len(failures))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
