"""Test the production RunCustody argv entry point using an existing binary.

Usage: python3 -B tests/task_command/custody_native.py RUNNER EVIDENCE_DIR
"""
import argparse
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import subprocess
import time

HERE = Path(__file__).resolve().parent
FIXTURES = HERE / "custody_regressions"
STEMS = (
    "early-send", "successor-changed-host", "successor-double-spend", "successor-entry-zero",
    "successor-expired-publication", "successor-inferred-grant", "successor-uncertain-reissue",
)


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run_controls(binary, evidence):
    binary = binary.resolve(strict=True)
    evidence.mkdir(parents=True, exist_ok=True)
    clean = [FIXTURES / f"{stem}.itf.json" for stem in STEMS]
    if sorted(FIXTURES.glob("*.itf.json")) != sorted(clean) or not all(
        path.is_file() and not path.is_symlink() for path in clean
    ):
        raise SystemExit("Unexpected custody regression inventory")
    identity = sha256(binary)
    failures = []

    def run(label, paths, status, stdout="", stderr="", stdin=None):
        log = evidence / f"{label}.json"
        started = time.monotonic()
        try:
            result = subprocess.run([binary, *paths], input=stdin, capture_output=True, text=True, timeout=20,
                                    stdin=subprocess.DEVNULL if stdin is None else None)
            code, out, err = result.returncode, result.stdout, result.stderr
        except subprocess.TimeoutExpired as exc:
            code = 124
            out, err = ((raw or b"").decode("utf-8", "replace") for raw in (exc.stdout, exc.stderr))
        except OSError as exc:
            code, out, err = None, "", type(exc).__name__
        elapsed = time.monotonic() - started
        log.write_text(json.dumps({
            "runner": str(binary), "runnerDigest": identity, "status": code, "elapsedSeconds": elapsed,
            "inputs": {str(path): sha256(path) if path.is_file() else None for path in paths},
            "stdin": stdin, "stdout": out, "stderr": err,
        }, indent=2) + "\n")
        if (code, out, err) != (status, stdout, stderr):
            failures.append(str(log))

    run("all-seven", clean, 0, stdout="Replayed 7 traces (run custody)\n")
    run("reset-both-worlds", [*reversed(clean), clean[2]], 0, stdout="Replayed 8 traces (run custody)\n")
    baseline = json.loads(clean[2].read_text())
    legacy = json.loads(clean[0].read_text())

    def save(label, value):
        path = (evidence / f"{label}.itf.json").absolute()
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path

    def reject(label, value, index, kind, detail):
        path = save(label, value)
        expected = f"{json.dumps(str(path), ensure_ascii=False)} step {index} kind {kind}: {detail}\n"
        run(label, [path], 1, stderr=expected)
        return path, expected

    altered_input = deepcopy(baseline)
    altered_input["states"][1]["inp"]["flag"] = False
    bad, refusal = reject("changed-input", altered_input, 1, "STATE_MISMATCH", "s.permitA")
    run("positive-negative-positive", [clean[0], bad, clean[-1]], 1, stderr=refusal)
    run("negative-first", [bad, clean[0]], 1, stderr=refusal)

    forged = deepcopy(baseline)
    del forged["states"][1]
    for index, row in enumerate(forged["states"]):
        row["#meta"]["index"] = index
    reject("removed-and-renumbered-approval", forged, 1, "STATE_MISMATCH", "s.permitA")

    for name, record in (("w", baseline["states"][0]["w"]), ("s", baseline["states"][0]["s"])):
        fields = [(key, subkey) for key, value in record.items() if key in ("a", "b") for subkey in value]
        fields += [(key,) for key in record if key not in ("a", "b")]
        for keys in fields:
            changed = deepcopy(baseline)
            target = changed["states"][0][name]
            for key in keys[:-1]:
                target = target[key]
            original = target[keys[-1]]
            if isinstance(original, bool):
                replacement = not original
            elif isinstance(original, str):
                replacement = {"Free": "Preparing", "Unknown": "Pending", "scheduled": "queued"}[original]
            else:
                replacement = {"#bigint": str(int(original["#bigint"]) + 1)}
            target[keys[-1]] = replacement
            field = ".".join((name, *keys))
            reject(f"altered-{field}", changed, 0, "STATE_MISMATCH", field)

    for label, key, value in (
        ("bad-slot", "slot", {"#bigint": "2"}),
        ("negative-ticket", "ticket", {"#bigint": "-1"}),
        ("outside-model-ticket", "ticket", {"#bigint": "5"}),
        ("overflow-ticket", "ticket", {"#bigint": "18446744073709551616"}),
        ("non-integer-ticket", "ticket", 1.25),
        ("wrong-flag-type", "flag", 1),
        ("unknown-operation", "op", "succ-unrecognized"),
        ("late-init", "op", "init"),
    ):
        changed = deepcopy(baseline)
        changed["states"][1]["inp"][key] = value
        detail = {"unknown-operation": "invalid custody operation", "late-init": "invalid custody initialization"}
        reject(label, changed, 1, "DECODE", detail.get(label, "invalid custody input"))

    missing = deepcopy(baseline)
    del missing["states"][1]
    reject("missing-row", missing, 1, "DECODE", "invalid state record or index")
    missing = deepcopy(baseline)
    del missing["states"][1]["s"]
    reject("missing-successor", missing, 1, "DECODE", "invalid state record or index")
    missing = deepcopy(baseline)
    del missing["states"][1]["inp"]["flag"]
    reject("missing-input", missing, 1, "DECODE", "invalid state record or index")
    lost = deepcopy(baseline)
    lost["vars"].remove("s")
    for row in lost["states"]:
        del row["s"]
    reject("cannot-strip-successor", lost, 1, "DECODE", "invalid custody operation")
    legacy["states"][2]["w"]["allowed"] = True
    reject("legacy-forged-delivery", legacy, 2, "STATE_MISMATCH", "w.allowed")

    reject("empty-states", {"vars": baseline["vars"], "states": []}, 0, "DECODE", "missing states")
    reject("empty-file", "", 0, "DECODE", "invalid JSON document")
    reject("malformed-json", '{"states":[}', 0, "DECODE", "invalid JSON document")
    reject("duplicate-key", json.dumps(baseline).replace('"flag": false', r'"fl\u0061g": true, "flag": false', 1),
           0, "DECODE", "invalid JSON document")
    reject("trailing-data", json.dumps(baseline) + " {}", 0, "DECODE", "trailing JSON data")
    reject("task-run-shape", {"vars": ["op", "run"], "states": [{"op": "init", "run": {}}]},
           0, "DECODE", "invalid ITF vars")
    missing_file = (evidence / "does-not-exist.itf.json").absolute()
    run("unreadable", [missing_file], 1,
        stderr=f"{json.dumps(str(missing_file), ensure_ascii=False)} step 0 kind READ: cannot read trace\n")

    # Existing stdin output and its field order, including both sides of the pipe.
    run("custody-stdin", [], 0, stdin="custody\ninit 0 0 0\nreserve 0 0 0\ndeliver 0 1 0\n", stdout=(
        "Free 0 Free 0 0 0 0 0 0 0 2 1 0 0 1 Unknown | 0 0 0 scheduled 0 0 0 0 0 0 0 4 2 0\n"
        "Preparing 1 Free 0 1 0 1 0 0 0 2 1 0 0 1 Unknown | 0 0 0 scheduled 0 0 0 0 0 0 0 4 2 0\n"
        "Preparing 1 Free 0 1 0 0 0 0 0 2 1 0 0 1 Unknown | 0 0 0 scheduled 0 0 0 0 0 0 0 4 2 0\n"
    ))
    run("task-run-stdin", [], 0, stdin="init\n", stdout=(
        "ready 1 1 0 1 1 1 0 none 0 0 0 1 0 1 0 0 -1 0 None 0 0 0 0 0 none 0 0\n"
    ))
    if failures:
        raise SystemExit("Native custody controls failed: " + ", ".join(failures))
    print(f"Native custody controls passed ({evidence})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runner", type=Path)
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args()
    run_controls(args.runner, args.evidence)
