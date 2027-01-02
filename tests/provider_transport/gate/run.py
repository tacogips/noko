"""Fail closed Gate A verification of odin/providertransport.

Run through the pinned runner from the checkout root, as `mise run --jobs 1
verify:provider-transport` does:

    .raven/raven builds run -- python -B tests/provider_transport/gate/run.py

It runs every required step in the foreground, never stops at the first
failure, and exits nonzero when any step or negative control fails or any
prerequisite is missing. Nothing here uses the network beyond the synthetic
loopback peers of the fixture and no live credential, provider or user data.
Scratch lives in a private run directory under the Odin build root, build
products and traces live under the owned Raven run in .raven. Only owned paths
are removed. Passing proves the covered offline behavior only. Gate A stays
open until the independent review, and the readiness flags stay false.
"""

import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from common import DEPS, FORBIDDEN_DEPS, MODES, PT, RAVEN, ROOT, UNCHANGED_HOSTS, Gate, need_env  # noqa: E402
import evidence  # noqa: E402
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

VET = "-vet"
NOKO_VET = "-vet-packages:main,aicli,httpturns,pdfcli,flowgraph,flowapi,flowrun,operator"
BAD_MEMORY_FATAL = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
PRIVATE_PROBES = ("State", "check", "tick_ns", "dial_proc", "write_guard", "trace_open")
HTTP = "vendor/odin-http-client"


def odin_root():
    out = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], capture_output=True, text=True, cwd=ROOT, check=False)
    if out.returncode != 0 or not out.stdout.strip():
        sys.exit("provider-transport gate: scripts/odin_paths.py did not resolve the build root")
    return pathlib.Path(out.stdout.strip())


def owned_run_dir():
    run = pathlib.Path(need_env("RAVEN_RUN_DIR")).resolve()
    if (ROOT / ".raven").resolve() not in run.parents:
        sys.exit("provider-transport gate: RAVEN_RUN_DIR is outside .raven")
    return run


def deps(g, name, entry, *rules, expect=None, defines=()):
    argv = [sys.executable, "-B", DEPS, entry]
    for define in defines:
        argv += ["--define", define]
    for kind, path in rules:
        argv += [f"--{kind}", path]
    g.run(name, argv, expect_fail=expect)


def required_results(*, faults=True):
    """What every selected mode must have recorded. A step that was skipped because
    an earlier one failed then fails under its own name."""
    names = ["control/trace-build", "control/trace-marker-seen", "slot/traces"]
    if faults:
        names.append("control/slot-production-mutant")
    for mode in MODES:
        names += [f"native/build-{mode}", f"native/test-{mode}", f"consumer/public-build-{mode}", f"consumer/public-run-{mode}", f"cli/build-{mode}",
                  f"native/linkage-noko-{mode}", f"native/linkage-public-{mode}"]
    return names


def executable(path):
    return pathlib.Path(path).is_file() and os.access(path, os.X_OK)


def artifact_problem(path):
    """The check of a positive build step: a zero exit must leave an executable."""
    return lambda _: "" if executable(path) else f"no executable at {path}"


def static_steps(g):
    g.run("static/boundary", [sys.executable, "-B", PT / "check.py"])
    g.run("static/evidence-controls", [sys.executable, "-B", PT / "gate" / "evidence_test.py"])
    problems = evidence.source_hooks(ROOT)
    problems += evidence.replay_defaults((PT / "replay.py").read_text())
    for path in evidence.loopback_files():
        if not path.is_file():
            problems.append(f"required {path.relative_to(ROOT)} does not exist")
    g.ok("static/hooks-and-defaults", "clean") if not problems else g.fail("static/hooks-and-defaults", "; ".join(problems))


def dependency_steps(g):
    rules = [("require", HTTP)] + [("forbid", d) for d in FORBIDDEN_DEPS]
    deps(g, "deps/providertransport", "odin/providertransport", *rules)
    for host in UNCHANGED_HOSTS:
        deps(g, f"deps/host-{host.removeprefix('odin/').replace('/', '-')}", host, ("forbid", "odin/providertransport"))
    # The two entry programs install the transport through odin/publicturns.
    for entry in ("odin/cmd/noko", "odin/aicli/cmd"):
        deps(g, f"deps/entry-{entry.removeprefix('odin/').replace('/', '-')}", entry, ("require", "odin/providertransport"))
    deps(g, "deps/public-probe", "tests/provider_transport/gate/public_probe", ("require", "odin/providertransport"), ("require", HTTP),
         ("forbid", "odin/httpturns"), ("forbid", "odin/cmd"))
    # The consumer drives the trace adapter, which exists only under this define.
    deps(g, "deps/replay-consumer", "tests/provider_transport/consumer", ("require", "odin/providertransport"), ("forbid", "odin/httpturns"),
         defines=("PROVIDER_TRANSPORT_TRACE=true",))
    # Negative controls, each must fail on its own named evidence.
    deps(g, "control/deps-missing-require", "odin/providertransport", ("require", "odin/httpturns"), expect=["missing odin/httpturns"])
    deps(g, "control/deps-forbidden-present", "odin/providertransport", ("forbid", HTTP), expect=[f"forbidden {HTTP}"])


def mode_flags(mode):
    return check_modes.plain() if mode == "none" else [check_modes.tool()]


def test_build(g, name, package, mode, out, traces):
    """One test binary with the witness replay in it. A failed compile is its own
    failure and nothing is run from it."""
    argv = ["odin", "build", package, "-build-mode:test", VET, *mode_flags(mode), "-define:ODIN_TEST_THREADS=1",
            BAD_MEMORY_FATAL, f"-define:SLOT_TRACE_DIR={traces}", f"-out:{out}"]
    pathlib.Path(out).unlink(missing_ok=True)
    ok, _ = g.run(name, argv, check=artifact_problem(out))
    return ok


def native_evidence(text):
    """The unfiltered run: every test, and the witness replay exactly once."""
    ran = re.search(r"Finished (\d+) tests?", text)
    if not ran or int(ran.group(1)) < 2:
        return "the native tests did not run"
    seen = text.count(WITNESS_MARK)
    return "" if seen == 1 else f"witness replay evidence seen {seen} times"


def native_tests(g, work, traces):
    """Needs the traces of slot_model. One compile and one run per mode."""
    for mode in MODES:
        out = work / f"pt-test-{mode}"
        if test_build(g, f"native/build-{mode}", "odin/providertransport", mode, out, traces):
            g.run(f"native/test-{mode}", [out], check=native_evidence)


def proofs(g, work, faults):
    g.run("proof/lean", [RAVEN, "lean", "prove", PT / "Session.lean"], check=lambda t: "; ".join(evidence.lean_problems(t)))
    g.run("proof/quint-typecheck", [RAVEN, "quint", "check", PT / "Session.qnt"])
    g.run("proof/quint-simulate", [RAVEN, "quint", "simulate", PT / "Session.qnt", "safe", "200", str(evidence.STEPS), "12345"])
    close_guard(g, work / "control", faults)
    if faults:
        # Controls on private copies. A sorry and a false invariant must be refused.
        ctl = work / "control"
        ctl.mkdir(exist_ok=True)
        lean = (PT / "Session.lean").read_text() + "\ntheorem ProviderTransport.gate_control : (1 : Nat) = 2 := by sorry\n"
        (ctl / "Session.lean").write_text(lean)
        g.run("control/lean-sorry", [RAVEN, "lean", "prove", ctl / "Session.lean"], expect_fail=["sorry"])
        qnt = (PT / "Session.qnt").read_text().rstrip()
        if not qnt.endswith("}"):
            g.fail("control/quint-false-invariant", "Session.qnt does not end with its module brace")
            return
        (ctl / "Session.qnt").write_text(qnt[:-1] + "\n  val gate_broken = false\n}\n")
        g.run("control/quint-false-invariant", [RAVEN, "quint", "simulate", ctl / "Session.qnt", "gate_broken", "5", "5", "1"], expect_fail=["gate_broken"])


def directed_run(model, name):
    return ["quint", "test", model, "--main=session", "--backend", "rust", f"--match=^{name}$", f"--seed={SLOT_SEED}"]


def one_passed(text):
    return "" if "1 passing" in text else "the directed run did not execute"


def close_guard(g, ctl, faults):
    """The client close guard at init and after the hand-out, and without it."""
    model = PT / "Session.qnt"
    g.run("proof/close-after-handout", directed_run(model, "close_after_handout_guard"), check=one_passed)
    g.run("proof/close-before-handout-refused", directed_run(model, "close_before_handout_guard"),
          expect_fail=["close_before_handout_guard"])
    if faults:
        text = model.read_text()
        if text.count(CLOSE_GUARD) != 1:
            g.fail("control/close-guard-removed", "the guard is not declared exactly once")
            return
        copy = ctl / "close-guard" / "Session.qnt"
        copy.parent.mkdir(parents=True)
        copy.write_text(text.replace(CLOSE_GUARD, "action clientClose = all { closeConn }"))
        g.run("control/close-guard-removed", directed_run(copy, "close_before_handout_guard"), check=one_passed)


CLOSE_GUARD = "action clientClose = all { m.handed, closeConn }"
SLOT_SEED = 12345
SLOT_WITNESS_TEST = "providertransport.slot_witnesses_replay_through_production"
WITNESS_MARK = "slot witness replay completed"  # logged by that test
# The runs of SlotOwnership.qnt that the test reads.
SLOT_RUNS = ("dual_drain_run", "active_supervise_run", "teardown_miss_run", "echild_run", "retained_pid_reap_run",
             "retained_pid_lost_run", "lost_job_claim_run")
# Each model defect must break the invariant in a private copy.
SLOT_MODEL_DEFECTS = ("UNLOCKED_PID_COPY", "RELEASE_ON_ABORT")
SLOT_PRODUCTION_ANCHOR = "if require_retained && !retained { return .Refuse }"


def slot_model(g, work):
    """The slot model checks and fresh witness traces. Returns their directory."""
    lean = PT / "SlotOwnership.lean"
    model = PT / "SlotOwnership.qnt"
    g.run("slot/lean", [RAVEN, "lean", "prove", lean],
          check=lambda t: "" if "axiom audit ok" in t and "sorry" not in t else "no clean axiom audit")
    g.run("slot/quint-typecheck", [RAVEN, "quint", "check", model])
    g.run("slot/quint-simulate", [RAVEN, "quint", "simulate", model, "safe", "2000", "12", str(SLOT_SEED)])
    traces = work / "slot" / "traces"
    shutil.rmtree(traces, ignore_errors=True)  # an earlier run's traces are not evidence
    traces.mkdir(parents=True)
    g.run("slot/quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$", f"--seed={SLOT_SEED}",
                                   "--out-itf", str(traces / "{test}.itf.json")])
    missing = [name for name in SLOT_RUNS if not (traces / f"{name}.itf.json").is_file()]
    g.ok("slot/traces", " ".join(SLOT_RUNS)) if not missing else g.fail("slot/traces", f"no trace for {missing}")
    return traces


def slot_controls(g, work, traces):
    model = PT / "SlotOwnership.qnt"
    own = work / "slot"
    text = model.read_text()
    for defect in SLOT_MODEL_DEFECTS:
        line = f"pure val {defect} = false"
        if text.count(line) != 1:
            g.fail(f"control/slot-model-{defect}", "defect switch not found exactly once")
            continue
        copy = own / defect
        copy.mkdir()
        (copy / model.name).write_text(text.replace(line, f"pure val {defect} = true"))
        g.run(f"control/slot-model-{defect}", [RAVEN, "quint", "simulate", copy / model.name, "safe", "2000", "12", str(SLOT_SEED)],
              expect_fail=["safe"])
    # A production decision that releases without the retained mark must fail replay.
    tree = own / "mutant"
    shutil.copytree(ROOT / "odin" / "providertransport", tree / "odin" / "providertransport")
    (tree / "vendor").symlink_to(ROOT / "vendor")
    source = tree / "odin" / "providertransport" / "launch_darwin.odin"
    code = source.read_text()
    if code.count(SLOT_PRODUCTION_ANCHOR) != 1:
        g.fail("control/slot-production-mutant", "mutant anchor not found exactly once")
        return
    source.write_text(code.replace(SLOT_PRODUCTION_ANCHOR, ""))
    binary = own / "mutant-test"
    if test_build(g, "control/slot-mutant-build", tree / "odin" / "providertransport", "none", binary, traces):
        g.run("control/slot-production-mutant", [binary, f"-tests:{SLOT_WITNESS_TEST}"], expect_fail=["witness mismatch"])


def replay(g, work, *, faults):
    out = work / "replay"
    out.mkdir()
    args = [sys.executable, "-B", PT / "replay.py", "--work", out]
    if not faults:
        args.append("--baseline-only")
    _, text = g.run("replay/full", args)
    marker = "Logs and traces: "
    lines = [ln[len(marker):] for ln in text.splitlines() if ln.startswith(marker)]
    path = pathlib.Path(lines[0].strip()) / "report.json" if lines else None
    if path is None or not path.is_file():
        g.fail("replay/report", "replay wrote no report.json")
        return
    report = json.loads(path.read_text())
    problems = evidence.replay_report(report, faults=faults)
    if problems:
        # The controls damage a passing report. On any other one they would
        # crash on missing entries or pass on problems that were already there.
        g.fail("replay/report", "; ".join(problems))
        g.fail("control/replay-report", "cannot run report negative controls on an incomplete or failing replay report")
        return
    g.ok("replay/report", f"modes {sorted(report['modes'])}")
    for damaged, text_wanted in evidence.damaged_reports(report, faults=faults):
        found = evidence.replay_report(damaged, faults=faults)
        name = "control/replay-report-" + text_wanted.replace(" ", "-")
        if any(text_wanted in p for p in found):
            g.ok(name, "rejected: " + "; ".join(found))
        else:
            g.fail(name, f"damaged report was not rejected for {text_wanted!r}: {found}")


def loopback(g, work, fixture_env):
    scratch = work / "loopback"
    scratch.mkdir()
    selfdir = scratch / "selfcheck"
    selfdir.mkdir()
    g.run("loopback/fixture-selfcheck", [sys.executable, "-B", PT / "loopback_tls" / "selfcheck.py", "--dir", selfdir], env=fixture_env)
    adapter = PT / "loopback_tls" / "check.py"
    if not adapter.is_file():
        g.fail("loopback/adapter-check", "tests/provider_transport/loopback_tls/check.py is missing, its owner must supply it")
        return
    # The adapter check owns its builds and fixture. It gets private paths only.
    env = dict(fixture_env, PROVIDER_TRANSPORT_GATE_WORK=str(scratch))
    g.run("loopback/adapter-check", [sys.executable, "-B", adapter], env=env)


def launch(g, work, fixture_env):
    base = work / "launch"
    base.mkdir()
    g.run("launch/acceptance", [sys.executable, "-B", PT / "launch" / "check.py"], env=dict(fixture_env, RAVEN_RUN_DIR=str(base)))


def build(g, name, src, mode, out, *flags):
    argv = ["odin", "build", src, VET, "-vet-packages:main", f"-o:{mode}", f"-out:{out}", *flags]
    pathlib.Path(out).unlink(missing_ok=True)  # an earlier run's binary is not evidence
    ok, _ = g.run(name, argv, check=artifact_problem(out))
    return ok


def consumer_steps(g, work):
    probe = work / "probe"
    probe.mkdir()
    built = {}
    for mode in MODES:
        out = probe / f"public-{mode}"
        if build(g, f"consumer/public-build-{mode}", "tests/provider_transport/gate/public_probe", mode, out):
            built[mode] = out
            g.run(f"consumer/public-run-{mode}", [out], check=lambda t: "" if "public probe: ok" in t else "no ok line")
    for name in PRIVATE_PROBES:
        g.run(f"consumer/private-{name}", ["odin", "build", f"tests/provider_transport/gate/private_probe/{name}", "-o:none", f"-out:{probe / ('private-' + name)}"],
              expect_fail=[f"pt.{name}"])
        if (probe / f"private-{name}").exists():
            g.fail(f"consumer/private-{name}-artifact", "a negative probe produced a binary")
    return built


def noko_steps(g, work, public, fixture_env):
    bins = {}
    for mode in MODES:
        out = work / mode / "noko"
        (work / mode).mkdir(exist_ok=True)
        out.unlink(missing_ok=True)
        ok, _ = g.run(f"cli/build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", VET, NOKO_VET, f"-o:{mode}", f"-out:{out}"],
                      check=artifact_problem(out))
        if ok:
            bins[mode] = out
    # Native linkage and test hook absence over every normal build.
    for label, path in [(f"noko-{m}", p) for m, p in bins.items()] + [(f"public-{m}", p) for m, p in public.items()]:
        deps_found = evidence.otool(path)
        native = True  # noko and the public probe both link the native adapter
        problems = ["otool failed"] if deps_found is None else evidence.linkage_problems(deps_found, native)
        problems += [f"trace marker {m}" for m in evidence.has_trace(path)]
        if label.startswith("noko") and b"providertransport" not in path.read_bytes():
            problems.append("the noko binary does not carry the transport package")
        g.ok(f"native/linkage-{label}", " ".join(deps_found or [])) if not problems else g.fail(f"native/linkage-{label}", "; ".join(problems))
    # The marker scan must see a real trace build, otherwise it is blind.
    trace = work / "probe" / "trace-control"
    if build(g, "control/trace-build", "tests/provider_transport/consumer", "none", trace, "-define:PROVIDER_TRANSPORT_TRACE=true"):
        seen = evidence.has_trace(trace)
        g.ok("control/trace-marker-seen", ",".join(seen)) if seen else g.fail("control/trace-marker-seen", "scan did not see markers in a trace build")
    # Real offline nonactivation checks, both binaries together.
    if len(bins) == len(MODES):
        cli = work / "cli"
        cli.mkdir()
        optimized = ["--binary", check_modes.path(bins, "speed")] if check_modes.release() else []
        argv = [sys.executable, "-B", PT / "cli_check.py", "--binary", bins["none"], *optimized, "--work", cli]
        g.run("cli/nonactivation", argv, env=cli_env(fixture_env))
        g.run("control/cli-missing-binary", [sys.executable, "-B", PT / "cli_check.py", "--binary", work / "absent" / "noko", "--work", work / "cli-control"],
              env=cli_env(fixture_env), expect_fail=["missing or non-executable noko binary"])
        g.run("control/cli-work-outside-raven", [sys.executable, "-B", PT / "cli_check.py", "--binary", bins["none"], "--work", pathlib.Path(tempfile.gettempdir()) / "pt-outside"],
              env=cli_env(fixture_env), expect_fail=["--work must be a subdirectory of"])
    else:
        g.fail("cli/nonactivation", "both noko builds are required")


def cli_env(env):
    return {k: v for k, v in env.items() if not k.endswith(("_API_KEY", "_TOKEN", "_SECRET"))}


def main():
    faults = fault_controls.wanted("verify:provider-transport", [
        ("false theorem", PT / "Session.lean", "end ProviderTransport"),
        ("false invariant", PT / "Session.qnt", 'run release_mid_dial_refusedTest'),
        ("close guard", PT / "Session.qnt", CLOSE_GUARD),
        *((defect, PT / "SlotOwnership.qnt", f"pure val {defect} = false") for defect in SLOT_MODEL_DEFECTS),
        ("retained mark", "odin/providertransport/launch_darwin.odin", SLOT_PRODUCTION_ANCHOR),
    ])
    if sys.platform != "darwin":
        sys.exit("provider-transport gate: the Darwin adapter evidence needs Darwin")
    for tool in (RAVEN,):
        if not tool.is_file():
            sys.exit(f"provider-transport gate: {tool} is missing, run noko:raven first")
    for tool in ("odin", "quint", "otool"):
        if shutil.which(tool) is None:
            sys.exit(f"provider-transport gate: pinned tool {tool} is not on PATH")
    run = owned_run_dir()
    work = run / "provider-transport-gate"
    work.mkdir(exist_ok=True)
    logs = work / "logs"
    logs.mkdir(exist_ok=True)
    scratch = pathlib.Path(tempfile.mkdtemp(prefix="run.", dir=odin_root()))
    (scratch / "home").mkdir()
    env = dict(os.environ)
    for key in ("TMPDIR", "TMP", "TEMP"):
        env[key] = str(scratch)
    # Under the private HOME a mise shim for the compiler's clang finds no trust
    # record. Trust this checkout for these children only.
    trusted = os.pathsep.join(filter(None, (env.get("MISE_TRUSTED_CONFIG_PATHS"), str(ROOT))))
    fixture_env = dict(env, HOME=str(scratch / "home"), MISE_TRUSTED_CONFIG_PATHS=trusted)
    print(f"scratch {scratch}\nwork {work}", flush=True)
    g = Gate(logs, env)
    g.require(*required_results(faults=faults))
    try:
        static_steps(g)
        dependency_steps(g)
        traces = slot_model(g, work)
        native_tests(g, work, traces)
        proofs(g, work, faults)
        if faults:
            slot_controls(g, work, traces)
        replay(g, work, faults=faults)
        loopback(g, work, fixture_env)
        launch(g, work, fixture_env)
        public = consumer_steps(g, work)
        noko_steps(g, work, public, fixture_env)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    return g.finish()


if __name__ == "__main__":
    sys.exit(main())
