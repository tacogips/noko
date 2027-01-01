"""Gate 4 and 5 of docs/migration/noko-catalog-admission.md.

usage: proof_check.py            (inside `raven builds run`, RAVEN_RUN_DIR set)

Runs, in order, each as a foreground process with a real exit status and a log
under the private run directory:
  1. package boundary of the external replay,
  2. the Lean proof odin/catalog/proofs/CatalogAdmission.lean with the Raven
     axiom audit and a placeholder scan,
  3. the Quint model odin/catalog/admission.qnt, its seeded directed traces and
     a check of every deterministic witness in those ITF traces,
  4. the external production replay, built checked and optimized, over every
     directed trace and over the seeded random run,
  5. targeted mutants of the replay decisions and tampered traces, which must
     diverge.
Nothing is written under the checkout. A failing real replay keeps its trace
and seed in the run directory. Minimize it and check the minimized trace in
under tests/catalog_admission before closing the failure.
"""
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "catalog" / "admission.qnt"
LEAN = ROOT / "odin" / "catalog" / "proofs" / "CatalogAdmission.lean"
REPLAY = ROOT / "tests" / "catalog_admission" / "replay"
RAVEN = ROOT / ".raven" / "raven"
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
SEED = "12345"
WANT = {"admission_run", "instance_run", "dependency_run", "launch_run", "review_run", "refusal_run"}
# Mutant name -> the directed trace it must break.
MUTANTS = {
    "leak_grant": "launch_run",
    "infer_dependency": "dependency_run",
    "drop_binding": "instance_run",
    "ignore_instance": "instance_run",
    "no_reviewer": "admission_run",
}
LEAN_THEOREMS = (
    "definition_ops_never_issue", "issue_implies_execution_route", "issue_needs_admission_and_grant",
    "reviewer_issue_needs_guarded_review", "ordinary_run_denies_reviewer", "run_without_grant_denies_agents",
    "definition_admits_agent_syntax", "ok_needs_exact_inputs", "changed_instance_conflicts",
    "refusal_keeps_state", "reads_never_write", "grant_does_not_carry", "witness_definition_admits_reviewer_gate",
    "witness_granted_run_issues", "witness_denied_launch", "witness_denied_dependency", "witness_changed_instance",
    "witness_accepted_review", "witness_ordinary_reviewer_denied",
)

failures = 0
checked = 0
log_index = 0


def note(ok, label):
    global failures, checked
    checked += 1
    if not ok:
        failures += 1
    print(f"{'ok' if ok else 'FAIL'}: {label}", flush=True)
    return ok


def run(args, work, label, env=None, expect=0):
    """Run one foreground command, keep its complete log and return (code, text)."""
    global log_index
    log_index += 1
    log = work / "logs" / f"{log_index:02d}-{label}.log"
    merged = dict(os.environ)
    merged.update(env or {})
    proc = subprocess.run([str(a) for a in args], cwd=ROOT, env=merged, capture_output=True, text=True, timeout=1800)
    text = proc.stdout + proc.stderr
    log.write_text(text)
    print(f"[{label}] exit={proc.returncode} log={log}", flush=True)
    if expect is not None and proc.returncode != expect:
        print(text[-4000:], flush=True)
    return proc.returncode, text


def num(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


def load(path):
    return json.loads(path.read_text())


def check_trace_independently(name, doc):
    """Checks of a trace that do not use the Quint invariants or the replay."""
    states = doc["states"]
    good = states[0]["inp"]["op"] == "init" and all({"s", "inp"} <= set(x) for x in states)
    for before, after in zip(states, states[1:]):
        a, b, op = before["s"], after["s"], after["inp"]["op"]
        commit = op in ("register", "update") and b["status"] == "ok"
        head = ("seq", "writes", "issues", "rev", "inst")
        same = all(num(a[k]) == num(b[k]) for k in head)
        if b["issued"]:
            good = good and op in ("run", "review") and after["inp"]["grant"] is True
            good = good and num(b["issues"]) == num(a["issues"]) + 1
        elif not commit:
            good = good and same
        if op in ("register", "update", "validate", "reopen"):
            good = good and not b["issued"]
        if commit:
            good = good and num(b["seq"]) == num(a["seq"]) + 1 and num(b["writes"]) == num(a["writes"]) + 1
    return note(good, f"independent trace check {name}")


def statuses(doc, op=None):
    return [x["s"]["status"] for x in doc["states"] if op is None or x["inp"]["op"] == op]


def check_witnesses(traces):
    docs = {n: load(p) for n, p in traces.items()}
    for name, doc in docs.items():
        check_trace_independently(name, doc)
    adm = docs["admission_run"]["states"]
    note(any(x["inp"]["op"] == "review" and x["s"]["status"] == "ok" and x["s"]["issued"] for x in adm),
         "witness accepted review issues")
    note(any(x["inp"]["op"] in ("reopen", "validate") and x["s"]["status"] == "ok" and not x["s"]["issued"]
             and x["inp"]["grant"] is True for x in adm), "witness reopen and validate never issue with a grant")
    note("role" in statuses(docs["admission_run"], "run"), "witness ordinary run denies reviewer")
    note(num(adm[1]["s"]["seq"]) == 1 and adm[1]["s"]["status"] == "ok", "witness positive admission")
    inst = docs["instance_run"]["states"]
    changed = [(a["s"], b["s"]) for a, b in zip(inst, inst[1:]) if b["inp"]["op"] == "update" and b["s"]["status"] == "ok"]
    note(bool(changed) and all(num(a["rev"]) == num(b["rev"]) and num(a["inst"]) != num(b["inst"]) for a, b in changed),
         "witness changed instance keeps the revision")
    note(statuses(docs["instance_run"])[-1] == "conflict", "witness stale instance conflicts")
    dep = statuses(docs["dependency_run"])
    note("dependency" in dep and "surplus" in dep, "witness denied dependency and surplus permission")
    launch = docs["launch_run"]["states"]
    note("agent" in statuses(docs["launch_run"], "run") and any(x["s"]["issued"] for x in launch),
         "witness denied launch then granted launch")
    note(all(not x["s"]["issued"] for x in launch if x["inp"]["op"] != "run"), "witness grant never issues outside run")
    rev = docs["review_run"]
    note({"grant", "shape"} <= set(statuses(rev)) and any(x["s"]["issued"] for x in rev["states"]),
         "witness review needs grant and shape")
    note({"missing", "binding"} <= set(statuses(docs["refusal_run"])), "witness refusals leave state unchanged")
    return docs


def lean_checks(work):
    text = LEAN.read_text()
    code = re.sub(r"--[^\n]*", "", text)
    note(re.search(r"\b(sorry|axiom|native_decide|unsafe|opaque|implemented_by|extern)\b|\bby\s+admit\b", code) is None,
         "lean has no placeholder, axiom or native evaluation")
    missing = [t for t in LEAN_THEOREMS if re.search(rf"\btheorem {t}\b", code) is None]
    note(not missing, f"lean theorem inventory complete {missing if missing else ''}")
    code_, out = run([RAVEN, "lean", "prove", LEAN], work, "lean-prove", env={"RAVEN_LEAN_SRC": str(ROOT)})
    note(code_ == 0, "lean proof checks")
    note("axiom audit ok" in out.lower(), "lean axiom audit reports ok")


def tamper(docs, traces, out, binary):
    """Each control corrupts exactly one expected observable or the shape."""
    def flip_last(name, fn):
        doc = json.loads(json.dumps(docs[name]))
        fn(doc["states"])
        return doc

    def last_status(states):
        states[-1]["s"]["status"] = "ok" if states[-1]["s"]["status"] != "ok" else "agent"

    def issues_up(states):
        states[-1]["s"]["issues"] = {"#bigint": str(num(states[-1]["s"]["issues"]) + 1)}

    def drop_issue(states):
        for x in states:
            if x["s"]["issued"]:
                x["s"]["issued"] = False

    def seq_up(states):
        states[-1]["s"]["seq"] = {"#bigint": str(num(states[-1]["s"]["seq"]) + 1)}

    def reuse_instance(states):
        first = next(x["s"]["inst"] for x in states if num(x["s"]["inst"]) != 0)
        states[-1]["s"]["inst"] = first

    def surplus(states):
        states[2]["inp"]["surplus"] = True

    def unknown(states):
        states[2]["inp"]["op"] = "frobnicate"

    controls = [
        ("status", "admission_run", last_status, "status"),
        ("issues", "launch_run", issues_up, "issues"),
        ("issued", "admission_run", drop_issue, "issued"),
        ("seq", "dependency_run", seq_up, "seq"),
        ("instance-identity", "instance_run", reuse_instance, "inst"),
        ("surplus-field", "admission_run", surplus, None),
        ("unknown-op", "admission_run", unknown, None),
    ]
    for label, name, fn, field in controls:
        path = out / f"tamper-{label}.itf.json"
        path.write_text(json.dumps(flip_last(name, fn)))
        proc = subprocess.run([str(binary), str(path)], capture_output=True, text=True, timeout=300)
        text = proc.stdout + proc.stderr
        good = proc.returncode == 1 and (field is None or f"field {field}" in text)
        note(good, f"tampered trace {label} rejected")
        if not good:
            print(text[-3000:])


def main():
    faults = fault_controls.wanted("verify:catalog-admission", fault_controls.defines(
        "ADMISSION_MUTANT", MUTANTS, "tests/catalog_admission/replay"))
    work_root = os.environ.get("RAVEN_RUN_DIR")
    if not work_root or not pathlib.Path(work_root).is_dir():
        sys.exit("RAVEN_RUN_DIR is required: run inside `raven builds run`")
    for needed in (RAVEN, MODEL, LEAN, REPLAY / "main.odin", DEPS):
        if not needed.exists():
            sys.exit(f"missing prerequisite {needed}")
    if shutil.which("quint") is None or shutil.which("odin") is None:
        sys.exit("pinned quint and odin are required on PATH")
    work = pathlib.Path(tempfile.mkdtemp(prefix="catalog-admission.", dir=work_root))
    (work / "logs").mkdir()
    traces_dir = work / "itf"
    traces_dir.mkdir()
    print(f"seed={SEED} work={work}", flush=True)

    code, _ = run([sys.executable, "-B", DEPS, "tests/catalog_admission/replay",
                   "--require", "odin/catalog", "--require", "odin/planhost", "--require", "odin/flowplan",
                   "--require", "odin/flowplan/local", "--forbid", "odin/cmd", "--forbid", "odin/runhost"], work, "deps")
    note(code == 0, "replay package imports only public production packages")

    lean_checks(work)

    code, _ = run([RAVEN, "quint", "check", MODEL], work, "quint-check")
    note(code == 0, "quint model checks")
    code, _ = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                   "--out-itf", f"{traces_dir}/{{test}}.itf.json"], work, "quint-test")
    note(code == 0, "quint directed witnesses pass")
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(traces_dir.glob("*_run.itf.json"))}
    note(set(traces) == WANT and all(p.stat().st_size > 0 for p in traces.values()), f"directed traces are exactly {sorted(WANT)}")
    if set(traces) != WANT:
        print(f"checked={checked} failures={failures}")
        sys.exit(1)
    docs = check_witnesses(traces)

    binaries = {}
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"replay-{mode}"
        code, _ = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"],
                      work, f"build-replay-{mode}")
        note(code == 0 and binary.exists(), f"external replay builds in {mode} mode")
        binaries[mode] = binary
    if failures:
        print(f"checked={checked} failures={failures}")
        sys.exit(1)

    for mode, binary in binaries.items():
        for name in sorted(WANT):
            proc = subprocess.run([str(binary), str(traces[name])], capture_output=True, text=True, timeout=600)
            ok = proc.returncode == 0 and "leaks=0 bad_frees=0" in proc.stdout
            note(ok, f"replay {mode} {name}")
            if not ok:
                kept = work / "failures"
                kept.mkdir(exist_ok=True)
                shutil.copy(traces[name], kept / f"{mode}-{name}.seed{SEED}.itf.json")
                print(proc.stdout + proc.stderr)

    # Seeded random traces through the same runner, decoded and compared per step.
    code, _ = run([RAVEN, "quint", "test", MODEL, "safe", "1000", "60", SEED], work, "random-replay",
                  env={"RAVEN_RUNNER": "tests/catalog_admission/replay"})
    note(code == 0, f"seeded random replay of safe over 1000 traces of 60 steps, seed {SEED}")

    tamper(docs, traces, work, binaries["none"])

    if faults:
        for mutant, target in MUTANTS.items():
            binary = work / f"replay-mutant-{mutant}"
            code, _ = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", "-o:none",
                           f"-define:ADMISSION_MUTANT={mutant}", f"-out:{binary}"], work, f"build-mutant-{mutant}")
            if not note(code == 0 and binary.exists(), f"mutant {mutant} builds"):
                continue
            proc = subprocess.run([str(binary), str(traces[target])], capture_output=True, text=True, timeout=600)
            text = proc.stdout + proc.stderr
            good = proc.returncode == 1 and "STATE_MISMATCH" in text and "status" in text
            note(good, f"mutant {mutant} diverges on {target}")
            if not good:
                print(text[-3000:])
            # The same mutant must not be a blanket failure: the baseline still passes.
            base = subprocess.run([str(binaries["none"]), str(traces[target])], capture_output=True, text=True, timeout=600)
            note(base.returncode == 0, f"baseline passes {target} beside mutant {mutant}")

    print(f"checked={checked} failures={failures} seed={SEED}")
    if failures:
        print(f"kept {work}")
        sys.exit(1)
    shutil.rmtree(work)


main()
