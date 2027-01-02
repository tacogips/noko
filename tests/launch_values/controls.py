"""Compile independent product mutations and require the named behavior to diverge."""
import json
from pathlib import Path
import shutil
import signal
import subprocess
import sys

from cases import Case, direct_cases, expiry_before_issue, pins_for_controls, pure_cycle, recover_cases, stale_fences, timeout_cases, wait_for, wait_stopped, wave

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402


def selected_reservations(case):
    raw = (case.store / "0000000000000001" / "journal").read_bytes()
    # Independent V1 frame-length field, file header and seal.
    width = int.from_bytes(raw[10:12], "little")
    assert width >= 1088 and (len(raw) - 224) % width == 0, ("frame size", len(raw), width)
    return sum(raw[start + 14 + 96] == 0 for start in range(144, len(raw) - 80, width))


def capacity_oracle(binary, scratch, dynamic):
    """Inspect the scheduler at its first wait with both fixtures blocked."""
    rules = [{"prompt": prompt, "action": "gate", "key": item, "text": item}
             for item in ("left", "right") for prompt in (item, json.dumps(item))]
    case = Case(binary, scratch, wave(dynamic), rules, {"action": "exit"})
    options = ["--max-concurrency", "1", "--deadline-ms", "30000"]
    command = [str(binary), *map(str, case.args(options, grant=True))]
    env = dict(case.env, RH_CUT_PAUSE="effective_wait")
    home = case.launcher_home
    with subprocess.Popen(command, cwd=case.root, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            wait_stopped(child)
            reserved = selected_reservations(case)
            child.send_signal(signal.SIGCONT)
            names = ("left", "right") if reserved == 3 else ("left",)
            wait_for([home / ("launch-" + item) for item in names], child)
            starts = len(case.launches())
        finally:
            (home / "release-left").touch()
            (home / "release-right").touch()
            if child.poll() is None:
                child.send_signal(signal.SIGCONT)
                try:
                    output = child.communicate(timeout=35)
                except subprocess.TimeoutExpired:
                    child.terminate()
                    child.communicate(timeout=20)
                    raise
        assert child.returncode == 0, ("capacity did not run", output)
        assert reserved == 2 and starts == 1, ("capacity reservation and physical start", dynamic, reserved, starts)


def loop_oracle(binary, scratch, mode):
    source = pure_cycle()
    source["maxIssues"] = 8
    case = Case(binary, scratch, source)
    if mode == "loop":
        flags, used = ["--max-loop-iterations", "2"], 4
    elif mode == "precedence":
        flags, used = ["--max-loop-iterations", "2", "--max-steps", "3"], 3
    elif mode == "guard":
        flags, used = ["--disable-default-loop-guard"], 8
    else:
        flags, used = ["--max-loop-iterations", "7"], 8
    out = case.run(case.args(flags))
    assert out.stdout, ("budget never executed", out)
    state = json.loads(out.stdout)
    assert state["terminal"]["cause"] == "step_limit", ("wrong terminal cause", state)
    assert int(state["used"]) == used, ("effective issue ceiling", mode, state["used"])


def run_control(binary, scratch, witness):
    if witness in ("entry and typed payload", "node-scoped sandbox"):
        direct_cases(binary, scratch, short=True)
    elif witness in ("static", "dynamic"):
        capacity_oracle(binary, scratch, witness == "dynamic")
    elif witness in ("loop", "precedence", "guard", "authored"):
        loop_oracle(binary, scratch, witness)
    elif witness == "timeout":
        timeout_cases(binary, scratch, first_only=True)
    elif witness == "pin":
        pins_for_controls(binary, scratch)
    elif witness == "recovery":
        recover_cases(binary, scratch)
    else:
        raise ValueError(witness)


MUTATIONS = [
    ("entry", "flowplan/effective.odin", "g.entry = Step_Index(entry)", "_ = entry",
     "entry and typed payload", "entry and typed payload"),
    ("patch", "flowplan/effective.odin", "access^ = {level, .Stated}", "access.source = .Stated",
     "node-scoped sandbox", "node-scoped sandbox"),
    ("other-node", "flowplan/effective.odin", "access := &b.access[index]",
     "access := &b.access[(index + 1) % b.graph.n_nodes]", "node-scoped sandbox", "node-scoped sandbox"),
    ("drop-json", "flowplan/effective.odin", "lv.write_value(&writer, value)", 'lv.write(&writer, "null")',
     "entry and typed payload", "entry and typed payload"),
    ("stringify-bool", "launchvalues/encode.odin", 'return write(w, "true" if boolean(v) else "false")',
     'return write_text(w, "true" if boolean(v) else "false")', "entry and typed payload", "entry and typed payload"),
    ("static-width", "flowplan/local/view.odin", "e.items, min(e.concurrency, width)", "e.items, e.concurrency",
     "static", "capacity reservation and physical start"),
    ("dynamic-width", "flowplan/local/view.odin", "row.succ, row.b, row.conc = .Fanout, u32(e.join), min(e.concurrency, width)",
     "row.succ, row.b, row.conc = .Fanout, u32(e.join), e.concurrency", "dynamic", "capacity reservation and physical start"),
    ("loop-budget", "launchvalues/options.odin", "limit = steps + loop", "limit = loop",
     "loop", "effective issue ceiling"),
    ("budget-precedence", "launchvalues/options.odin", "if explicit != 0 {\n\t\tlimit = explicit",
     "if explicit != 0 && loop == 0 {\n\t\tlimit = explicit", "precedence", "effective issue ceiling"),
    ("guard-cap", "launchvalues/options.odin", "limit = min(host, 1_000_000)", "limit = min(host, steps)",
     "guard", "effective issue ceiling"),
    ("issue-cap", "launchvalues/options.odin", "min(limit, authored, host)", "min(limit, host)",
     "authored", "effective issue ceiling"),
    ("omit-explicit-entry-pin", "flowplan/effective.odin", "lv.hash_text(&ctx, options.entry)", "// omitted entry presence",
     "pin", "pin component"),
    ("omit-default-timeout-pin", "flowplan/effective.odin", "lv.hash_number(&ctx, options.step_timeout_ms)",
     "// omitted per-step cap", "pin", "pin component"),
    ("reread-entry", "runhost/effective_darwin.odin", "s.effective_values = e\n\treturn true, .None",
     'e.input.options.entry = ""\n\ts.effective_values = e\n\treturn true, .None', "recovery", "rehydrated resume"),
    ("timeout-cap", "flowrun/host_darwin.odin", "remaining = min(remaining, job.step_timeout_ms)",
     "remaining = min(remaining, rn.budget_ms)", "timeout", "step timeout"),
]


CLEAN_WITNESSES = ('entry and typed payload', 'node-scoped sandbox', 'static', 'dynamic', 'loop', 'precedence', 'guard', 'authored', 'pin', 'recovery', 'timeout')


def controls(work, tool, run_mutants):
    """Use a disposable source tree; the gate never edits checkout sources."""
    stage = work / "launch-values-product"
    stage.mkdir()
    shutil.copytree(ROOT / "odin", stage / "odin", symlinks=True,
                    ignore=shutil.ignore_patterns(".raven", "proofs", "*_test.odin"))
    for path in ("vendor", "examples", "tests"):
        (stage / path).symlink_to(ROOT / path, target_is_directory=True)

    def compile_driver(label):
        binary = stage / (label + "-noko")
        ok, _ = tool(f"launch-values-build-{label}", ["odin", "build", stage / "odin/cmd/noko",
                     *check_modes.plain(), "-define:RUNHOST_DRIVER=true", f"-out:{binary}"])
        assert ok, ("launch values build", label)
        return binary

    baseline = compile_driver("clean")
    for action in (stale_fences, recover_cases, expiry_before_issue, pins_for_controls):
        tool(f"launch-values-{action.__name__}",
             [sys.executable, "-B", __file__, action.__name__, baseline, work])
    for witness in CLEAN_WITNESSES:
        tool(f"launch-values-original-{witness}", [sys.executable, "-B", __file__, witness, baseline, work])
    if run_mutants is not None:
        run_mutants(stage, work, tool, compile_driver)


def product_mutants(stage, work, tool, compile_driver):
    assert tuple(dict.fromkeys(row[4] for row in MUTATIONS)) == CLEAN_WITNESSES
    for label, relative, old, new, witness, observation in MUTATIONS:
        source = stage / "odin" / relative
        original = source.read_text()
        assert original.count(old) == 1, (label, "mutation anchor")
        try:
            source.write_text(original.replace(old, new, 1))
            mutant = compile_driver(label)
            rejected, out = tool(f"launch-values-diverges-{label}",
                                 [sys.executable, "-B", __file__, witness, mutant, work], 1)
            assert rejected and "AssertionError:" in out and observation in out, (label, observation, out)
        finally:
            source.write_text(original)


if __name__ == "__main__":
    name, binary, scratch = sys.argv[1:]
    binary, scratch = Path(binary), Path(scratch)
    drivers = {action.__name__: action for action in (stale_fences, recover_cases, expiry_before_issue, pins_for_controls)}
    if name in drivers:
        drivers[name](binary, scratch)
    else:
        run_control(binary, scratch, name)
