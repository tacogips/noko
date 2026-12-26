#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited."""
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests" / "command_steps"))
from children import run_jobs  # noqa: E402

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
    return run


def model(copy):
    # The model's own named run must notice a second child for one ticket.
    return cm.sh(["quint", "test", str(copy / "odin/workflowcall/calls.qnt"), "--backend=rust",
                  "--match", "reopen_run", "--seed=12345"], copy)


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
     model, "reopen_run"),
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
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = cm.claim_work(sys.argv[1])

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

    problems = [p for p in run_jobs(control, enumerate(CONTROLS, 1)) if p]
    for p in problems:
        print("FAIL " + p)
    print("workflow_calls mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
