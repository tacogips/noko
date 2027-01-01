"""Gate for the R5 committed-workboard search (odin/retrieval).

Package boundaries, Lean proofs and a targeted Lean negative control, unit
tests in checked and speed modes with seeded defects, the independent
consumer on real private stores in debug and speed builds, static-SQLite
inspection, Quint checking and real Odin replay with baseline and targeted
controls. Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private
scratch. Evidence, complete logs and metrics stay under .raven."""
import atexit
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from local_quint import verify as verify_quint  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import transcripts  # noqa: E402
PKG = ROOT / "odin/retrieval"
TESTS = ROOT / "tests/retrieval"
HAKO = ROOT / "vendor/hako"
SEEDS = 20
STEPS = 30
CONTROLS = {
    # mutant: (unit test that must fail, replay field that must differ)
    "skip_grant": ("grant_change_blocks_publication", "status"),
    "publish_interrupted": ("interrupted_attempt_never_publishes", "status"),
    "skip_read": ("ungranted_task_is_never_visible", "live"),
}


def display_controls(run, exit_of_last, require, evidence):
    """Compile production helpers with exactly one changed mapping or bound."""
    shifted_start = ("return sp.start / CODE_BYTES, (sp.end - sp.start) / CODE_BYTES",
                     "decoded := sp.start / CODE_BYTES\n\t\t\tif decoded == 123 {decoded += 1}\n"
                     "\t\t\treturn decoded, (sp.end - sp.start) / CODE_BYTES")
    calc = "from := min(start - min(start, left), total - max_scalars)"
    shifted_window = (calc, calc + "\n\tif from > 0 && from < total - max_scalars {from += 1}")
    boundary = ("matched := min(length, max_scalars)\n\tleft := min(max_scalars / 4, max_scalars - matched)\n\t" + calc,
                "from := max(0, start - max_scalars / 4)\n\tif length > max_scalars {from = start}\n"
                "\tif from + max_scalars > total {from = total - max_scalars}")
    unit_name = "display_text_is_bounded_on_scalar_boundaries"
    for label, filename, patch, diagnostic in (
            ("decode-start", "session.odin", shifted_start, "exact literal scalar start 124 vs 123"),
            ("shift-window", "snippet.odin", shifted_window, "exact literal window bytes at start 123 length 1"),
            ("old-context", "snippet.odin", boundary, "exact literal window bytes at start 100 length 151")):
        root = evidence / label
        copy = root / "odin/retrieval"
        copy.mkdir(parents=True)
        (root / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        for sibling in PKG.parent.iterdir():
            if sibling.is_dir() and sibling != PKG:
                (root / "odin" / sibling.name).symlink_to(sibling, target_is_directory=True)
        for path in PKG.glob("*.odin"):
            shutil.copyfile(path, copy / path.name)
        mutated = copy / filename
        source = mutated.read_text()
        before, after = patch
        require(source.count(before) == 1, f"wrong display control anchor for {label}")
        mutant_source = source.replace(before, after)
        mutated.write_text(mutant_source)
        argv = ["odin", "test", copy, "-vet", check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_THREADS=1", f"-define:ODIN_TEST_NAMES={unit_name}", f"-out:{root}/unit"]
        output = run("unit-display-" + label, argv, expect_fail=True)
        require(transcripts.unit_verdict(exit_of_last(), output, 1, (unit_name,)) and diagnostic in output,
                f"wrong display failure for {label}: {output}")
        if label in ("decode-start", "shift-window"):
            # Keep the repeated-text assertions and omit only the added exact
            # window cases for the comparison with the former test.
            test_file = copy / "retrieval_test.odin"
            test_source = test_file.read_text()
            exact_cases = "\texact_display_windows(t)\n"
            require(test_source.count(exact_cases) == 1, "wrong repeated-text control anchor")
            test_file.write_text(test_source.replace(exact_cases, ""))
            old = f"unit-display-old-repeated-text-{label}"
            output = run(old, argv)
            require(transcripts.unit_verdict(exit_of_last(), output, 1), "old repeated-text case failed")
            mutated.write_text(source)
            output = run(old + "-clean", argv)
            require(transcripts.unit_verdict(exit_of_last(), output, 1), "old clean repeated-text case failed")
        if label == "old-context":
            mutated.write_text(source)
            fixed = run("unit-display-fixed-context", argv)
            require(transcripts.unit_verdict(exit_of_last(), fixed, 1), "fixed context failed original bound inputs")
            mutated.write_text(mutant_source)
            reverted = run("unit-display-reverted-context", argv, expect_fail=True)
            require(transcripts.unit_verdict(exit_of_last(), reverted, 1, (unit_name,)) and diagnostic in reverted,
                    "restoring the original context did not restore the boundary failure")

    lean = PKG / "proofs/Retrieval.lean"
    for label, before, after, objective, example in (
            ("shift-quotient", "let s := offset / 7", "let s := offset / 7 + 1",
             "literal_occurrence", "example : 21 / 7 + 1 = 3 := by decide"),
            ("old-bound", "min (cap / 4) (cap - min length cap)", "min (cap / 4) (if length > cap then 0 else cap)",
             "window_contains", None)):
        source = lean.read_text()
        require(source.count(before) == 1, f"wrong proof control anchor for {label}")
        mutant = evidence / f"{label}.lean"
        source = source.replace(before, after)
        if example:
            source = source.replace("end Retrieval", f"{example}\n\nend Retrieval")
        mutant.write_text(source)
        output = run(f"lean-display-{label}", [ROOT / ".raven/raven", "lean", "prove", mutant], expect_fail=True)
        block = source[source.index("theorem " + objective):]
        line = source[:source.index("theorem " + objective)].count("\n") + 1
        end = line + block.split("\n\n", 1)[0].count("\n")
        counterexample_line = next(n for n, content in enumerate(source.splitlines(), 1)
                                   if content.startswith("example : " + ("21 / 7" if example else "windowFrom 500")))
        diagnostics = re.findall(rf"^{re.escape(str(mutant))}:(\d+):\d+: error: (.*)$", output, re.M)
        require(exit_of_last() == 1 and len(diagnostics) == output.count(": error:") and diagnostics
                and any(line <= int(n) <= end and message == "omega could not prove the goal:"
                        for n, message in diagnostics)
                and any(int(n) == counterexample_line and message.startswith("Tactic `decide`")
                        for n, message in diagnostics)
                and all(line <= int(n) <= end or int(n) == counterexample_line for n, _ in diagnostics)
                and "is false" in output,
                f"wrong proof-control diagnostic for {label}: {output}")


def main():
    faults = fault_controls.wanted("verify:retrieval", [
        *fault_controls.defines("RETRIEVAL_MUTANT", CONTROLS, PKG),
        ("decode start", PKG / "session.odin", "return sp.start / CODE_BYTES, (sp.end - sp.start) / CODE_BYTES"),
        ("shift display window", PKG / "snippet.odin", "from := min(start - min(start, left), total - max_scalars)"),
        ("old display context", PKG / "snippet.odin",
         "matched := min(length, max_scalars)\n\tleft := min(max_scalars / 4, max_scalars - matched)\n\t"
         "from := min(start - min(start, left), total - max_scalars)"),
        ("old repeated-text test", PKG / "retrieval_test.odin", "\texact_display_windows(t)\n"),
        ("Lean shift quotient", PKG / "proofs/Retrieval.lean", "let s := offset / 7"),
        ("Lean old bound", PKG / "proofs/Retrieval.lean", "min (cap / 4) (cap - min length cap)"),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="retrieval-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="retrieval-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": git("rev-parse", "HEAD"), "hako": git("-C", "vendor/hako", "rev-parse", "HEAD"),
               "steps": [], "quint_verify": []}
    # Persist the summary on every exit so failed attempts keep their evidence.
    atexit.register(lambda: (evidence / "summary.json").write_text(json.dumps(summary, indent=2)))

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def exit_of_last():
        return summary["steps"][-1]["exit"]

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Reusable pinned SQLite for Hako, built under .raven by Hako's own script.
    run("hako-sqlite", [sys.executable, "-B", HAKO / "scripts/sqlite.py"])
    archive = HAKO / "lib/libhako_sqlite.a"
    require(archive.exists(), "pinned SQLite archive missing")

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "vendor/raven"]
    run("deps-package", [sys.executable, "-B", deps, PKG, "--require", ROOT / "odin/workboard",
                         "--require", ROOT / "odin/workboard/store", "--require", HAKO / "search", *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG, *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG,
                        "--require", "vendor/raven/quint-odin"])
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        require(re.search(r"system:(sqlite|c)\b", text) is None, f"{source.name} links a system library")
        require(not re.search(r"\b(sqlite3_\w+|exec_sql|\"SELECT|\"INSERT)", text), f"{source.name} contains SQL or SQLite calls")

    # Lean proofs: no holes and no new axioms; negative control fails by decide only.
    lean = PKG / "proofs/Retrieval.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    require(code.count("theorem") >= 10 and code.count("example") >= 20, "proof file lost its theorems or witnesses")
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    run("lean-negative-baseline", [ROOT / ".raven/raven", "lean", "prove", TESTS / "negative/Baseline.lean"])
    text = run("lean-negative-control", [ROOT / ".raven/raven", "lean", "prove", TESTS / "negative/Control.lean"],
               expect_fail=True)
    require("decide" in text and "false" in text, "Lean control failed for the wrong reason")

    # Unit tests of the package, checked and speed modes, bad memory fatal.
    for mode in check_modes.select(("none", "speed")):
        run("unit-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mode}"])
    if faults:
        display_controls(run, exit_of_last, require, evidence)
    # Seeded defects make exactly the intended unit test fail.
    for mutant, (test, _) in CONTROLS.items() if faults else ():
        text = run("unit-control-" + mutant,
                   ["odin", "test", PKG, "-vet", "-o:none", f"-define:RETRIEVAL_MUTANT={mutant}",
                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")

    # Independent consumer on real private stores, debug and speed builds.
    metrics = {}
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", f"-o:{mode}", *extra,
                                       f"-out:{binary}"])
        private = work / ("consumer-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("consumer-run-" + mode, [binary, private, "all"])
        require("retrieval consumer ok" in out, "consumer did not finish")
        line = next(l for l in out.splitlines() if l.startswith("RETRIEVAL_METRICS "))
        metrics[mode] = json.loads(line.split(" ", 1)[1])
        require(metrics[mode]["recall_den"] > 0 and metrics[mode]["recall_num"] == metrics[mode]["recall_den"]
                and metrics[mode]["extras"] == 0, "recall below 100% or extras present")
        if mode == check_modes.last():
            speed_binary = binary

    # Static SQLite: definitions come from the pinned archive and are linked into the
    # binary; no dynamic SQLite dependency; the FTS5 module is present and exercised
    # by the consumer's successful searches above.
    archive_syms = run("nm-archive", ["nm", "-g", archive])
    binary_syms = run("nm-binary", ["nm", "-g", speed_binary])
    linked = run("otool-binary", ["otool", "-L", speed_binary])
    # sqlite3Fts5Init is file-local in the amalgamation (not in `nm -g`), so the public
    # API is asserted here and FTS5 itself by the consumer's real MATCH queries.
    for symbol in ("_sqlite3_open_v2", "_sqlite3_prepare_v2", "_sqlite3_create_module_v2"):
        require(re.search(r"\sT " + symbol + r"$", archive_syms, re.M), symbol + " not defined by the pinned archive")
        require(re.search(r"\sT " + symbol + r"$", binary_syms, re.M), symbol + " not defined in the linked binary")
    require("sqlite" not in linked.lower(), "binary depends on a dynamic SQLite library")
    require(re.search(r"/usr/lib/libSystem", linked) is not None, "unexpected link table")

    # Isolated resident growth after load, as a proxy only. Includes untracked SQLite
    # memory and allocator noise; reported, never asserted.
    growth = {}
    for kind in ("idle", "load"):
        samples = []
        for repeat in range(3):
            private = work / f"rss-{kind}-{repeat}"
            private.mkdir(mode=0o700)
            os.chmod(private, 0o700)
            out = run(f"rss-{kind}-{repeat}", ["/usr/bin/time", "-l", speed_binary, private, kind])
            found = re.search(r"(\d+)\s+maximum resident set size", out)
            require(found is not None, "no resident size reported")
            samples.append(int(found.group(1)))
        growth[kind] = statistics.median(samples)
    metrics["resident_growth_bytes"] = growth["load"] - growth["idle"]
    metrics["resident_idle_bytes"] = growth["idle"]
    metrics["resident_load_bytes"] = growth["load"]
    summary["metrics"] = metrics

    # Quint: model check and named witnesses.
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json")) or sorted(evidence.glob("*.itf.json"))
    require(len(traces) >= 10, "expected a trace per named witness")
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    # Cheap deterministic checks of the local verifier helper; no verifier is started here.
    run("quint-helper-tests", [sys.executable, "-B", TESTS / "test_parallel_quint.py", "--cheap"])
    # Depth-eight exploration with two authorities, revisions, grants and competing attempts,
    # then reachability: each goal must be a genuine Quint counterexample to that invariant.
    # Every call gets a fresh loopback endpoint and its own scratch directory (local_quint).
    quint_checks = [("quint-depth8", "safe", "safe"),
                    *(("quint-reach-" + goal, goal, "reachable") for goal in
                      ("neverPublish", "neverReturn", "neverRevoked", "neverInterrupted", "neverStale"))]
    for name, invariant, expect in quint_checks:
        verify_quint(model.resolve(), invariant, 8, expect, work, evidence, name, sink=summary["quint_verify"])
        print(name, "accepted", flush=True)
    accepted = {r["step"] for r in summary["quint_verify"] if r["accepted"]}
    require(len(accepted) == len(quint_checks), f"not all {len(quint_checks)} Quint checks were accepted")

    # Replay through production lifecycle code; clean first, then each control.
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    for mutant, (_, field) in CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:RETRIEVAL_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
            if result.returncode != 0 and field in log.read_text(errors="replace"):
                failing = trace
                break
        require(failing is not None, f"control {mutant} never failed the {field} comparison")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(work)})
        run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
        run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(work)})
        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    summary["coverage"] = {"witnesses": len(traces) - SEEDS, "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("retrieval metrics", json.dumps(metrics))
    print("retrieval check passed", (evidence / "summary.json").relative_to(ROOT))


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
