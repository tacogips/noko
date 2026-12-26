"""Accept one complete and successful `odin test` run of an expected size.

usage: test_completion.py EXPECTED EXIT_STATUS   (the whole run output on stdin)

The count alone proves nothing: a quoted line, a cut report or a failed run can
carry it. A run passes only with exit status 0 and exactly one runner line that
states the expected count and success. The caller keeps the log.
"""
import re
import sys

ANSI = re.compile(r"\x1b\[[0-9;]*m")
MENTION = re.compile(r"Finished \d+ tests?\b")
VERDICT = re.compile(r"Finished (\d+) tests? in \S+\. (?:All tests were|The test was) successful\.")
NEGATIVE = re.compile(r"\b\d+ tests? failed\.|\bAll tests failed\.|\bThe test failed\.|"
                      r"\btests? (?:was|were) left undone")


def problem(output, expected, status):
    """Why this run does not count, or None."""
    if status != 0:
        return f"exit status {status}"
    lines = ANSI.sub("", output).splitlines()
    reports = [line.rstrip() for line in lines if MENTION.search(line)]
    if len(reports) != 1:
        return f"expected one runner report, found {len(reports)}"
    verdict = VERDICT.fullmatch(reports[0])
    if not verdict:
        return f"not a successful runner report: {reports[0]!r}"
    if int(verdict.group(1)) != expected:
        return f"finished {verdict.group(1)} tests, expected {expected}"
    if any(NEGATIVE.search(line) for line in lines):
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
