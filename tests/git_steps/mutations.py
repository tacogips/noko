#!/usr/bin/env python3
"""mutations.py WORK [LOGS]: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason (section 16.4
of docs/migration/noko-git-steps.md). The unedited copy must pass every one of
those checks first. The checkout is never edited. M7 is the one control with two
edits: forcing needs the flag and the widened decision together. The runner, its
verdicts and the logs are those of tests/command_steps/mutations.py."""
import importlib.util
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
MODEL = "odin/gitstep/git_step.qnt"
# The test runners of the command controls.
_spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
cm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cm)


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    shutil.copytree(ROOT / "scripts", copy / "scripts")
    for part in ("command_steps", "git_steps"):
        shutil.copytree(ROOT / "tests" / part, copy / "tests" / part)
    (copy / "vendor").symlink_to(ROOT / "vendor")
    (copy / "examples").symlink_to(ROOT / "examples")
    return copy


def case(name):
    def run(copy):
        out = copy / "driver-bin"
        code, text = cm.sh(["odin", "build", "odin/runhost/tests/driver", *cm.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-define:GITSTEP_LOCAL_REMOTES=true",
                            "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return cm.sh([sys.executable, "-B", "tests/git_steps/check.py", "case", name, str(out),
                      str(copy / "scratch")], copy)
    return cm.judged_by_case(run, "git_steps", name)


# name, file, [(old, new)], check, the text its failure must show
CONTROLS = [
    ("M1 a commit permission allows a push", "odin/gitstep/decide.odin",
     [("return commit && push", "return commit")], cm.unit("gitstep", "decision_tables"), "decision_tables"),
    ("M2 a push needs no permission of its own", "odin/runhost/step_grant.odin",
     [("if req.git.push {given += {.Git_Push}}", "given += {.Git_Push}")], case("grants"), "grants run: a push step without its permission"),
    ("M3 the push permission is not sealed", "odin/stepgrant/grant.odin",
     [("push := [1]u8{1 if .Git_Push in g.given else 0}", "push := [1]u8{0}")],
     cm.unit("runhost", "git_fingerprint_covers_every_field"), "git_fingerprint_covers_every_field"),
    ("M4 the reflog scan reports no entry", "odin/gitstep/local/commit_darwin.odin",
     [("if subject != message {continue}", 'if subject != "" {continue}')],
     case("crash_then_user_commit"), "crash_then_user_commit reports the commit"),
    ("M5 the predecessor hash is not compared", "odin/runhost/git_host_darwin.odin",
     [("if !g.pred_ok || expected != g.pred_commit {", "if !g.pred_ok {")],
     case("push_wrong_hash"), "push_wrong_hash is refused with expected_commit"),
    ("M6 foreign staged paths pass", "odin/gitstep/local/commit_darwin.odin",
     [("if !listed {return nil, nil, refuse(.Staged)}", "if !listed {continue}")],
     case("commit_refusals_staged"), "commit_refusals staged is refused with staged"),
    ("M7 the push is forced", "odin/gitstep/local/push_darwin.odin",
     [('"push", "--porcelain",', '"push", "--force", "--porcelain",'), ("return .Other, {}", "return .Parent, {}")],
     case("push_diverged"), "push_diverged: the remote is not forced"),
    ("M8 the model sends without the permission", MODEL,
     [('s.phase == "push_send", pushAllowed(s.mayCommit, s.mayPush), s.remote == 0,',
       's.phase == "push_send", s.remote == 0,')],
     cm.quint_run(MODEL, "push_needs_permission_run"), "push_needs_permission_run"),
    ("M9 git is a supported builtin", "odin/noderun/plan.odin",
     [(" && k != .Git", "")], cm.unit("noderun", "sleep_and_data_operations_become_a_two_step_plan"),
     "sleep_and_data_operations_become_a_two_step_plan"),
    ("M10 the size check uses the shorter status", "odin/gitstep/local/commit_darwin.odin",
     [("c.in_.files, true); !fits", "c.in_.files, false); !fits")], case("crash_at_limit"), "crash_at_limit: one more byte is refused with too_large"),
    ("M11 the index lock is given up before the edit", "odin/gitstep/local/commit_darwin.odin",
     [("defer index_lock_release(&held)", "index_lock_release(&held)")], case("index_stage"), "index_stage: the competing stage is refused"),
    ("M12 the branch is not checked under the lock", "odin/gitstep/local/commit_darwin.odin",
     [("if h.kind != .Go || branch != c.branch || tip != commit {", "if h.kind != .Go || tip == {} {")],
     case("index_switch"), "index_switch: the other checkout is untouched"),
    ("M13 the branch is not locked through the install", "odin/gitstep/local/commit_darwin.odin",
     [("ref_lock_take(c.repo.common_dir, ref_lock)", "ref_lock_take(c.repo.common_dir, next_lock)")],
     case("index_refs_held"), "refs_held: the competing writers are refused"),
]


def main():
    cm.run_suite("git_steps", __doc__, CONTROLS, stage, sys.argv)


if __name__ == "__main__":
    main()
