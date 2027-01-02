"""Accept one complete and successful `odin test` run of an expected size.

usage: test_completion.py EXPECTED EXIT_STATUS   (the whole run output on stdin)

The count alone proves nothing: a quoted line, a cut report or a failed run can
carry it. A run passes only with exit status 0 and exactly one runner line that
states the expected count and success. core:testing writes "1 test ... The test
was successful." for one test and "N tests ... All tests were successful." for
any other count, so a line that mixes the forms is not its line. The caller
keeps the log.
"""
import re
import sys

ANSI = re.compile(r"\x1b\[[0-9;]*m")
MENTION = re.compile(r"Finished \d+ test")
DURATION = r"(?:[0-9]+(?:\.[0-9]+)?(?:ns|µs|ms|s|m|h))+"
VERDICT = re.compile(rf"Finished ([0-9]+) (tests?) in {DURATION}\. (.+)")
NEGATIVE = re.compile(r"\b\d+ tests? failed\.|\bAll tests failed\.|\bThe test failed\.|"
                      r"\btests? (?:was|were) left undone")
FAILED_ROW = re.compile(r"^ - (?:\w+\.)+\w+(?:[ \t]|$)", re.M)
MEMORY = re.compile(r"Memory failure|\+\+\+ (?:leak|bad free)")


def problem(output, expected, status):
    """Why this run does not count, or None."""
    if status != 0:
        return f"exit status {status}"
    if expected <= 0:
        return f"expected a positive selection, got {expected}"
    plain = ANSI.sub("", output).replace("\r\n", "\n")
    mentions = len(MENTION.findall(plain))
    if mentions != 1:
        return f"expected one runner report, found {mentions}"
    report = next(line for line in plain.split("\n") if MENTION.search(line))
    verdict = VERDICT.fullmatch(report)
    noun = "test" if expected == 1 else "tests"
    success = "The test was successful." if expected == 1 else "All tests were successful."
    if verdict is None or verdict.group(2, 3) != (noun, success):
        return f"not a successful runner report: {report!r}"
    finished = verdict.group(1)
    if finished != str(expected):
        return f"finished {finished} tests, expected {expected}"
    if MEMORY.search(plain):
        return "the run reported a memory fault"
    if NEGATIVE.search(plain) or FAILED_ROW.search(plain):
        return "the report contradicts itself"
    return None


def main(argv):
    if len(argv) != 2:
        print("usage: test_completion.py EXPECTED EXIT_STATUS", file=sys.stderr)
        return 2
    found = problem(sys.stdin.buffer.read().decode("utf-8", "replace"), int(argv[0]), int(argv[1]))
    if found:
        print(f"test-completion: {found}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
