#!/usr/bin/env python3
"""Replay Turn.qnt traces through the production decisions, then run mutants.

Runs under `raven builds run` (RAVEN_RUN_DIR) from the repository root.
Directed runs and seeded simulations are recorded as ITF. Each step is turned
into one command for tests/http_turns/replay (stdin only, no expected values),
and the observed line is compared with the model state after that step.
Mutants are built from mutated copies of the production sources and must all
diverge. Logs are kept in the run directory.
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
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/http_turns/Turn.qnt"
DECISION_MODEL = "tests/http_turns/Decision.qnt"
SEEDS = (12345, 5162887)
FIELDS = ("phase", "fault", "sends", "head", "evidence", "trailer", "emits", "stopped", "unknown", "status")
PHASES = {"idle", "sent", "body", "evidence", "success", "failed"}
FAULTS = {"none", "admission", "status", "protocol", "late", "duplicate", "missing", "provider", "transport",
          "cancelled", "expired", "revoked", "sink"}


def need(cond, message):
    if not cond:
        raise SystemExit(f"replay check failed: {message}")


def run(args, log, stdin=None, env=None):
    done = subprocess.run(args, cwd=ROOT, env=env, input=stdin, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True, errors="backslashreplace")
    Path(log).write_text(done.stdout + f"\nexit status: {done.returncode}\n", encoding="utf-8")
    return done


def num(v):
    return int(v["#bigint"]) if isinstance(v, dict) and "#bigint" in v else v


def commands(states):
    """One replay command per model step, with the model state to compare."""
    out = []
    for st in states:
        kind = st["kind"]
        if kind == "init":
            out.append(("reset", {k: num(st["s"][k]) for k in FIELDS}))
        elif kind == "in":
            out.append((f"in {st['op']} {1 if st['wrote'] else 0} {num(st['code'])}",
                        {k: num(st["s"][k]) for k in FIELDS}))
        elif kind == "settle":
            out.append((f"settle {st['sr_reason']} {st['sr_latch']}", st["sr_out"]))
        elif kind == "bind":
            out.append((f"bind {st['b_route']} {st['b_grant']} {st['b_model']} {st['b_endpoint']} {st['b_mode']}",
                        st["b_out"]))
        else:
            need(False, f"unknown step kind {kind}")
    return out


def replay(binary, trace, log, cover=None):
    data = json.loads(Path(trace).read_text())
    steps = commands(data["states"])
    done = run([str(binary)], log, stdin="\n".join(c for c, _ in steps) + "\n")
    lines = [l for l in done.stdout.splitlines() if not l.startswith("exit status")]
    if done.returncode != 0 or len(lines) != len(steps):
        return [f"STATE_MISMATCH replay exited {done.returncode} with {len(lines)} lines for {len(steps)} steps"]
    bad = []
    for index, ((cmd, want), got) in enumerate(zip(steps, lines)):
        if isinstance(want, dict):
            try:
                seen = json.loads(got)
            except ValueError:
                bad.append(f"STATE_MISMATCH step {index} undecodable")
                continue
            for field in FIELDS:
                if seen.get(field) != want[field]:
                    bad.append(f"STATE_MISMATCH field {field} step {index}")
            if cover is not None:
                cover["phases"].add(want["phase"])
                cover["faults"].add(want["fault"])
        elif want is not None:
            if got != want:
                bad.append(f"STATE_MISMATCH field verdict step {index}: {got} != {want}")
            if cover is not None and cmd.startswith("settle"):
                cover["settles"].add((cmd.split()[1], want))
            if cover is not None and cmd.startswith("bind"):
                cover["verdicts"].add(want)
    return bad


def traces_of(work, label, args):
    out = work / label
    out.mkdir()
    done = run(["quint", *args], work / f"{label}.log")
    need(done.returncode == 0, f"quint {label} exited {done.returncode}")
    found = sorted(out.glob("*.itf.json"))
    need(bool(found), f"quint {label} produced no traces")
    return found


def build(work, name, replay_dir):
    binary = work / name
    done = run(["odin", "build", str(replay_dir), *check_modes.plain(), "-vet", "-vet-packages:main", f"-out:{binary}"], work / f"{name}-build.log")
    return binary, done.returncode == 0


def mutate(work, name, edits):
    """Copy the tool and both production packages, apply exact-once edits, rewrite the imports."""
    base = work / f"mut-{name}"
    import shutil
    # Mirror the repository layout so every relative import stays unchanged:
    # the mutated packages are real copies, everything else links to the original.
    copied = {"odin/agentpolicy", "odin/httpturns", "vendor/miko/httpturn", "tests/http_turns/replay"}
    for rel in sorted(copied):
        (base / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(ROOT / rel, base / rel)
    for parent in ("odin", "vendor", "vendor/miko"):
        for entry in sorted((ROOT / parent).iterdir()):
            rel = f"{parent}/{entry.name}"
            if rel in copied or rel == "vendor/miko" or not entry.is_dir():
                continue
            target = base / rel
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                target.symlink_to(entry)
    for rel, old, new in edits:
        need(not (base / rel).is_symlink(), f"mutant {name}: {rel} is not a copied file")
        path = base / rel
        src = path.read_text()
        need(src.count(old) == 1, f"mutant {name}: {old!r} matched {src.count(old)} times in {rel}")
        path.write_text(src.replace(old, new))
    return base


SETTLE = "vendor/miko/httpturn/settle.odin"
POLICY = "odin/httpturns/policy.odin"
# name: list of (file, old, new). Each old string must occur exactly once.
MUTANTS = {
    "second-admit": [(SETTLE, "if s.phase == .Idle {\n\t\t\ts.phase = .Sent", "if true {\n\t\t\ts.phase = .Sent")],
    # .Body must leave the Missing case, or Odin rejects the duplicate case value.
    "eof-alone-succeeds": [(SETTLE, "case .Evidence:\n\t\t\ts.phase = .Success\n\t\tcase .Body, .Sent:",
                            "case .Evidence, .Body:\n\t\t\ts.phase = .Success\n\t\tcase .Sent:")],
    "unknown-cleared": [(SETTLE, "s.unknown = s.sends > 0 && (wrote || s.head)", "s.unknown = false")],
    "bad-status-unknown": [(SETTLE, "fail(s, .Status, false)\n\t\t\ts.unknown = false", "fail(s, .Status, true)")],
    "delta-in-evidence": [(SETTLE, "case .Body:\n\t\t\ts.emits += 1\n\t\t\temit = true\n\t\tcase .Evidence:\n\t\t\tfail(s, .Late, wrote)",
                           "case .Body, .Evidence:\n\t\t\ts.emits += 1\n\t\t\temit = true")],
    "duplicate-terminal": [(SETTLE, "case .Evidence:\n\t\t\tfail(s, .Duplicate, wrote)", "case .Evidence:\n\t\t\ts.evidence = true")],
    "head-unrecorded": [(SETTLE, "s.phase = .Body\n\t\t\ts.head = true", "s.phase = .Body")],
    "settled-ignored": [(SETTLE, "if settled(s^) {", "if false {")],
    "model-unchecked": [(POLICY, "if model != grant_model {", "if false {")],
    "grant-provider-unchecked": [(POLICY, " || grant_provider != provider {", " {")],
    "endpoint-unchecked": [(POLICY, "if endpoint != grant_endpoint {", "if false {")],
    "public-ready": [(POLICY, "PUBLIC_TRANSPORT_READY :: false", "PUBLIC_TRANSPORT_READY :: true")],
    "revoked-unmapped": [(POLICY, "case .Revoked:\n\t\t\treturn .Permission_Denied", "case .Other:\n\t\t\treturn .Permission_Denied")],
    "idle-unmapped": [(POLICY, "case .Connect_Timeout, .Head_Timeout, .Idle_Timeout:", "case .Connect_Timeout, .Head_Timeout:")],
    "port-unchecked": [(POLICY, "len(s) < 1 || len(s) > 5 || s[0] == '0'", "len(s) < 1 || len(s) > 5"),
                       (POLICY, "return v >= 1 && v <= 65535", "return true")],
}


DECISION_GRANT = "odin/agentpolicy/decision_grant.odin"
DECISION_BINDING = "odin/agentpolicy/decision.odin"
DECISION_MUTANTS = {
    "decision-digest": (DECISION_BINDING, "issued.digest == requested.digest &&", ""),
    "decision-generation": (DECISION_BINDING,
                            "issued.ticket.attempt.generation == requested.ticket.attempt.generation &&", ""),
    "decision-suffix": (DECISION_BINDING, " || d.target[len(d.base):] != suffix", ""),
    "decision-refusal": (DECISION_GRANT, "verdict := facts.failure",
                         "verdict := .None if facts.failure == .Refused else facts.failure"),
    "decision-clock": (DECISION_GRANT, "cause := decision_sample(run, g, ticket, now, external)",
                       "cause := decision_sample(run, g, ticket, g.route.request.binding.start_ms + 2, external)"),
    "decision-spend": (DECISION_GRANT, "if !decision_owned(run, g, ticket) || (run.phase != .Running",
                       "if run != nil && run.phase == .Done { return true }\n if !decision_owned(run, g, ticket) || (run.phase != .Running"),
}
DECISION_OBSERVATIONS = {
    "decision-digest": ("bad_digest", "accepted"),
    "decision-generation": ("bad_generation", "accepted"),
    "decision-suffix": ("bad_suffix", "accepted"),
    "decision-refusal": ("refused_return", "published"),
    "decision-clock": ("expire_commit", "cause"),
    "decision-spend": ("finish", "accepted"),
}


def replay_decision(binary, path, log):
    states = json.loads(path.read_text())["states"]
    done = run([str(binary)], log, stdin="".join(f"decision {row['op']}\n" for row in states))
    lines = done.stdout.splitlines()
    need(done.returncode == 0 and len(lines) == len(states),
         f"{path.name}: decision replay failed, see {log}")
    mismatches = set()
    for row, line in zip(states, lines):
        want = {key: num(value) for key, value in row["s"].items()}
        got = json.loads(line)
        mismatches.update((row["op"], key) for key, value in want.items() if got.get(key) != value)
    return mismatches


def check_decisions(work, binary, faults):
    directed = traces_of(work, "decision-directed", ["test", DECISION_MODEL, "--backend", "rust",
        "--match", "_run$", "--seed", str(SEEDS[0]),
        "--out-itf", str(work / "decision-directed/{test}-{seq}.itf.json")])
    named = set(re.findall(r"(?m)^\s*run\s+(\w+_run)\s*=", (ROOT / DECISION_MODEL).read_text()))
    need(named <= {p.name.rsplit("-", 1)[0] for p in directed}, "missing directed decision witness")
    seeded = []
    for seed in SEEDS:
        label = f"decision-{seed}"
        seeded += traces_of(work, label, ["run", DECISION_MODEL, "--backend", "rust",
            "--init", "init", "--step", "step", "--invariant", "safe", "--max-samples", "100",
            "--max-steps", "35", "--seed", str(seed), "--n-traces", "100",
            "--out-itf", str(work / label / "{seq}.itf.json")])
    for path in directed + seeded:
        bad = replay_decision(binary, path, work / f"typed-{path.stem}.log")
        need(not bad, f"{path.name}: {sorted(bad)}")
    for name, edit in DECISION_MUTANTS.items() if faults else ():
        base = mutate(work, name, [edit])
        mbin, built = build(work, f"mut-{name}-bin", base / "tests/http_turns/replay")
        need(built, f"mutant {name} did not build")
        failures = set()
        for path in directed:
            failures.update(replay_decision(mbin, path, work / f"mut-{name}-{path.stem}.log"))
        need(DECISION_OBSERVATIONS[name] in failures, f"mutant {name} missed its intended observation: {failures}")
    if faults:
        for path in directed:
            need(not replay_decision(binary, path, work / f"restored-{path.stem}.log"), "restored decision replay diverged")
        print(f"Typed decision replay passed: {len(directed)} directed and {len(seeded)} seeded traces, "
              f"{len(DECISION_MUTANTS)} mutants killed")
    else:
        print(f"Typed decision replay passed: {len(directed)} directed and {len(seeded)} seeded traces")


def main():
    faults = fault_controls.wanted("verify:http-turns", [
        *((f"{name} edit {index}", file, old)
          for name, edits in MUTANTS.items() for index, (file, old, _) in enumerate(edits, 1)),
        *((name, file, old) for name, (file, old, _) in DECISION_MUTANTS.items()),
    ])
    work = Path(os.environ["RAVEN_RUN_DIR"])
    print(f"Logs: {work}", flush=True)
    binary, ok = build(work, "http-turns-replay", ROOT / "tests/http_turns/replay")
    need(ok, "replay build failed")
    env = os.environ.copy()
    directed = traces_of(work, "directed", ["test", MODEL, "--backend", "rust", "--match", "_run$",
                                            "--seed", str(SEEDS[0]),
                                            "--out-itf", str(work / "directed/{test}-{seq}.itf.json")])
    named = set(re.findall(r"(?m)^\s*run\s+(\w+_run)\s*=", (ROOT / MODEL).read_text()))
    got = {p.name.rsplit("-", 1)[0] for p in directed}
    need(named <= got, f"directed witnesses without traces: {sorted(named - got)}")
    seeded = []
    for seed in SEEDS:
        seeded += traces_of(work, f"seed-{seed}", ["run", MODEL, "--backend", "rust", "--init", "init", "--step", "step",
                                                   "--invariant", "safe", "--max-samples", "200",
                                                   "--max-steps", "40", "--seed", str(seed), "--n-traces", "200",
                                                   "--out-itf", str(work / f"seed-{seed}/{{seq}}.itf.json")])
    cover = {"phases": set(), "faults": set(), "settles": set(), "verdicts": set()}
    for path in directed + seeded:
        bad = replay(binary, path, work / f"replay-{path.stem}.log", cover)
        need(not bad, f"{path.name}: {bad[:3]}")
    need(cover["phases"] >= PHASES, f"phases seen {sorted(cover['phases'])}")
    need(cover["faults"] >= FAULTS, f"faults seen {sorted(cover['faults'])}")
    need(any(a != b for a, b in cover["settles"]), "no settle rewrite covered")
    need({"ok", "provider_mismatch", "model_mismatch", "model_invalid", "endpoint_mismatch",
          "endpoint_invalid", "public_unavailable", "unknown_provider"} <= cover["verdicts"],
         f"verdicts seen {sorted(cover['verdicts'])}")

    # Tamper control: a changed expectation must be reported as a mismatch.
    sample = next(p for p in directed if p.name.startswith("success_run-"))
    data = json.loads(sample.read_text())
    last = copy.deepcopy(data)
    last["states"][-1]["s"]["emits"] = {"#bigint": "99"}
    tampered = work / "tamper.itf.json"
    tampered.write_text(json.dumps(last))
    bad = replay(binary, tampered, work / "tamper.log")
    need(any("field emits" in b for b in bad), "tampered trace was not refused at emits")

    # Mutants. Every one must diverge from the model on some directed or seeded trace.
    survivors = []
    for name, edits in MUTANTS.items() if faults else ():
        base = mutate(work, name, edits)
        mbin, built = build(work, f"mut-{name}-bin", base / "tests/http_turns/replay")
        need(built, f"mutant {name} did not build, see mut-{name}-bin-build.log")
        diverged = any(replay(mbin, p, work / f"mut-{name}-{p.stem}.log") for p in directed + seeded)
        if not diverged:
            survivors.append(name)
    need(not survivors, f"surviving mutants: {survivors}")
    check_decisions(work, binary, faults)
    if faults:
        print(f"HTTP turn replay passed: {len(directed)} directed and {len(seeded)} seeded traces, {len(MUTANTS)} mutants killed")
    else:
        print(f"HTTP turn replay passed: {len(directed)} directed and {len(seeded)} seeded traces")


if __name__ == "__main__":
    main()
