"""Claim a fresh work directory for a mutation driver.

A driver is given a path by its caller. It only ever creates that path, below
the private run root of this checkout, and never removes what is already there.
"""
import os
from pathlib import Path

import odin_paths

ROOT = Path(__file__).resolve().parents[1]
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def claim_work(argument):
    """Create the directory `argument` names and return its physical path.

    The path may spell the run root through its links or physically. Below that
    root every parent must be a real directory, and the last part must not
    exist in any form. The parents are entered through descriptors that follow
    no link, so a name swapped on the way cannot move the creation elsewhere.
    mkdir is the claim, so two callers cannot both win. Nothing is removed.
    Any failing call, a close included, refuses the claim.
    """
    given = Path(argument)
    if ".." in given.parts:
        raise SystemExit("work directory refused, it has a '..' part: %s" % argument)
    given = Path(os.path.abspath(given))
    try:
        physical, held = odin_paths.hold_build_dir(ROOT)
        try:
            relative = None
            for base in (physical, odin_paths.logical_build_dir(ROOT)):
                try:
                    relative = given.relative_to(base)
                except ValueError:
                    continue
                break
            if relative is None or not relative.parts:
                raise SystemExit("work directory refused, it is not below %s: %s" % (physical, argument))
            work = physical / relative
            for part in relative.parts[:-1]:
                below = os.open(part, DIRECTORY, dir_fd=held)
                # The child is owned before the parent goes: a failing close
                # releases its number too, so it is never tried again.
                parent, held = held, below
                os.close(parent)
            os.mkdir(relative.parts[-1], 0o700, dir_fd=held)
            made = os.open(relative.parts[-1], DIRECTORY, dir_fd=held)
            try:
                # The returned path must name what was just made.
                if not os.path.samestat(os.fstat(made), os.lstat(work)):
                    raise SystemExit("work directory refused, it was moved while claimed: %s" % work)
            finally:
                os.close(made)
        finally:
            os.close(held)
    except OSError as error:
        raise SystemExit("work directory refused: %s" % error)
    return work
