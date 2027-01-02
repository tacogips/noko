#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass that check first. The checkout is never edited.
"""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

TIMEOUT = 1800
# Controls that may run at once.
WORKERS = 2


def sh(argv, cwd, env=None):
    done = subprocess.run([str(a) for a in argv], cwd=cwd, capture_output=True, text=True, errors="replace",
                          timeout=TIMEOUT, env={**os.environ, **(env or {})})
    return done.returncode, done.stdout + done.stderr


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    for part in ("workflow_copy", "cache_maintenance", "known_faults_tools"):
        shutil.copytree(ROOT / "tests" / part, copy / "tests" / part)
    shutil.copyfile(ROOT / "tests" / "private_scratch.py", copy / "tests" / "private_scratch.py")
    # private_scratch looks for scripts/odin_paths.py beside tests.
    shutil.copytree(ROOT / "scripts", copy / "scripts")
    (copy / "vendor").symlink_to(ROOT / "vendor")
    return copy


def scratch(copy):
    """A new private directory per run, so a second run finds nothing of the first."""
    base = copy / "runs"
    base.mkdir(exist_ok=True)
    path = base / str(len(list(base.iterdir())))
    path.mkdir(mode=0o700)
    path.chmod(0o700)
    return path


def build(copy, package, out):
    return sh(["odin", "build", copy / package, *check_modes.plain(), f"-out:{out}"], copy)


def initial_state(copy):
    """The gmail runner of the copy on a trace with only its first state."""
    runner = copy / "replay-bin"
    code, text = build(copy, "odin/connectors/gmail/replay", runner)
    if code != 0:
        return code, "BUILD FAILED " + text
    work = scratch(copy)
    traces = work / "traces"
    traces.mkdir()
    code, text = sh(["quint", "test", copy / "odin/connectors/gmail/model.qnt", "--backend", "rust",
                     "--match", "^denial_run$", "--out-itf", traces / "{test}.itf.json"], copy)
    written = sorted(traces.glob("*.itf.json"))
    if code != 0 or len(written) != 1:
        return 1, "TRACES FAILED " + text
    data = json.loads(written[0].read_text())
    initial = work / "initial.itf.json"
    initial.write_text(json.dumps({**data, "states": data["states"][:1]}))
    return sh([runner, initial], copy, {"RAVEN_RUN_DIR": str(work)})


def publisher(copy):
    consumer = copy / "consumer-bin"
    code, text = build(copy, "tests/workflow_copy/consumer", consumer)
    if code != 0:
        return code, "BUILD FAILED " + text
    work = scratch(copy)
    return sh([sys.executable, "-B", "tests/workflow_copy/consumer_check.py", "--only", "ancestor", consumer], copy,
              {"TMPDIR": str(work), "TMP": str(work), "TEMP": str(work)})


def budget(copy):
    binary = copy / "cache-bin"
    code, text = build(copy, "tests/known_faults_tools/cache_cli", binary)
    if code != 0:
        return code, "BUILD FAILED " + text
    work = scratch(copy)
    # The budget group runs no harness, so the program stands in for it.
    return sh([sys.executable, "-B", "tests/cache_maintenance/cli_check.py", binary, binary, work, "output_budget"],
              copy)


def bundle_asset(copy):
    """Build the real linked CLI, then drive only the independent inventory oracle."""
    for name in ("ir", "quint-odin"):
        link = copy / name
        if not link.is_symlink():
            link.symlink_to(ROOT / name)
    builds = copy / ".raven"
    builds.mkdir(mode=0o700, exist_ok=True)
    binary = builds / "noko"
    work = scratch(copy)
    label = "original" if work.name == "0" else "mutant"
    logs = Path(os.environ.get("RAVEN_RUN_DIR", str(copy.parent)))
    build_log = logs / f"workflow-copy-m5-{label}-build.log"
    code, out = sh(["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,workflowcopy,cliargs",
                    *check_modes.plain(), f"-out:{binary}"], copy)
    build_log.write_text(out)
    print(f"M5 {label} build exit {code}: {build_log}", flush=True)
    if code != 0:
        return code, "BUILD FAILED " + out
    home = work / "home"
    home.mkdir(mode=0o700)
    code, out = sh([sys.executable, "-B", "tests/workflow_copy/check.py", "--only", "bundle_asset", binary], copy,
                   {"TMPDIR": str(work), "TMP": str(work), "TEMP": str(work), "HOME": str(home),
                    "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".local")})
    check_log = logs / f"workflow-copy-m5-{label}-oracle.log"
    check_log.write_text(out)
    print(f"M5 {label} oracle exit {code}: {check_log}", flush=True)
    if code != 0 and (code != 1 or "published bundle for exact inventory comparison" not in out.splitlines()
                      or out.splitlines()[-1] != "AssertionError: bundle mismatch: missing z/sub/asset.bin"):
        return code, "ORACLE FAILED " + out
    return code, out


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 the runner requires a step", "odin/connectors/gmail/replay/main.odin",
     "if runs == 0 {", "if runs == 0 || steps == 0 {", initial_state, "no trace was replayed"),
    ("M2 any directory of the caller is a safe ancestor", "odin/workflowcopy/local/publish_darwin.odin",
     "if m.uid == u64(posix.geteuid()) {return m.mode & 0o002 == 0}",
     "if m.uid == u64(posix.geteuid()) {return true}", publisher, "ancestor 777"),
    ("M3 get ignores the charge", "odin/cache/ops_darwin.odin",
     "if size > max_bytes - used {", "if false && size > max_bytes - used {", budget, "'521'"),
    ("M4 get ignores the encoded size", "odin/cache/ops_darwin.odin",
     "return bounded(out^, max_bytes)", "return .None", budget, "exit 0 want 1"),
    ("M5 export drops the last inventory entry", "odin/cmd/noko/workflow_copy_darwin.odin",
     "tree = tree,", "tree = tree[:len(tree) - 1],", bundle_asset,
     "AssertionError: bundle mismatch: missing z/sub/asset.bin"),
]


def run_controls(control, controls, executor=ThreadPoolExecutor):
    """Every numbered control once, at most WORKERS at a time; the failures in order."""
    with executor(WORKERS) as pool:
        return [p for p in pool.map(control, enumerate(controls, 1)) if p]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    if not fault_controls.wanted("verify:known-faults-tools", [
        (name, path, old) for name, path, old, _, _, _ in CONTROLS
        ]):
        return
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
        if code == 0 or "BUILD FAILED" in out or "TRACES FAILED" in out or "ORACLE FAILED" in out or reason not in out:
            return "%s: not caught for its reason (rc=%d)\n%s" % (name, code, out[-1500:])
        print("caught " + name, flush=True)
        shutil.rmtree(copy, ignore_errors=True)
        return None

    problems = run_controls(control, CONTROLS)
    for problem in problems:
        print("FAIL " + problem)
    print("known_faults_tools mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
