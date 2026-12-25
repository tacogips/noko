#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass that check first. The checkout is never edited."""
import importlib.util
from pathlib import Path
import shutil
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]

# The helpers of the command controls.
_spec = importlib.util.spec_from_file_location("command_mutations", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)
import check_modes  # noqa: E402  (its folder is on the path since the import above)
sh, unit = cm.sh, cm.unit


def stage(work, name):
    copy = cm.stage(work, name)
    shutil.copytree(ROOT / "tests" / "container_steps", copy / "tests" / "container_steps")
    shutil.copytree(ROOT / "scripts", copy / "scripts")
    return copy


def case(name):
    def run(copy):
        out = copy / "driver-bin"
        code, text = sh(["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(), "-define:RUNHOST_DRIVER=true",
                         "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return sh([sys.executable, "-B", "tests/container_steps/check.py", "case", name, str(out),
                   str(copy / "scratch")], copy)
    return run


def replay(copy):
    runner = copy / "replay-bin"
    code, text = sh(["odin", "build", "odin/runhost/container_replay", *check_modes.plain(), "-out:" + str(runner)], copy)
    if code != 0:
        return code, "BUILD FAILED " + text
    traces = copy / "traces"
    shutil.rmtree(traces, ignore_errors=True)
    traces.mkdir()
    code, text = sh(["quint", "run", str(copy / "odin/runhost/container_step.qnt"), "--backend=rust",
                     "--n-traces=1000", "--max-samples=1000", "--max-steps=60", "--seed=12345",
                     "--out-itf=" + str(traces / "t_{seq}.itf.json")], copy)
    if code != 0:
        return code, "TRACES FAILED " + text
    files = sorted(str(p) for p in traces.iterdir())
    if not files:
        return 1, "TRACES FAILED none written"
    return sh([str(runner), *files], copy)


OUTCOME = "odin/containerrun/outcome.odin"
HOST = "odin/runhost/container_host_darwin.odin"
NO_CANCEL_REMOVAL = ("case .Cancelled, .Lost: return true", "case .Cancelled: return false\n\tcase .Lost: return true")

# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 no removal after a cancel", OUTCOME, *NO_CANCEL_REMOVAL,
     unit("containerrun", "settle_is_the_whole_table"), "settle_is_the_whole_table"),
    ("M1 no removal after a cancel, run", OUTCOME, *NO_CANCEL_REMOVAL, case("cancel"), "cancel removes the container"),
    ("M2 an engine error is a result", OUTCOME,
     "end.kind == .Exited && end.code != ENGINE_EXIT {return .Result}", "end.kind == .Exited {return .Result}",
     unit("containerrun", "settle_is_the_whole_table"), "settle_is_the_whole_table"),
    ("M3 the container has a network", "odin/containerrun/client.odin", '"--network=none"', '"--network=bridge"',
     unit("containerrun", "run_arguments_are_exact"), "run_arguments_are_exact"),
    ("M4 the run path grants nothing", "odin/runhost/execute.odin",
     "s.authority = need\n", "s.authority = need - {.Container}\n", case("values"), "a chain of containers succeeds"),
    ("M5 no sweep", HOST,
     "guard := string(s.container.guard[:s.container.guard_n])\n\tfor active in rs.active_view(s.head) {",
     "guard := string(s.container.guard[:s.container.guard_n])\n\tfor active in rs.active_view(s.head) {\n\t\tif true {break}",
     case("killed_repeat"), "a repeatable step repeats"),
    ("M6 the endpoint is not sealed", "odin/stepgrant/grant.odin",
     "section(&ctx, .Container, 4 + len(g.endpoint))\n\t\tput_field(&ctx, g.endpoint)",
     "section(&ctx, .Container, 4)\n\t\tput_field(&ctx, \"\")",
     unit("runhost", "container_fingerprint_binds_every_part"), "container_fingerprint_binds_every_part"),
    ("M6 the endpoint is not sealed, run", "odin/stepgrant/grant.odin",
     "section(&ctx, .Container, 4 + len(g.endpoint))\n\t\tput_field(&ctx, g.endpoint)",
     "section(&ctx, .Container, 4)\n\t\tput_field(&ctx, \"\")", case("other_engine"), "another engine is refused"),
    ("M7 the attempt names the container", HOST,
     "key.ticket.wave, key.ticket.item})", "key.ticket.wave, key.ticket.item + u32(key.attempt)})",
     unit("runhost", "container_names_differ_by_ticket_and_binding"), "container_names_differ_by_ticket_and_binding"),
    ("M8 an unconfirmed removal is an engine failure", OUTCOME,
     "if !removed {return .Lost}", "if !removed {return .Engine_Failed}", replay, "outcome"),
    ("M9 a removal without its runner", HOST,
     "s.container.pins[i].runner = resolved", "if images {s.container.pins[i].runner = resolved}",
     case("settle_only"), "settled without what a start needs"),
]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = Path(sys.argv[1]).resolve()
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)

    def control(item):
        index, (name, path, old, new, check, reason) = item
        copy = stage(work, "m%d" % index)
        source = copy / path
        text = source.read_text()
        if text.count(old) != 1:
            return "%s: the edited text is found %d times" % (name, text.count(old))
        code, out = check(copy)
        if code != 0:
            return "%s: the unedited copy fails\n%s" % (name, out[-1500:])
        source.write_text(text.replace(old, new))
        code, out = check(copy)
        if code == 0 or "BUILD FAILED" in out or "TRACES FAILED" in out or reason not in out:
            return "%s: not caught for its reason (rc=%d)\n%s" % (name, code, out[-1500:])
        print("caught " + name, flush=True)
        shutil.rmtree(copy, ignore_errors=True)
        return None

    with ThreadPoolExecutor(3) as pool:
        problems = [p for p in pool.map(control, enumerate(CONTROLS, 1)) if p]
    for p in problems:
        print("FAIL " + p)
    print("container_steps mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
