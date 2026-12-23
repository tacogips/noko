"""Real `noko topic` processes for repository topics and the local defaults.

usage: cli_check.py NOKO DRIVER SCRATCH

NOKO is a debug or -o:speed build and DRIVER is tests/topiccli/driver built in
the same mode, used only for admission and receipt calls. SCRATCH is an empty
private directory. Every HOME, repository and store is synthetic and lives under
SCRATCH. Nothing is cloned or fetched and no network or user data is used.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

NOKO = DRIVER = SCRATCH = None
COUNTER = 0
USAGE = b"noko: error: invalid topic arguments, see noko topic --help\n"
REMOTE = b"noko: error: remote-ref sync mode is unsupported in this build\n"
NOT_REPOSITORY = b"noko: error: sync mode requires a repository topic\n"
BAD_REPOSITORY = b"noko: error: path is not a git repository\n"
BAD_HOME = b"noko: error: default topic store needs a private directory under an absolute HOME\n"
MISSING = b"noko: error: topic or topic policy not found\n"
DUPLICATE = b"noko: error: topic id or title already exists\n"
NOOP = b"noko: error: the edit would change nothing\n"
STALE = b"noko: error: topic revision is stale\n"
STALE_ORDER = b"noko: error: topic order version is stale\n"
ILLEGAL = b"noko: error: the topic lifecycle does not allow this edit\n"
WRONG_BOT = b"noko: error: topic store belongs to another main bot\n"
CORRUPT = b"noko: error: topic store data is invalid\n"
UNSAFE = b"noko: error: topic store directory or files are not private\n"
BUSY = b"noko: error: topic store is locked\n"
DEFAULTS = {"delegatable_tags": [], "allow_delegate_nodes": None, "preferred_workflows": []}
GENERAL = {"id": "topic:general", "kind": "General", **DEFAULTS}


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def private(name):
    global COUNTER
    COUNTER += 1
    path = SCRATCH / f"{name}-{COUNTER}"
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def environment(home):
    env = {"PATH": "/usr/bin:/bin", "TMPDIR": str(SCRATCH), "TMP": str(SCRATCH), "TEMP": str(SCRATCH)}
    if home is not None:
        env["HOME"] = str(home)
    return env


def noko(home, *args, cwd=None, env=None):
    result = subprocess.run([str(NOKO), "topic", *map(str, args)], capture_output=True, timeout=120,
                            env=env or environment(home), cwd=cwd or home or SCRATCH)
    return result.returncode, result.stdout, result.stderr


def ok(home, *args, **options):
    code, out, err = noko(home, *args, **options)
    check(code == 0 and err == b"", f"{args} exit {code} stderr {err!r}")
    return out


def fails(home, code, err, *args, **options):
    got = noko(home, *args, **options)
    check(got == (code, b"", err), f"{args} gave {got} want {code} {err!r}")


def show(home, name):
    out = ok(home, "show", name)
    check(out.count(b"\n") == 1, out)
    return json.loads(out)


def topics(home):
    return json.loads(ok(home, "list", "--output", "json"))["topics"]


def store_of(home):
    return home / ".noko" / "nokoapp" / "topics"


def image(home):
    path = store_of(home) / "topics.img"
    return path.read_bytes() if path.exists() else None


def git(cwd, *args):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(SCRATCH), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
           "TMPDIR": str(SCRATCH)}
    subprocess.run(["/usr/bin/git", "-c", "user.name=fixture", "-c", "user.email=fixture@invalid", *args],
                   cwd=cwd, env=env, check=True, capture_output=True, timeout=120)


def repository(name):
    root = private(name)
    git(root, "init", "-q")
    (root / "child").mkdir()
    return root


def git_kind(root, mode):
    return {"GitRepo": {"root_path": str(root), "default_remote": None, "sync_mode": mode}}


def consent(action, expected):
    return ["--profile", "local", "--target", "local", "--operation", f"noko.topic.{action}", "--write",
            "--expected", str(expected)]


def explicit(home, name, bot=1):
    return json.loads(ok(home, "show", "--store", store_of(home), "--bot", bot, "--topic", name, "--output", "json"))


def general_and_empty_homes():
    a, b = private("home-a"), private("home-b")
    fails(a, 1, MISSING, "show", "ghost")
    fails(a, 1, MISSING, "set-policy", "ghost")
    fails(a, 1, MISSING, "set-policy", "general", "--local-only")
    check(image(a) is None, "a refusal seeded the default store")
    check(ok(a, "list", "--output", "text") == b"topic:general\n", "text list")
    check(topics(a) == [GENERAL] and show(a, "general") == GENERAL, "general")
    before = image(a)
    check(topics(a) == [GENERAL] and image(a) == before, "a later read rewrote the store")
    for part in (a / ".noko", a / ".noko" / "nokoapp", store_of(a)):
        check(part.stat().st_mode & 0o777 == 0o700, f"mode of {part}")
    # show general initializes too, an independent home stays independent.
    check(show(b, "topic:general") == GENERAL, "show general")
    ok(b, "create", "only-b")
    check([t["id"] for t in topics(a)] == ["topic:general"], "homes are not independent")
    fails(b, 1, DUPLICATE, "create", "general")
    c = private("home-c")
    fails(c, 1, DUPLICATE, "create", "general")
    check(image(c) is None, "a refused create published the seed")
    check(ok(c, "create", "first") == b"topic:first\n", "created id")
    check([t["id"] for t in topics(c)] == ["topic:general", "topic:first"], "atomic seed")


def repository_policy(driver_env):
    home = private("home")
    root = repository("repo")
    check(ok(home, "create", "work", "--repo", "child", cwd=root) == b"topic:work\n", "created")
    check(show(home, "work") == {"id": "topic:work", "kind": git_kind(root, "GitBundleDelta"), **DEFAULTS}, show(home, "work"))
    check(image(home)[8:12] == (4).to_bytes(4, "little"), "typed images use version 4")
    check(ok(home, "set-policy", "topic:work", "--sync-mode", "presynced") == b"", "set-policy is silent")
    check(show(home, "work")["kind"] == git_kind(root, "PreSyncedCheckout"), "presynced")
    lists = ["--allow-delegate-tag", "rust", "--allow-node", "node-b", "--allow-node", "node-a",
             "--preferred-workflow", "wf"]
    ok(home, "set-policy", "work", *lists)
    shown = show(home, "work")
    check(shown["kind"] == git_kind(root, "PreSyncedCheckout"), "omitted mode was not retained")
    check(shown["delegatable_tags"] == ["rust"] and shown["allow_delegate_nodes"] == ["node-b", "node-a"]
          and shown["preferred_workflows"] == ["wf"], shown)
    before = image(home)
    fails(home, 1, NOOP, "set-policy", "work", *lists)
    check(image(home) == before, "a no-op changed bytes")
    ok(home, "set-policy", "work", "--local-only")
    check(show(home, "work")["allow_delegate_nodes"] == [], "local only")
    ok(home, "set-policy", "work")
    check(show(home, "work") == {"id": "topic:work", "kind": git_kind(root, "PreSyncedCheckout"), **DEFAULTS}, "cleared")
    ok(home, "set-policy", "work", "--sync-mode", "bundle")
    check(show(home, "work")["kind"] == git_kind(root, "GitBundleDelta"), "explicit bundle")
    # The same image through explicit selectors.
    view = explicit(home, "topic:work")
    check(view["kind"] == git_kind(root, "GitBundleDelta"), view)
    listed = json.loads(ok(home, "list", "--output", "json"))["topics"]
    check([t["id"] for t in listed] == ["topic:general", "topic:work"], listed)
    ok(home, "pause", "--store", store_of(home), "--bot", 1, "--topic", "topic:work", *consent("pause", view["revision"]))
    ok(home, "set-policy", "work", "--sync-mode", "presynced")
    check(explicit(home, "topic:work")["lifecycle"] == "paused", "paused edit")
    ok(home, "resume", "--store", store_of(home), "--bot", 1, "--topic", "topic:work",
       *consent("resume", explicit(home, "topic:work")["revision"]))
    # A mode only change revokes admission evidence, also after switching back.
    revision = explicit(home, "topic:work")["revision"]

    def drive(verb, rev):
        result = subprocess.run([str(DRIVER), verb, str(store_of(home)), "1", "topic:work", str(rev), "7"],
                                capture_output=True, text=True, timeout=120, env=driver_env)
        return dict(part.split("=") for part in result.stdout.split())

    check(drive("admit", revision) == {"reason": "None", "fresh": "true"}, "admit")
    ok(home, "set-policy", "work", "--sync-mode", "bundle")
    ok(home, "set-policy", "work", "--sync-mode", "presynced")
    check(drive("receipt", revision)["state"] == "Revoked", "a receipt survived a mode change")
    check(drive("admit", revision)["reason"] == "Stale", "an old revision was admitted")
    ok(home, "archive", "--store", store_of(home), "--bot", 1, "--topic", "topic:work",
       *consent("archive", explicit(home, "topic:work")["revision"]))
    before = image(home)
    fails(home, 1, ILLEGAL, "set-policy", "work", "--sync-mode", "bundle")
    check(image(home) == before, "an archived topic changed")


def repository_roots():
    home = private("home")
    root = repository("roots")
    # An unborn branch, a relative child, the root itself and a quoted name.
    odd = private('odd "name" \u904b')
    git(odd, "init", "-q")
    for name, path, cwd, want in (("unborn", ".", root, root), ("child", "child", root, root),
                                  ("absolute", str(root / "child"), home, root), ("odd", ".", odd, odd)):
        ok(home, "create", name, "--repo", path, cwd=cwd)
        check(show(home, name)["kind"] == git_kind(want, "GitBundleDelta"), f"{name} root")
    ok(home, "create", "warm", "--repo", root, "--sync-mode", "presynced")
    check(show(home, "warm")["kind"] == git_kind(root, "PreSyncedCheckout"), "presynced create")
    ok(home, "create", "named", "--repo", root, "--sync-mode", "bundle", "--local-only")
    check(show(home, "named")["kind"] == git_kind(root, "GitBundleDelta"), "explicit bundle create")
    git(root, "commit", "-q", "--allow-empty", "-m", "fixture")
    linked = private("linked-parent") / "linked"
    git(root, "worktree", "add", "-q", "--detach", str(linked))
    ok(home, "create", "linked", "--repo", linked)
    check(show(home, "linked")["kind"] == git_kind(linked, "GitBundleDelta"), "linked worktree root")
    # The stored root is never probed again.
    shutil.rmtree(odd)
    ok(home, "set-policy", "odd", "--sync-mode", "presynced", env={"PATH": "", "HOME": str(home)})
    check(show(home, "odd")["kind"] == git_kind(odd, "PreSyncedCheckout"), "root lost")
    bare = private("bare")
    git(bare, "init", "-q", "--bare")
    plain = private("plain") / "file"
    plain.write_text("x")
    before = image(home)
    for path in ("missing", "/", str(bare), str(plain), str(root / ".git")):
        fails(home, 1, BAD_REPOSITORY, "create", "bad", "--repo", path)
    check(image(home) == before, "a bad root changed the store")
    # Inherited git overrides cannot redirect the probe.
    hostile = dict(environment(home), GIT_DIR=str(root / ".git"), GIT_WORK_TREE=str(root))
    fails(home, 1, BAD_REPOSITORY, "create", "hostile", "--repo", "/", env=hostile)


def projects():
    home = private("home")
    work = private("work")
    ok(home, "create", "plain")
    ok(home, "create", "empty", "--project")
    ok(home, "create", "relative", "--project", "some/where", cwd=work)
    ok(home, "create", "absolute", "--project", "/synthetic/project")
    for name, path in (("plain", None), ("empty", None), ("relative", f"{work}/some/where"),
                       ("absolute", "/synthetic/project")):
        check(show(home, name)["kind"] == {"Project": {"root_path": path}}, show(home, name))
    before = image(home)
    for name in ("plain", "general"):
        for mode in ("bundle", "presynced"):
            fails(home, 1, NOT_REPOSITORY, "set-policy", name, "--sync-mode", mode, "--local-only")
    check(image(home) == before, "a partial edit was published")
    ok(home, "set-policy", "plain", "--local-only")
    check(show(home, "plain")["allow_delegate_nodes"] == [], "project lists")
    # A legacy local row made through the explicit selector has no kind.
    order = 5
    selectors = ["--store", store_of(home), "--bot", 1]
    ok(home, "create", *selectors, "--topic", "topic:legacy", "--title", "Legacy", "--order", order, *consent("create", 0))
    check(show(home, "legacy")["kind"] is None, "legacy kind")
    check("kind" not in explicit(home, "topic:legacy"), "legacy explicit view gained a kind")
    fails(home, 1, NOT_REPOSITORY, "set-policy", "legacy", "--sync-mode", "bundle")


def explicit_positional():
    home = private("home")
    store = private("store")
    root = repository("fenced")
    selectors = ["--store", store, "--bot", 7]
    made = json.loads(ok(home, "create", "fenced", *selectors, "--title", "Fenced", "--order", 0, "--repo", root,
                         *consent("create", 0)))
    check(made["order"] == 1 and made["topic"]["kind"] == git_kind(root, "GitBundleDelta")
          and made["topic"]["title"] == "Fenced", made)
    fails(home, 1, STALE_ORDER + b"noko: current order version 1\n", "create", "other", *selectors, "--title", "Other",
          "--order", 0, *consent("create", 0))
    edit = ["set-policy", "fenced", *selectors, "--sync-mode", "presynced"]
    fails(home, 1, STALE, *edit, *consent("set-policy", 2))
    ok(home, *edit, *consent("set-policy", 1))
    shown = json.loads(ok(home, "show", "fenced", *selectors, "--output", "json"))
    check(shown["kind"] == git_kind(root, "PreSyncedCheckout") and shown["revision"] == 2, shown)
    check(b"\tkind={\"GitRepo\":" in ok(home, "show", "fenced", *selectors), "text view kind")
    fails(home, 1, WRONG_BOT, "show", "fenced", "--store", store, "--bot", 8)
    check(not (home / ".noko").exists(), "explicit selectors touched the default store")
    # An existing image is never seeded.
    ok(home, "list", "--output", "text")
    other = private("home")
    store_of(other).mkdir(parents=True, mode=0o700)
    for part in (other / ".noko", other / ".noko" / "nokoapp", store_of(other)):
        os.chmod(part, 0o700)
    ok(other, "create", "--store", store_of(other), "--bot", 1, "--topic", "topic:alone", "--title", "Alone",
       "--order", 0, *consent("create", 0))
    check(image(other)[8:12] == (2).to_bytes(4, "little"), "legacy images stay version 2")
    check([t["id"] for t in topics(other)] == ["topic:alone"], "an existing image was seeded")
    fails(other, 1, MISSING, "show", "general")
    foreign_home = private("home")
    store_of(foreign_home).mkdir(parents=True, mode=0o700)
    os.chmod(store_of(foreign_home), 0o700)
    ok(foreign_home, "create", "--store", store_of(foreign_home), "--bot", 9, "--topic", "topic:nine", "--title", "Nine",
       "--order", 0, *consent("create", 0))
    fails(foreign_home, 1, WRONG_BOT, "list", "--output", "text")


def refusals():
    home = private("home")
    long = "a" * 63
    bad = [["list"], ["list", "--output", "yaml"], ["create", "Invalid"], ["create", "-bad"], ["create", "invalid_name"],
           ["create", long + "a"], ["create", "a", "b"], ["create", "a", "--repo", "x", "--project"],
           ["create", "a", "--project", "--repo", "x"], ["create", "a", "--project", "--project"],
           ["create", "a", "--repo", "x", "--repo", "x"], ["create", "a", "--repo"], ["create", "a", "--repo", "-x"],
           ["create", "a", "--sync-mode", "bundle"], ["create", "a", "--sync-mode", "remote-ref"],
           ["create", "a", "--project", "--sync-mode", "bundle"], ["create", "a", "--repo", "x", "--sync-mode", ""],
           ["create", "a", "--repo", "x", "--sync-mode", "other"], ["set-policy", "a", "--sync-mode"],
           ["set-policy", "a", "--repo", "x"], ["set-policy", "a", "--project"], ["set-policy", "a", "--sync", "x"],
           ["set-policy", "a", "--local-only", "--allow-node", "n"],
           ["set-policy", "a", "--allow-node", "n", "--local-only"], ["set-policy", "a", "--title", "x"],
           ["show", "a", "--output", "json"], ["show", "a", "--topic", "topic:a"], ["show", "a", "--bot", "1"]]
    for args in bad:
        fails(home, 2, USAGE, *args)
    fails(home, 1, REMOTE, "create", "a", "--repo", "/missing", "--sync-mode", "remote-ref")
    fails(home, 1, REMOTE, "set-policy", "a", "--sync-mode", "remote-ref")
    check(list(home.iterdir()) == [], "a refusal before IO touched HOME")
    ok(home, "create", long)
    check(show(home, long)["id"] == "topic:" + long, "longest slug")
    for action in ("create", "show", "set-policy", "list"):
        check(ok(home, action, "--help").startswith(f"Usage: noko topic {action} ".encode()), action)
    check(b"noko topic create SLUG" in ok(home, "--help"), "local help")


def unsafe_homes():
    missing = SCRATCH / "no-such-home"
    real = private("real-home")
    link = SCRATCH / "home-link"
    os.symlink(real, link)
    for home in (None, "relative", "", missing, link):
        env = environment(home)
        fails(None, 1, BAD_HOME, "list", "--output", "text", env=env)
        fails(None, 1, BAD_HOME, "create", "a", env=env)
    check(not missing.exists() and list(real.iterdir()) == [], "an unsafe HOME was used")
    linked = private("home")
    os.symlink(real, linked / ".noko")
    fails(linked, 1, BAD_HOME, "list", "--output", "text")
    check(list(real.iterdir()) == [], "a link was followed")
    wide = private("home")
    ok(wide, "create", "a")
    os.chmod(store_of(wide), 0o755)
    fails(wide, 1, UNSAFE, "list", "--output", "text")
    os.chmod(store_of(wide), 0o700)
    good = image(wide)
    (store_of(wide) / "topics.img").write_bytes(good[:-1] + bytes([good[-1] ^ 255]))
    for args in (["list", "--output", "text"], ["show", "a"], ["set-policy", "a", "--local-only"], ["create", "b"]):
        fails(wide, 1, CORRUPT, *args)


def edit_admission_races(driver_env):
    """A real local mode edit against admission. Only the two serial orders may appear."""
    for round_ in range(8):
        home = private("admit-race")
        root = repository("admit-repo")
        ok(home, "create", "raced", "--repo", root)

        def driver(verb):
            return [str(DRIVER), verb, str(store_of(home)), "1", "topic:raced", "1", "7"]

        def drive(verb):
            result = subprocess.run(driver(verb), capture_output=True, text=True, timeout=120, env=driver_env)
            return dict(part.split("=") for part in result.stdout.split())

        args = ["set-policy", "raced", "--sync-mode", "presynced"]
        edit = subprocess.Popen([str(NOKO), "topic", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=environment(home), cwd=home)
        admit = subprocess.Popen(driver("admit"), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                 env=driver_env)
        out, err = edit.communicate(timeout=120)
        admitted, _ = admit.communicate(timeout=120)
        if edit.returncode != 0:
            check((edit.returncode, out, err) == (1, b"", BUSY), f"edit {edit.returncode} {out!r} {err!r}")
            ok(home, *args)
        fields = dict(part.split("=") for part in admitted.split())
        if fields["reason"] == "Busy":
            # The edit held the lock, so the retry follows it.
            fields = drive("admit")
        state = drive("receipt")["state"]
        want = {"None": "Revoked", "Stale": "Absent"}
        check(want.get(fields["reason"]) == state, f"round {round_}: {fields} {state}")
        check(show(home, "raced")["kind"] == git_kind(root, "PreSyncedCheckout"), "the edit was lost")


def concurrent_first_opens():
    for _ in range(6):
        home = private("race")
        procs = [subprocess.Popen([str(NOKO), "topic", "list", "--output", "text"], stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=environment(home), cwd=home) for _ in range(4)]
        for proc in procs:
            out, err = proc.communicate(timeout=120)
            check((proc.returncode, out, err) in ((0, b"topic:general\n", b""), (1, b"", BUSY)),
                  f"{proc.returncode} {out!r} {err!r}")
        check(ok(home, "list", "--output", "text") == b"topic:general\n", "one General")


def main():
    global NOKO, DRIVER, SCRATCH
    NOKO, DRIVER, SCRATCH = Path(sys.argv[1]), Path(sys.argv[2]), Path(os.path.realpath(sys.argv[3]))
    general_and_empty_homes()
    repository_policy(environment(SCRATCH))
    repository_roots()
    projects()
    explicit_positional()
    refusals()
    unsafe_homes()
    concurrent_first_opens()
    edit_admission_races(environment(SCRATCH))
    print("repository topic CLI checks ok")


if __name__ == "__main__":
    main()
