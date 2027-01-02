#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits a staged copy of the sources and must
make its named check fail for the stated reason. The unedited copy must pass
every one of those checks first. The checkout is never edited.
The runner, its verdicts and the logs are those of
tests/command_steps/mutations.py."""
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
    return cm.judged_by_case(run, "plugin_steps", name)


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
     case("drift_live"), "drift_live refuses the changed program"),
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
     cm.quint_run("odin/runhost/plugin_step.qnt", "crash_plain_run"), "crash_plain_run"),
    ("M10 a failed stop is hidden", "odin/pluginrun/types.odin",
     [("if r.outcome == .Not_Stopped {return {kind = .Not_Stopped}}",
       "if over {return {kind = .Output_Limit}}\n\tif r.outcome == .Not_Stopped {return {kind = .Not_Stopped}}")],
     cm.unit("pluginrun", "the_guard_end_is_the_whole_table"), "the_guard_end_is_the_whole_table"),
]


def main():
    cm.run_suite("plugin_steps", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
