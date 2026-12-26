#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited.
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
    for part in ("data_steps", "dynamic_fanout", "workflow_calls"):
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
        return cm.sh([sys.executable, "-B", "tests/workflow_calls/check.py", "case", name, str(out),
                      str(copy / "scratch")], copy)
    return cm.judged_by_case(run, "workflow_calls", name)


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 an unreadable try is skipped", "odin/workflowcall/decide.odin",
     "case .Uncertain: return .Uncertain, i", "case .Uncertain:",
     cm.unit("workflowcall", "tries_are_taken_in_order"), "tries_are_taken_in_order"),
    ("M2 a published child is not reopened", "odin/workflowcall/decide.odin",
     "case .Published: return .Reopen, i", "case .Published:",
     case("running"), "the same child is reopened"),
    ("M3 the width factor is gone", "odin/workflowcall/graph.odin",
     "saturate(int(e.width) * (1 + int(live[v])))", "saturate(1 + int(live[v]))",
     cm.unit("workflowcall", "graph_limits_are_exact"), "graph_limits_are_exact"),
    ("M4 an uncertain child is a failure", "odin/workflowcall/decide.odin",
     "if end == .Uncertain {return .Lost, .None}", "if end == .Uncertain {return .Failed, .None}",
     cm.unit("workflowcall", "an_uncertain_child_is_never_definite"), "an_uncertain_child_is_never_definite"),
    ("M5 only the root's own steps need a grant", "odin/runhost/call_tree_darwin.odin",
     "bits = s.calls.tree.callees.needs\n",
     "return plan_needs(s.plan)\n",
     case("refusals"), "the tree needs the commands grant"),
    ("M6 the report does not wait for children", "odin/runhost/call_view_darwin.odin",
     "if terminal {drain_slots(s)}", "if terminal {}",
     case("cancel"), "the child row is cancelled"),
    ("M7 the frozen file is not compared", "odin/runhost/call_tree_darwin.odin",
     "if reason != .None || sha256(buf[:n]) != s.binding_fp {", "if reason != .None {",
     case("tampered"), "a tampered callees file is refused"),
    ("M8 the model creates after a published try", "odin/workflowcall/calls.qnt",
     "cur.tries.nth(i) != 1)", "cur.tries.nth(i) == 0)",
     cm.quint_run("odin/workflowcall/calls.qnt", "reopen_run"), "reopen_run"),
    ("M9 the consent for calls is not set on a create", "odin/runhost/execute.odin",
     "s.calls.granted = plan.calls > 0\n", "s.calls.granted = false\n",
     case("values"), "a call with a text parameter succeeds"),
    ("M10 a damaged reservation hides its published child", "odin/workflowcall/decide.odin",
     "return .Published if record == .Valid else .Uncertain", "return .Published if record == .Valid else .Debris",
     case("damaged"), "a damaged reservation starts nothing"),
    ("M11 a rebuilt head counts without its receipt", "odin/runhost/call_host_darwin.odin",
     "wc.consumed_end(end, call_view_acknowledged(s))", "wc.consumed_end(end, true)",
     case("unacknowledged"), "an unacknowledged child end authorizes nothing"),
    ("M12 an absent try hides later evidence", "odin/workflowcall/decide.odin",
     "if action != .Create {return}", "if true {return}",
     case("gap"), "a lost earlier reservation starts nothing"),
]


def main():
    cm.run_suite("workflow_calls", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
