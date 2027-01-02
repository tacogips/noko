#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:command-steps. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed.

names.py finished COUNT: reads one whole `odin test` log from stdin and exits 0
only when it holds exactly one completion record, of COUNT successful tests. The
feature tasks that count their tests share this reader."""
import re
import sys

TABLE = {
    "flowrun": ["a_command_job_reports_each_end_and_copies_its_input"],
    "runstore": [
        "command_header_is_version_four_and_only_the_journal_readers_take_it",
        "versions_are_never_mixed_with_the_command_flag",
        "failure_evidence_needs_the_command_flag_and_one_closure",
        "window_versions_are_distinct_and_bound_into_digests",
    ],
    "runhost": [
        "command_binding_is_the_plan_magic_with_the_version_two_header",
        "no_binding_magic_takes_a_command_journal_header",
        "the_commands_pair_is_removed_once_and_whole",
        "the_fingerprint_seals_the_directory_and_the_agent_grant",
        "http_typed_entry_refuses_a_command_grant",
    ],
}


def completed(text, count):
    """True when the log holds exactly one line that starts a completion record,
    colours aside, and it is the whole record of `count` successful tests as
    core:testing prints it. A quoted, cut, repeated or conflicting record is
    none."""
    lines = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", text).split("\n")
    records = [line for line in lines if line.startswith("Finished ")]
    noun, subject = ("test", "The test was") if count == 1 else ("tests", "All tests were")
    want = r"Finished %d %s in \S+\. %s successful\." % (count, noun, subject)
    return len(records) == 1 and re.fullmatch(want, records[0]) is not None


def main(argv):
    if len(argv) == 3 and argv[1] == "finished":
        count = int(argv[2])
        if not completed(sys.stdin.buffer.read().decode(errors="replace"), count):
            sys.exit("names: the log holds no single completion record of %d successful tests" % count)
        return
    package, count = argv[1], int(argv[2])
    rows = TABLE[package]
    if len(rows) != count or len(set(rows)) != count:
        sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
    print(",".join("%s.%s" % (package, name) for name in rows))


if __name__ == "__main__":
    main(sys.argv)
