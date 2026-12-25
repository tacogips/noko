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


def required_results():
    """What every selected mode must have recorded. A step that was skipped because
    an earlier one failed then fails under its own name."""
    names = ["control/trace-build", "control/trace-marker-seen"]
    for mode in MODES:
        names += [f"consumer/public-build-{mode}", f"consumer/public-run-{mode}", f"cli/build-{mode}",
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


def native_tests(g, work):
    for mode in MODES:
        argv = ["odin", "test", "odin/providertransport", VET, "-define:ODIN_TEST_THREADS=1", BAD_MEMORY_FATAL, "-out:" + str(work / f"pt-test-{mode}")]
        argv[4:4] = check_modes.plain() if mode == "none" else [check_modes.tool()]
        g.run(f"native/test-{mode}", argv)


def proofs(g, work):
    g.run("proof/lean", [RAVEN, "lean", "prove", PT / "Session.lean"], check=lambda t: "; ".join(evidence.lean_problems(t)))
    g.run("proof/quint-typecheck", [RAVEN, "quint", "check", PT / "Session.qnt"])
    g.run("proof/quint-simulate", [RAVEN, "quint", "simulate", PT / "Session.qnt", "safe", "200", str(evidence.STEPS), "12345"])
    # Controls on private copies. A sorry and a false invariant must be refused.
    ctl = work / "control"
    ctl.mkdir()
    lean = (PT / "Session.lean").read_text() + "\ntheorem ProviderTransport.gate_control : (1 : Nat) = 2 := by sorry\n"
    (ctl / "Session.lean").write_text(lean)
    g.run("control/lean-sorry", [RAVEN, "lean", "prove", ctl / "Session.lean"], expect_fail=["sorry"])
    qnt = (PT / "Session.qnt").read_text().rstrip()
    if not qnt.endswith("}"):
        g.fail("control/quint-false-invariant", "Session.qnt does not end with its module brace")
        return
    (ctl / "Session.qnt").write_text(qnt[:-1] + "\n  val gate_broken = false\n}\n")
    g.run("control/quint-false-invariant", [RAVEN, "quint", "simulate", ctl / "Session.qnt", "gate_broken", "5", "5", "1"], expect_fail=["gate_broken"])


SLOT_SEED = 12345
SLOT_WITNESS_TEST = "providertransport.slot_witnesses_replay_through_production"
# Each model defect must break the invariant in a private copy.
SLOT_MODEL_DEFECTS = ("UNLOCKED_PID_COPY", "RELEASE_ON_ABORT")
SLOT_PRODUCTION_ANCHOR = "if require_retained && !retained { return .Refuse }"


def slot_replay(g, name, package, traces, work, mode="none", expect=None):
    argv = ["odin", "test", package, VET, f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", BAD_MEMORY_FATAL,
            f"-define:SLOT_TRACE_DIR={traces}", f"-define:ODIN_TEST_NAMES={SLOT_WITNESS_TEST}", f"-out:{work / name.replace('/', '-')}"]
    if expect:
        g.run(name, argv, expect_fail=expect)
    else:
        g.run(name, argv, check=lambda t: "" if "Finished 1 test" in t else "the witness test did not run")


def slot_ownership(g, work):
    lean = PT / "SlotOwnership.lean"
    model = PT / "SlotOwnership.qnt"
    g.run("slot/lean", [RAVEN, "lean", "prove", lean],
          check=lambda t: "" if "axiom audit ok" in t and "sorry" not in t else "no clean axiom audit")
    g.run("slot/quint-typecheck", [RAVEN, "quint", "check", model])
    g.run("slot/quint-simulate", [RAVEN, "quint", "simulate", model, "safe", "2000", "12", str(SLOT_SEED)])
    own = work / "slot"
    traces = own / "traces"
    traces.mkdir(parents=True)
    g.run("slot/quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$", f"--seed={SLOT_SEED}",
                                   "--out-itf", str(traces / "{test}.itf.json")])
    for mode in MODES:
        slot_replay(g, f"slot/replay-{mode}", "odin/providertransport", traces, own, mode=mode)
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
    slot_replay(g, "control/slot-production-mutant", tree / "odin" / "providertransport", traces, own, expect=["witness mismatch"])


def replay(g, work):
    # Full defaults. No --baseline-only, no seed, trace, step or mode override.
    out = work / "replay"
    out.mkdir()
    ok, text = g.run("replay/full", [sys.executable, "-B", PT / "replay.py", "--work", out])
    marker = "Logs and traces: "
    lines = [ln[len(marker):] for ln in text.splitlines() if ln.startswith(marker)]
    path = pathlib.Path(lines[0].strip()) / "report.json" if lines else None
    if path is None or not path.is_file():
        g.fail("replay/report", "replay wrote no report.json")
        return
    report = json.loads(path.read_text())
    problems = evidence.replay_report(report)
    if problems:
        # The controls damage a passing report. On any other one they would
        # crash on missing entries or pass on problems that were already there.
        g.fail("replay/report", "; ".join(problems))
        g.fail("control/replay-report", "cannot run report negative controls on an incomplete or failing replay report")
        return
    g.ok("replay/report", f"modes {sorted(report['modes'])}")
    for damaged, text_wanted in evidence.damaged_reports(report):
        found = evidence.replay_report(damaged)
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
    g.require(*required_results())
    try:
        static_steps(g)
        dependency_steps(g)
        native_tests(g, work)
        proofs(g, work)
        slot_ownership(g, work)
        replay(g, work)
        loopback(g, work, fixture_env)
        launch(g, work, fixture_env)
        public = consumer_steps(g, work)
        noko_steps(g, work, public, fixture_env)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    return g.finish()


if __name__ == "__main__":
    sys.exit(main())
