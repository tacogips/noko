"""Check bounded Quint evidence against the imported production decisions."""
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

SPEC = ROOT / "odin/connectors/notion/checkpoint.qnt"
REPLAY = ROOT / "tests/notion_write/replay"
RAVEN = ROOT / ".raven/raven"
WITNESSES = {"restart_run", "loss_run", "beforeSend_run", "occupied_run",
             "unauthorized_run", "remote_run", "failedFlush_run"}
SEED = 827
MUTANTS = {
    "checkpoint_skip_ack": ("failedFlush_run", "field accepted: expected"),
    "checkpoint_reissue": ("loss_run", "field cur.live: expected"),
}


def command(directory, name, argv, expected=0, *, cwd=ROOT, env=None):
    argv = [str(arg) for arg in argv]
    log = directory / f"{name}.log"
    with log.open("w") as f:
        print(argv, file=f, flush=True)
        result = subprocess.run(argv, cwd=cwd, env={**os.environ, **(env or {})}, stdin=subprocess.DEVNULL,
                                stdout=f, stderr=subprocess.STDOUT, timeout=180)
        print(f"exit {result.returncode}", file=f)
    print(f"{name} exit {result.returncode} log {log}", flush=True)
    if result.returncode != expected:
        raise AssertionError(log.read_text())
    return log.read_text()


def build(directory, mutant=""):
    replay = directory / f"replay-{mutant or 'clean'}"
    defs = [f"-define:NOTION_MUTANT={mutant}"] if mutant else []
    command(directory, f"build-{mutant or 'clean'}",
            ["odin", "build", REPLAY, "-vet", *check_modes.plain(), f"-out:{replay}", *defs])
    return replay


def witness_checks(paths):
    seen = set()
    for path in paths:
        states = json.loads(path.read_text())["states"]
        if len(states) < 2 or states[0]["inp"]["op"] != "init":
            raise AssertionError(f"empty or missing initial observation in {path}")
        for state in states[1:]:
            a = state["inp"]
            refused_for = tuple(k for k in ("binding", "grant", "remote", "durable") if not a[k])
            if a["cancelled"]:
                refused_for += ("cancelled",)
            seen.add((a["op"], state["accepted"], refused_for))
    required = {
        ("open", False, ()), ("open", False, ("binding",)),
        ("issue", False, ()), ("issue", False, ("remote",)), ("issue", False, ("durable",)),
        ("send", False, ()), ("send", False, ("grant",)), ("send", False, ("cancelled",)),
        ("ack", False, ("remote",)), ("ack", False, ("durable",)),
        ("open", True, ()), ("issue", True, ()), ("send", True, ()), ("ack", True, ()),
        ("crash", True, ()), ("loss", True, ()),
    }
    if not required <= seen:
        raise AssertionError(f"missing model coverage {required - seen}")


def checks(directory):
    faults = fault_controls.wanted("verify:notion-write", fault_controls.defines(
        "NOTION_MUTANT", MUTANTS, "odin/connectors/notion"))
    directory.mkdir(mode=0o700)
    command(directory, "quint-check", [RAVEN, "quint", "check", SPEC])
    command(directory, "quint-witnesses",
            ["quint", "test", SPEC, "--match", "_run$", "--backend", "typescript", f"--seed={SEED}",
             "--out-itf", directory / "{test}.itf.json"])
    directed = {p.name.split(".")[0]: p for p in directory.glob("*_run.itf.json")}
    if set(directed) != WITNESSES:
        raise AssertionError(f"expected witnesses {WITNESSES}, got {set(directed)}")
    witness_checks(directed.values())
    command(directory, "quint-simulate",
            ["quint", "run", SPEC, "--backend", "typescript", "--invariant", "safe", f"--seed={SEED}",
             "--max-samples", "100", "--n-traces", "100", "--max-steps", "40", "--verbosity", "1",
             "--out-itf", directory / "sample-{seq}.itf.json"])
    samples = sorted(directory.glob("sample-*.itf.json"))
    if len(samples) != 100 or any(len(json.loads(p.read_text())["states"]) != 41 for p in samples):
        raise AssertionError("expected 100 nonempty bounded traces of 40 steps")
    clean = build(directory)
    regression = ROOT / "tests/notion_write/regression/reopened-issue.itf.json"
    command(directory, "replay", [clean, *directed.values(), *samples, regression])
    for mutant, (example, reason) in MUTANTS.items() if faults else ():
        tool = build(directory, mutant)
        log = command(directory, mutant, [tool, directed[example]], expected=1)
        if reason not in log or "kind STATE_MISMATCH" not in log:
            raise AssertionError(f"{mutant} did not diverge as expected: {log}")
        command(directory, "restored-" + mutant, [clean, directed[example]])


def sanitizers(directory):
    for sanitizer in ("address", "thread"):
        fixture = directory / f"checkpoint-{sanitizer}"
        fixture.mkdir(mode=0o700)
        command(directory, f"sanitize-{sanitizer}",
                ["odin", "test", ROOT / "odin/connectors/notion", "-vet", "-debug",
                 *check_modes.plain(), f"-sanitize:{sanitizer}",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                 "-define:ODIN_TEST_NAMES=connector_notion.write_memory_fails", f"-out:{fixture / 'memory'}"],
                cwd=fixture, env={"TMPDIR": str(fixture), "TMP": str(fixture), "TEMP": str(fixture),
                                  "ASAN_OPTIONS": "detect_stack_use_after_return=1", "TSAN_OPTIONS": "halt_on_error=1"})
