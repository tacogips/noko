#!/usr/bin/env python3
"""mutations.py WORK: each control edits one line of a staged copy of the
sources and must make its named check fail for the stated reason (section 16.4
of docs/migration/noko-git-steps.md). The unedited copy must pass every one of
those checks first. The checkout is never edited. M7 is the one control with two
edits: forcing needs the flag and the widened decision together."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
from mutation_work import claim_work  # noqa: E402

TIMEOUT = 1800
MODEL = "odin/gitstep/git_step.qnt"


def sh(argv, cwd):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=TIMEOUT, env=dict(os.environ))
    return done.returncode, done.stdout + done.stderr


def stage(work, name):
    copy = work / name
    copy.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", copy / "odin")
    shutil.copytree(ROOT / "scripts", copy / "scripts")
    for part in ("command_steps", "git_steps"):
        shutil.copytree(ROOT / "tests" / part, copy / "tests" / part)
    (copy / "vendor").symlink_to(ROOT / "vendor")
    return copy


def unit(package, *tests):
    def run(copy):
        fixture = copy / ("fixture-" + package.replace("/", "-"))
        (fixture / ".raven").mkdir(parents=True, exist_ok=True)
        leaf = package.rsplit("/", 1)[-1]
        names = ",".join("%s.%s" % (leaf, t) for t in tests)
        return sh(["odin", "test", str(copy / "odin" / package), *check_modes.plain(), "-define:ODIN_TEST_THREADS=1",
                   "-define:ODIN_TEST_NAMES=" + names, "-out:" + str(fixture / "tests")], fixture)
    return run


def case(name):
    def run(copy):
        out = copy / "driver-bin"
        code, text = sh(["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(), "-define:RUNHOST_DRIVER=true",
                         "-define:GITSTEP_LOCAL_REMOTES=true", "-out:" + str(out)], copy)
        if code != 0:
            return code, "BUILD FAILED " + text
        return sh([sys.executable, "-B", "tests/git_steps/check.py", "case", name, str(out), str(copy / "scratch")], copy)
    return run


def quint(name):
    def run(copy):
        return sh(["quint", "test", str(copy / MODEL), "--backend=rust", "--match", name, "--seed=12345"], copy)
    return run


# name, file, [(old, new)], check, the text its failure must show
CONTROLS = [
    ("M1 a commit permission allows a push", "odin/gitstep/decide.odin",
     [("return commit && push", "return commit")], unit("gitstep", "decision_tables"), "decision_tables"),
    ("M2 a push needs no permission of its own", "odin/runhost/step_grant.odin",
     [("if req.git.push {given += {.Git_Push}}", "given += {.Git_Push}")], case("grants"), "push_denied"),
    ("M3 the push permission is not sealed", "odin/stepgrant/grant.odin",
     [("push := [1]u8{1 if .Git_Push in g.given else 0}", "push := [1]u8{0}")],
     unit("runhost", "git_fingerprint_covers_every_field"), "git_fingerprint_covers_every_field"),
    ("M4 the reflog scan reports no entry", "odin/gitstep/local/commit_darwin.odin",
     [("if subject != message {continue}", 'if subject != "" {continue}')],
     case("crash_then_user_commit"), "crash_then_user_commit"),
    ("M5 the predecessor hash is not compared", "odin/runhost/git_host_darwin.odin",
     [("if !g.pred_ok || expected != g.pred_commit {", "if !g.pred_ok {")],
     case("push_wrong_hash"), "push_wrong_hash"),
    ("M6 foreign staged paths pass", "odin/gitstep/local/commit_darwin.odin",
     [("if !listed {return nil, nil, refuse(.Staged)}", "if !listed {continue}")],
     case("commit_refusals_staged"), "commit_refusals staged"),
    ("M7 the push is forced", "odin/gitstep/local/push_darwin.odin",
     [('"push", "--porcelain",', '"push", "--force", "--porcelain",'), ("return .Other, {}", "return .Parent, {}")],
     case("push_diverged"), "push_diverged"),
    ("M8 the model sends without the permission", MODEL,
     [('s.phase == "push_send", pushAllowed(s.mayCommit, s.mayPush), s.remote == 0,',
       's.phase == "push_send", s.remote == 0,')],
     quint("push_needs_permission_run"), "push_needs_permission_run"),
    ("M9 git is a supported builtin", "odin/noderun/plan.odin",
     [(" && k != .Git", "")], unit("noderun", "sleep_and_data_operations_become_a_two_step_plan"),
     "sleep_and_data_operations_become_a_two_step_plan"),
    ("M10 the size check uses the shorter status", "odin/gitstep/local/commit_darwin.odin",
     [("c.in_.files, true); !fits", "c.in_.files, false); !fits")], case("crash_at_limit"), "crash_at_limit"),
    ("M11 the index lock is given up before the edit", "odin/gitstep/local/commit_darwin.odin",
     [("defer index_lock_release(&held)", "index_lock_release(&held)")], case("index_stage"), "index_stage"),
    ("M12 the branch is not checked under the lock", "odin/gitstep/local/commit_darwin.odin",
     [("if h.kind != .Go || branch != c.branch || tip != commit {", "if h.kind != .Go || tip == {} {")],
     case("index_switch"), "index_switch"),
    ("M13 the branch is not locked through the install", "odin/gitstep/local/commit_darwin.odin",
     [("ref_lock_take(c.repo.common_dir, ref_lock)", "ref_lock_take(c.repo.common_dir, next_lock)")],
     case("index_refs_held"), "refs_held: the competing writers are refused"),
]


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    work = claim_work(sys.argv[1])

    def control(item):
        index, (name, path, edits, check, reason) = item
        copy = stage(work, "m%d" % index)
        source = copy / path
        text = source.read_text()
        for old, _ in edits:
            if text.count(old) != 1:
                return "%s: the edited text %r is found %d times" % (name, old, text.count(old))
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
    print("git_steps mutations: %d controls, %d failures" % (len(CONTROLS), len(problems)))
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
