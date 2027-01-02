"""Real noko processes against the default application root.

usage: cli_check.py NOKO SCRATCH

NOKO is a debug or -o:speed build. SCRATCH is a private directory. Every HOME
is a new directory below the resolved SCRATCH and the environment is built from
nothing, so the real HOME is never consulted. Expected paths, modes and output
are literals here. Cases A to Q run in order and the first failure ends the run
with "FAIL case X: ..." on stderr. No network, provider or user data.
"""
import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile

NOKO = sys.argv[1]
SCRATCH = Path(sys.argv[2]).resolve()

BUILT_IN = ["claude-code", "codex", "cursor-acp", "kiro-acp", "muse-acp", "opencode-acp", "pi-rpc",
            "antigravity", "openai", "anthropic", "gemini", "openrouter", "typesafe"]
APP = ".noko/nokoapp"
PROFILE = ".noko/nokoapp/profiles/default"
UNSET = object()
MESH_ENV_ERROR = b"noko: error: NOKO_MESH_ROOT must name a private absolute directory\n"
MESH_HOME_ERROR = b"noko: error: mesh needs NOKO_MESH_ROOT or a HOME directory\n"
MESH_PRIVATE_ERROR = b"noko: error: mesh store directory or files are not private\n"
INIT = ["mesh", "init", "--env-id", "local", "--role", "main", "--tailscale-socket", "/synthetic/tailscaled.sock"]
PEER_ADD = ["mesh", "peer", "add", "remote", "--peer-id", "nodekey:abc", "--role", "sub", "--addr", "100.64.0.2:4444"]
MEM_SAVE = ["memory", "save", "m", "--workflow-id", "w", "--payload-json", '"x"']
MEM_LOAD = ["memory", "load", "m", "--workflow-id", "w"]
ADD = ["provider", "add", "--id", "work", "--driver", "codex", "--custom-model", "m1", "--expected-revision", "0"]


def check(ok, *detail):
    if not ok:
        raise AssertionError(" ".join(repr(d) for d in detail)[:1500])


def private(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


class Box:
    """One case directory with a private HOME and an empty working directory."""

    def __init__(self, name):
        self.base = Path(tempfile.mkdtemp(prefix=name + ".", dir=SCRATCH))
        self.home = private(self.base / "home")
        self.cwd = private(self.base / "cwd")

    def env(self, home=UNSET, mesh=None):
        env = {"PATH": "/usr/bin:/bin", "TMPDIR": str(self.base)}
        home = str(self.home) if home is UNSET else home
        if home is not None:
            env["HOME"] = str(home)
        if mesh is not None:
            env["NOKO_MESH_ROOT"] = str(mesh)
        return env

    def spawn(self, args, **kw):
        return subprocess.Popen([NOKO, *args], env=self.env(**kw), cwd=self.cwd, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def run(self, *args, **kw):
        return subprocess.run([NOKO, *args], env=self.env(**kw), cwd=self.cwd, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=60)

    def ok(self, *args, **kw):
        r = self.run(*args, **kw)
        check(r.returncode == 0 and r.stderr == b"", args, r)
        return r.stdout

    def exits(self, code, stderr, *args, **kw):
        r = self.run(*args, **kw)
        check(r.returncode == code and r.stdout == b"" and r.stderr == stderr, args, r)

    def provider_list(self, *extra, **kw):
        return json.loads(self.ok("provider", "list", "--output", "json", *extra, **kw))


def tree(root):
    """path -> (type, mode, link target, content) of everything below root."""
    out = {}
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            path = Path(directory) / name
            st = path.lstat()
            link = os.readlink(path) if stat.S_ISLNK(st.st_mode) else None
            data = path.read_bytes() if stat.S_ISREG(st.st_mode) else None
            out[str(path.relative_to(root))] = (stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode), link, data)
    return out


def layout(root):
    """path -> (is directory, permission bits)."""
    return {name: (kind == stat.S_IFDIR, mode) for name, (kind, mode, _, _) in tree(root).items()}


def ids(listing):
    return [p["id"] for p in listing["providers"]]


def chain(home, relative):
    """Create the private parents of HOME/relative and return the leaf path."""
    path = home
    parts = relative.split("/")
    for part in parts[:-1]:
        path = path / part
        if not path.exists():
            private(path)
    return path / parts[-1]


def doctor_checks(result):
    report = json.loads(result.stdout)
    return {c["id"]: (c["status"], c["advice"]) for c in report["data"]["checks"]}


def case_a():
    """Fresh reads create nothing."""
    box = Box("a")

    def unchanged(label):
        check(tree(box.home) == {}, "a read created entries", label, sorted(tree(box.home)))

    listing = box.provider_list()
    unchanged("provider list")
    check(listing["revision"] == "0" and ids(listing) == BUILT_IN, listing)
    text = box.ok("provider", "list")
    check(text == "".join(f"id: {i}\n" for i in BUILT_IN).encode(), text)
    shown = box.ok("provider", "show", "codex")
    check(shown.startswith(b"id: codex\ndriver: codex\nbuilt_in: yes\n"), shown)
    unchanged("provider show")
    models = box.ok("model", "list")
    # No model name is built in: without a models file there is nothing to list.
    check(models == b"", models[:300])
    box.exits(1, b"noko: error: model: model_unknown\n", "model", "show", "fake-unknown-model")
    unchanged("model")
    r = box.run("doctor", "--output", "json")
    check(r.returncode == 1 and r.stderr == b"", r)
    found = doctor_checks(r)
    check(found["profile_root"] == ("missing", "created by the first noko provider change"), found)
    r = box.run("doctor")
    check(r.returncode == 1 and b"profile_root: missing - created by the first noko provider change\n" in r.stdout, r)
    unchanged("doctor")
    for args, want in ((["peer", "list"], b""), (["peer", "list", "--output", "json"], b'{"peers":[]}\n'),
                       (["nodes"], b""), (["telemetry", "--output", "json"], b'{"telemetry":[]}\n'),
                       (["delegate-policy", "show", "remote"], b"\n")):
        check(box.ok("mesh", *args) == want, args)
        unchanged(args)
    box.exits(1, b"noko: error: mesh is not configured\n", "mesh", "serve")
    unchanged("mesh serve")
    check(box.ok(*MEM_LOAD) == b'{"records":[]}\n', "load")
    check(box.ok("memory", "search", "m", "--workflow-id", "w", "--match", "x") == b'{"records":[]}\n', "search")
    meta = json.loads(box.ok("memory", "metadata", "m"))
    check(meta == {"databasePath": f"{box.home}/{APP}/memory/m.sqlite", "memoryId": "m"}, meta)
    unchanged("memory")


FIRST_ADD_DIRS = [".noko", APP, APP + "/profiles", PROFILE]


def case_b():
    """The first provider change creates exactly the private directories."""
    box = Box("b")
    box.ok(*ADD)
    made = layout(box.home)
    check(sorted(n for n, (d, _) in made.items() if d) == FIRST_ADD_DIRS, made)
    check(all(mode == (0o700 if d else 0o600) for d, mode in made.values()), made)
    files = {n for n, (d, _) in made.items() if not d}
    check({PROFILE + "/settings", PROFILE + "/providers.db"} <= files, files)
    check(all(n.startswith(PROFILE + "/") for n in files), files)


def case_c():
    """Later changes, and the explicit spelling of the same profile."""
    box = Box("c")
    box.ok(*ADD)
    pair = ["--profile-dir", str(box.home / APP / "profiles"), "--profile", "default"]

    def state(revision, present):
        listing = box.provider_list()
        check(listing["revision"] == revision and ("work" in ids(listing)) == present, revision, listing)
        for args in (["provider", "list", "--output", "json"], ["provider", "list"], ["model", "list"]):
            check(box.ok(*args) == box.ok(*args, *pair), "explicit pair differs", args)

    state("1", True)
    check(b"m1" in box.ok("model", "list"), "registered model is invisible")
    check(box.ok("provider", "show", "work").startswith(b"id: work\ndriver: codex\nbuilt_in: no\n"), "show")
    box.ok("provider", "update", "work", "--custom-model", "m2", "--expected-revision", "1")
    state("2", True)
    box.ok("provider", "refresh", "--expected-revision", "2")
    state("3", True)
    box.ok("provider", "remove", "work", "--expected-revision", "3")
    state("4", False)


def case_d():
    """A rejected first write creates nothing."""
    box = Box("d")
    for code, reason, args in (
        (3, "stale_revision", ["add", "--id", "work", "--driver", "codex", "--expected-revision", "1"]),
        (1, "reserved", ["add", "--id", "claude-code", "--driver", "codex", "--expected-revision", "0"]),
        (2, "bad_value", ["add", "--id", "work", "--driver", "nope", "--expected-revision", "0"]),
        (1, "missing", ["update", "work", "--expected-revision", "0"]),
        (1, "missing", ["remove", "work", "--expected-revision", "0"]),
    ):
        box.exits(code, f"noko: error: provider: {reason}\n".encode(), "provider", *args)
        check(tree(box.home) == {}, "a rejected write created entries", args, sorted(tree(box.home)))


def case_e():
    """mesh writes with the default root."""
    box = Box("e")
    check(box.ok(*INIT) == b"", "init output")
    made = layout(box.home)
    check(sorted(n for n, (d, _) in made.items() if d) == [".noko", APP, APP + "/mesh"], made)
    check(all(mode == (0o700 if d else 0o600) for d, mode in made.values()), made)
    check(APP + "/mesh/mesh.sqlite" in made, made)
    db = sqlite3.connect(box.home / APP / "mesh" / "mesh.sqlite")
    try:
        check(db.execute("SELECT env_id, role FROM mesh_config").fetchall() == [("local", "main")], "mesh_config")
    finally:
        db.close()
    check(box.ok(*PEER_ADD) == b"", "add output")
    rows = json.loads(box.ok("mesh", "peer", "list", "--output", "json"))["peers"]
    check([(r["env_id"], r["peer_id"]) for r in rows] == [("remote", "nodekey:abc")], rows)
    check(box.ok("mesh", "peer", "remove", "remote") == b"", "remove output")
    check(box.ok("mesh", "peer", "list") == b"", "peer remained")


MESH_ABSENT = [
    (["peer", "list"], 0, b"", b""),
    (["peer", "list", "--output", "json"], 0, b'{"peers":[]}\n', b""),
    (["nodes"], 0, b"", b""),
    (["nodes", "--output", "json"], 0, b'{"nodes":[]}\n', b""),
    (["telemetry"], 0, b"", b""),
    (["telemetry", "--output", "json"], 0, b'{"telemetry":[]}\n', b""),
    (["telemetry", "node"], 0, b"", b""),
    (["delegate-policy", "show", "remote"], 0, b"\n", b""),
    (["peer", "remove", "remote"], 0, b"", b""),
    (PEER_ADD[1:], 1, b"", b"noko: error: mesh is not initialized\n"),
    (["delegate-policy", "set", "remote", "--allow-tags", "rust"], 1, b"",
     b"noko: error: node is not an enrolled peer\n"),
    (["serve"], 1, b"", b"noko: error: mesh is not configured\n"),
]


def case_f():
    """An absent default root answers like an existing root without a store."""
    box = Box("f")
    explicit = private(box.base / "explicit")
    for args, code, out, err in MESH_ABSENT:
        for mesh in (None, explicit):
            r = box.run("mesh", *args, mesh=mesh)
            check((r.returncode, r.stdout, r.stderr) == (code, out, err), args, mesh, r)
    check(tree(box.home) == {} and tree(explicit) == {}, "created", sorted(tree(box.home)))


def case_g():
    """An explicit location is used alone, whatever HOME holds."""
    box = Box("g")
    root = private(box.base / "profiles")
    mesh = private(box.base / "mesh-root")
    memory = private(box.base / "memory-root")
    pair = ["--profile-dir", str(root), "--profile", "p"]
    box.ok("config", "init", *pair)
    box.ok("provider", "add", "--id", "other", "--driver", "codex", "--custom-model", "m9",
           "--expected-revision", "0", *pair)

    def explicit_only(home):
        listing = box.provider_list(*pair, home=home)
        check("other" in ids(listing) and "work" not in ids(listing), listing)
        models = box.ok("model", "list", *pair, home=home)
        check(b"m9" in models and b"m1" not in models, "explicit model list")
        r = box.run("doctor", *pair, "--output", "json", home=home)
        check(doctor_checks(r)["profile_root"][0] == "ready", r)
        box.ok(*INIT, mesh=mesh, home=home)
        box.ok(*PEER_ADD, mesh=mesh, home=home)
        check(b"nodekey:abc" in box.ok("mesh", "peer", "list", mesh=mesh, home=home), "explicit mesh")
        box.ok(*MEM_SAVE, "--memory-root", str(memory), home=home)

    # An unsafe HOME does not matter to an explicit location.
    os.chmod(box.home, 0o777)
    before = tree(box.home)
    explicit_only(str(box.home))
    check(tree(box.home) == before, "HOME changed")
    os.chmod(box.home, 0o700)
    # A populated default neither leaks in nor changes.
    other = private(box.base / "populated")
    box.ok(*ADD, home=str(other))
    box.ok(*INIT, home=str(other))
    before = tree(other)
    explicit_only(str(other))
    check(tree(other) == before, "the default changed")


def case_h():
    """HOME unset or empty."""
    box = Box("h")
    for home in (None, ""):
        box.exits(2, b"noko: error: provider: bad_locator\n", "provider", "list", home=home)
        r = box.run("doctor", home=home)
        check(r.returncode == 2 and r.stdout == b"", r)
        box.exits(1, MESH_HOME_ERROR, "mesh", "peer", "list", home=home)
        box.exits(1, MESH_HOME_ERROR, *INIT, home=home)
        check(box.ok("model", "list", home=home) == b"", "no built-in model")
        check(tree(box.cwd) == {}, "cwd was written", sorted(tree(box.cwd)))


def refused_everywhere(box, home):
    unsafe = b"noko: error: provider: unsafe\n"
    box.exits(1, unsafe, "provider", "list", home=home)
    box.exits(1, unsafe, *ADD, home=home)
    box.exits(1, b"noko: error: model: unsafe\n", "model", "list", home=home)
    r = box.run("doctor", "--output", "json", home=home)
    check(r.returncode == 1 and doctor_checks(r)["profile_root"][0] == "unsafe", r)
    box.exits(1, MESH_PRIVATE_ERROR, "mesh", "peer", "list", home=home)
    box.exits(1, MESH_PRIVATE_ERROR, *INIT, home=home)
    for args in (MEM_LOAD, MEM_SAVE):
        r = box.run(*args, home=home)
        check(r.returncode == 1 and r.stdout == b"", args, r)


def case_i():
    """A HOME that is not admitted."""
    box = Box("i")
    target = private(box.base / "target")
    (box.base / "alias").symlink_to(target)
    private(box.cwd / "relative")
    writable_group = private(box.base / "group")
    writable_other = private(box.base / "other")
    os.chmod(writable_group, 0o770)
    os.chmod(writable_other, 0o702)
    before = tree(box.base)
    for home in ("relative", str(target) + "/", str(box.base / "alias"), str(box.base / "absent"),
                 str(writable_group), str(writable_other)):
        refused_everywhere(box, home)
        check(tree(box.base) == before, "an unsafe HOME was written", home)
    if os.geteuid() == 0:
        print("skip /usr: running as root, so /usr is not foreign-owned", flush=True)
    else:
        refused_everywhere(box, "/usr")
        check(not os.path.lexists("/usr/.noko"), "/usr was written")


def case_j():
    """An unsafe component is refused and never repaired."""
    profile = [["provider", "list"], ADD, ["model", "list"]]
    mesh = [["mesh", "peer", "list"], INIT]
    memory = [MEM_LOAD, MEM_SAVE]
    components = {
        ".noko": profile + mesh + memory + [["doctor"]],
        APP: profile + mesh + memory + [["doctor"]],
        APP + "/profiles": profile + [["doctor"]],
        PROFILE: profile + [["doctor"]],
        APP + "/memory": memory,
        APP + "/mesh": mesh,
    }
    for component, commands in components.items():
        for shape in ("symlink", "open", "file"):
            box = Box("j")
            leaf = chain(box.home, component)
            if shape == "symlink":
                leaf.symlink_to(private(box.base / "elsewhere"))
            elif shape == "open":
                leaf.mkdir()
                os.chmod(leaf, 0o755)
            else:
                leaf.write_bytes(b"synthetic\n")
                os.chmod(leaf, 0o600)
            before = tree(box.base)
            for args in commands:
                r = box.run(*args)
                check(r.returncode == 1, component, shape, args, r)
                if args != ["doctor"]:
                    check(r.stdout == b"", component, shape, args, r)
                check(tree(box.base) == before, "an unsafe component was changed", component, shape, args)


def case_k():
    """Usage errors stay usage errors."""
    box = Box("k")
    for args in (["provider", "list", "--profile-dir", "/r"], ["provider", "list", "--profile", "p"],
                 ["doctor", "--profile-dir", "/r"], ["doctor", "--profile", "p"],
                 ["model", "list", "--profile-dir", "/r"], ["model", "list", "--profile", "p"],
                 ["model", "list", "--actor", "x"],
                 ["provider", "serve", "--once", "--operation", "list"],
                 ["provider", "add", "--id", "work", "--driver", "codex"]):
        r = box.run(*args)
        check(r.returncode == 2 and r.stdout == b"", args, r)
        check(tree(box.home) == {}, "a usage error created entries", args)


def case_l():
    """A set but unusable NOKO_MESH_ROOT keeps its refusal."""
    box = Box("l")
    for value in ("", "relative"):
        box.exits(1, MESH_ENV_ERROR, "mesh", "peer", "list", mesh=value)
        check(tree(box.home) == {} and tree(box.cwd) == {}, "created", value)


def case_m():
    """Concurrent first writers: exactly one commits."""
    for round_ in range(5):
        box = Box("m")
        children = {f"w{i}": box.spawn(["provider", "add", "--id", f"w{i}", "--driver", "codex",
                                        "--expected-revision", "0"]) for i in range(8)}
        results = {name: (child.communicate(timeout=60), child.returncode) for name, child in children.items()}
        winners = [name for name, (_, code) in results.items() if code == 0]
        check(len(winners) == 1, "winners", round_, results)
        for name, ((out, err), code) in results.items():
            if code:
                check(out == b"" and (code, err) in ((3, b"noko: error: provider: stale_revision\n"),
                                                     (1, b"noko: error: provider: busy\n")), round_, name, code, err)
        listing = box.provider_list()
        check(listing["revision"] == "1" and ids(listing) == BUILT_IN + winners, listing, winners)


def case_n():
    """A profile directory without settings is healed by the next write."""
    box = Box("n")
    private(chain(box.home, PROFILE))
    before = tree(box.home)
    box.exits(1, b"noko: error: provider: missing\n", "provider", "list")
    check(tree(box.home) == before, "a read changed the profile")
    box.ok(*ADD)
    check(box.provider_list()["revision"] == "1", "write")


def case_o():
    """memory writes with the default root."""
    box = Box("o")
    box.ok(*MEM_SAVE)
    loaded = json.loads(box.ok(*MEM_LOAD))["records"]
    check([r["payload"] for r in loaded] == ["x"], loaded)
    made = layout(box.home)
    check(sorted(n for n, (d, _) in made.items() if d) == [".noko", APP, APP + "/memory"], made)
    check(all(mode == (0o700 if d else 0o600) for d, mode in made.values()), made)
    check(APP + "/memory/m.sqlite" in made, made)
    before = tree(box.home)
    r = box.run("memory", "retire-history", "m", "--record-id", "1", "--workflow-id", "w", "--node-id", "n",
                "--tag", "a", "--expected-head-version", "1", "--through-version", "1")
    check(r.returncode == 1 and r.stdout == b"" and b"requires an absolute --memory-root" in r.stderr, r)
    check(tree(box.home) == before, "retire changed storage")


def case_p():
    """Flagless config stays on config.toml."""
    box = Box("p")
    config = box.home / ".config" / "noko" / "config.toml"
    check(box.ok("config", "path") == f"{config}\n".encode(), "path")
    box.ok("config", "init")
    box.ok("config", "show")
    box.ok("config", "validate")
    check(stat.S_IMODE(config.lstat().st_mode) == 0o600, "mode")
    check(not os.path.lexists(box.home / ".noko"), "config created .noko")


def case_q():
    """Default user reservations are created only by writes and survive reopen."""
    from contextlib import ExitStack

    workflow = (b'{"format":"noko-local-v1","id":"demo","entryStepId":"s",'
                b'"nodes":[{"id":"n","kind":"literal","text":"user"}],'
                b'"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')
    unavailable = b"catalog configuration is unavailable\n"
    for first in ("register", "init"):
        box = Box(f"q-{first}")
        box.exits(1, unavailable, "workflow", "checkout", "demo")
        check(tree(box.home) == {} and tree(box.cwd) == {}, "copy read created entries")
        if first == "init":
            check(box.ok("workflow", "catalog", "init") == b"catalog initialized\n")
            before = tree(box.home)
            box.exits(1, b"unknown workflow 'demo'\n", "workflow", "checkout", "demo", "--scope", "user")
            check(tree(box.home) == before, "empty initialized read changed entries")
        source = box.cwd / "demo.json"
        source.write_bytes(workflow)
        source.chmod(0o600)
        check(box.ok("workflow", "register", source.name) == b"demo\n")
        source.unlink()
        root = box.home / APP / "catalog"
        reservation = (root / "config/catalog.authority").read_bytes()
        check(reservation[0] == 2 and reservation[-14:] == b"\x01" + os.geteuid().to_bytes(8, "big") + b"local")
        check(box.ok("workflow", "catalog", "export", "demo") == workflow)
        dest = box.cwd / "copied"
        check(box.ok("workflow", "checkout", "copied", "--source", "demo", "--scope", "user") ==
              f"{dest}\n".encode())
        check((dest / "workflow.json").read_bytes() == workflow)
        check((root / "config/catalog.authority").read_bytes() == reservation)
        refused = box.run("run", "demo", "--scope", "user")
        check(refused.returncode != 0 and refused.stdout == b"" and b"--scope" in refused.stderr, refused)

        def bad_bindings(pairs, fds=()):
            before = tree(box.cwd)
            result = subprocess.run([NOKO, "workflow", "checkout", "never", "--source", "demo"],
                                    env=dict(box.env(), **pairs), pass_fds=fds, cwd=box.cwd,
                                    capture_output=True, timeout=60)
            check((result.returncode, result.stdout, result.stderr) == (1, b"", unavailable), pairs, result)
            check(tree(box.cwd) == before, pairs)

        config, store = root / "config", root / "store"
        bad_bindings({"NOKO_CATALOG_USER_CONFIG_FD": ""})
        bad_bindings({"NOKO_CATALOG_USER_CONFIG_FD": "", "NOKO_CATALOG_USER_STORE_FD": ""})
        bad_bindings({"NOKO_CATALOG_PROJECT": str(box.cwd)})
        bad_bindings({"NOKO_CATALOG_CONFIG": str(config)})
        with ExitStack() as opened:
            config_fd, store_fd, alias_fd = (os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                                              for path in (config, store, config))
            for fd in (config_fd, store_fd, alias_fd):
                opened.callback(os.close, fd)
            user = {"NOKO_CATALOG_USER_CONFIG_FD": str(config_fd), "NOKO_CATALOG_USER_STORE_FD": str(store_fd)}
            bad_bindings(dict(user, NOKO_CATALOG_CONFIG=str(config), NOKO_CATALOG_STORE=str(store)), (config_fd, store_fd))
            bad_bindings(dict(user, NOKO_CATALOG_USER_STORE_FD=str(alias_fd)), (config_fd, alias_fd))
            bad_bindings(dict(user, NOKO_CATALOG_CONFIG_FD=str(alias_fd), NOKO_CATALOG_STORE_FD=str(store_fd)),
                         (config_fd, store_fd, alias_fd))
        lock = root / "config/catalog.authority.lock"
        lock.rename(lock.with_suffix(".saved"))
        before = tree(box.home)
        refused = box.run("workflow", "checkout", "demo")
        check(refused.returncode == 1 and refused.stdout == b"" and tree(box.home) == before, refused)
        unsafe = private(box.base / "unsafe")
        unsafe.chmod(0o777)
        box.exits(1, unavailable, "workflow", "checkout", "demo", home=str(unsafe))
        check(tree(unsafe) == {}, "unsafe read created entries")


def main():
    for case in (case_a, case_b, case_c, case_d, case_e, case_f, case_g, case_h, case_i, case_j, case_k,
                 case_l, case_m, case_n, case_o, case_p, case_q):
        letter = case.__name__[-1].upper()
        try:
            case()
        except Exception as error:  # every failure names its case
            print(f"FAIL case {letter}: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
            sys.exit(1)
        print("ok case", letter, flush=True)
    print("default root CLI checks ok (17 cases)")


if __name__ == "__main__":
    main()
