#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

TIMEOUT = 1800


def sh(argv, cwd):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=TIMEOUT)
    return done.returncode, done.stdout + done.stderr


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    shutil.copytree(ROOT / "tests" / "otlp_traces", copy / "tests" / "otlp_traces")
    (copy / "vendor").symlink_to(ROOT / "vendor")
    return copy


def unit(package, odin_name, test):
    def run(copy):
        fixture = copy / ("fixture-" + odin_name)
        (fixture / ".raven").mkdir(parents=True, exist_ok=True)
        return sh(["odin", "test", str(copy / "odin" / package), *check_modes.plain(), "-define:ODIN_TEST_THREADS=1",
                   "-define:ODIN_TEST_NAMES=%s.%s" % (odin_name, test), "-out:" + str(fixture / "tests")], fixture)
    return run


def case(name):
    def run(copy):
        out = copy / "driver-bin"
        code, text = sh(["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(),
                         "-define:RUNHOST_DRIVER=true", "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        scratch = copy / "scratch"
        scratch.mkdir(exist_ok=True)
        return sh([sys.executable, "-B", "tests/otlp_traces/check.py", "case", name, str(out), str(scratch)], copy)
    return run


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
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = Path(sys.argv[1]).resolve()
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)

    def control(item):
        index, (name, path, old, new, check, reason) = item
        copy = stage(work, "m%d" % index)
        source = copy / path
        text = source.read_text()
        if text.count(old) != 1:
            return "%s: the edited text is found %d times" % (name, text.count(old))
        code, out = check(copy)
        if code != 0:
            return "%s: the unedited copy fails\n%s" % (name, out[-1500:])
        source.write_text(text.replace(old, new))
        code, out = check(copy)
        if code == 0 or "BUILD FAILED" in out or reason not in out:
            return "%s: not caught for its reason (rc=%d)\n%s" % (name, code, out[-1500:])
        print("caught " + name, flush=True)
        shutil.rmtree(copy, ignore_errors=True)
        return None

    with ThreadPoolExecutor(3) as pool:
        problems = [p for p in pool.map(control, enumerate(CONTROLS, 1)) if p]
    for p in problems:
        print("FAIL " + p)
    print("otlp_traces mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
