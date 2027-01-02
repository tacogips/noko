#!/usr/bin/env python3
"""Gate for odin/httpgrant: ITF replay of grant.qnt against production, with
independent mutation validation. Contract: tests/httpgrant/itf.md. Scope notes:
tests/httpgrant/replay.md.

Run: python -B tests/httpgrant/model_check.py
It re-executes itself through `.raven/raven builds run` when RAVEN_RUN_DIR is
not set, so all scratch lives in the Raven run directory. Evidence (complete
logs with exit status, ITF traces, results and a summary) stays under
.raven/httpgrant-check/. Nothing is skipped silently: a missing tool, witness,
anchor, result line or pin mismatch is a failure with a name.

Stages
  1  pins: quint and odin versions equal the mise.toml pins
  2  Quint check of the model
  3  Quint test of every witness run (83), ITF per run, exact run list
  4  witness shape: providers, every denial class with a passing control
  5  seeded Quint runs, fixed seeds, ITF per seed
  6  replay of all traces through production, debug and speed builds. Both
     builds must give the same bytes. Per seed coverage of st, res and branch.
  7  prefix minimization and replay of every baseline failure
  8  mutants, one at a time, in a private copy of the package tree: pristine
     copy passes, the mutant diverges at the intended step, the restored copy
     is byte identical and gives the baseline result again
  9  public API consumer in both modes

Mutation reads the production sources and edits only the private copies.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "httpgrant"
MODEL = PKG / "grant.qnt"
CONSUMER = ROOT / "tests" / "httpgrant" / "consumer"
EVIDENCE_ROOT = ROOT / ".raven" / "httpgrant-check"

DIRECTED_SEED = 12345
SEEDS = (12345, 20260101, 7)
SEED_TRACES = 20
SEED_STEPS = 30
SEED_SAMPLES = 100
REPLAY_TEST = "httpgrant.replay_itf_traces"
MODES = check_modes.select({"debug": ["-o:none", "-debug"], "speed": ["-o:speed"]})
OKS = {"ok", "settled", "crashed"}
BRANCHES = {"success", "status_429", "lost_response", "redeem_fail", "invalid_usage", "malformed_result",
            "cancel_before_send", "cancel_mid_stream", "crash_before_send", "crash_after_send"}

# deny_issue_<name>_run and deny_dispatch_<name>_run: the model class that each
# denial witness must contain. The replay checks the class against the input.
ISSUE_DENIALS = {
    "workspace": "workspace", "policy": "policy", "launcher": "launcher", "permission": "permission",
    "broker": "broker", "probe": "probe", "clock": "clock", "handle": "handle", "lease": "lease",
    "model": "model", "endpoint": "endpoint", "generation": "generation", "revoked": "revoked",
    "lease_end_equal": "lease_end", "run_end_equal": "run_end", "clock_max": "run_end",
    "result_cap": "result_cap", "result_raw": "result_cap", "stream_ratio": "stream_ratio",
    "stream_cap": "stream_cap", "deadline_zero": "deadline", "deadline_cap": "deadline",
    "local_provider": "transport", "bad_serial": "identity", "bad_generation": "identity",
    "clock_back": "clock_back",
}
DISPATCH_DENIALS = {
    "workspace": "workspace", "policy": "policy", "launcher": "launcher", "permission": "permission",
    "broker": "broker", "probe": "probe", "clock": "clock", "handle": "handle", "lease": "lease",
    "model": "model", "endpoint": "endpoint", "generation": "generation", "revoked": "revoked",
    "lease_end_equal": "lease_end", "route_changed": "route", "local_provider": "transport",
    "bad_serial": "identity", "clock_back": "clock_back", "old_owner": "epoch", "missing": "missing",
    "budget": "budget",
}
PROVIDER_RUNS = {"cursor_api": "cursor-api", "openai": "openai", "anthropic": "anthropic",
                 "gemini": "gemini", "openrouter": "openrouter"}


def expected_witnesses():
    names = [f"success_{p}_run" for p in PROVIDER_RUNS]
    names += ["success_no_usage_run", "two_keys_run",
              "competing_issue_run", "serial_reuse_run", "competing_after_charge_run",
              "uncertain_restart_run", "restart_before_send_run", "restart_after_issue_run",
              "restart_after_settle_run", "commit_loss_run",
              "failure_status_run", "failure_lost_response_run", "failure_redeem_run",
              "failure_invalid_usage_run", "failure_malformed_result_run",
              "failure_cancel_before_send_run", "failure_cancel_mid_stream_run",
              "failure_stop_after_result_run",
              "revoke_before_dispatch_run", "cancel_before_dispatch_run", "terminate_run",
              "revoke_probe_run", "expire_equal_run", "expire_before_run", "preflight_refused_run",
              "stop_no_effect_run", "adopt_run",
              "cancel_then_revoke_run", "cancel_then_terminate_run", "cancel_then_revoke_pre_run", "revoked_probe_used_key_run",
              "revoked_probe_fenced_key_run", "revoked_probe_issued_key_run", "provider_changed_run",
              "clamp_run", "clamp_cap_run", "wide_run"]
    names += [f"deny_issue_{n}_run" for n in ISSUE_DENIALS]
    names += [f"deny_dispatch_{n}_run" for n in DISPATCH_DENIALS]
    return names


# One production defect per mutant, applied to a private copy. Each lists the
# witness and the step label where the replay must diverge. A mutant whose anchor
# is not present exactly once is a failure of the gate, never a skip.
MUTANTS = [
    {"name": "workspace_permission_dropped", "package": "agentpolicy", "file": "admission.odin",
     "old": "|| !permit_matches(w.http, r.endpoint) { return {}, .Denied }",
     "new": "{ return {}, .Denied }",
     "expect": [("deny_issue_permission_run", "deny"), ("deny_dispatch_permission_run", "deny")]},
    {"name": "endpoint_changed", "package": "httpgrant", "file": "issue.odin",
     "old": "|| lease.endpoint != req.endpoint {", "new": "{",
     "expect": [("deny_issue_endpoint_run", "deny"), ("deny_dispatch_endpoint_run", "deny")]},
    {"name": "generation_changed", "package": "httpgrant", "file": "issue.odin",
     "old": "lease.identity != id || ", "new": "",
     "expect": [("deny_issue_generation_run", "deny"), ("deny_dispatch_generation_run", "deny")]},
    {"name": "lease_expiry_equality_allowed", "package": "httpgrant", "file": "issue.odin",
     "old": "if lease.end_ms <= now {", "new": "if lease.end_ms < now {",
     "expect": [("deny_issue_lease_end_equal_run", "deny"), ("deny_dispatch_lease_end_equal_run", "deny")]},
    {"name": "run_end_equality_allowed", "package": "httpgrant", "file": "issue.odin",
     "old": "if !ok || now >= l.run_end_ms {", "new": "if !ok || now > l.run_end_ms {",
     "expect": [("deny_issue_run_end_equal_run", "deny")]},
    {"name": "budget_equality_allowed", "package": "httpgrant", "file": "dispatch.odin",
     "old": "if now < e.start_ms || now >= e.end_ms {", "new": "if now < e.start_ms || now > e.end_ms {",
     "expect": [("deny_dispatch_budget_run", "equal")]},
    {"name": "double_issue", "package": "httpgrant", "file": "issue.odin",
     "old": "if existing := find(l, key_of(id)); existing != nil {",
     "new": "if existing := find(l, key_of(id)); false && existing != nil {",
     "expect": [("competing_issue_run", "second")]},
    {"name": "uncertainty_cleared", "package": "httpgrant", "file": "dispatch.odin",
     "old": "out.uncertain = facts.unknown_outcome", "new": "out.uncertain = false",
     "expect": [("failure_lost_response_run", "d")]},
    {"name": "retry_on_reopen", "package": "httpgrant", "file": "ledger.odin",
     "old": "e.outcome = {charged = true, unresolved = true, uncertain = true}\n\tl.count += 1",
     "new": "e.outcome = {charged = true, unresolved = true, uncertain = true}",
     "expect": [("uncertain_restart_run", "restart"), ("restart_after_settle_run", "restart")]},
    {"name": "publish_after_stop", "package": "httpgrant", "file": "dispatch.odin",
     "old": "\t_ = live_ok(&ctx.live)\n\n\tfacts: policy.Finish_Facts",
     "new": "\n\tfacts: policy.Finish_Facts",
     "expect": [("failure_stop_after_result_run", "d")]},
]


class Gate:
    def __init__(self, scratch, evidence):
        self.scratch = Path(scratch)
        self.evidence = Path(evidence)
        self.failures = []
        self.steps = []
        env = dict(os.environ)
        env.update(TMPDIR=str(self.scratch), TMP=str(self.scratch), TEMP=str(self.scratch))
        self.env = env
        self.prefix = ["mise", "exec", "--"] if shutil.which("mise") else []
        self.counter = 0

    def note(self, ok, label):
        if not ok:
            self.failures.append(label)
            print("FAIL:", label, flush=True)
        return ok

    def run(self, name, args, extra_env=None, cwd=None, timeout=1800, tools=True):
        """Runs one real command. The log keeps the command, the output and the exit status."""
        self.counter += 1
        argv = [str(a) for a in args]
        if tools:
            argv = self.prefix + argv
        log = self.evidence / f"{self.counter:03d}-{name}.log"
        env = dict(self.env, **(extra_env or {}))
        try:
            result = subprocess.run(argv, env=env, cwd=str(cwd or ROOT), stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, timeout=timeout)
            code, out = result.returncode, result.stdout
        except subprocess.TimeoutExpired as error:
            code, out = 124, (error.stdout or "") if isinstance(error.stdout, str) else ""
        log.write_text("$ " + " ".join(argv) + "\n" + out + f"\nexit {code}\n")
        self.steps.append({"name": name, "exit": code, "log": str(log.relative_to(ROOT))})
        print(f"{name} exit {code} log {log.relative_to(ROOT)}", flush=True)
        return code, out


def value(v):
    if isinstance(v, dict) and set(v) == {"#bigint"}:
        return int(v["#bigint"])
    if isinstance(v, dict):
        return {k: value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [value(x) for x in v]
    return v


def load_itf(path):
    data = json.loads(Path(path).read_text())
    states = data.get("states")
    if not isinstance(states, list) or not states:
        raise ValueError("no states")
    if set(data.get("vars", [])) != {"led", "obs"}:
        raise ValueError(f"unexpected variables {data.get('vars')}")
    for state in states:
        if "led" not in state or "obs" not in state:
            raise ValueError("a state without led or obs")
    if value(states[0])["obs"]["kind"] != "init":
        raise ValueError("the first state is not init")
    return data


def pins():
    text = (ROOT / "mise.toml").read_text()
    odin = re.search(r'^odin = "([^"]+)"', text, re.M)
    return (pinned_quint_version(ROOT), odin.group(1) if odin else None)


def parse_results(text):
    """TRACE lines and the SUMMARY of one replay result file."""
    traces, summary = {}, None
    for line in text.splitlines():
        if line.startswith("SUMMARY "):
            summary = dict(re.findall(r"(\w+)=(\d+)", line))
            continue
        m = re.match(r"^TRACE (\S+) steps=(\d+) status=(PASS|FAIL)(.*)$", line)
        if not m:
            raise ValueError(f"unreadable result line {line!r}")
        name, steps, status, rest = m.group(1), int(m.group(2)), m.group(3), m.group(4)
        rec = {"steps": steps, "status": status}
        if status == "FAIL":
            f = re.match(r" step=(\d+) kind=(\S+) label=(\S*) field=(\S+) detail=(.*)$", rest)
            if not f:
                raise ValueError(f"unreadable failure line {line!r}")
            rec.update(step=int(f.group(1)), kind=f.group(2), label=f.group(3), field=f.group(4), detail=f.group(5))
        else:
            rec["published"] = " published=true" in rest
            rec["fenced"] = " fenced=true" in rest
            rec["cover"] = {k: v for k, v in re.findall(r" ((?:st|res|branch)\d)=(\S*)", rest)}
        traces[name] = rec
    return traces, summary


def replay(gate, label, binary_dir, mode, listing, out, package=PKG, extra=()):
    """Builds and runs the replay test of one package copy. Returns (exit, parsed results or None)."""
    out.unlink(missing_ok=True)
    args = ["odin", "test", package, "-vet", *MODES[mode], f"-define:ODIN_TEST_NAMES={REPLAY_TEST}",
            "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            f"-out:{binary_dir}/{label}", *extra]
    code, _ = gate.run(label, args, {"HTTPGRANT_REPLAY_LIST": str(listing), "HTTPGRANT_REPLAY_OUT": str(out)})
    if not out.exists():
        gate.note(False, f"{label}: no result file was written (exit {code})")
        return code, None, None
    text = out.read_text()
    try:
        traces, summary = parse_results(text)
    except ValueError as error:
        gate.note(False, f"{label}: {error}")
        return code, None, text
    listed = [Path(p).name[:-len(".itf.json")] for p in listing.read_text().splitlines() if p.strip()]
    ok = summary is not None and int(summary.get("traces", -1)) == len(listed) and set(traces) == set(listed)
    gate.note(ok, f"{label}: result file covers the {len(listed)} listed traces")
    failing = [n for n, r in traces.items() if r["status"] == "FAIL"]
    gate.note((code == 0) == (not failing and ok), f"{label}: exit {code} agrees with {len(failing)} failing traces")
    return code, traces, text


def main():
    faults = fault_controls.wanted("verify:workflow-http", [
        (row["name"], ROOT / "odin" / row["package"] / row["file"], row["old"]) for row in MUTANTS
    ])
    os.chdir(ROOT)
    if not os.environ.get("RAVEN_RUN_DIR"):
        os.execv(".raven/raven", [".raven/raven", "builds", "run", "--", sys.executable, "-B", str(Path(__file__).resolve())])
    EVIDENCE_ROOT.mkdir(parents=True, exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="run.", dir=EVIDENCE_ROOT))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    with tempfile.TemporaryDirectory(prefix="httpgrant.", dir=os.environ["RAVEN_RUN_DIR"]) as scratch:
        gate = Gate(scratch, evidence)
        summary = {"seeds": list(SEEDS), "directed_seed": DIRECTED_SEED}
        try:
            stages(gate, Path(scratch), evidence, summary, faults)
        finally:
            summary["steps"] = gate.steps
            summary["failures"] = gate.failures
            (evidence / "summary.json").write_text(json.dumps(summary, indent=1, sort_keys=True))
    print("summary", (evidence / "summary.json").relative_to(ROOT))
    if gate.failures:
        print(f"{len(gate.failures)} failures")
        return 1
    print("httpgrant model check passed")
    return 0


def stages(gate, scratch, evidence, summary, faults):
    work = scratch / "work"
    work.mkdir()
    bins = scratch / "bin"
    bins.mkdir()

    # 1. Pins.
    want_quint, want_odin = pins()
    gate.note(want_odin is not None, "mise.toml pins quint and odin")
    code, out = gate.run("quint-version", ["quint", "--version"])
    gate.note(code == 0 and out.strip() == want_quint, "quint matches the mise.toml pin")
    code, out = gate.run("odin-version", ["odin", "version"])
    gate.note(code == 0 and want_odin is not None and want_odin in out, f"odin matches the pin {want_odin}")
    gate.note((ROOT / ".raven" / "raven").exists(), ".raven/raven is built")

    # 2. Model check.
    code, _ = gate.run("quint-check", [ROOT / ".raven" / "raven", "quint", "check", MODEL])
    gate.note(code == 0, "raven quint check of grant.qnt")

    # 3. Witnesses.
    expected = expected_witnesses()
    gate.note(len(expected) == 89 and len(set(expected)) == 89, "the expected witness list has 89 names")
    declared = re.findall(r"^\s*run\s+(\w+)\s*=", MODEL.read_text(), re.M)
    gate.note(set(declared) == set(expected) and len(declared) == len(set(declared)),
              f"model runs equal the expected list (missing {sorted(set(expected) - set(declared))}, extra {sorted(set(declared) - set(expected))})")
    directed = evidence / "directed"
    directed.mkdir()
    code, out = gate.run("quint-witnesses", ["quint", "test", MODEL, "--main", "Grant", "--backend", "rust",
                                             "--match", "_run$", f"--seed={DIRECTED_SEED}",
                                             "--out-itf", str(directed / "{test}.itf.json")])
    passing = re.search(r"(\d+) passing", out)
    gate.note(code == 0 and passing is not None and int(passing.group(1)) == len(expected) and "failing" not in out,
              f"quint passes all {len(expected)} witnesses")
    traces = {}
    for name in expected:
        path = directed / f"{name}.itf.json"
        try:
            load_itf(path)
            traces[name] = path
        except (OSError, ValueError, KeyError) as error:
            gate.note(False, f"witness {name} has no valid ITF trace: {error}")
    extra = {p.name for p in directed.glob("*.itf.json")} - {f"{n}.itf.json" for n in expected}
    gate.note(not extra, f"no unexpected trace files {sorted(extra)}")

    # 4. Shape of the witnesses.
    witness_shape(gate, traces)

    # 5. Seeded runs.
    seeded = {}
    for seed in SEEDS:
        sdir = evidence / f"seed-{seed}"
        sdir.mkdir()
        code, out = gate.run(f"quint-seed-{seed}", [
            "quint", "run", MODEL, "--main", "Grant", "--backend", "rust", "--invariant", "safe",
            "--max-steps", str(SEED_STEPS), "--max-samples", str(SEED_SAMPLES), "--n-traces", str(SEED_TRACES),
            "--seed", str(seed), "--out-itf", str(sdir / f"seed-{seed}-{{seq}}.itf.json")])
        gate.note(code == 0 and "[violation]" not in out, f"seed {seed}: no invariant violation")
        files = sorted(sdir.glob("*.itf.json"))
        gate.note(len(files) == SEED_TRACES, f"seed {seed}: {len(files)} of {SEED_TRACES} traces written")
        valid = []
        for path in files:
            try:
                load_itf(path)
                valid.append(path)
            except (OSError, ValueError, KeyError) as error:
                gate.note(False, f"seed {seed}: {path.name} is not a valid trace: {error}")
        seeded[seed] = valid

    # 6. Baseline replay against production.
    all_traces = [traces[n] for n in sorted(traces)] + [p for s in SEEDS for p in seeded[s]]
    listing = evidence / "traces.txt"
    listing.write_text("\n".join(str(p) for p in all_traces) + "\n")
    summary["traces"] = {"directed": len(traces), "seeded": {str(s): len(seeded[s]) for s in SEEDS}}
    results = {}
    texts = {}
    for mode in MODES:
        out_file = evidence / f"replay-{mode}.out"
        code, parsed, text = replay(gate, f"replay-{mode}", bins, mode, listing, out_file)
        results[mode], texts[mode] = parsed, text
    gate.note(texts["debug"] is not None, "the checked replay produced a result")
    if len(texts) > 1:
        gate.note(texts["debug"] == texts["speed"], "debug and speed replays give identical results")
    base = results["debug"]
    if base is not None:
        failing = sorted(n for n, r in base.items() if r["status"] == "FAIL")
        gate.note(not failing, f"baseline replay: {len(failing)} traces diverge from production: {failing[:8]}")
        summary["baseline_failures"] = {n: {k: base[n][k] for k in ("step", "kind", "label", "field", "detail")} for n in failing}
        coverage(gate, base, seeded, evidence, summary)
        minimize(gate, base, traces, seeded, evidence, bins, summary)

    # 8. Mutants.
    if faults and base is not None:
        mutate(gate, base, listing, scratch, evidence, summary)

    # 9. Public consumer.
    for mode in MODES:
        binary = bins / f"consumer-{mode}"
        code, _ = gate.run(f"consumer-build-{mode}", ["odin", "build", CONSUMER, "-vet", *MODES[mode], f"-out:{binary}"])
        if gate.note(code == 0, f"consumer builds in {mode}"):
            code, out = gate.run(f"consumer-run-{mode}", [binary], tools=False)
            gate.note(code == 0 and re.search(r"httpgrant consumer matched \d+ checks", out) is not None, f"consumer runs in {mode}")


def witness_shape(gate, traces):
    for name, path in traces.items():
        rows = [value(s) for s in load_itf(path)["states"]]
        steps = [r["obs"] for r in rows if r["obs"]["kind"] in ("issue", "dispatch")]
        m = re.match(r"success_(\w+)_run$", name)
        if m and m.group(1) in PROVIDER_RUNS:
            gate.note(steps and all(s["inp"]["provider"] == PROVIDER_RUNS[m.group(1)] for s in steps),
                      f"{name}: every step uses provider {PROVIDER_RUNS[m.group(1)]}")
            gate.note(any(s["kind"] == "dispatch" and s["res"] == "settled" for s in steps), f"{name}: the provider run settles")
        m = re.match(r"deny_(issue|dispatch)_(\w+)_run$", name)
        if m:
            table = ISSUE_DENIALS if m.group(1) == "issue" else DISPATCH_DENIALS
            klass = table[m.group(2)]
            kinds = [s["deny"] for s in steps if s["kind"] == m.group(1)]
            gate.note(klass in kinds, f"{name}: has the denial class {klass} (saw {sorted(set(kinds))})")
            gate.note(any(s["res"] in OKS for s in steps if s["kind"] == m.group(1)), f"{name}: has a passing control")
            gate.note(all(s["res"] not in OKS for s in steps if s["deny"] != "none"), f"{name}: a denied step never succeeds")
    branches = set()
    for path in traces.values():
        for r in (value(s) for s in load_itf(path)["states"]):
            if r["obs"]["kind"] == "dispatch":
                branches.add(r["obs"]["inp"]["branch"])
    gate.note(branches >= BRANCHES, f"directed witnesses reach all ten branches (missing {sorted(BRANCHES - branches)})")
    reopens = sum(1 for s in load_itf(traces["uncertain_restart_run"])["states"] if value(s)["obs"]["kind"] == "reopen")
    gate.note(reopens == 2, "uncertain_restart_run reopens twice")


def coverage(gate, base, seeded, evidence, summary):
    """Per seed coverage of production states, results and branches, read from the replay."""
    cover = {}
    for seed in SEEDS:
        names = [p.name[:-len(".itf.json")] for p in seeded[seed]]
        sets = {}
        published = fenced = False
        for n in names:
            rec = base.get(n)
            if rec is None or rec["status"] != "PASS":
                continue
            published = published or rec["published"]
            fenced = fenced or rec["fenced"]
            for k, v in rec["cover"].items():
                sets.setdefault(k, set()).update(x for x in v.split("|") if x)
        cover[str(seed)] = {"published": published, "fenced": fenced, "traces": len(names),
                            "cover": {k: sorted(v) for k, v in sorted(sets.items())}}
        gate.note(published or fenced, f"seed {seed} reaches a published or a fenced key")
    summary["seed_coverage"] = cover
    (evidence / "seeded-coverage.json").write_text(json.dumps(cover, indent=1, sort_keys=True))


def minimize(gate, base, traces, seeded, evidence, bins, summary):
    """Failing prefix of every distinct baseline divergence, replayed again."""
    paths = {n: p for n, p in traces.items()}
    for seed in SEEDS:
        for p in seeded[seed]:
            paths[p.name[:-len(".itf.json")]] = p
    seen, chosen = set(), []
    for name in sorted(n for n, r in base.items() if r["status"] == "FAIL"):
        sig = (base[name]["field"], base[name]["label"], base[name]["kind"])
        if sig not in seen and name in paths:
            seen.add(sig)
            chosen.append(name)
    if not chosen:
        summary["minimized"] = {}
        return
    mdir = evidence / "minimized"
    mdir.mkdir()
    files = []
    for name in chosen:
        data = json.loads(paths[name].read_text())
        data["states"] = data["states"][: base[name]["step"] + 1]
        target = mdir / f"{name}.min.itf.json"
        target.write_text(json.dumps(data))
        files.append(target)
    listing = mdir / "traces.txt"
    listing.write_text("\n".join(str(f) for f in files) + "\n")
    out_file = mdir / "replay.out"
    _, parsed, _ = replay(gate, "replay-minimized", bins, "debug", listing, out_file)
    kept = {}
    for name in chosen:
        rec = None if parsed is None else parsed.get(f"{name}.min")
        same = rec is not None and rec["status"] == "FAIL" and all(rec[k] == base[name][k] for k in ("step", "label", "field"))
        gate.note(same, f"minimized trace of {name} fails at the same step and field")
        kept[name] = str(files[chosen.index(name)].relative_to(ROOT))
    # Check a failing prefix in under tests/httpgrant/regressions once the cause is reviewed.
    summary["minimized"] = kept


def private_tree(scratch, name, packages):
    """A tree where only the named packages are copies and everything else is linked read-only."""
    tree = scratch / "mutants" / name
    (tree / "odin").mkdir(parents=True)
    for entry in sorted((ROOT / "odin").iterdir()):
        if entry.name not in packages:
            (tree / "odin" / entry.name).symlink_to(entry)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    if (ROOT / "examples").exists():
        (tree / "examples").symlink_to(ROOT / "examples")
    for package in packages:
        shutil.copytree(ROOT / "odin" / package, tree / "odin" / package, symlinks=True)
    return tree


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def mutate(gate, base, listing, scratch, evidence, summary):
    report = {}
    for mutant in MUTANTS:
        name = mutant["name"]
        packages = sorted({"httpgrant", mutant["package"]})
        tree = private_tree(scratch, name, packages)
        target = tree / "odin" / mutant["package"] / mutant["file"]
        original = target.read_text()
        before = sha(target)
        out_dir = evidence / f"mutant-{name}"
        out_dir.mkdir()
        bins = scratch / "mutants" / f"{name}-bin"
        bins.mkdir()
        entry = {"expect": [list(e) for e in mutant["expect"]]}
        report[name] = entry

        # The pristine copy must reproduce the baseline.
        _, pristine, ptext = replay(gate, f"mutant-{name}-pristine", bins, "debug", listing, out_dir / "pristine.out",
                                    package=tree / "odin" / "httpgrant")
        gate.note(pristine is not None and pristine == base, f"{name}: the pristine copy equals the baseline")

        count = original.count(mutant["old"])
        if not gate.note(count == 1, f"{name}: anchor appears once in {mutant['package']}/{mutant['file']} (found {count})"):
            entry["status"] = "anchor"
            continue
        target.write_text(original.replace(mutant["old"], mutant["new"]))
        gate.note(sha(target) != before, f"{name}: the copy changed")
        _, mutated, _ = replay(gate, f"mutant-{name}", bins, "debug", listing, out_dir / "mutant.out",
                               package=tree / "odin" / "httpgrant")
        diverged = {}
        if mutated is not None:
            diverged = {n: r for n, r in mutated.items() if r["status"] == "FAIL" and base.get(n, {}).get("status") == "PASS"}
        entry["diverged"] = {n: {k: r[k] for k in ("step", "label", "field", "detail")} for n, r in sorted(diverged.items())}
        for trace, label in mutant["expect"]:
            rec = diverged.get(trace)
            ok = rec is not None and rec["label"] == label
            gate.note(ok, f"{name}: {trace} diverges at step label {label!r} (got {None if rec is None else rec['label']!r}"
                          f" field {None if rec is None else rec['field']!r}; baseline {base.get(trace, {}).get('status')})")

        target.write_text(original)
        gate.note(sha(target) == before, f"{name}: the restored copy is byte identical")
        _, restored, _ = replay(gate, f"mutant-{name}-restored", bins, "debug", listing, out_dir / "restored.out",
                                package=tree / "odin" / "httpgrant")
        gate.note(restored is not None and restored == base, f"{name}: the restored copy gives the baseline again")
        entry["status"] = "detected" if all(diverged.get(t, {}).get("label") == l for t, l in mutant["expect"]) else "survived"
    summary["mutants"] = report


if __name__ == "__main__":
    sys.exit(main())
