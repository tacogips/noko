"""Check the pure records package native test logs.

usage: check.py PASS_LOG [MUTANT_LOG:EXPECTED_TEST ...]

PASS_LOG holds the complete output of an unfiltered `odin test odin/records`.
The check fails when the runner finished a different number of tests than the
package declares, when it did not report success, or when a required regression
is not declared. Each MUTANT_LOG must show the named test failing, so a seeded
defect that leaves every test green fails the gate. Standard library only.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "odin" / "records"

REQUIRED = (
    "revisions_are_monotone_and_the_fence_survives_delete",
    "delete_of_a_missing_stream_is_a_noop_only_at_zero",
    "two_writers_at_one_parent_have_one_winner",
    "scopes_and_kinds_are_isolated",
    "admission_rejects_reserved_blank_and_long_keys",
    "list_pages_are_literal_and_ordered",
    "value_size_edge_is_exact",
    "decide_hits_the_signed_maximum",
    "query_matches_unicode_substrings",
    "query_rejects_unsupported_syntax_and_long_patterns",
    "query_reports_incomplete_never_a_complete_miss",
    "query_budget_edges_are_exact",
    "templates_preserve_types_and_reject_mixed_interpolation",
    "template_depth_and_expansion_are_bounded",
)


def declared():
    names = []
    for path in sorted(PACKAGE.glob("*_test.odin")):
        text = path.read_text(encoding="utf-8")
        names += re.findall(r"@\(test\)\s*\n\s*([A-Za-z0-9_]+)\s*::", text)
    return names


def fail(message):
    print("records check failed: " + message)
    sys.exit(1)


def main(argv):
    if len(argv) < 2:
        fail("a pass log is required")
    names = declared()
    for name in REQUIRED:
        if name not in names:
            fail("required test is not declared: " + name)
    log = pathlib.Path(argv[1]).read_text(encoding="utf-8", errors="replace")
    m = re.search(r"Finished (\d+) tests?", log)
    if not m:
        fail("the runner did not finish")
    if int(m.group(1)) != len(names):
        fail("finished %s tests but %d are declared" % (m.group(1), len(names)))
    if "All tests were successful" not in log:
        fail("the runner did not report success")
    if re.search(r"\bfailed\b|\[ERROR\]|bad memory|leaked", log, re.I):
        fail("the pass log reports a failure or a memory fault")
    for spec in argv[2:]:
        path, _, test = spec.rpartition(":")
        text = pathlib.Path(path).read_text(encoding="utf-8", errors="replace")
        if "All tests were successful" in text:
            fail("mutant run passed: " + spec)
        if test not in text:
            fail("mutant run did not fail in " + test)
    print("records check ok: %d tests" % len(names))


main(sys.argv)
