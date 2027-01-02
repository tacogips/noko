#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited.
The runner, its verdicts and the logs are those of
tests/command_steps/mutations.py."""
from functools import wraps
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
# The staging and test runners of the command controls.
_spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)


def stage(work, name):
    copy = cm.stage(work, name)
    for part in ("data_steps", "dynamic_fanout"):
        shutil.copytree(ROOT / "tests" / part, copy / "tests" / part)
    # The staged check.py files import the check modes from scripts/.
    (copy / "scripts").mkdir()
    shutil.copy(ROOT / "scripts" / "check_modes.py", copy / "scripts" / "check_modes.py")
    return copy


def case(name):
    """One group of check.py against a driver built from the staged sources."""
    def run(copy):
        out = copy / "driver-bin"
        code, text = cm.sh(["odin", "build", "odin/runhost/tests/driver", *cm.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return cm.sh([sys.executable, "-B", "tests/dynamic_fanout/check.py", "case", name, str(out),
                      str(copy / "scratch")], copy)
    return cm.judged_by_case(run, "dynamic_fanout", name)



def restored_control(runner, check, source):
    """Keep the mutant verdict only if its byte-identical restoration passes."""
    @wraps(check)
    def run(copy):
        path = copy / source
        original = (ROOT / source).read_bytes()
        edited = path.read_bytes() != original
        verdict = check(copy)
        if not edited:
            return verdict
        path.write_bytes(original)
        if path.read_bytes() != original:
            return 2, "restoration changed the production source"
        commands = runner.EVIDENCE.path
        runner.EVIDENCE.path = commands.with_name(commands.stem + "-restored.log")
        try:
            status, output = check(copy)
            runner.EVIDENCE.path.with_name(commands.stem + "-restored-verdict.log").write_text(
                f"verdict {status}\n{output}")
        finally:
            runner.EVIDENCE.path = commands
        return verdict if status == 0 else (2, "restored check failed: " + output)

    return run

READINESS_SOURCE = "odin/flowcore/dependency_sched.odin"
_readiness_unit = cm.unit("runstate", "dependency_ready_order_requires_accepted_parents")


def readiness_control(copy):
    """Run the same named unit after restoring the staged mutant's exact bytes."""
    path = copy / READINESS_SOURCE
    original = (ROOT / READINESS_SOURCE).read_bytes()
    edited = path.read_bytes() != original
    result = _readiness_unit(copy)
    if not edited:
        return result
    path.write_bytes(original)
    if path.read_bytes() != original:
        return 2, "restoration changed the production source"
    edited_commands = cm.EVIDENCE.path
    cm.EVIDENCE.path = edited_commands.with_name("readiness-restored.commands.log")
    try:
        status, output = _readiness_unit(copy)
        cm.EVIDENCE.path.with_name("readiness-restored.log").write_text(f"verdict {status}\n{output}")
    finally:
        cm.EVIDENCE.path = edited_commands
    if status != 0:
        return 2, "restored readiness check failed: " + output
    return result


readiness_control.unit_verdict = True


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 no room for the join", "odin/flowcore/dynamic_sched.odin",
     "w.n - w.next + 1", "w.n - w.next",
     cm.unit("flowcore", "the_whole_wave_must_fit_the_budget"), "the_whole_wave_must_fit_the_budget"),
    ("M2 the join is in arrival order", "odin/runstate/dynamic.odin",
     "s.dyn.results[item] = {s.dyn.used, u32(len(bytes))}",
     "s.dyn.results[s.scheduler.wave.done - 1] = {s.dyn.used, u32(len(bytes))}",
     cm.unit("runstate", "the_join_is_in_item_order"), "the_join_is_in_item_order"),
    ("M3 the first repeated member wins", "odin/flowcore/dynamic.odin",
     "if fits && string(key[:key_size]) == name {found = value}",
     "if found < 0 && fits && string(key[:key_size]) == name {found = value}",
     cm.unit("flowcore", "items_are_read_as_written_by_hand"), "items_are_read_as_written_by_hand"),
    ("M4 two writers without a statement", "odin/flowplan/dynamic.odin",
     "e.concurrency > 1 && e.ownership == .Unstated", "false",
     cm.unit("flowplan", "two_writers_need_a_shared_workspace"), "two_writers_need_a_shared_workspace"),
    ("M5 the reason quotes the result", "odin/runhost/dynamic_host_darwin.odin",
     "payload = transmute([]u8)fr.items_failure(why)}", "payload = command.payload}",
     case("refusals"), "holds the fixed object"),
    ("M6 wide items under every header", "odin/runstate/dynamic.odin",
     "return fc.MAX_DYNAMIC_ITEMS if h.dynamic_items else fc.MAX_ITEMS", "return fc.MAX_DYNAMIC_ITEMS",
     cm.unit("runstore", "wide_items_need_header_five"), "wide_items_need_header_five"),
    ("M7 the binding of a command run", "odin/runhost/binding_plan.odin",
     "magic := BINDING_MAGIC_V2 if header.dynamic_items else BINDING_MAGIC_PLAN", "magic := BINDING_MAGIC_PLAN",
     cm.unit("runhost", "the_dynamic_binding_is_the_model_magic_with_the_version_two_header"),
     "the_dynamic_binding_is_the_model_magic_with_the_version_two_header"),
    ("M8 gather uses the plan's items", "odin/runhost/data_host_darwin.odin",
     "return dynamic_join_items(slot, fr.plan_items_from(plan, u32(source)))", "return true",
     case("gather"), "gather returns every item in order"),
    ("M10 issues before a parent is accepted", READINESS_SOURCE,
     "row.status != .Pending || !branch_ready(row.parents, w.accepted)", "row.status != .Pending",
     readiness_control, "dependency early issue"),
    ("M9 the model forgets the join", "odin/runstate/dynamic_wave.qnt",
     "cur.limit - cur.used < cur.n - cur.next + 1", "cur.limit - cur.used < cur.n - cur.next",
     cm.quint_run("odin/runstate/dynamic_wave.qnt", "short_budget_run"), "short_budget_run"),
    ("M11 mixed issuance uses one worker", READINESS_SOURCE,
     "step := dependency_worker(row, w.worker)", "step := w.worker",
     restored_control(cm, cm.unit("runstate", "mixed_durable_routes"), READINESS_SOURCE), "mixed issuance route"),
    ("M12 mixed uncertain dispatch is repeated", "odin/runstate/command_step.odin",
     "if e.key.ticket.wave != 0 && s.scheduler.wave.dependencies {return false}",
     "if e.key.ticket.wave != 0 && s.scheduler.wave.dependencies && s.mixed.source.ticket.serial == 0 {return false}",
     restored_control(cm, cm.unit("runstate", "mixed_durable_routes"), "odin/runstate/command_step.odin"),
     "mixed uncertain dispatch keeps custody"),
    ("M13 mixed accepted result can be overwritten", "odin/runstate/mixed.odin",
     "if t.item >= 2 || s.mixed.accepted[t.item].generation != 0 {return false}",
     "if t.item >= 2 {return false}",
     restored_control(cm, cm.unit("runstate", "mixed_durable_routes"), "odin/runstate/mixed.odin"),
     "mixed indexed acceptance is immutable"),

]


def main():
    cm.run_suite("dynamic_fanout", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
