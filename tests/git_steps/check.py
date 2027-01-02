#!/usr/bin/env python3
"""Black box checks of git steps (docs/migration/noko-git-steps.md).

    check.py pure CONSUMER SCRATCH      configuration and URL rules against a
                                        second implementation written here
    check.py records DRIVER SCRATCH     old plans keep their stored form
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko; crash cuts need the driver
    check.py noko NOKO SCRATCH          the other CLI surfaces
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

Every repository, bare remote, HOME and store is made below SCRATCH. Commit
hashes are computed here with hashlib. No network address is contacted: the
only remotes are local directories, which only the check driver accepts."""
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback
from urllib.parse import quote

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import rules  # noqa: E402

# The harness of the command checks: private HOME, store and binary.
_spec = importlib.util.spec_from_file_location("command_checks", ROOT / "tests" / "command_steps" / "check.py")
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

# The commit this slice starts from.
BASE_COMMIT = "9b6f091c003b09ae7ef76bc98b7a0dd85127aa21"
GIT = "/usr/bin/git"
NAME, EMAIL = "Ada Tester", "ada@example.invalid"
MARK = "canary-7c1e-private"
LIMIT = 65536
COMMIT_OP, PUSH_OP = "noko/git-commit", "noko/git-push"


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


# ---------------------------------------------------------------- repositories

def git_env(home):
    return {"PATH": "/usr/bin:/bin", "HOME": str(home), "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": NAME, "GIT_AUTHOR_EMAIL": EMAIL,
            "GIT_COMMITTER_NAME": NAME, "GIT_COMMITTER_EMAIL": EMAIL, "GIT_AUTHOR_DATE": "@1000000000 +0000",
            "GIT_COMMITTER_DATE": "@1000000000 +0000"}


BASE_FILES = {"a.txt": ("100644", b"one\n"), "gone.txt": ("100644", b"gone\n"), "other.txt": ("100644", b"other\n"),
              "src/parse.c": ("100644", b"int parse;\n")}


def put(root, path, data, mode="100644"):
    target = root / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)
    os.chmod(target, 0o755 if mode == "100755" else 0o644)


def object_id(algorithm, kind, body):
    return hashlib.new(algorithm, b"%s %d\0" % (kind, len(body)) + body).hexdigest()


def tree_id(algorithm, files):
    """The tree of {path: (mode, data)}. A directory sorts as its name with a slash."""
    entries, below = [], {}
    for path, (mode, data) in files.items():
        if "/" in path:
            head, rest = path.split("/", 1)
            below.setdefault(head, {})[rest] = (mode, data)
        else:
            entries.append((path.encode(), mode.encode(), object_id(algorithm, b"blob", data), path.encode()))
    for head, inner in below.items():
        entries.append((head.encode() + b"/", b"40000", tree_id(algorithm, inner), head.encode()))
    body = b"".join(mode + b" " + name + b"\0" + bytes.fromhex(oid) for _, mode, oid, name in sorted(entries))
    return object_id(algorithm, b"tree", body)


def commit_id(algorithm, files, parent, message, seconds):
    who = "%s <%s> %d +0000" % (NAME, EMAIL, seconds)
    body = "tree %s\nparent %s\nauthor %s\ncommitter %s\n\n%s\n" % (
        tree_id(algorithm, files), parent, who, who, message)
    return object_id(algorithm, b"commit", body.encode())


class Repo:
    """A private repository with one base commit, beside the store of `h`."""

    def __init__(self, h, name="repo", algorithm="sha1", files=None):
        self.h, self.path, self.algorithm = h, h.root / name, algorithm
        self.githome = h.root / "githome"
        self.githome.mkdir(exist_ok=True)
        self.path.mkdir()
        extra = ["--object-format=sha256"] if algorithm == "sha256" else []
        self.git("init", "-q", "-b", "main", *extra)
        self.git("config", "user.name", NAME)
        self.git("config", "user.email", EMAIL)
        self.files = dict(BASE_FILES if files is None else files)
        for path, (mode, data) in self.files.items():
            put(self.path, path, data, mode)
        if self.files:
            self.git("add", "-A")
            self.git("commit", "-q", "-m", "base")

    def git(self, *args, cwd=None, stdin=None, check=True):
        done = subprocess.run([GIT, "-C", str(cwd or self.path), *args], env=git_env(self.githome), input=stdin,
                              capture_output=True, timeout=TIMEOUT)
        if check and done.returncode != 0:
            raise RuntimeError("git %r: %r" % (args, done.stderr[-500:]))
        return done

    def out(self, *args, cwd=None):
        return self.git(*args, cwd=cwd).stdout.decode().strip()

    def tip(self, ref="HEAD", cwd=None):
        done = self.git("rev-parse", "-q", "--verify", ref, cwd=cwd, check=False)
        return done.stdout.decode().strip() or None

    def index(self):
        path = Path(self.out("rev-parse", "--path-format=absolute", "--git-path", "index"))
        return path.read_bytes() if path.exists() else None

    def worktree(self):
        found = {}
        for root, dirs, names in os.walk(self.path):
            dirs[:] = [d for d in dirs if d != ".git"]
            for name in names:
                path = Path(root) / name
                if name == ".git":
                    continue
                key = str(path.relative_to(self.path))
                found[key] = os.readlink(path) if path.is_symlink() else path.read_bytes()
        return found

    def state(self):
        return (self.tip(), self.index(), self.worktree())

    def tokens(self, ref="main"):
        """The reflog entries that git steps wrote."""
        listing = self.out("log", "--walk-reflogs", "--format=%gs", ref)
        return [line for line in listing.splitlines() if line.startswith("noko-git-step:")]

    def objects(self):
        return sorted(str(p) for p in (self.path / ".git" / "objects").rglob("*") if p.is_file())

    def seconds(self, ref="HEAD", cwd=None):
        for line in self.out("cat-file", "commit", ref, cwd=cwd).splitlines():
            if line.startswith("committer "):
                return int(line.split()[-2])
        raise RuntimeError("no committer line")

    def foreign_commit(self, ref, message="foreign", tree_of=None):
        """A commit made by someone else, without touching the index."""
        parent = self.tip(ref)
        tree = self.out("rev-parse", (tree_of or parent) + "^{tree}")
        commit = self.out("commit-tree", tree, "-p", parent, "-m", message)
        self.git("update-ref", ref, commit)
        return commit

    def bare(self, name="remote.git"):
        """A local bare remote that holds the base commit, set as the upstream."""
        path = self.h.root / name
        extra = ["--object-format=sha256"] if self.algorithm == "sha256" else []
        self.git("init", "-q", "--bare", "-b", "main", *extra, str(path), cwd=self.h.root)
        self.git("push", "-q", str(path), "main")
        self.git("remote", "add", "origin", "file://" + quote(str(path)))
        self.git("config", "branch.main.remote", "origin")
        self.git("config", "branch.main.merge", "refs/heads/main")
        return path


# ---------------------------------------------------------------- plans

def commit_node(identity="save", message="{{message}}", files="{{files}}"):
    return {"id": identity, "kind": "git", "git": {"op": COMMIT_OP, "config": {
        "allowCommit": True, "commitMessageTemplate": message, "committedFilesTemplate": files}}}


def push_node(identity="send", expected="{{git.commitHash}}"):
    return {"id": identity, "kind": "git", "git": {"op": PUSH_OP, "config": {
        "allowPush": True, "expectedCommitHashTemplate": expected}}}


def write_plan(h, nodes, name="plan.json"):
    path = h.root / name
    path.write_text(compact({
        "format": "noko-plan-2", "id": "t", "entryStepId": nodes[0]["id"], "nodes": nodes,
        "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
        "transitions": [{"fromStepId": a["id"], "target": {"kind": "local", "toStepId": b["id"]}}
                        for a, b in zip(nodes, nodes[1:])]}))
    return str(path)


def job_plan(h, message, files, push=False, expected="{{git.commitHash}}", name="plan.json"):
    """A literal step that states message and files, a commit and maybe a push."""
    nodes = [{"id": "s", "kind": "literal", "text": compact({"message": message, "files": files})}, commit_node()]
    if push:
        nodes.append(push_node(expected=expected))
    return write_plan(h, nodes, name)


def grant(repo, push=False, path=None):
    flags = ["--git-repo", str(path or repo.path), "--allow-git-commit"]
    return flags + ["--allow-git-push"] if push else flags


def run(h, repo, plan, *flags, push=False, env=None, path=None):
    return h.run(plan, *flags, env=env, grant=grant(repo, push, path))


def commit_output(commit, message, files, already=False, branch="refs/heads/main"):
    return compact({"git": {"branch": branch, "commitHash": commit, "commitMessage": message,
                            "committedFiles": sorted(files), "operation": "commit",
                            "status": "already-committed" if already else "committed"}}).encode()


def push_output(commit, already=False):
    return compact({"git": {"commitHash": commit, "operation": "push", "pushedBranch": "refs/heads/main",
                            "pushedRemote": "origin",
                            "status": "already-pushed" if already else "pushed"}}).encode()


def stored(h, want):
    return any(want in blob for blob in cs.results(h))


def succeeded(done, what):
    expect(done.returncode == 0 and cause(done) == "succeeded", what + " " + describe(done))


def step_refused(done, reason, what, op=COMMIT_OP):
    rows = view(done).get("stepFailures") or [{}]
    expect(done.returncode == 1 and cause(done) == "failed" and
           rows[0].get("result") == {"status": "failed", "op": op, "reason": reason},
           what + " is refused with " + reason + " " + describe(done))


def nothing_stored(h):
    return not any(p.name != "owner.lock" for p in h.store.iterdir())


CHANGE = ["a.txt", "gone.txt", "new.txt", "run.sh"]


def change(repo):
    """A new, a changed, an executable and a deleted file, and one that stays."""
    put(repo.path, "a.txt", b"two\n")
    put(repo.path, "new.txt", b"new\n")
    put(repo.path, "run.sh", b"#!/bin/sh\n", "100755")
    (repo.path / "gone.txt").unlink()
    put(repo.path, "other.txt", b"other changed\n")
    after = dict(repo.files)
    del after["gone.txt"]
    after["a.txt"] = ("100644", b"two\n")
    after["new.txt"] = ("100644", b"new\n")
    after["run.sh"] = ("100755", b"#!/bin/sh\n")
    return after


def exact_commit(repo, after, parent, message, started, what, ref="HEAD", cwd=None):
    """The tip is the commit computed here; only its time comes from noko."""
    seconds = repo.seconds(ref, cwd=cwd)
    expect(int(started) <= seconds <= int(time.time()) + 1, what + " commit time %d" % seconds)
    want = commit_id(repo.algorithm, after, parent, message, seconds)
    expect(repo.tip(ref, cwd=cwd) == want, what + " the commit hash is exact: %s want %s" % (repo.tip(ref, cwd=cwd), want))
    return want


# ---------------------------------------------------------------- commit

def case_commit(binary, scratch, algorithm):
    what = "commit_" + algorithm
    h = cs.Home(binary, scratch, what)
    repo = Repo(h, algorithm=algorithm)
    after, parent = change(repo), repo.tip()
    started = time.time()
    done = run(h, repo, job_plan(h, "  Fix the parser \n", CHANGE))
    succeeded(done, what)
    commit = exact_commit(repo, after, parent, "Fix the parser", started, what)
    expect(stored(h, commit_output(commit, "Fix the parser", CHANGE)), what + " output %r" % cs.results(h))
    expect(repo.out("diff", "--cached", "--name-only") == "", what + " the index is the new tree")
    expect(repo.out("diff", "--name-only") == "other.txt", what + " other changes stay")
    expect(len(repo.tokens()) == 1, what + " one reflog entry %r" % repo.tokens())
    leftover = [p.name for p in (repo.path / ".git").iterdir() if p.name.startswith("noko-")]
    expect(not leftover, what + " private files are removed %r" % leftover)


def case_commit_worktree(binary, scratch):
    h = cs.Home(binary, scratch, "linked")
    main = Repo(h)
    linked = h.root / "linked"
    main.git("worktree", "add", "-q", str(linked), "-b", "side")
    put(linked, "a.txt", b"side\n")
    after = dict(main.files)
    after["a.txt"] = ("100644", b"side\n")
    parent, started = main.tip(), time.time()
    done = run(h, main, job_plan(h, "side change", ["a.txt"]), path=linked)
    succeeded(done, "commit_worktree")
    commit = exact_commit(main, after, parent, "side change", started, "commit_worktree", cwd=linked)
    expect(stored(h, commit_output(commit, "side change", ["a.txt"], branch="refs/heads/side")),
           "commit_worktree output %r" % cs.results(h))
    expect(main.tip("main") == parent, "commit_worktree leaves main alone")


def refusal_row(binary, scratch, row, reason, prepare, files=("a.txt",), message="m", files_of=None):
    """One row of commit_refusals: exact evidence and an untouched repository."""
    what = "commit_refusals " + row
    h = cs.Home(binary, scratch, "refuse_" + row)
    repo = Repo(h, files={} if row == "no_commit" else None)
    put(repo.path, "a.txt", b"two\n")
    prepare(repo)
    before = repo.state()
    done = run(h, repo, job_plan(h, message, files_of or list(files)))
    step_refused(done, reason, what)
    expect(repo.state() == before, what + " leaves branch, index and worktree unchanged")


def stage_other(repo):
    put(repo.path, "other.txt", b"staged\n")
    repo.git("add", "other.txt")


def attributes(repo):
    put(repo.path, ".gitattributes", b"*.txt filter=x\n")


REFUSALS = [
    ("staged", "staged", stage_other, {}),
    ("unchanged", "unchanged", lambda r: None, {"files": ("a.txt", "other.txt")}),
    ("symlink", "file", lambda r: os.symlink("a.txt", r.path / "link"), {"files": ("link",)}),
    ("hard_link", "file", lambda r: os.link(r.path / "a.txt", r.path / "twin"), {"files": ("twin",)}),
    ("missing", "file", lambda r: None, {"files": ("nothing.txt",)}),
    ("wrong_case", "file", lambda r: put(r.path, "src/parse.c", b"int other;\n"), {"files": ("Src/parse.c",)}),
    ("filter", "filter", attributes, {}),
    ("locked", "locked", lambda r: (r.path / ".git" / "index.lock").write_bytes(b""), {}),
    ("detached", "detached", lambda r: r.git("update-ref", "--no-deref", "HEAD", r.tip()), {}),
    ("no_commit", "no_commit", lambda r: None, {}),
    ("index", "index", lambda r: r.git("update-index", "--skip-worktree", "a.txt"), {}),
    ("files", "files", lambda r: None, {"files": ("../escape",)}),
    ("message", "message", lambda r: None, {"message": "   "}),
]


def case_refusal(binary, scratch, row):
    for name, reason, prepare, more in REFUSALS:
        if name == row:
            refusal_row(binary, scratch, name, reason, prepare, **more)


def padded(target):
    """File names whose compact JSON list is exactly `target` bytes."""
    names, total = [], 1
    while total + 203 < target - 40:
        names.append(("d/f%04d" % len(names)).ljust(200, "x"))
        total += 203
    names.append("d/last".ljust(target - total - 3, "y"))
    if len(compact(names)) != target:
        raise RuntimeError("padding is wrong")
    return names


def literal_commit(h, message, files, name="plan.json"):
    """The files and the message stand in the configuration itself."""
    return write_plan(h, [{"id": "s", "kind": "literal", "text": "{}"}, commit_node(message=message, files=files)], name)


def case_too_large(binary, scratch):
    """The result cannot be stored, which is seen before any object is written."""
    h = cs.Home(binary, scratch, "too_large")
    repo = Repo(h)
    files = padded(61400)
    for path in files:
        put(repo.path, path, b"x\n")
    before, objects = repo.state(), repo.objects()
    done = run(h, repo, literal_commit(h, "m" * 4000, files))
    step_refused(done, "too_large", "commit_refusals too_large")
    expect(repo.state() == before and repo.objects() == objects, "commit_refusals too_large writes nothing")


def case_planted(binary, scratch):
    """Nothing planted in a repository or a user's configuration ever runs."""
    marker_script = "#!/bin/sh\necho ran >> \"$0.marker\"\n"
    h = cs.Home(binary, scratch, "hooks")
    repo = Repo(h)
    hooks = repo.path / ".git" / "hooks"
    hooks.mkdir(exist_ok=True)
    for name in ("pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-index-change",
                 "reference-transaction", "pre-auto-gc", "post-checkout", "fsmonitor-watchman", "pre-push"):
        (hooks / name).write_text(marker_script)
        os.chmod(hooks / name, 0o755)
    put(repo.path, "a.txt", b"two\n")
    (Path(h.env(None)["HOME"]) / ".gitconfig").write_text(
        "[core]\n\tfsmonitor = %s\n\thooksPath = %s\n" % (hooks / "pre-commit", hooks))
    done = run(h, repo, job_plan(h, "m", ["a.txt"]))
    succeeded(done, "planted hooks")
    expect(not list(h.root.rglob("*.marker")), "planted hooks never run")

    for row, text in (("filter", '[filter "x"]\n\tclean = %s\n'), ("fsmonitor", "[core]\n\tfsmonitor = %s\n"),
                      ("sshCommand", "[core]\n\tsshCommand = %s\n"), ("hooksPath", "[core]\n\thooksPath = %s\n")):
        h = cs.Home(binary, scratch, "planted_" + row)
        repo = Repo(h)
        script = h.root / "planted.sh"
        script.write_text(marker_script)
        os.chmod(script, 0o755)
        config = repo.path / ".git" / "config"
        config.write_text(config.read_text() + text % script)
        put(repo.path, "a.txt", b"two\n")
        done = run(h, repo, job_plan(h, "m", ["a.txt"]))
        expect(done.returncode == 1 and "git_config" in done.stderr and nothing_stored(h),
               "planted %s is refused %s" % (row, describe(done)))
        expect(not list(h.root.rglob("*.marker")), "planted %s never runs" % row)


def case_preflight(binary, scratch):
    def row(name, code, prepare, path_of=None, push=False):
        h = cs.Home(binary, scratch, "preflight_" + name)
        repo = Repo(h)
        prepare(h, repo)
        path = path_of(h, repo) if path_of else repo.path
        done = run(h, repo, job_plan(h, "m", ["a.txt"], push=push), push=push, path=path)
        expect(done.returncode == 1 and code in done.stderr and nothing_stored(h),
               "preflight %s says %s and creates nothing %s" % (name, code, describe(done)))

    row("not_a_repository", "git_repository", lambda h, r: None, path_of=lambda h, r: h.work)
    row("below_the_top", "git_repository", lambda h, r: None, path_of=lambda h, r: r.path / "src")
    row("include", "git_config", lambda h, r: r.git("config", "include.path", "x"))
    row("identity", "git_identity", lambda h, r: r.git("config", "--unset", "user.name"))
    row("user_config", "git_user_config",
        lambda h, r: (Path(h.env(None)["HOME"]) / ".gitconfig").write_text("[broken\n"), push=True)


def usable(h):
    return job_plan(h, "m", ["a.txt"], name="commit.json"), job_plan(h, "m", ["a.txt"], push=True, name="push.json")


def refused_grant(h, done, code, what):
    expect(done.returncode != 0 and code in done.stderr and ("push_denied" in done.stderr) == (code == "push_denied"),
           "%s is %s %s" % (what, code, describe(done)))


def case_grants(binary, scratch):
    h = cs.Home(binary, scratch, "grants")
    repo = Repo(h)
    repo.bare()
    put(repo.path, "a.txt", b"two\n")
    commit, push = usable(h)
    plain = write_plan(h, [{"id": "s", "kind": "literal", "text": "x"}], "plain.json")
    before, remote = repo.state(), repo.tip("main", cwd=h.root / "remote.git")
    rows = [("git steps without options", commit, [], "denied"),
            ("a push step without its permission", push, grant(repo), "push_denied"),
            ("a permission without git steps", plain, grant(repo), "denied"),
            ("a push permission without a push step", commit, grant(repo, push=True), "denied"),
            ("a commit permission without a repository", commit, ["--allow-git-commit"], "usage"),
            ("a repository without the commit permission", commit, ["--git-repo", str(repo.path)], "usage"),
            ("a push permission alone", push, ["--allow-git-push"], "usage"),
            ("a repository inside the store", commit, grant(repo, path=h.store / "x"), "usage")]
    for name, plan, flags, code in rows:
        done = h.run(plan, grant=flags)
        refused_grant(h, done, code, "grants run: " + name)
        expect(nothing_stored(h) and repo.state() == before, "grants run: %s changes nothing" % name)
    expect(repo.tip("main", cwd=h.root / "remote.git") == remote, "grants run: the remote is unchanged")


def case_grants_resume(driver, scratch):
    h = cs.Home(driver, scratch, "grants_resume")
    repo = Repo(h)
    bare = repo.bare()
    other = Repo(h, name="second")
    put(repo.path, "a.txt", b"two\n")
    parent = repo.tip()
    done = run(h, repo, job_plan(h, "m", ["a.txt"], push=True), push=True, env={"RH_CUT_EXIT": "git_after_sync"})
    expect(done.returncode == 42, "grants resume: the cut is reached " + describe(done))
    commit, journal = repo.tip(), h.snapshot()
    for name, flags, code in (("without the push permission", grant(repo), "push_denied"),
                              ("another repository without the push permission", grant(other), "push_denied"),
                              ("another repository", grant(other, push=True), "denied"),
                              ("without options", [], "denied")):
        done = h.call("resume", *flags)
        refused_grant(h, done, code, "grants resume: " + name)
        expect(h.snapshot() == journal and repo.tip() == commit and repo.tip("main", cwd=bare) == parent,
               "grants resume: %s changes nothing" % name)
    done = h.call("resume", *grant(repo, push=True))
    succeeded(done, "grants resume with the whole grant")
    expect(repo.tip("main", cwd=bare) == commit, "grants resume pushes the commit")


def case_grants_safety(driver, scratch):
    h = cs.Home(driver, scratch, "grants_safety")
    repo = Repo(h)
    bare = repo.bare()
    put(repo.path, "a.txt", b"two\n")
    parent = repo.tip()
    begun = time.monotonic()
    done = run(h, repo, job_plan(h, "m", ["a.txt"], push=True), "--deadline-ms", "90000", push=True,
               env={"RH_CUT_EXIT": "git_before_send"})
    expect(done.returncode == 42, "grants_safety: the cut is reached " + describe(done))
    while time.monotonic() < begun + 91:
        time.sleep(0.5)
    journal = h.snapshot()
    done = h.call("resume", *grant(repo))
    refused_grant(h, done, "push_denied", "grants_safety: a resume without the push permission")
    expect(h.snapshot() == journal, "grants_safety: the refusal leaves the journal bytes")
    # Any git admission would now refuse, so success shows that none ran.
    repo.git("config", "include.path", "nothing")
    done = h.call("resume")
    expect(cause(done) == "timeout" and "git_config" not in done.stderr,
           "grants_safety: a resume without options ends the run " + describe(done))
    expect(repo.tip("main", cwd=bare) == parent, "grants_safety: nothing is sent")


# ---------------------------------------------------------------- crashes

def committed_once(h, repo, after, parent, message, files, started, what, already=True):
    commit = exact_commit(repo, after, parent, message, started, what)
    expect(stored(h, commit_output(commit, message, files, already=already)), what + " output %r" % cs.results(h))
    expect(len(repo.tokens()) == 1, what + " exactly one commit of this ticket %r" % repo.tokens())
    return commit


def crashed_commit(driver, scratch, point, name=None):
    """A commit run killed at a cut. Returns (h, repo, after, parent, started)."""
    h = cs.Home(driver, scratch, name or point)
    repo = Repo(h)
    after, parent, started = change(repo), repo.tip(), time.time()
    done = run(h, repo, job_plan(h, "m", CHANGE), env={"RH_CUT_EXIT": point})
    expect(done.returncode == 42, "%s: the cut is reached %s" % (name or point, describe(done)))
    return h, repo, after, parent, started


def private_indexes(repo):
    """The private index copies of commit attempts that are on disk."""
    return sorted(p for p in (repo.path / ".git").iterdir()
                  if p.name.startswith("noko-index-") and not p.name.endswith(".lock"))


def killed_index(repo, what):
    """The one private index that a killed attempt left."""
    found = private_indexes(repo)
    expect(len(found) == 1, "%s: the kill leaves the private index %r" % (what, found))
    return found[0]


def case_crash_commit(driver, scratch, point, label, already):
    h, repo, after, parent, started = crashed_commit(driver, scratch, point, label)
    killed_index(repo, label)
    done = h.call("resume", *grant(repo))
    succeeded(done, label)
    committed_once(h, repo, after, parent, "m", CHANGE, started, label, already=already)
    expect(repo.out("diff", "--cached", "--name-only") == "", label + " the index is in step")
    expect(repo.out("diff", "--name-only") == "other.txt", label + " other changes stay")
    expect(not private_indexes(repo), label + " no private index stays %r" % private_indexes(repo))


def case_crash_at_limit(driver, scratch):
    """The longest result that fits is still reported after a kill."""
    h = cs.Home(driver, scratch, "at_limit")
    repo = Repo(h)
    files, size = [], 0
    while True:
        size = len(commit_output("0" * 40, "", files, already=True))
        if LIMIT - size <= 3000:
            break
        files.append(("d/f%04d" % len(files)).ljust(200, "x"))
    message = "m" * (LIMIT - size)
    for path in files:
        put(repo.path, path, b"x\n")
    after = dict(repo.files)
    after.update({path: ("100644", b"x\n") for path in files})
    parent, started = repo.tip(), time.time()
    done = run(h, repo, literal_commit(h, message, files), env={"RH_CUT_EXIT": "git_after_update"})
    expect(done.returncode == 42, "crash_at_limit: the cut is reached " + describe(done))
    done = h.call("resume", *grant(repo))
    succeeded(done, "crash_at_limit")
    commit = exact_commit(repo, after, parent, message, started, "crash_at_limit")
    want = commit_output(commit, message, files, already=True)
    expect(len(want) == LIMIT and stored(h, want), "crash_at_limit: the result is exactly the limit")

    h = cs.Home(driver, scratch, "over_limit")
    repo = Repo(h)
    for path in files:
        put(repo.path, path, b"x\n")
    before = repo.state()
    done = run(h, repo, literal_commit(h, message + "m", files))
    step_refused(done, "too_large", "crash_at_limit: one more byte")
    expect(repo.state() == before, "crash_at_limit: one more byte writes nothing")


def case_crash_then_user_commit(driver, scratch):
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "user_commit")
    ours = exact_commit(repo, after, parent, "m", started, "crash_then_user_commit")
    theirs = repo.foreign_commit("refs/heads/main")
    index = repo.index()
    killed_index(repo, "crash_then_user_commit")
    done = h.call("resume", *grant(repo))
    succeeded(done, "crash_then_user_commit")
    expect(not private_indexes(repo), "crash_then_user_commit: the contained commit clears the private index")
    expect(repo.tip() == theirs and len(repo.tokens()) == 1, "crash_then_user_commit: no second commit")
    expect(stored(h, commit_output(ours, "m", CHANGE, already=True)), "crash_then_user_commit reports the commit")
    expect(repo.index() == index, "crash_then_user_commit: the index is untouched")


def case_crash_then_switch(driver, scratch):
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "switch")
    ours = repo.tip()
    repo.git("branch", "other", parent)
    repo.git("symbolic-ref", "HEAD", "refs/heads/other")
    done = h.call("resume", *grant(repo))
    expect(done.returncode == 1 and cause(done) == "ambiguous", "crash_then_switch is ambiguous " + describe(done))
    expect(repo.tip("main") == ours and repo.tip("other") == parent, "crash_then_switch: no commit on either branch")


def case_crash_foreign_file(driver, scratch):
    """Only the ticket's own plain file is cleared: another name and a link at
    the ticket's name stay."""
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "foreign_file")
    own = killed_index(repo, "foreign_file")
    other = own.with_name("noko-index-" + "0" * 32)
    expect(other != own, "foreign_file: the unrelated name differs")
    other.write_bytes(b"unrelated")
    target = h.root / "target"
    target.write_bytes(b"theirs")
    own.unlink()
    own.symlink_to(target)
    done = h.call("resume", *grant(repo))
    succeeded(done, "foreign_file")
    expect(other.read_bytes() == b"unrelated", "foreign_file: the unrelated name stays")
    expect(own.is_symlink() and target.read_bytes() == b"theirs", "foreign_file: the link and its target stay")


def case_crash_live_writer(driver, scratch):
    """While the private index is locked its writer may live: both files stay."""
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "live_writer")
    own = killed_index(repo, "live_writer")
    held = own.read_bytes()
    lock = own.with_name(own.name + ".lock")
    lock.write_bytes(b"writer")
    done = h.call("resume", *grant(repo))
    succeeded(done, "live_writer")
    expect(own.read_bytes() == held and lock.read_bytes() == b"writer", "live_writer: copy and lock stay")
    expect(len(repo.tokens()) == 1, "live_writer: one commit")


def sentinel(path, data=b"theirs"):
    """A file of another writer and what identifies it."""
    path.write_bytes(data)
    found = path.stat()
    return path, data, (found.st_dev, found.st_ino)


def untouched(kept, what):
    for path, data, identity in kept:
        found = path.stat() if path.exists() else None
        expect(found is not None and (found.st_dev, found.st_ino) == identity and path.read_bytes() == data,
               "%s: %s of another writer stays" % (what, path.name))


def lock_of(path):
    return path.with_name(path.name + ".lock")


def case_scratch_contested_retry(driver, scratch):
    """A lock at the ticket's private index name refuses the retry. Nothing of the
    other writer is removed and no commit is made."""
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_before_update", "contested_retry")
    own = killed_index(repo, "contested_retry")
    kept = [sentinel(lock_of(own)), sentinel(own, b"their index")]
    index = repo.index()
    done = h.call("resume", *grant(repo))
    step_refused(done, "locked", "contested_retry")
    untouched(kept, "contested_retry")
    expect(repo.tip() == parent and repo.index() == index and not repo.tokens(), "contested_retry: nothing moved")


def case_scratch_contested_sync(driver, scratch):
    """The same at the sync name: the commit stays the only one and is reported,
    and the real index is not installed."""
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "contested_sync")
    token = killed_index(repo, "contested_sync").name[len("noko-index-"):]
    name = repo.path / ".git" / ("noko-sync-" + token)
    kept = [sentinel(lock_of(name)), sentinel(name, b"their index")]
    index = repo.index()
    done = h.call("resume", *grant(repo))
    index_refused(done, repo, "contested_sync")
    untouched(kept, "contested_sync")
    expect(repo.index() == index and len(repo.tokens()) == 1, "contested_sync: one commit, index as it was")
    expect(not (repo.path / ".git" / "index.lock").exists(), "contested_sync: our index lock is gone")


def case_scratch_lock_at_cleanup(driver, scratch):
    """A lock that appears before the cleanup of a failed attempt keeps both
    scratch files; a later run works once its owner removed them."""
    h = cs.Home(driver, scratch, "cleanup_lock")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    kept = []

    def contest():
        own = killed_index(repo, "cleanup_lock")
        kept.extend([sentinel(lock_of(own)), sentinel(own, b"their index")])
        repo.foreign_commit("refs/heads/main")

    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_before_update", False, contest)
    step_refused(done, "moved", "cleanup_lock")
    expect(len(kept) == 2, "cleanup_lock: the pause is reached")
    untouched(kept, "cleanup_lock")
    expect(not repo.tokens(), "cleanup_lock: no commit of this ticket")
    for path, _, _ in kept:
        path.unlink()
    again = cs.Home(driver, scratch, "cleanup_lock_again")
    done = run(again, repo, job_plan(again, "m", ["a.txt"]))
    succeeded(done, "cleanup_lock: the next run")
    expect(len(repo.tokens()) == 1 and not index_leftovers(repo), "cleanup_lock: one commit, nothing left")


# ---------------------------------------------------------------- pauses

def paused_run(h, repo, plan, point, push, act, verb="run", env=None):
    """Runs until the process stops itself at `point`, calls act, continues."""
    env = h.env({"RH_CUT_PAUSE": point, **(env or {})})
    child = subprocess.Popen(h.argv(verb, [*grant(repo, push), *([plan] if plan else [])]), env=env, cwd=h.root,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, stdin=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + TIMEOUT
        while True:
            pid, status = os.waitpid(child.pid, os.WUNTRACED | os.WNOHANG)
            if pid:
                break
            if time.monotonic() > deadline:
                raise RuntimeError("no pause at " + point)
            time.sleep(0.02)
        if not os.WIFSTOPPED(status):
            child.returncode = os.waitstatus_to_exitcode(status)
            out, err = child.communicate(timeout=TIMEOUT)
            raise RuntimeError("ended before the pause at %s: %s %s" % (point, out[-300:], err[-300:]))
        act()
        os.kill(child.pid, signal.SIGCONT)
        out, err = child.communicate(timeout=TIMEOUT)
    finally:
        if not cs.reap(child):
            expect(False, "the paused run at %s is not reaped" % point)
    return subprocess.CompletedProcess([], child.returncode, out, err)


def case_race(driver, scratch):
    h = cs.Home(driver, scratch, "race")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    theirs = []
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_before_update", False,
                      lambda: theirs.append(repo.foreign_commit("refs/heads/main")))
    step_refused(done, "moved", "race")
    expect(repo.tip() == theirs[0] and not repo.tokens(), "race: the foreign commit stays")


def index_refused(done, repo, what, commit=None):
    """The commit exists and only the index step is refused, naming it. `commit`
    is its hash when main has moved on."""
    rows = view(done).get("stepFailures") or [{}]
    expect(done.returncode == 1 and cause(done) == "failed" and
           rows[0].get("result") == {"status": "failed", "op": COMMIT_OP, "reason": "index_not_updated",
                                     "commitHash": commit or repo.tip("main")},
           what + " reports the commit and leaves the index " + describe(done))


def case_index_stage(driver, scratch):
    """A stage that comes after the comparison has to wait for the lock."""
    h = cs.Home(driver, scratch, "index_stage")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    competing = []

    def stage():
        put(repo.path, "a.txt", b"three\n")
        competing.append(repo.git("add", "a.txt", check=False).returncode)

    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_index_compared", False, stage)
    succeeded(done, "index_stage")
    expect(competing and competing[0] != 0, "index_stage: the competing stage is refused %r" % competing)
    expect(repo.out("diff", "--cached", "--name-only") == "", "index_stage: the index is in step")
    repo.git("add", "a.txt")
    expect(repo.out("diff", "--cached", "--name-only") == "a.txt", "index_stage: the lock is gone afterwards")
    leftover = [p.name for p in (repo.path / ".git").iterdir() if p.name.startswith("noko-")]
    expect(not leftover and len(repo.tokens()) == 1, "index_stage: one commit, no private file %r" % leftover)


def case_index_foreign_lock(driver, scratch):
    h = cs.Home(driver, scratch, "index_lock")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    lock = repo.path / ".git" / "index.lock"
    before = repo.index()
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_after_update", False,
                      lambda: lock.write_bytes(b"theirs"))
    index_refused(done, repo, "index_lock")
    expect(lock.read_bytes() == b"theirs", "index_lock: the foreign lock stays")
    expect(repo.index() == before and len(repo.tokens()) == 1, "index_lock: the index is untouched")


def case_index_switch(driver, scratch):
    """A live switch after the update: the other branch's checkout stays as it is,
    although its listed entries equal those the step started from."""
    h = cs.Home(driver, scratch, "index_switch")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    parent, seen = repo.tip(), []

    def switch():
        repo.git("branch", "other", parent)
        repo.git("symbolic-ref", "HEAD", "refs/heads/other")
        seen.append((repo.index(), repo.worktree(), repo.out("symbolic-ref", "HEAD")))

    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_after_update", False, switch)
    index_refused(done, repo, "index_switch")
    expect(seen and (repo.index(), repo.worktree(), repo.out("symbolic-ref", "HEAD")) == seen[0],
           "index_switch: the other checkout is untouched")
    expect(repo.tip("other") == parent and len(repo.tokens()) == 1, "index_switch: the commit is on main only")


def switch_to_parent(repo, parent, seen):
    """Another branch at `parent` is checked out, without touching index or files."""
    repo.git("branch", "other", parent)
    repo.git("symbolic-ref", "HEAD", "refs/heads/other")
    seen.append((repo.index(), repo.worktree(), repo.out("symbolic-ref", "HEAD")))


def case_index_switch_compared(driver, scratch):
    """A switch after the private snapshot and before the refs are locked."""
    h = cs.Home(driver, scratch, "switch_compared")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    parent, seen = repo.tip(), []
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_index_compared", False,
                      lambda: switch_to_parent(repo, parent, seen))
    index_refused(done, repo, "switch_compared")
    expect(seen and (repo.index(), repo.worktree(), repo.out("symbolic-ref", "HEAD")) == seen[0],
           "switch_compared: the other checkout is untouched")
    expect(repo.tip("other") == parent and len(repo.tokens()) == 1, "switch_compared: one commit, on main")


def case_index_moved_tip(driver, scratch):
    h = cs.Home(driver, scratch, "moved_tip")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    seen = []

    def move():
        ours = repo.tip("main")
        theirs = repo.foreign_commit("refs/heads/main")
        seen.append((ours, theirs, repo.index(), repo.worktree()))

    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_index_compared", False, move)
    expect(bool(seen), "moved_tip: the pause is reached")
    ours, theirs, index, worktree = seen[0]
    index_refused(done, repo, "moved_tip", commit=ours)
    expect(repo.tip("main") == theirs and (repo.index(), repo.worktree()) == (index, worktree),
           "moved_tip: the competing tip, index and files stay")
    expect(len(repo.tokens()) == 1, "moved_tip: one commit of this ticket")


def case_index_switch_resume(driver, scratch):
    """The later sync of a resume is bound to the branch in the same way."""
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "switch_resume")
    ours, seen = repo.tip(), []
    done = paused_run(h, repo, None, "git_index_compared", False,
                      lambda: switch_to_parent(repo, parent, seen), verb="resume")
    index_refused(done, repo, "switch_resume")
    expect(seen and (repo.index(), repo.worktree(), repo.out("symbolic-ref", "HEAD")) == seen[0],
           "switch_resume: the other checkout is untouched")
    expect(repo.tip("main") == ours and repo.tip("other") == parent, "switch_resume: no second commit")


def chain_head(repo, seen=None):
    """HEAD names an alias of main. A writer could retarget the alias while HEAD
    and main are locked, so the chain is no checked out branch."""
    repo.git("symbolic-ref", "refs/heads/alias", "refs/heads/main")
    repo.git("symbolic-ref", "HEAD", "refs/heads/alias")
    if seen is not None:
        seen.append((repo.index(), repo.worktree()))


def case_chained_head(binary, scratch):
    refusal_row(binary, scratch, "chained_head", "detached", chain_head)


def case_chained_compared(driver, scratch):
    h = cs.Home(driver, scratch, "chained_compared")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    seen = []
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_index_compared", False,
                      lambda: chain_head(repo, seen))
    index_refused(done, repo, "chained_compared")
    expect(seen and (repo.index(), repo.worktree()) == seen[0], "chained_compared: index and files stay")
    expect(len(repo.tokens()) == 1, "chained_compared: one commit, on main")


def case_chained_resume(driver, scratch):
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", "chained_resume")
    ours, seen = repo.tip(), []
    done = paused_run(h, repo, None, "git_index_compared", False,
                      lambda: chain_head(repo, seen), verb="resume")
    index_refused(done, repo, "chained_resume")
    expect(seen and (repo.index(), repo.worktree()) == seen[0], "chained_resume: index and files stay")
    expect(repo.tip("main") == ours and len(repo.tokens()) == 1, "chained_resume: no second commit")


def case_index_refs_held(driver, scratch):
    """While the index is installed no writer moves HEAD or the branch."""
    h = cs.Home(driver, scratch, "refs_held")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    parent, competing = repo.tip(), []
    # HEAD.lock alone already stops an update from this worktree. A linked worktree
    # has its own HEAD, so only the branch lock stops one from there.
    side = h.root / "side"
    repo.git("branch", "other", parent)
    repo.git("worktree", "add", "-q", str(side), "other")

    def write():
        competing.append(repo.git("symbolic-ref", "HEAD", "refs/heads/other", check=False).returncode)
        competing.append(repo.git("update-ref", "refs/heads/main", parent, cwd=side, check=False).returncode)

    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_refs_held", False, write)
    succeeded(done, "refs_held")
    expect(len(competing) == 2 and 0 not in competing, "refs_held: the competing writers are refused %r" % competing)
    expect(repo.out("symbolic-ref", "HEAD") == "refs/heads/main" and repo.tip("main") != parent,
           "refs_held: the branch stays")
    locks = [p for p in (repo.path / ".git" / "HEAD.lock", repo.path / ".git" / "refs" / "heads" / "main.lock")
             if p.exists()]
    expect(not locks and repo.out("diff", "--cached", "--name-only") == "", "refs_held: no lock stays %r" % locks)


def case_index_ref_lock(driver, scratch):
    """A foreign branch lock refuses after HEAD was locked; only ours is removed."""
    h = cs.Home(driver, scratch, "ref_lock")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    before = repo.index()
    lock = repo.path / ".git" / "refs" / "heads" / "main.lock"
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_index_compared", False,
                      lambda: lock.write_bytes(b"theirs"))
    index_refused(done, repo, "ref_lock")
    expect(lock.read_bytes() == b"theirs" and repo.index() == before, "ref_lock: foreign lock and index stay")
    left = [p.name for p in (repo.path / ".git").iterdir() if p.name in ("HEAD.lock", "index.lock")]
    expect(not left, "ref_lock: our locks are gone %r" % left)


def case_crash_under_lock(driver, scratch):
    """A kill inside the transaction leaves git's lock. The next attempt keeps it,
    reports the commit and makes no second one."""
    h, repo, after, parent, started = crashed_commit(driver, scratch, "git_index_compared", "under_lock")
    ours = exact_commit(repo, after, parent, "m", started, "crash_under_lock")
    lock, index = repo.path / ".git" / "index.lock", repo.index()
    expect(lock.exists(), "crash_under_lock: the lock stays behind")
    held = lock.read_bytes()
    done = h.call("resume", *grant(repo))
    index_refused(done, repo, "crash_under_lock")
    expect(repo.tip() == ours and len(repo.tokens()) == 1, "crash_under_lock: no second commit")
    expect(lock.read_bytes() == held and repo.index() == index, "crash_under_lock: lock and index stay")


def index_leftovers(repo):
    """Private files and locks of a step that are still there."""
    git = repo.path / ".git"
    names = [p.name for p in git.iterdir() if p.name.startswith("noko-") or p.name in ("index.lock", "HEAD.lock")]
    if (git / "refs" / "heads" / "main.lock").exists():
        names.append("main.lock")
    return names


def case_write_stopped(driver, scratch):
    """A cancel during the write of the private index copy, before any update."""
    h = cs.Home(driver, scratch, "write_stopped")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    before = repo.state()
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_index_write", False,
                      lambda: expect(h.call("cancel").returncode in (0, 1), "cancel is accepted"),
                      env={"RH_GIT_SHORT": "/noko-index-", "RH_GIT_SHORT_UNTIL": "cancel"})
    expect(cause(done) == "cancelled", "write_stopped " + describe(done))
    expect(repo.state() == before and not repo.tokens(), "write_stopped: no commit, ref and index stay")
    left = index_leftovers(repo)
    expect(not left, "write_stopped: nothing private stays %r" % left)


def case_write_expired(driver, scratch, resume):
    """The settlement limit passes during the write to index.lock, under both ref
    locks. The pause is longer than SETTLE_MS of package gitstep."""
    what = "write_expired_resume" if resume else "write_expired"
    if resume:
        h, repo, after, parent, started = crashed_commit(driver, scratch, "git_after_update", what)
        killed_index(repo, what)
    else:
        h = cs.Home(driver, scratch, what)
        repo = Repo(h)
        put(repo.path, "a.txt", b"two\n")
    index, worktree = repo.index(), repo.worktree()
    done = paused_run(h, repo, None if resume else job_plan(h, "m", ["a.txt"]), "git_index_write", False,
                      lambda: time.sleep(11), verb="resume" if resume else "run", env={"RH_GIT_SHORT": "/index.lock"})
    index_refused(done, repo, what)
    expect((repo.index(), repo.worktree()) == (index, worktree), what + ": index and files stay")
    expect(len(repo.tokens()) == 1, what + ": one commit")
    left = index_leftovers(repo)
    expect(not left, what + ": no lock or private file stays %r" % left)


def case_cancel(driver, scratch):
    h = cs.Home(driver, scratch, "cancel")
    repo = Repo(h)
    put(repo.path, "a.txt", b"two\n")
    parent = repo.tip()
    done = paused_run(h, repo, job_plan(h, "m", ["a.txt"]), "git_before_update", False,
                      lambda: expect(h.call("cancel").returncode in (0, 1), "cancel is accepted"))
    expect(cause(done) == "cancelled", "cancel before the update " + describe(done))
    expect(repo.tip() == parent and not repo.tokens(), "cancel makes no commit")


# ---------------------------------------------------------------- push

def push_setup(binary, scratch, name, expected="{{git.commitHash}}"):
    h = cs.Home(binary, scratch, name)
    repo = Repo(h)
    bare = repo.bare()
    put(repo.path, "a.txt", b"two\n")
    return h, repo, bare, repo.tip(), job_plan(h, "m", ["a.txt"], push=True, expected=expected)


def remote_tip(repo, bare):
    return repo.tip("main", cwd=bare)


def case_push(driver, scratch):
    h, repo, bare, parent, plan = push_setup(driver, scratch, "push")
    done = run(h, repo, plan, push=True)
    succeeded(done, "push")
    commit = repo.tip()
    expect(commit != parent and remote_tip(repo, bare) == commit, "push: the remote tip is the commit")
    expect(stored(h, push_output(commit)), "push output %r" % cs.results(h))
    expect(not [p for p in (repo.path / ".git").iterdir() if p.name.startswith("noko-")],
           "push: private files are removed")


def case_push_already(driver, scratch):
    h, repo, bare, parent, plan = push_setup(driver, scratch, "already")
    done = paused_run(h, repo, plan, "git_after_sync", True, lambda: repo.git("push", "-q", str(bare), "main"))
    succeeded(done, "push_already")
    expect(stored(h, push_output(repo.tip(), already=True)), "push_already output %r" % cs.results(h))


def case_push_diverged(driver, scratch):
    h, repo, bare, parent, plan = push_setup(driver, scratch, "diverged")
    theirs = []

    def replace():
        tree = repo.out("rev-parse", "main^{tree}", cwd=bare)
        theirs.append(repo.out("commit-tree", tree, "-p", parent, "-m", "theirs", cwd=bare))
        repo.git("update-ref", "refs/heads/main", theirs[0], cwd=bare)

    done = paused_run(h, repo, plan, "git_after_sync", True, replace)
    step_refused(done, "diverged", "push_diverged", op=PUSH_OP)
    expect(remote_tip(repo, bare) == theirs[0], "push_diverged: the remote is not forced")


def case_push_rejected(driver, scratch):
    h, repo, bare, parent, plan = push_setup(driver, scratch, "rejected")
    # core.hooksPath=/dev/null reaches the receiving side of a local push, so a
    # hook of this test could not refuse. A hidden ref is refused by the
    # receiver and still listed by ls-remote.
    repo.git("config", "receive.hideRefs", "refs/heads/main", cwd=bare)
    done = run(h, repo, plan, push=True)
    step_refused(done, "rejected", "push_rejected", op=PUSH_OP)
    expect(remote_tip(repo, bare) == parent, "push_rejected: the remote is unchanged")


def case_push_wrong_hash(driver, scratch):
    h, repo, bare, parent, plan = push_setup(driver, scratch, "wrong_hash", expected="0" * 40)
    done = run(h, repo, plan, push=True)
    step_refused(done, "expected_commit", "push_wrong_hash", op=PUSH_OP)
    expect(remote_tip(repo, bare) == parent, "push_wrong_hash: the remote is unchanged")


def case_crash_send(driver, scratch, point, already):
    label = "crash_" + point
    h, repo, bare, parent, plan = push_setup(driver, scratch, label)
    done = run(h, repo, plan, push=True, env={"RH_CUT_EXIT": point})
    expect(done.returncode == 42, label + ": the cut is reached " + describe(done))
    commit = repo.tip()
    expect(remote_tip(repo, bare) == (commit if already else parent), label + ": the remote before the resume")
    done = h.call("resume", *grant(repo, push=True))
    succeeded(done, label)
    expect(remote_tip(repo, bare) == commit and stored(h, push_output(commit, already=already)),
           label + " pushes once %r" % cs.results(h))


def case_crash_push_diverged(driver, scratch):
    h, repo, bare, parent, plan = push_setup(driver, scratch, "crash_diverged")
    done = run(h, repo, plan, push=True, env={"RH_CUT_EXIT": "git_after_send"})
    expect(done.returncode == 42, "crash_push_diverged: the cut is reached " + describe(done))
    tree = repo.out("rev-parse", "main^{tree}", cwd=bare)
    theirs = repo.out("commit-tree", tree, "-p", parent, "-m", "theirs", cwd=bare)
    repo.git("update-ref", "refs/heads/main", theirs, cwd=bare)
    done = h.call("resume", *grant(repo, push=True))
    expect(done.returncode == 1 and cause(done) == "ambiguous" and not view(done).get("stepFailures"),
           "crash_push_diverged is ambiguous, not a failure " + describe(done))
    expect(remote_tip(repo, bare) == theirs, "crash_push_diverged leaves the remote")


def case_push_remote_url(noko, scratch):
    """noko is built without the test switch and refuses a file remote."""
    h, repo, bare, parent, plan = push_setup(noko, scratch, "remote_url")
    done = run(h, repo, plan, push=True)
    step_refused(done, "remote_url", "push with noko", op=PUSH_OP)
    expect(remote_tip(repo, bare) == parent, "noko sends nothing to a file remote")


def case_private_text(binary, scratch):
    """Failures and stderr never hold a message, a file name or a URL."""
    h = cs.Home(binary, scratch, "private")
    repo = Repo(h)
    put(repo.path, MARK + ".txt", b"x\n")
    stage_other(repo)
    done = run(h, repo, job_plan(h, "message " + MARK, [MARK + ".txt"]))
    step_refused(done, "staged", "private_text")
    expect(MARK not in compact(view(done).get("stepFailures")) and MARK not in done.stderr,
           "private_text: nothing private in the report " + describe(done))
    h = cs.Home(binary, scratch, "private_url")
    repo = Repo(h)
    bare = repo.bare(MARK + ".git")
    put(repo.path, "a.txt", b"two\n")
    if Path(binary).name != "noko":
        repo.git("config", "receive.hideRefs", "refs/heads/main", cwd=bare)
    done = run(h, repo, job_plan(h, "message " + MARK, ["a.txt"], push=True), push=True)
    step_refused(done, "remote_url" if Path(binary).name == "noko" else "rejected", "private_text url", op=PUSH_OP)
    expect(MARK not in compact(view(done).get("stepFailures")) and MARK not in done.stderr,
           "private_text: the URL is not reported " + describe(done))


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_commit, "sha1"), (case_commit, "sha256"), (case_commit_worktree,), (case_too_large,),
             (case_planted,), (case_preflight,), (case_grants,), (case_private_text,), (case_chained_head,)]
    cases += [(case_refusal, row[0]) for row in REFUSALS]
    if driver:
        cases += [(case_crash_commit, "git_before_update", "crash_before_update", False),
                  (case_crash_commit, "git_after_update", "crash_after_update", True),
                  (case_crash_commit, "git_after_sync", "crash_after_sync", True),
                  (case_crash_at_limit,), (case_crash_then_user_commit,), (case_crash_foreign_file,),
                  (case_crash_live_writer,), (case_crash_then_switch,), (case_race,),
                  (case_scratch_contested_retry,), (case_scratch_contested_sync,), (case_scratch_lock_at_cleanup,),
                  (case_index_stage,), (case_index_foreign_lock,), (case_index_switch,), (case_crash_under_lock,),
                  (case_index_switch_compared,), (case_index_moved_tip,), (case_index_switch_resume,),
                  (case_index_refs_held,), (case_index_ref_lock,), (case_chained_compared,), (case_chained_resume,),
                  (case_cancel,), (case_write_stopped,), (case_write_expired, False),
                  (case_write_expired, True), (case_grants_resume,), (case_grants_safety,), (case_push,), (case_push_already,),
                  (case_push_diverged,), (case_push_rejected,), (case_push_wrong_hash,),
                  (case_crash_send, "git_before_send", False), (case_crash_send, "git_after_send", True),
                  (case_crash_push_diverged,)]
    else:
        cases.append((case_push_remote_url,))

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    cs.run_jobs(one, cases)


# ---------------------------------------------------------------- records

def build_driver(scratch, commit):
    """The driver of the commit before git steps. Unavailable means failed."""
    work = Path(tempfile.mkdtemp(prefix="old.", dir=scratch))
    archive = subprocess.run(["git", "-C", str(ROOT), "archive", commit, "odin"], capture_output=True, timeout=TIMEOUT)
    if archive.returncode != 0:
        raise RuntimeError("commit %s is unavailable: %r" % (commit, archive.stderr))
    with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
        tar.extractall(work, filter="data")
    (work / "vendor").symlink_to(ROOT / "vendor")
    out = work / "driver"
    built = subprocess.run(["odin", "build", str(work / "odin/runhost/tests/driver"), *cs.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-out:" + str(out)],
                           capture_output=True, text=True, timeout=TIMEOUT, cwd=work)
    if built.returncode != 0:
        raise RuntimeError("the driver of %s does not build: %s" % (commit, built.stderr[-800:]))
    return str(out)


def records(driver, scratch):
    """Each binary reads the other's store identically and produces the same
    storage layout and result bytes for the same plan."""
    base = build_driver(scratch, BASE_COMMIT)
    literal = {"id": "s", "kind": "literal", "text": "x"}
    command = {"id": "c", "kind": "command", "command": {"argv": ["/bin/cat"], "output": "stdout"}}
    compose = {"id": "d", "kind": "data", "data": {"op": "noko/json-compose", "config": {"payload": {}}}}
    journal = cs.journal_decoder()
    for name, nodes, granted, result in (
        ("literal", [literal], False, None),
        ("data", [dict(literal, text="{}"), compose], False, b"{}"),
        ("command", [literal, command], True, b"x"),
    ):
        shapes = []
        for label, maker, reader in (("old", base, driver), ("new", driver, base)):
            h = cs.Home(maker, scratch, "%s_%s" % (name, label))
            flags = h.grant() if granted else []
            done = h.run(write_plan(h, nodes), grant=flags)
            succeeded(done, "records %s by %s" % (name, label))
            mine = h.call("status")
            h.binary = str(Path(reader).resolve())
            theirs = h.call("status")
            expect((theirs.returncode, theirs.stdout) == (mine.returncode, mine.stdout),
                   "records %s: both binaries read the %s store alike %s" % (name, label, describe(theirs)))
            files = h.snapshot()
            blobs = {path: data for path, data in files.items() if Path(path).name.startswith("r-")}
            expected = {}
            if result is not None and cause(done) == "succeeded":
                records, _ = cs.stored(journal, files[cs.RUN_JOURNAL])
                key = [record["key"].raw for record in records if record["op"] == "complete"][-1]
                expected[f"{cs.HOST_DIR}/{cs.result_name(key, result)}"] = result
            expect(blobs == expected, f"records {name} by {label}: exact result name and bytes {blobs!r}")
            # The result name includes the run policy, which binds each run's
            # start time. Compare its slot only after checking the full name.
            sizes = sorted((path if path not in expected else f"{cs.HOST_DIR}/result", len(data))
                           for path, data in files.items())
            shapes.append((sizes, sorted(blobs.values())))
        expect(shapes[0] == shapes[1], "records %s: the same layout, sizes and results %r" % (name, shapes))
    h = cs.Home(base, scratch, "old_refuses")
    done = h.run(write_plan(h, [literal, commit_node(message="m", files=["a"])]), grant=[])
    expect(done.returncode == 1 and "invalid_plan" in done.stderr, "the base binary refuses a git plan " + describe(done))


# ---------------------------------------------------------------- noko

def noko_cases(noko, scratch):
    h = cs.Home(noko, scratch, "surfaces")
    repo = Repo(h)
    bare = repo.bare()
    put(repo.path, "a.txt", b"two\n")
    plan = job_plan(h, "m", ["a.txt"], push=True)
    before, remote = repo.state(), remote_tip(repo, bare)

    def call(args, env=None):
        return subprocess.run([h.binary, *args], env=env or h.env(None), cwd=h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    def refused(done, word, what):
        expect(done.returncode != 0 and word in done.stderr, what + " " + describe(done))
        expect(nothing_stored(h) and repo.state() == before and remote_tip(repo, bare) == remote,
               what + " changes nothing")

    expected = [{"node": "save", "kind": "git", "op": COMMIT_OP}, {"node": "send", "kind": "git", "op": PUSH_OP}]
    for flags in ([], ["--check-agent"]):
        done = call(["workflow", "validate", *flags, "--file", plan])
        expect(done.returncode == 0 and view(done).get("stepKinds") == expected,
               "validate lists the git steps " + describe(done))
    mixed = write_plan(h, [{"id": "s", "kind": "literal", "text": "{}"}, commit_node(), push_node(),
                           {"id": "a", "kind": "agent", "role": "assistant"}], "mixed.json")
    done = call(["workflow", "validate", "--check-agent", "--file", mixed])
    expect(done.returncode == 0 and view(done).get("stepKinds") == expected,
           "validate admits the mixed plan with the agent check " + describe(done))
    refused(call(["workflow", "validate", "--file", mixed]), "Admission Denied", "validate without the agent check")
    refused(call(["workflow", "run", plan]), "", "a run without a store")
    refused(call(["workflow", "run", "--file", plan]), "Admission Denied Kind", "a run --file")
    store = ["--store", str(h.store), "--run-id", "9"]
    flags = grant(repo, push=True)
    configured = call(["model", "default", "set", "--route", "claude-code", repo.path.name])
    expect(configured.returncode == 0, "set a private model default for profile parsing " + describe(configured))
    for name, extra in (("monitored", ["--stall-seconds", "60", "--max-replacements", "1"]),
                        ("prompt", ["--stall-seconds", "60", "--max-replacements", "1", "--prompt-limit", "2",
                                    "--retry-step-ceiling", "4", "--max-steps", "4", "--deadline-ms", "600000"]),
                        ("window", ["--durable-window"]), ("pause", ["--pause-uncertain"]),
                        ("profile", ["--authorize-launch", "--workdir", str(h.work), "--default-profile", "claude",
                                     "--profile", "claude", "/usr/bin/true", str(h.work)])):
        # --durable-window is read only directly after the run id.
        refused(call(["workflow", "run", *store, *extra, *flags, plan]), "usage", name + " with git options")
    for op in (COMMIT_OP, PUSH_OP, "git"):
        state = h.root / ("state" + op.replace("/", "_"))
        state.mkdir(mode=0o700)
        done = call(["node", "run", op, "--config", "{}", "--variables", "{}", "--output", "json"],
                    env=h.env({"NOKO_STATE_DIR": str(state)}))
        expect(done.returncode != 0 and not done.stdout, "node run %s is refused %s" % (op, describe(done)))
    for part in ("config", "project"):
        (h.root / part).mkdir(mode=0o700)
    (h.root / "project" / "t.json").write_text(Path(plan).read_text())
    (h.root / "project" / "t.json").chmod(0o600)
    with cs.fixture_fds(h.root) as fds:
        def catalog(*args):
            env = h.env(None)
            cs.fd_env(env, fds)
            return subprocess.run([h.binary, "workflow", "catalog", *args], env=env, cwd=h.root, capture_output=True,
                                  text=True, pass_fds=fds, timeout=TIMEOUT, stdin=subprocess.DEVNULL)

        expect(catalog("init").returncode == 0, "the catalog is created")
        listed = catalog("list").stdout
        done = catalog("import", "t", "t.json", "--request", "2" * 32, "--reason", "git")
        expect(done.returncode == 1 and "Invalid_Input" in done.stderr and catalog("list").stdout == listed,
               "the catalog refuses a git plan " + describe(done))
    expect(repo.state() == before, "no surface changed the repository")


# ---------------------------------------------------------------- entry

def one_case(name, binary, scratch):
    """One named group, for the mutation controls."""
    table = {
        "grants": (case_grants,),
        "crash_then_user_commit": (case_crash_then_user_commit,),
        "push_wrong_hash": (case_push_wrong_hash,),
        "commit_refusals_staged": (case_refusal, "staged"),
        "push_diverged": (case_push_diverged,),
        "crash_at_limit": (case_crash_at_limit,),
        "index_stage": (case_index_stage,),
        "index_switch": (case_index_switch,),
        "index_refs_held": (case_index_refs_held,),
    }
    case = table[name]
    case[0](binary, scratch, *case[1:])


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        one_case(sys.argv[2], binary, scratch)
    elif len(sys.argv) == 4 and sys.argv[1] in ("pure", "records", "process", "noko"):
        mode, binary, scratch = sys.argv[1], str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        if mode == "pure":
            rules.pure(binary, scratch, expect, TIMEOUT)
        else:
            {"records": records, "process": process, "noko": noko_cases}[mode](binary, scratch)
    else:
        sys.exit(__doc__)
    print("git_steps %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


if __name__ == "__main__":
    main()
