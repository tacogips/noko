#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited.
The runner, its verdicts and the logs are those of
tests/command_steps/mutations.py."""
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]

# The runner of the command controls.
_spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)
import check_modes  # noqa: E402  (its folder is on the path since the import above)
import mutation_unit  # noqa: E402


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    shutil.copytree(ROOT / "tests" / "otlp_traces", copy / "tests" / "otlp_traces")
    # check.py takes its job budget from the command harness.
    (copy / "tests" / "command_steps").mkdir()
    shutil.copy(ROOT / "tests" / "command_steps" / "children.py", copy / "tests" / "command_steps" / "children.py")
    (copy / "vendor").symlink_to(ROOT / "vendor")
    return copy


def unit(folder, package, test):
    """One test of odin/<folder>, whose package name is <package>."""
    check = mutation_unit.unit(folder, package, [test])
    check.unit_verdict = True
    return check


def case(name):
    def run(copy):
        out = copy / "driver-bin"
        code, text = cm.sh(["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(),
                         "-define:RUNHOST_DRIVER=true", "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        scratch = copy / "scratch"
        scratch.mkdir(exist_ok=True)
        return cm.sh([sys.executable, "-B", "tests/otlp_traces/check.py", "case", name, str(out), str(scratch)], copy)
    return cm.judged_by_case(run, "otlp_traces", name)


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 nothing is sensitive", "odin/telemetry/scrub.odin",
     "if contains_fold(text, word) {return true}", "if contains_fold(text, word) {return false}",
     unit("telemetry", "telemetry", "each_sensitive_word_redacts_in_any_case"),
     "each_sensitive_word_redacts_in_any_case"),
    ("M2 the ring overwrites the newest span", "odin/telemetry/recorder.odin",
     "r.spans[r.head] = span", "r.spans[(r.head + r.capacity - 1) % r.capacity] = span",
     unit("telemetry", "telemetry", "the_ring_equals_a_plain_list"), "the_ring_equals_a_plain_list"),
    ("M3 any authority with an endpoint", "odin/connectors/transport/transport.odin",
     "return same_authority(a, &e.authority)", "return true",
     unit("telemetry/export", "telemetry_export", "only_the_chosen_authority_is_reachable"),
     "only_the_chosen_authority_is_reachable"),
    ("M4 redirects are followed", "odin/telemetry/export/export.odin",
     "redirects = 0,", "redirects = 1,", case("collector_faults"), "fault redirect line"),
    ("M5 a default address", "odin/telemetry/config.odin",
     "if len(address) == 0 {return}", 'if len(address) == 0 {address, source = "http://127.0.0.1:4318", SOURCE_NOKO}',
     unit("telemetry", "telemetry", "off_unless_an_address_is_set"), "off_unless_an_address_is_set"),
    ("M6 a completion is ignored", "odin/runhost/trace.odin",
     "case .Complete, .Loss:", "case .Loss:", case("failed_step"), "step status of a failed command"),
]


def main():
    cm.run_suite("otlp_traces", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
