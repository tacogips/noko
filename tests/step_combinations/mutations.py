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

# The staging and test runners of the command controls.
_spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)


def stage(work, name):
    copy = cm.stage(work, name)
    for part in ("data_steps", "dynamic_fanout", "container_steps", "plugin_steps", "git_steps", "state_steps",
                 "step_combinations"):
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
                            "-define:RUNHOST_DRIVER=true",
                            "-define:GITSTEP_LOCAL_REMOTES=true", "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return cm.sh([sys.executable, "-B", "tests/step_combinations/check.py", "case", name, str(out),
                      str(copy / "scratch")], copy)
    return run


def stopped_replay(copy):
    """The model's stop run, replayed by a runner of the staged sources."""
    runner = copy / "replay-bin"
    code, text = cm.sh(["odin", "build", "odin/stepgrant/replay", *cm.check_modes.plain(), "-out:" + str(runner)], copy)
    if code != 0:
        return code, "BUILD FAILED " + text
    traces = copy / "traces"
    traces.mkdir(exist_ok=True)
    code, text = cm.sh(["quint", "test", str(copy / "odin/stepgrant/step_grants.qnt"), "--backend=rust",
                        "--match", "^stop_run$", "--seed=12345", "--out-itf", str(traces / "{test}.itf.json")], copy)
    if code != 0:
        return code, "TRACES FAILED " + text
    files = sorted(str(p) for p in traces.iterdir())
    if not files:
        return 1, "TRACES FAILED none written"
    return cm.sh([str(runner), *files], copy)


GATE = "odin/runhost/step_grant.odin"
ADMIT = "odin/stepgrant/admit.odin"
TREE = "odin/runhost/call_tree_darwin.odin"
AUTHORITY = "odin/runhost/step_authority_darwin.odin"

# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("U1 the seal leaves out the git section", "odin/stepgrant/grant.odin",
     "if .Git in g.given {", "if false {", case("git+command"), "resume another git"),
    ("U2 a permission without a step is taken", ADMIT,
     "if given == need {return .Granted}", "if need <= given {return .Granted}",
     case("data+sleep"), "with agent as well"),
    ("U3 a resume does not compare the value", ADMIT,
     "if !same_seal {return .Refused, {}}", "if false {return .Refused, {}}",
     case("data+command"), "resume another command"),
    ("U4 runs of agents and commands get the new format", "odin/stepgrant/grant.odin",
     "if g.given - {.Agent, .Command} == {} {", "if false {",
     cm.unit("runhost", "base_seals_are_unchanged"), "base_seals_are_unchanged"),
    ("U5 a child gets all of its parent's needs", "odin/runhost/call_host_darwin.odin",
     "sg.narrow(slot.parent_need, row_need)", "sg.narrow(slot.parent_need, row_need + slot.parent_need)",
     case("nested"), "each child holds its own value"),
    ("U6 git starts without its permission", AUTHORITY,
     "if .Git not_in s.authority {return false}", "if .Git not_in s.authority {return true}",
     cm.unit("runhost", "one_switch_decides_who_may_start"), "one_switch_decides_who_may_start"),
    ("U7 a resume leaves out the plugins of callees", TREE,
     "if !plugin_resolve(probe, out) || !add_own_targets(s, out, probe) {", "if !plugin_resolve(probe, out) {",
     case("changed"), "changed: restored"),
    ("U8 only direct calls below a fan-out are followed", "odin/workflowcall/graph.odin",
     "if e.present && (e.fanout || reached[u]) {reached[v] = true}",
     "if e.present && e.fanout {reached[v] = true}", case("call_git"), "a git callee 2 calls below"),
    ("U9 a stop keeps the authority", ADMIT,
     "if safety {return .Stop_Only, {}}", "if safety {return .Stop_Only, need}", stopped_replay, "field live"),
    ("U10 an allowed model is not looked at", GATE,
     "return len(req.allow_model) == 0 && !req.profile_mode", "return !req.profile_mode",
     case("modes"), "resume with an allowed model"),
    ("U11 a continue takes the stop exception", GATE,
     "return .Proceed if verdict == .Granted && launches else .Refuse",
     "return .Proceed if verdict != .Refused && launches else .Refuse",
     cm.unit("runhost", "resume_gate_decides_continue_and_waits"), "resume_gate_decides_continue_and_waits"),
    ("U12 a pending question is not shown again", GATE,
     "if op == .Resume && pending && !safety {", "if false {",
     cm.unit("runhost", "resume_gate_decides_continue_and_waits"), "resume_gate_decides_continue_and_waits"),
    ("U13 a child borrows the endpoint", "odin/runhost/container_host_darwin.odin",
     "s.container.endpoint = owned\n", "delete(owned, s.a)\n\t\ts.container.endpoint = frame.tree.endpoint\n",
     cm.unit("runhost", "a_child_owns_its_endpoint"), "a_child_owns_its_endpoint"),
    ("U14 the root resolves no engine for a callee", AUTHORITY,
     "root_needs := s.calls.frame == nil && .Container in tree_need(s)", "root_needs := false",
     case("deep"), "deep:"),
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
    print("step_combinations mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
