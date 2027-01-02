"""Host tests of the document commands (verify:documents-host).

One test binary of odin/cmd/noko is built for each enabled mode. The conversion
and the copy tests are selected from it at run time, and each selection must run
exactly the tests named here. verify:workflow-convert and verify:workflow-copy
depend on this task, so a run of both builds once.

Run through `.raven/raven builds run`, so RAVEN_RUN_DIR names private scratch
for the binaries. Complete logs stay under .raven. Standard library only.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402
from test_completion import problem  # noqa: E402

SOURCE = ROOT / "odin/cmd/noko/documents_host_darwin_test.odin"
TIMEOUT = 1800
SELECTIONS = {
    "workflow-convert": (12, (
        "documents_destination_failures_never_create",
        "documents_destination_inside_a_source",
        "documents_publication_writes_exact_private_files",
        "documents_stage_collision_keeps_the_foreign_entry",
        "documents_owned_stage_is_removed_on_failure",
        "documents_existing_file_is_not_replaced",
        "documents_mixed_outcome_is_synced_once_and_reported_exactly",
        "documents_failed_output_keeps_committed_files",
        "documents_late_release_failures_fail_the_command",
        "documents_oversized_report_writes_nothing",
        "documents_allocation_failures_write_nothing",
        "documents_path_allocation_failures_stop_before_any_effect",
    )),
    "workflow-copy": (1, (
        "documents_copy_closes_the_owner_before_output",
    )),
}


def check_selections():
    """The named tests are exactly the annotated ones, each in one selection."""
    annotated = re.findall(r"^@\(test\)\n(\w+) :: proc", SOURCE.read_text(), re.M)
    selected = []
    for label, (count, names) in SELECTIONS.items():
        if not names or len(names) != count or len(set(names)) != count:
            sys.exit(f"{label}: expected {count} distinct tests, named {len(names)}")
        selected += names
    if len(selected) != len(set(selected)):
        sys.exit("a test is in two selections")
    if sorted(selected) != sorted(annotated):
        sys.exit(f"selections and annotated tests differ: {sorted(set(selected) ^ set(annotated))}")


def run(argv, log, env, *, unit_count=None):
    """Runs argv to exit, keeps its whole output in log and prints both."""
    with open(log, "wb") as out:
        status = subprocess.run(argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=out,
                                stderr=subprocess.STDOUT, timeout=TIMEOUT).returncode
    print(f"exit {status}, log {log}: {' '.join(argv)}", flush=True)
    text = log.read_bytes().decode("utf-8", "replace")
    if status != 0:
        sys.exit(f"{log.stem}: exit {status}, log {log}\n{text[-8000:]}")
    if unit_count is not None:
        found = problem(text, unit_count, status)
        if found:
            sys.exit(f"{log.stem}: {found}, log {log}")
    return text


def run_units(binary, mode, logs, env):
    for label, (count, names) in SELECTIONS.items():
        run([str(binary), "-tests:" + ",".join(f"main.{name}" for name in names)],
            logs / f"{label}-{mode}.log", env, unit_count=count)


def main():
    check_selections()
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    work = Path(tempfile.mkdtemp(prefix="documents-host-", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
    logs = Path(tempfile.mkdtemp(prefix="documents-host.", dir=ROOT / ".raven"))
    root = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/odin_paths.py")], capture_output=True,
                          text=True, check=True, timeout=TIMEOUT).stdout.strip()
    scratch = tempfile.mkdtemp(prefix="run.", dir=root)
    env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
    try:
        for mode in check_modes.select(("none", "speed")):
            binary = work / f"documents-{mode}"
            run(["odin", "build", "odin/cmd/noko", "-build-mode:test", "-vet", "-vet-packages:main", f"-o:{mode}",
                 "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"],
                logs / f"build-{mode}.log", env)
            run_units(binary, mode, logs, env)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"document host tests passed: {check_modes.describe()}")


if __name__ == "__main__":
    main()
