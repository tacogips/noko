#!/usr/bin/env python3
"""Seeded Route.qnt traces through production decisions, with coverage and tamper controls.

Runs under `raven builds run` (RAVEN_RUN_DIR) from the repository root. Every
log is kept with its exit status; nothing is deleted.
"""
import copy
import json
import os
import re
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/protocol_routes/Route.qnt"
PROFILES = ["pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"]
VENDORS = {"pi-rpc": "pirpc", "cursor-acp": "cursoracp", "kiro-acp": "kiroacp",
           "opencode-acp": "opencodeacp", "muse-acp": "museacp"}
REASONS = {
    "duplicate_dispatch", "authorization_mismatch", "permission_required", "permission_escalation",
    "tools_unavailable", "unsupported_feature", "invalid_prompt", "invalid_model", "environment_not_allowed",
    "invalid_executable", "invalid_working_dir", "invalid_limits", "cancelled",
}
SETTLES = {"complete", "transport", "unverified", "timeout", "known_protocol"}


def run(args, log, env=None):
    # The consumer deliberately prints non-UTF-8 child bytes; never let decoding abort the gate.
    done = subprocess.run(args, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    raw = done.stdout
    try:
        raw.decode("utf-8")
        done.valid_utf8 = True
    except UnicodeDecodeError:
        done.valid_utf8 = False
    done.stdout = raw.decode("utf-8", errors="backslashreplace")
    log.write_text(done.stdout + f"\nexit status: {done.returncode}\n", encoding="utf-8")
    return done


def safe(text):
    """Printable ASCII only, so untrusted child bytes never reach the gate output raw."""
    return "".join(c if " " <= c < "\x7f" or c == "\n" else f"\\x{ord(c):02x}" for c in text)


def mismatched(text):
    """The field names the replay reported as differing, from its own diagnostics."""
    return sorted(set(re.findall(r"^\s*field (\w+):", text, re.M)))


def need(cond, message):
    if not cond:
        raise SystemExit(f"replay check failed: {message}")


def simulate(work, label, samples, steps, seed, env):
    done = run([".raven/raven", "quint", "simulate", MODEL, "safe", str(samples), str(steps), str(seed)],
               work / f"simulate-{label}.log", env)
    need(done.returncode == 0, f"simulation {label} exited {done.returncode}")
    found = re.search(r"^ITF directory (\S+)", done.stdout, re.M)
    need(found is not None, f"simulation {label} reported no traces")
    traces = sorted((ROOT / found.group(1)).glob("*.itf.json"))
    need(bool(traces), f"simulation {label} produced no traces")
    return traces


def states(path):
    return json.loads(Path(path).read_text())["states"]


def value(v):
    # ITF integers may be wrapped as {"#bigint": "N"}.
    return int(v["#bigint"]) if isinstance(v, dict) and "#bigint" in v else v


def coverage(traces):
    admitted, refused, settled = set(), set(), set()
    exposed = reused = False
    for path in traces:
        for st in states(path):
            if st["op"] == "admit" and st["decision"] == "admit":
                admitted.add(st["input"]["route"])
            elif st["op"] == "admit":
                refused.add(st["reason"])
            elif st["op"] == "settle":
                settled.add(st["input"]["kind"])
            elif st["op"] == "expose":
                exposed = True
            if st["op"] == "admit" and st["reason"] == "duplicate_dispatch" and value(st["dispatches"]) == 1:
                reused = True
    return admitted, refused, settled, exposed, reused


def first(traces, wanted):
    for path in traces:
        data = json.loads(Path(path).read_text())
        for index, st in enumerate(data["states"]):
            if wanted(st):
                return data, index
    return None, None


def tamper(binary, work, traces, name, wanted, edit, field):
    data, index = first(traces, wanted)
    need(data is not None, f"no state to tamper for {name}")
    changed = copy.deepcopy(data)
    edit(changed["states"][index])
    path = work / f"tamper-{name}.itf.json"
    path.write_text(json.dumps(changed))
    done = run([str(binary), str(path)], work / f"tamper-{name}.log")
    need(done.returncode == 1, f"tampered {name} exited {done.returncode}, expected a divergence (1)")
    need(done.valid_utf8, f"tampered {name} printed invalid UTF-8")
    need(field in mismatched(done.stdout),
         f"tampered {name} did not fail at {field}; mismatched: {mismatched(done.stdout)}; tail: {safe(done.stdout[-300:])}")


def main():
    work = Path(os.environ["RAVEN_RUN_DIR"])
    print(f"Logs: {work}", flush=True)
    binary = work / "protocol-replay"
    built = run(["odin", "build", "tests/protocol_routes/replay", *check_modes.plain(), f"-out:{binary}"], work / "build.log")
    need(built.returncode == 0, "replay build failed")
    env = os.environ.copy()
    env["RAVEN_RUNNER"] = "tests/protocol_routes/replay"
    seeded = simulate(work, "seed-12345", 200, 30, 12345, env)
    second = simulate(work, "seed-5162887", 200, 30, 5162887, env)
    traces = seeded + second
    pristine = run([str(binary), *map(str, traces)], work / "pristine.log")
    need(pristine.returncode == 0,
         f"pristine replay exited {pristine.returncode}; mismatched: {mismatched(pristine.stdout)}; tail: {safe(pristine.stdout[-300:])}")
    need(pristine.valid_utf8, "pristine replay printed invalid UTF-8")
    regression = ROOT / "tests/protocol_routes/regressions/owned-model.itf.json"
    pinned = run([str(binary), str(regression)], work / "regression.log")
    need(pinned.returncode == 0 and pinned.valid_utf8,
         f"owned-model regression exited {pinned.returncode}; mismatched: {mismatched(pinned.stdout)}; tail: {safe(pinned.stdout[-300:])}")

    # The pinned trace must really compare the owned model, not pass vacuously.
    pinned_data = json.loads(regression.read_text())
    for name, field, edit in (
        ("pinned-model", "model", lambda st: st.update(model="openai/other")),
        ("pinned-empty-model", "model", lambda st: st.update(model="")),
        ("pinned-vendor", "vendor", lambda st: st.update(vendor="claude")),
    ):
        changed = copy.deepcopy(pinned_data)
        edit(changed["states"][1])
        path = work / f"{name}.itf.json"
        path.write_text(json.dumps(changed))
        done = run([str(binary), str(path)], work / f"{name}.log")
        need(done.returncode == 1 and done.valid_utf8 and field in mismatched(done.stdout),
             f"tampered {name} exited {done.returncode}; mismatched: {mismatched(done.stdout)}; tail: {safe(done.stdout[-300:])}")

    admitted, refused, settled, exposed, reused = coverage(traces)
    need(admitted == set(PROFILES), f"routes admitted: {sorted(admitted)}")
    need(refused >= REASONS, f"refusal classes missing: {sorted(REASONS - refused)}")
    need(settled == SETTLES, f"settlement kinds: {sorted(settled)}")
    need(exposed and reused, "exposure or consumed-grant reuse never occurred")

    is_admit = lambda st: st["op"] == "admit" and st["decision"] == "admit"
    tamper(binary, work, traces, "vendor", is_admit, lambda st: st.update(vendor="claude"), "vendor")
    tamper(binary, work, traces, "driver", is_admit, lambda st: st.update(driver="pi_rpc" if st["driver"] == "acp" else "acp"), "driver")
    tamper(binary, work, traces, "model", is_admit, lambda st: st.update(model="other"), "model")
    tamper(binary, work, traces, "dispatches", is_admit, lambda st: st.update(dispatches={"#bigint": "2"}), "dispatches")
    tamper(binary, work, traces, "decision", is_admit, lambda st: st.update(decision="refuse"), "decision")
    tamper(binary, work, traces, "grant", is_admit,
           lambda st: st["input"].update(grant_route="muse-acp" if st["input"]["route"] != "muse-acp" else "pi-rpc"),
           "decision")
    tamper(binary, work, traces, "route", is_admit,
           lambda st: st["input"].update(route="muse-acp" if st["input"]["route"] != "muse-acp" else "pi-rpc"),
           "vendor")
    tamper(binary, work, traces, "reason", lambda st: st["op"] == "admit" and st["decision"] == "refuse",
           lambda st: st.update(reason="cancelled" if st["reason"] != "cancelled" else "invalid_model"), "reason")
    tamper(binary, work, traces, "uncertainty",
           lambda st: st["op"] == "settle" and st["unknown"] is True,
           lambda st: st.update(unknown=False), "unknown")
    tamper(binary, work, traces, "certainty",
           lambda st: st["op"] == "settle" and st["unknown"] is False and st["exposed"] is True,
           lambda st: st.update(unknown=True), "unknown")
    restored = run([str(binary), *map(str, traces)], work / "restored.log")
    need(restored.returncode == 0 and restored.valid_utf8, "restored replay failed")
    print("Protocol route replay passed: seeds 12345 and 5162887, all tamper controls refused")


if __name__ == "__main__":
    main()
