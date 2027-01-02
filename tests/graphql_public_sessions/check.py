#!/usr/bin/env python3
"""Gate for the public GraphQL session reads and child rollup.

Run by `verify:graphql-public-sessions` through `.raven/raven builds run` so
RAVEN_RUN_DIR names private scratch, with TMPDIR set to a private run
directory. Stages: package boundaries, Lean with failing negative controls,
Quint witnesses and invariant, production replay with filter and truncation
mutants, counted native tests in debug and speed and process acceptance
against debug and speed noko binaries.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = "odin/publicsessions"
MODEL = f"{PKG}/public_sessions.qnt"
PROOF = f"{PKG}/proofs/PublicSessions.lean"
CLI = "tests/graphql_public_sessions/cli.py"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# One compiler thread, as the other noko builds use. The threaded compiler can
# die on a large package before it prints anything.
SERIAL = "-thread-count:1"
# Each control removes one required premise, so the proof must stop compiling.
# A removed hypothesis is also replaced where it is used, by an attempt to prove
# it, so the failure is the missing fact and not an unknown name.
CONTROLS = {
    "positive-limit": [("(cs : List Candidate) (positive : 0 < limit) :", "(cs : List Candidate) :"),
                       ("by simp [start], positive⟩", "by simp [start], by omega⟩")],
    "revisit-guard": [("  if c.id ∈ s.visited then s\n  else if", "  if false then s\n  else if")],
    "unknown-text": [("(h : text ∉ table.map Prod.fst) :", ":"),
                     ("lookup_absent text table h\n", "lookup_absent text table (by simp [table])\n")],
}
# mutant, witness that must diverge, field the mismatch must name
MUTANTS = [("filter", "pausedFilterTest", "matched"), ("truncation", "capCutTest", "visitOrder")]
WITNESSES = ["pausedFilterTest", "nonterminalFilterTest", "unknownStatusTest", "treeTest", "cycleTest",
             "capCutTest", "zeroLimitTest"]
# package path -> (package name, test name filter, tests)
TESTS = {
    PKG: ("publicsessions", None, [
        "lifecycle_follows_cause_revision_and_wait", "filters_accept_only_the_legacy_spellings",
        "selection_filters_orders_and_cuts", "trail_tracks_replacement_wait_and_terminal_attempts",
        "root_resolution_refuses_cycles_gaps_and_depth", "rollup_orders_children_and_cuts_cycles_and_caps",
        "rollup_limit_1000_and_1001"]),
    "odin/runhost": ("runhost", "session_public_", [
        "session_public_read_projects_confirmed_runs", "session_public_list_observes_created_and_running_runs",
        "session_public_list_filters_and_tree_of_a_root_run",
        "session_public_tree_limits_two_and_three"]),
    "odin/workview": ("workview", "public_", [
        "public_children_break_ties_by_update_then_public_identifier",
        "public_select_orders_all_by_identifier_and_children_by_placement",
        "public_whole_reads_order_by_public_identifier",
        "public_whole_selection_orders_by_public_identifier", "public_time_is_rfc3339_utc"]),
    "odin/cmd/noko": ("main", "web_sessions_", [
        "web_sessions_filters_by_the_legacy_grammar_before_any_read",
        "web_sessions_project_the_confirmed_snapshot_and_progress", "web_sessions_roll_up_children_in_one_slot",
        "web_sessions_keep_health_refusal_and_list_bounds",
        "web_sessions_descendant_wire_policy"]),
}


def main():
    faults = fault_controls.wanted("verify:graphql-public-sessions", [
        *fault_controls.defines("PUBLIC_SESSIONS_MUTANT", (name for name, *_ in MUTANTS), f"{PKG}/replay"),
        *((f"Lean {name} edit {index}", PROOF, old)
          for name, edits in CONTROLS.items() for index, (old, _) in enumerate(edits, 1)),
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="publicsessions.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="graphql-public-sessions-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = [0]

    def run(label, command, fails=False, timeout=1800, cwd=ROOT):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=cwd)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == 0)
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            print(text[-6000:])
            sys.exit(1)
        return text

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    deps("pure", PKG, require=["odin/sessiondirectory"],
         forbid=["odin/runhost", "odin/runstore", "odin/runstate", "odin/cmd", "odin/webdispatch", "odin/webhost",
                 "vendor/odin-graphql", "vendor/hako"])
    deps("replay", f"{PKG}/replay", require=[PKG, "vendor/raven/quint-odin"],
         forbid=["odin/runhost", "odin/runstore", "odin/cmd"])
    deps("runhost", "odin/runhost", require=[PKG], forbid=["odin/cmd", "vendor/odin-graphql"])
    deps("cmd", "odin/cmd/noko", require=[PKG, "odin/runhost", "odin/webdispatch"])

    proof = (ROOT / PROOF).read_text()
    code = re.sub(r"/-.*?-/|--[^\n]*", "", proof.replace("#print axioms", ""), flags=re.S)
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", code):
            sys.exit(f"proof mentions {hole}")
    run("lean", [".raven/raven", "lean", "prove", PROOF])
    for name, edits in CONTROLS.items() if faults else ():
        changed = proof
        for old, new in edits:
            if changed.count(old) != 1:
                sys.exit(f"control {name} no longer names one premise")
            changed = changed.replace(old, new)
        control = logs / f"Control_{name.replace('-', '_')}.lean"
        control.write_text(changed)
        output = run(f"lean-control-{name}", [".raven/raven", "lean", "prove", control], fails=True)
        if "error" not in output or "unknown identifier" in output.lower():
            sys.exit(f"control {name} failed without a proof error")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=public_sessions", "--match=Test$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=public_sessions", "--invariant=inv", "--max-samples=1000",
                            "--max-steps=14", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}.itf.json" for name in WITNESSES]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    random = work / "random"
    random.mkdir()
    run("quint-random", ["quint", "run", MODEL, "--main=public_sessions", "--max-samples=50", "--n-traces=50",
                         "--max-steps=14", "--seed=12345", "--backend", "rust", "--verbosity=1",
                         "--out-itf", f"{random}/random-{{seq}}.itf.json"])

    replay = work / "replay"
    run("replay-build", ["odin", "build", f"{PKG}/replay", *check_modes.plain(), SERIAL, "-vet", "-vet-packages:main,publicsessions",
                         f"-out:{replay}"])
    sampled = sorted(random.glob("*.itf.json"))
    if not sampled:
        sys.exit("no random traces")
    for trace in [*witnesses, *sampled]:
        run(f"replay-{trace.name.split('.')[0]}", [replay, trace])
    for mutant, witness, field in MUTANTS if faults else ():
        exe = work / f"replay-{mutant}"
        run(f"mutant-build-{mutant}", ["odin", "build", f"{PKG}/replay", *check_modes.plain(), SERIAL,
                                       f"-define:PUBLIC_SESSIONS_MUTANT={mutant}", f"-out:{exe}"])
        output = run(f"mutant-{mutant}", [exe, traces / f"{witness}.itf.json"], fails=True)
        if "STATE_MISMATCH" not in output or field not in output:
            sys.exit(f"the {mutant} mutant did not diverge on {field}")

    for path, (package, prefix, names) in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / path).glob("*_test.odin"))
        declared = set(re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M))
        own = {name for name in declared if prefix is None or name.startswith(prefix)}
        if own != set(names):
            sys.exit(f"test list of {package} differs from its sources: {own ^ set(names)}")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            # runhost fixture stores live under .raven of the working directory.
            fixture = Path(tempfile.mkdtemp(prefix="fx.", dir=work))
            (fixture / ".raven").mkdir()
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", ROOT / path, SERIAL, "-vet", f"-vet-packages:{package}", option,
                        "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                        f"-define:ODIN_TEST_NAMES={qualified}", f"-out:{work}/{package}-{mode}"], cwd=fixture)
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", SERIAL, "-vet", "-vet-packages:main,runhost,publicsessions",
                             option, f"-out:{work}/{mode}/noko"])
        # The driver stops at a named durable point, for created and running runs.
        run(f"noko-driver-{mode}", ["odin", "build", "odin/cmd/noko", SERIAL, "-vet",
                                    "-vet-packages:main,runhost,publicsessions", option,
                                    "-define:RUNHOST_DRIVER=true", f"-out:{work}/{mode}/noko-driver"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", CLI, fixtures, *binaries]), end="")
    print("graphql-public-sessions gate ok; logs", logs)


if __name__ == "__main__":
    main()
