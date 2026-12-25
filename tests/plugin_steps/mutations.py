#!/usr/bin/env python3
"""mutations.py WORK: each control edits a staged copy of the sources and must
make its named check fail for the stated reason. The unedited copy must pass
every one of those checks first. The checkout is never edited."""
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
    shutil.copytree(ROOT / "tests" / "plugin_steps", copy / "tests" / "plugin_steps")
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
        return cm.sh([sys.executable, "-B", "tests/plugin_steps/check.py", "case", name, str(out),
                      str(copy / "scratch")], copy)
    return run


def model(copy):
    return cm.sh(["quint", "test", str(copy / "odin/runhost/plugin_step.qnt"), "--backend=rust",
                  "--match", "crash_plain_run", "--seed=12345"], copy)


# name, file, [(old, new)], check, the text its failure must show
CONTROLS = [
    ("M1 every plugin repeats", "odin/flowcore/kinds.odin",
     [("case .Plugin:  return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared,",
       "case .Plugin:  return {input = true, recorded = true, evidence = true, versioned = true, repeat = .Always,")],
     case("crash_plain"), "a plugin is never repeated"),
    ("M2 the seal omits the targets", "odin/stepgrant/grant.odin",
     [("digest := g.targets[i]\n\t\t\tput_length(&ctx, 32)\n\t\t\tsha2.update(&ctx, digest[:])", "_ = g.targets[i]")],
     case("drift"), "drift replaced"),
    ("M3 no check at the start", "odin/runhost/plugin_host_darwin.odin",
     [("if fresh.digest != p.target.digest {", "if false && fresh.digest != p.target.digest {")],
     case("drift_live"), "drift_live"),
    ("M4 a closed pipe is ignored", "odin/pluginrun/guard_darwin.odin",
     [("sandbox.cancel(&guard_cancel)\n\t\t\twatching = false", "watching = false")],
     case("sigkill"), "the program dies with its owner"),
    ("M5 the copy is not compared", "odin/pluginrun/pin_darwin.odin",
     [("if sum != expected {return false}", "if false && sum != expected {return false}")],
     cm.unit("pluginrun", "a_changed_program_is_not_started"), "a_changed_program_is_not_started"),
    ("M6 output has no limit", "odin/pluginrun/types.odin",
     [("return {kind = .Output_Limit if over else .Cancelled}", "return {kind = .Cancelled}"),
      ("if over || r.output_lost {", "if r.output_lost {")],
     case("limits"), "limit raw"),
    ("M7 a missing G is ignored", "odin/pluginrun/types.odin",
     [("if s.eof && !s.started {", "if !s.started {")],
     cm.unit("pluginrun", "verdict_is_the_whole_table"), "verdict_is_the_whole_table"),
    ("M8 a grant is not needed", "odin/runhost/step_authority_darwin.odin",
     [("case .Plugin: return .Plugin in s.authority", "case .Plugin: return true")],
     cm.unit("runhost", "a_plugin_start_needs_its_grant"), "a_plugin_start_needs_its_grant"),
    ("M9 the model repeats silently", "odin/runhost/plugin_step.qnt",
     [("cur.phase == 1 or (cur.phase == 2 and cur.repeatable)", "cur.phase == 1 or cur.phase == 2")],
     model, "crash_plain_run"),
    ("M10 a failed stop is hidden", "odin/pluginrun/types.odin",
     [("if r.outcome == .Not_Stopped {return {kind = .Not_Stopped}}",
       "if over {return {kind = .Output_Limit}}\n\tif r.outcome == .Not_Stopped {return {kind = .Not_Stopped}}")],
     cm.unit("pluginrun", "the_guard_end_is_the_whole_table"), "the_guard_end_is_the_whole_table"),
]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = Path(sys.argv[1]).resolve()
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)

    def control(item):
        index, (name, path, edits, check, reason) = item
        copy = stage(work, "m%d" % index)
        source = copy / path
        text = source.read_text()
        for old, _ in edits:
            if text.count(old) != 1:
                return "%s: the edited text is found %d times" % (name, text.count(old))
        code, out = check(copy)
        if code != 0:
            return "%s: the unedited copy fails\n%s" % (name, out[-1500:])
        for old, new in edits:
            text = text.replace(old, new)
        source.write_text(text)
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
    print("plugin_steps mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
