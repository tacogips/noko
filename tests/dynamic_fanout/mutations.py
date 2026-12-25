#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited."""
import importlib.util
from pathlib import Path
import shutil
import sys
from concurrent.futures import ThreadPoolExecutor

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
    return run


def model(copy):
    # M9: the invariant must fail on the model's own named run.
    return cm.sh(["quint", "test", str(copy / "odin/runstate/dynamic_wave.qnt"), "--backend=rust",
                  "--match", "short_budget_run", "--seed=12345"], copy)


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
    ("M9 the model forgets the join", "odin/runstate/dynamic_wave.qnt",
     "cur.limit - cur.used < cur.n - cur.next + 1", "cur.limit - cur.used < cur.n - cur.next",
     model, "short_budget_run"),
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
        if code == 0 or "BUILD FAILED" in out or reason not in out:
            return "%s: not caught for its reason (rc=%d)\n%s" % (name, code, out[-1500:])
        print("caught " + name, flush=True)
        shutil.rmtree(copy, ignore_errors=True)
        return None

    with ThreadPoolExecutor(3) as pool:
        problems = [p for p in pool.map(control, enumerate(CONTROLS, 1)) if p]
    for p in problems:
        print("FAIL " + p)
    print("dynamic_fanout mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
