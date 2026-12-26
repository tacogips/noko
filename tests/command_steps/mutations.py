#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason. The unedited
copy must pass every one of those checks first. The checkout is never edited."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import mutation_unit  # noqa: E402
from mutation_work import claim_work  # noqa: E402

TIMEOUT = 1800


def sh(argv, cwd, env=None):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=TIMEOUT,
                          env={**os.environ, **(env or {})})
    return done.returncode, done.stdout + done.stderr


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    shutil.copytree(ROOT / "tests" / "command_steps", copy / "tests" / "command_steps")
    # The staged harness reads stored journals with the independent decoder.
    (copy / "tests" / "answer_cross").mkdir()
    shutil.copy(ROOT / "tests" / "answer_cross" / "journal.py", copy / "tests" / "answer_cross" / "journal.py")
    shutil.copytree(ROOT / "examples", copy / "examples")
    (copy / "vendor").symlink_to(ROOT / "vendor")
    return copy


def command_stage(work, name):
    """The stage of these controls. The wrappers of stage() add their own
    scripts folder, so this one stays apart."""
    copy = stage(work, name)
    # The staged check.py imports the check modes from scripts/.
    (copy / "scripts").mkdir()
    shutil.copy(ROOT / "scripts" / "check_modes.py", copy / "scripts" / "check_modes.py")
    return copy


def unit(package, *tests):
    """Tests of odin/<package>, whose package name is <package>."""
    return mutation_unit.unit(package, package, tests)


def case(name, kind="driver"):
    def run(copy):
        out = copy / (kind + "-bin")
        if kind == "driver":
            build = ["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(), "-define:RUNHOST_DRIVER=true", "-out:" + str(out)]
        else:
            build = ["odin", "build", "tests/command_steps/consumer", *check_modes.plain(), "-out:" + str(out)]
        code, text = sh(build, copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return sh([sys.executable, "-B", "tests/command_steps/check.py", "case", name, str(out),
                   str(copy / "scratch")], copy)
    return run


def replay(copy):
    # Run directories of Raven belong to the checkout, so the traces of the
    # staged model are replayed by a runner built from the staged sources.
    runner = copy / "replay-bin"
    code, text = sh(["odin", "build", "odin/runhost/command_replay", *check_modes.plain(), "-out:" + str(runner)], copy)
    if code != 0:
        return code, "BUILD FAILED " + text
    traces = copy / "traces"
    traces.mkdir(exist_ok=True)
    code, text = sh(["quint", "run", str(copy / "odin/runhost/command_step.qnt"), "--backend=rust",
                     "--n-traces=400", "--max-samples=400", "--max-steps=60", "--seed=12345",
                     "--out-itf=" + str(traces / "t_{seq}.itf.json")], copy)
    if code != 0:
        return code, "TRACES FAILED " + text
    files = sorted(str(p) for p in traces.iterdir())
    if not files:
        return 1, "TRACES FAILED none written"
    return sh([str(runner), *files], copy)


# name, file, old, new, check, the text its failure must show
CONTROLS = [
    ("M1 every command repeats", "odin/flowcore/plan.odin",
     "case .Declared: return n.repeatable", "case .Declared: return true",
     case("crash_plain"), "is never repeated"),
    ("M2 the guard signals one process", "odin/commandrun/guard_darwin.odin",
     "g_kill(-me, sig)", "g_kill(me, sig)", case("sigkill"), "sigkill ends the whole process group"),
    ("M3 a lost owner is ignored", "odin/commandrun/wire.odin",
     "case .Owner_Gone: return .Done, .Kill_Group\n\t\t}\n\tcase .Stopping:",
     "case .Owner_Gone: return .Running, .None\n\t\t}\n\tcase .Stopping:",
     unit("commandrun", "guard_decisions_are_the_whole_table"), "guard_decisions_are_the_whole_table"),
    ("M4 truncation is never stated", "odin/commandrun/command.odin",
     'put(&w, "true" if truncated else "false")', 'put(&w, "false")',
     unit("commandrun", "limits_are_stated"), "limits_are_stated"),
    ("M5 no room to mask a split secret", "odin/commandrun/command.odin",
     "CAPTURE_BYTES :: KEEP_BYTES + MAX_SECRET", "CAPTURE_BYTES :: KEEP_BYTES",
     unit("commandrun", "secrets_are_masked_wherever_they_start"), "secrets_are_masked_wherever_they_start"),
    ("M6 no access check for commands", "odin/runhost/access_rule.odin",
     "r = command_access_check(plan)", "r = {}", case("refusals"), "read-only by node"),
    ("M7 a repeat outranks a stop", "odin/runstate/transition.odin",
     "if guard.priority == .Proceed {\n\t\t// Version two",
     "if repeat {guard = {}}\n\tif guard.priority == .Proceed {\n\t\t// Version two",
     replay, "cause"),
    ("M8 a plain binding header", "odin/runhost/binding_plan.odin",
     "plain, boot, fingerprint, .V2)", "plain, boot, fingerprint, .V1)",
     unit("runhost", "command_binding_is_the_plan_magic_with_the_version_two_header"),
     "command_binding_is_the_plan_magic"),
    ("M9 recovery without a grant", "odin/runhost/execute.odin",
     "!rs.can_repeat(s.head, s.plan))", "true)", case("crash_repeatable"), "resume needs the grant"),
    ("M10 any reader takes the command flag", "odin/runstore/codec.odin",
     "if !valid || contract != .V1 || header.commands {", "if !valid || contract != .V1 {",
     unit("runstore", "command_header_is_version_four_and_only_the_journal_readers_take_it"),
     "command_header_is_version_four"),
    ("M11 evidence needs a single closure", "odin/sessiondiff/fold.odin",
     "rec.event.outcome != .Failed || !ref_present", "rec.event.outcome != .Failed || rec.closed_count != 1 || !ref_present",
     unit("sessiondiff", "a_failed_command_closes_its_sibling_in_the_same_record"),
     "a_failed_command_closes_its_sibling"),
    ("M12 a failed flag change is ignored", "odin/commandrun/guard_darwin.odin",
     "return flags >= 0 && guard_fcntl(g, fd, F_SETFL, flags | O_NONBLOCK) != -1",
     "_ = guard_fcntl(g, fd, F_SETFL, flags | O_NONBLOCK)\n\treturn flags >= 0",
     unit("commandrun", "spawn_checks_every_flag_before_the_fork"), "spawn_checks_every_flag_before_the_fork"),
]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = claim_work(sys.argv[1])

    def control(item):
        index, (name, path, old, new, check, reason) = item
        copy = command_stage(work, "m%d" % index)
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

    with ThreadPoolExecutor(2) as pool:
        problems = [p for p in pool.map(control, enumerate(CONTROLS, 1)) if p]
    for p in problems:
        print("FAIL " + p)
    print("command_steps mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
