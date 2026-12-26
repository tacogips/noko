#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the sources
and must make its named check fail for the stated reason. The unedited copy must pass
that check first. The checkout is never edited. The runner, its verdicts and the logs
are those of tests/command_steps/mutations.py."""
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
# The helpers of the command controls.
_spec = importlib.util.spec_from_file_location("command_mutations", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)
unit = cm.unit


def stage(work, name):
    copy = cm.stage(work, name)
    shutil.copytree(ROOT / "tests" / "container_steps", copy / "tests" / "container_steps")
    shutil.copytree(ROOT / "scripts", copy / "scripts")
    shutil.copy(ROOT / "tests/private_scratch.py", copy / "tests/private_scratch.py")
    if not (copy / "scripts/odin_paths.py").exists():
        shutil.copy(ROOT / "scripts/odin_paths.py", copy / "scripts/odin_paths.py")
    return copy


def case(name):
    def run(copy):
        out = copy / "driver-bin"
        code, text = cm.sh(["odin", "build", "odin/runhost/tests/driver", *cm.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return cm.sh([sys.executable, "-B", "tests/container_steps/check.py", "case", name, str(out),
                      str(copy / "scratch")], copy)
    return cm.judged_by_case(run, "container_steps", name)


def container_traces(copy, directory):
    return ["quint", "run", str(copy / "odin/runhost/container_step.qnt"), "--backend=rust",
            "--n-traces=1000", "--max-samples=1000", "--max-steps=60", "--seed=12345",
            "--out-itf=" + str(directory / "t_{seq}.itf.json")]


replay = cm.traced_replay("odin/runhost/container_replay", "runhost-container-step", container_traces)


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
     "if !container_pin_runner(s, out, i, target.runner) {return false}",
     "if images {if !container_pin_runner(s, out, i, target.runner) {return false}}",
     case("settle_only"), "settled without what a start needs"),
    ("M12 timeout leaves its leader unreaped", "odin/containercli/engine_darwin.odin",
     "ops.kill(ops.data, pid)\n\t_ = ops.reap(ops.data, pid)",
     "ops.kill(ops.data, pid)\n\tif ops.data == nil || deadline != 500 * time.Millisecond {_ = ops.reap(ops.data, pid)}",
     unit("containercli", "a_failed_probe_leaves_no_member_of_its_group"), "the timed out leader stayed"),
    ("M13 unlink without ending the guest", "tests/container_steps/fake_engine.py",
     "if pid > 0:\n", "if False:\n", case("timeout"), "the timed out guest survived removal"),
]


def main():
    cm.run_suite("container_steps", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
