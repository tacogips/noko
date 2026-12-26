"""Strict readings of the transcripts that gates judge: the summary of one
`odin test` run and the field mismatch of one raven replay.

A zero exit, a count quoted somewhere or a test name in a log proves nothing, so
each reader accepts only the complete output of the thing it asks about.
`controls` feeds both readers their impostors."""
import re

# Colours, cursor movement and window titles of the test runner.
ESCAPES = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\r")
SUMMARY = re.compile(r"Finished (\d+) tests? in [^ \n]+\. (.+)")
FAILURE_LINE = re.compile(r"^ - (?:[\w]+\.)*(\w+)[ \t]*\t", re.M)
MEMORY = re.compile(r"Memory failure|\+\+\+ (?:leak|bad free)")


def unit_verdict(status, text, count, failed=()):
    """True only for the complete transcript of one run of count tests in which
    exactly the named tests failed, and no memory failure was reported."""
    text = ESCAPES.sub("", text)
    mentions = [line for line in text.split("\n") if re.search(r"Finished \d+ tests?\b", line)]
    if len(mentions) != 1 or MEMORY.search(text):
        return False
    summary = SUMMARY.fullmatch(mentions[0].rstrip())
    if summary is None or int(summary.group(1)) != count:
        return False
    verdict = summary.group(2)
    named = sorted(FAILURE_LINE.findall(text))
    if not failed:
        return status == 0 and not named and verdict in ("All tests were successful.", "The test was successful.")
    if len(failed) == count:
        wanted = "The test failed." if count == 1 else "All tests failed."
    else:
        wanted = f"{len(failed)} test{'' if len(failed) == 1 else 's'} failed."
    return status == 1 and verdict == wanted and named == sorted(failed)


def mismatch(status, text, trace, field, at=None, values=None):
    """True only for a replay that failed on this field of this trace.

    at is (step, action), with None for any step, and values is (expected,
    actual), when they are fixed."""
    step, action = (r"\d+" if at[0] is None else str(at[0]), re.escape(at[1])) if at else (r"\d+", r"\S+")
    expected, actual = map(re.escape, values) if values else (r".+?", r".+")
    header = rf"^{re.escape(str(trace))} step {step} action {action} kind STATE_MISMATCH$"
    line = rf"^  field {re.escape(field)}: expected {expected} actual {actual}$"
    found = re.search(header, text, re.M)
    # The field must belong to this failure, so it is sought after its header.
    return status == 1 and found is not None and re.search(line, text[found.end():], re.M) is not None


def controls(require):
    unit_controls(require)
    matcher_controls(require)


def unit_controls(require):
    passed = "noise\n\nFinished 7 tests in 1.5ms. All tests were successful.\n"
    require(unit_verdict(0, passed, 7), "a clean run was refused")
    require(unit_verdict(0, "Finished 1 test in 9µs. The test was successful.\n", 1), "one clean test was refused")
    failed = ("\nFinished 8 tests in 2ms. \x1b[31m2\x1b[0m tests failed.\n"
              " - pkg.first_guard   \texpected a\n - pkg.second_guard  \texpected b\n\nTo run only the failed tests, use:\n")
    both = ("first_guard", "second_guard")
    require(unit_verdict(1, failed, 8, both), "the two expected failures were refused")
    require(unit_verdict(1, "Finished 1 test in 1ms. The test failed.\n - pkg.only \tx\n", 1, ("only",)), "one expected failure was refused")
    for what, status, text, count, names in (
            ("seven of eleven", 0, passed, 11, ()),
            ("quoted summary", 0, 'log: "Finished 7 tests in 1.5ms. All tests were successful."\n', 7, ()),
            ("quoted count only", 0, "expected Finished 7 tests\n", 7, ()),
            ("duplicate summary", 0, passed + passed, 7, ()),
            ("contradiction", 0, passed + "Finished 7 tests in 1ms. 1 test failed.\n", 7, ()),
            ("truncated", 0, "Finished 7 tests in 1.5ms.", 7, ()),
            ("left undone", 0, "Finished 7 tests in 1ms. 1 test was left undone. All tests were successful.\n", 7, ()),
            ("zero exit with failures", 0, failed, 8, both),
            ("wrong exit", 2, failed, 8, both),
            ("failing exit of a clean run", 1, passed, 7, ()),
            ("memory failure", 0, "Memory failure in `pkg.a` with 1 leak.\n" + passed, 7, ()),
            ("leak report", 1, "+++ leak 8B @ 0x0\n" + failed, 8, both),
            ("compiler error naming a test", 1, "a.odin(1:1) Error: first_guard\n", 8, ("first_guard",)),
            ("one of two failures", 1, failed, 8, ("first_guard",)),
            ("an unrelated failure", 1, failed, 8, ("first_guard", "third_guard"))):
        require(not unit_verdict(status, text, count, names), f"unit verdict accepted: {what}")


def matcher_controls(require):
    head = "/e/t.itf.json step 3 action release kind STATE_MISMATCH\n  detail: d\n"
    good = head + "  field errOpen: expected true actual false\n  replay: r /e/t.itf.json\n"
    fixed = ((3, "release"), ("true", "false"))
    require(mismatch(1, good, "/e/t.itf.json", "errOpen", *fixed), "a scalar difference was refused")
    require(mismatch(1, good.replace("step 3", "step 1"), "/e/t.itf.json", "errOpen", (None, "release")),
            "the same difference at another step was refused")
    lists = head + "  field emittedLengths: expected [2] actual []\n  field emitted: expected [200, 200] actual []\n"
    require(mismatch(1, lists, "/e/t.itf.json", "emitted"), "a list difference was refused")
    for status, text, field in (
            (1, "/e/t.itf.json\n", "errOpen"),
            (1, "  replay: /w/replay-drop_pending /e/t.itf.json\n", "pend"),
            (1, "/e/t.itf.json step 3 action ? kind DECODE\n  detail: errOpen\n", "errOpen"),
            (1, good, "reaped"),
            (1, good, "err"),
            (1, good.replace("/e/t.itf.json step", "/e/u.itf.json step"), "errOpen"),
            (1, head + "  field emittedLengths: expected [2] actual []\n", "emitted"),
            (0, good, "errOpen"),
            (2, good, "errOpen"),
            (-11, good, "errOpen"),
            (3, good, "errOpen")):
        require(not mismatch(status, text, "/e/t.itf.json", field), f"accepted {status} {field} {text!r}")
    require(not mismatch(1, good, "/e/t.itf.json", "errOpen", (4, "release")), "accepted the wrong step")
    require(not mismatch(1, good, "/e/t.itf.json", "errOpen", (None, "acquire")), "accepted another action")
    require(not mismatch(1, good, "/e/t.itf.json", "errOpen", (3, "release"), ("false", "true")),
            "accepted inverted values")
