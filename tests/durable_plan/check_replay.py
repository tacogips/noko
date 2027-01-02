"""Replay the durable plan Quint witnesses through production decisions.

Usage: python -I -B tests/durable_plan/check_replay.py QUINT WORK_DIR

QUINT is the pinned quint binary. WORK_DIR must be a new or empty private
directory. The script

1. exports the seeded witnesses twice with export_traces.py and requires
   byte-identical traces, so the seed is stable,
2. builds the replay consumer in tests/durable_plan/replay plain and once per
   mutant (ignore_instance, raw_input, early_write, reissue),
3. replays every witness with the plain consumer and requires exit 0 and
   no leaks,
4. replays one witness per mutant and requires exit 1, a STATE_MISMATCH at
   the intended step and action and exactly the intended set of differing
   fields with the intended values,
5. rebuilds the plain consumer from the same sources and replays every
   witness again to show the run is restored.

Nothing is written outside WORK_DIR. A missing tool, a missing witness or a
mutant that is not caught is a failure.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
EXPORT = ROOT / "tests" / "durable_plan" / "export_traces.py"
REPLAY = ROOT / "tests" / "durable_plan" / "replay"
TRACES = (
    "happy_run", "create_denied_run", "reopen_mismatch_run", "reopen_denied_run",
    "pin_change_run", "file_replaced_run", "replace_before_create_run",
    "projection_denied_run",
    "stale_authority_run", "deadline_run", "budget_run", "uncertain_recover_run",
    "confirmed_recover_run", "reserved_recover_run",
)

# name: (trace, failing step, action, {field: (expected, actual)})
MUTANTS = {
    "ignore_instance": ("reopen_mismatch_run", 3, "reopen",
                        {"acc": ("false", "true"), "reason": ("pin_mismatch", ""),
                         "opened": ("false", "true")}),
    "raw_input": ("happy_run", 3, "reserve", {"resvProj": ("ask-in", "in")}),
    "early_write": ("create_denied_run", 1, "create", {"writes": ("0", "4")}),
    "reissue": ("confirmed_recover_run", 4, "recover",
                {"launches": ("1", "2"), "writes": ("7", "8")}),
}


def run(cmd, log=None):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, cwd=ROOT, check=False)
    if log is not None:
        Path(log).write_text(r.stdout + r.stderr)
    return r


# Quint writes "Created by Quint on <JS Date.toString()>" into the top level
# metadata description. Only this exact generated form is wall clock provenance.
QUINT_STAMP = re.compile(
    r"Created by Quint on [A-Z][a-z]{2} [A-Z][a-z]{2} \d{2} \d{4} "
    r"\d{2}:\d{2}:\d{2} GMT[+-]\d{4} \([^()\n]+\)"
)
STAMP_PLACEHOLDER = "Created by Quint on <wall clock>"


TIME_PLACEHOLDER = "<wall clock>"


def is_epoch_millis(value):
    """True for a positive JSON number that is not a boolean."""
    return isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0


def normalize(doc):
    """Replace only the two generated wall clock fields in top level metadata.

    These are the Quint description stamp and the positive numeric epoch
    milliseconds timestamp. Everything else is kept as is.
    """
    if isinstance(doc, dict):
        meta = doc.get("#meta")
        if isinstance(meta, dict):
            changed = dict(meta)
            text = meta.get("description")
            if isinstance(text, str) and QUINT_STAMP.fullmatch(text):
                changed["description"] = STAMP_PLACEHOLDER
            if is_epoch_millis(meta.get("timestamp")):
                changed["timestamp"] = TIME_PLACEHOLDER
            if changed != meta:
                doc = {**doc, "#meta": changed}
    return doc


def stable(path):
    """Parse a trace and normalize only the two generated wall clock fields."""
    return normalize(json.loads(path.read_text()))


def self_test():
    """Prove normalize hides only the timestamp and keeps every other change."""
    def doc(desc="Created by Quint on Tue Dec 22 2026 00:52:17 GMT+0900 (Japan Standard Time)",
            stamp=1797867758989, **extra):
        meta = {"format": "ITF"}
        if desc is not None:
            meta["description"] = desc
        if stamp is not None:
            meta["timestamp"] = stamp
        return {"#meta": meta, "states": [{"writes": {"#bigint": "1"}}], "vars": ["writes"], **extra}

    other = "Created by Quint on Tue Dec 22 2026 00:52:22 GMT+0900 (Japan Standard Time)"
    checks = [
        ("timestamps equal", normalize(doc()) == normalize(doc(other))),
        ("state change", normalize(doc()) != normalize(doc(states=[{"writes": {"#bigint": "2"}}]))),
        ("arbitrary description", normalize(doc()) != normalize(doc("hand written"))),
        ("stamp with suffix", normalize(doc(other + " extra")) != normalize(doc())),
        ("absent description", normalize(doc()) != normalize(doc(None))),
        ("nested description", normalize(doc(nested={"#meta": {"description": other}}))
         != normalize(doc(nested={"#meta": {"description": other.replace("22 2026", "23 2026")}}))),
        ("other meta field", normalize(doc()) != normalize({**doc(), "#meta": {"format": "X", "description": other}})),
        ("timestamps differ only by clock", normalize(doc(stamp=1797867758989)) == normalize(doc(stamp=1797867764334))),
        ("both fields differ", normalize(doc()) == normalize(doc(other, 1797867764334))),
        ("absent timestamp", normalize(doc()) != normalize(doc(stamp=None))),
        ("text timestamp", normalize(doc(stamp="1797867758989")) != normalize(doc())),
        ("different text timestamps", normalize(doc(stamp="soon")) != normalize(doc(stamp="later"))),
        ("boolean timestamp", normalize(doc(stamp=True)) != normalize(doc())),
        ("zero timestamp", normalize(doc(stamp=0)) != normalize(doc())),
        ("negative timestamp", normalize(doc(stamp=-5)) != normalize(doc(stamp=-6))),
        ("null timestamp", normalize(doc(stamp=json.loads("null"))) != normalize(doc())),
        ("nested timestamp", normalize(doc(nested={"#meta": {"timestamp": 1797867758989}}))
         != normalize(doc(nested={"#meta": {"timestamp": 1797867764334}}))),
        ("plain nested timestamp", normalize(doc(nested={"timestamp": 5})) != normalize(doc(nested={"timestamp": 6}))),
        ("seed data kept", normalize(doc(seed=1)) != normalize(doc(seed=2))),
    ]
    bad = [name for name, ok in checks if not ok]
    for name, ok in checks:
        print(f"{'ok' if ok else 'FAIL'}: stable {name}")
    return not bad


def export(quint, out):
    r = run([sys.executable, "-I", "-B", EXPORT, quint, out], out.parent / f"{out.name}.log")
    print(f"export {out.name} -> {r.returncode}")
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        return False
    return True


def build(name, mutant, work):
    binary = work / f"replay-{name}"
    cmd = ["odin", "build", REPLAY, "-vet", "-o:none", f"-out:{binary}"]
    if mutant:
        cmd.insert(-1, f"-define:DURABLE_MUTANT={mutant}")
    r = run(cmd, work / f"build-{name}.log")
    print(f"build {name} -> {r.returncode}")
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        return None
    return binary


def replay_plain(binary, itf, label):
    failures = 0
    for name in TRACES:
        r = run([binary, itf / f"{name}.itf.json"])
        ok = r.returncode == 0 and "leaks=0 bad_frees=0" in r.stdout
        print(f"{'ok' if ok else 'FAIL'}: {label} replay {name}")
        if not ok:
            print(r.stdout + r.stderr)
            failures += 1
    return failures


def check_mutant(name, binary, itf, spec):
    trace, step, action, fields = spec
    r = run([binary, itf / f"{trace}.itf.json"])
    text = r.stdout + r.stderr
    head = re.search(rf"step {step} action {action} kind STATE_MISMATCH\b", text)
    seen = {m[0]: (m[1], m[2]) for m in re.findall(r"(?m)^  field (\w+): expected (.*) actual (.*)$", text)}
    good = r.returncode == 1 and head is not None and seen == fields
    print(f"{'ok' if good else 'FAIL'}: mutant {name} fails {trace} at step {step} {action}")
    if not good:
        print(f"want {fields}\ngot  {seen}\n{text}")
    return 0 if good else 1


def main():
    faults = fault_controls.wanted("verify:durable-plan", fault_controls.defines(
        "DURABLE_MUTANT", MUTANTS, REPLAY))
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    if not self_test():
        return 1
    quint = Path(sys.argv[1])
    work = Path(sys.argv[2]).resolve()
    if not quint.is_file():
        print(f"missing quint binary {quint}")
        return 1
    work.mkdir(parents=True, exist_ok=True)
    if any(work.iterdir()):
        print(f"{work} is not empty")
        return 1
    first, second = work / "itf-a", work / "itf-b"
    if not (export(quint, first) and export(quint, second)):
        return 1
    for name in TRACES:
        a = stable(first / f"{name}.itf.json")
        b = stable(second / f"{name}.itf.json")
        if a != b:
            print(f"FAIL: trace {name} differs between seeded exports")
            return 1
    print(f"ok: {len(TRACES)} seeded traces have identical states across exports")
    plain = build("plain", "", work)
    if plain is None:
        return 1
    failures = replay_plain(plain, first, "production")
    for name, spec in MUTANTS.items() if faults else ():
        binary = build(name, name, work)
        if binary is None:
            return 1
        failures += check_mutant(name, binary, first, spec)
    if faults:
        restored = build("restored", "", work)
        if restored is None:
            return 1
        failures += replay_plain(restored, first, "restored")
        print(f"checked={2 * len(TRACES) + len(MUTANTS)} failures={failures}")
    else:
        print(f"checked={len(TRACES)} failures={failures}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
