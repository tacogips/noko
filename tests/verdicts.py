"""Verdicts of the services harnesses that no interpreter option can remove.

Python drops `assert` statements under -O and PYTHONOPTIMIZE. Harnesses that
still use them refuse to start, and mutation and replay verdicts are explicit
checks from this module. tests/verdicts_test.py is its own control.
"""
import re
import sys


class Rejected(ValueError):
    """A verdict or a mutation anchor that did not hold."""


def refuse_optimized():
    """Call before any side effect in a harness that uses assert."""
    if not __debug__:
        sys.exit("assertions are required: run without -O and with PYTHONOPTIMIZE unset")


def replace_once(path, anchor, replacement, name):
    """Applies one mutation. The anchor must occur exactly once."""
    source = path.read_text()
    count = source.count(anchor)
    if count != 1:
        raise Rejected(f"{name}: anchor occurs {count} times in {path}")
    path.write_text(source.replace(anchor, replacement))
    return source


def succeeded(name, code, output, *labels):
    """A clean control: exit 0 and every label printed."""
    missing = [label for label in labels if label not in output]
    if code != 0 or missing:
        raise Rejected(f"{name} fails ({code}), missing {missing}:\n{output[-6000:]}")


def single_test(test, code, output):
    """A clean control that selects the test package.name of a binary at run
    time. The runner exits zero for a name it does not know, and a count does
    not tell which test ran, so the runner's own line for that test is required.
    The binary is built with ODIN_TEST_LOG_STATE_CHANGES=true."""
    ran = re.findall(r"^Finished (\d+) tests? in ", output, re.M)
    ended = re.findall(r"\bTest #\d+ (\S+) changed state to (Successful|Failed)\.", output)
    if code != 0 or ran != ["1"] or ended != [(test, "Successful")] or "No test found for the name" in output:
        raise Rejected(f"unmutated {test} did not run exactly that test and pass ({code}, finished {ran}, "
                       f"ended {ended}):\n{output[-6000:]}")


def killed(name, code, output, *labels):
    """A mutant is killed when it fails and every label is printed. A label
    printed by a run also proves that the mutant compiled. A signal is a
    crash, not a verdict."""
    missing = [label for label in labels if label not in output]
    if code <= 0 or missing:
        raise Rejected(f"{name} survived or did not compile ({code}), missing {missing}:\n{output[-6000:]}")


def replay_rejected(code, output, trace, field):
    """A replay mutant is rejected only by a state mismatch in the named field
    of the named trace. A crash, a memory error, a decode failure and a
    mismatch elsewhere are not rejections."""
    header = re.compile(r"^" + re.escape(str(trace)) + r" step \d+ action \S+ kind STATE_MISMATCH$", re.M)
    difference = re.compile(r"^  field " + re.escape(field) + r": expected ", re.M)
    if code != 1 or not header.search(output) or not difference.search(output):
        raise Rejected(f"replay was not rejected on {field} by {trace} (exit {code}):\n{output[-2500:]}")


def selection(names, known, what):
    """The cases a comma separated filter selects. None or "" selects all.
    A filter with no name or with an unknown name is refused."""
    if not names:
        return list(known)
    wanted = [name for name in names.split(",") if name]
    unknown = [name for name in wanted if name not in known]
    if not wanted or unknown:
        raise Rejected(f"{what} selects no known case: {names!r}, unknown {unknown}")
    return [name for name in known if name in wanted]


def substring_selection(filters, cases, what):
    """Cases (name, kind) matched by any filter. Every filter must match one."""
    for text in filters:
        if not any(text in name for name, _ in cases):
            raise Rejected(f"{what} {text!r} matches no case")
    return [(name, kind) for name, kind in cases if not filters or any(text in name for text in filters)]
