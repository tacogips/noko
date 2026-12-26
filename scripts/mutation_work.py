"""Claim a fresh work directory for a mutation driver.

A driver is given a path by its caller. It only ever creates that path, below
the private run root of this checkout, and never removes what is already there.
"""
import os
from pathlib import Path
import stat

import odin_paths

ROOT = Path(__file__).resolve().parents[1]


def claim_work(argument):
    """Create the directory `argument` names and return its physical path.

    The path may spell the run root through its links or physically. Below that
    root every parent must be a real directory, and the last part must not
    exist in any form. mkdir is the claim, so two callers cannot both win.
    """
    given = Path(argument)
    if ".." in given.parts:
        raise SystemExit("work directory refused, it has a '..' part: %s" % argument)
    given = Path(os.path.abspath(given))
    physical = odin_paths.build_dir(ROOT)
    relative = None
    for base in (physical, odin_paths.logical_build_dir(ROOT)):
        try:
            relative = given.relative_to(base)
        except ValueError:
            continue
        break
    if relative is None or not relative.parts:
        raise SystemExit("work directory refused, it is not below %s: %s" % (physical, argument))
    step = physical
    try:
        for part in relative.parts[:-1]:
            step = step / part
            if not stat.S_ISDIR(os.lstat(step).st_mode):
                raise SystemExit("work directory refused, a parent is a link or a file: %s" % step)
        work = step / relative.parts[-1]
        os.mkdir(work, 0o700)
    except OSError as error:
        raise SystemExit("work directory refused: %s" % error)
    return work
