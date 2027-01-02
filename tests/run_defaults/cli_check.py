"""Real noko processes for `noko run <workflow-id>` with only HOME set
(docs/migration/noko-run-defaults.md, section 11).

usage: cli_check.py NOKO DRIVER SCRATCH [--only CASE]

NOKO is a debug or -o:speed build and DRIVER the build with RUNHOST_DRIVER=true.
SCRATCH is a private directory whose ancestors no other user can write. Every
HOME is new, the environment is built from nothing and the only agent is the
offline fixture, so the real HOME, login and network are never used. Expected
output, modes and paths are literals from the design. The first failure prints
"FAIL case X: ...".
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import fcntl
import hashlib
import json
import os
from pathlib import Path
import resource
import select
import shlex
import shutil
import signal
import stat
import sqlite3
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from package_store.cli import AGENT as PACKAGE_AGENT, compact, literal, package, several  # noqa: E402
NOKO = sys.argv[1]
DRIVER = sys.argv[2]
SCRATCH = Path(sys.argv[3]).resolve()
ONLY = sys.argv[5] if len(sys.argv) > 4 and sys.argv[4] == "--only" else None
SUMMARY_TESTS = os.environ.get("RUN_DEFAULTS_SUMMARY_TESTS")

# The fixture echoes this name. It is test data, never a product default.
MODEL = "fixture-default-a"
TIMEOUT = 600
APP = ".noko/nokoapp"
RUNS = APP + "/runs"
UNSET = object()

DAILY = {"format": "noko-plan-1", "id": "daily", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}], "steps": [{"id": "a", "nodeId": "seed"}],
         "transitions": []}
AGENT = {"format": "noko-plan-1", "id": "ask", "entryStepId": "a",
         "nodes": [{"id": "seed", "kind": "literal", "text": "q"}, {"id": "ask", "kind": "agent"}],
         "steps": [{"id": "a", "nodeId": "seed"},
                   {"id": "q", "nodeId": "ask", "input": {"kind": "prefix", "value": "ASK:"}}],
         "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "q"}}]}
PARAM = {"format": "noko-plan-1", "id": "param", "entryStepId": "seed", "parameters": [{"name": "p", "type": "text"}],
         "nodes": [{"id": "seed", "kind": "literal", "text": "anchor"},
                   {"id": "n", "kind": "literal", "text": {"param": "p"}}],
         "steps": [{"id": "seed", "nodeId": "seed"}, {"id": "a", "nodeId": "n"}],
         "transitions": [{"fromStepId": "seed", "target": {"kind": "local", "toStepId": "a"}}]}

OBJECT_SEED = '{"z":[false,null,{"y":2,"a":1}],"value":42}'
OBJECT_REPLY = b'{"value":42,"z":[false,null,{"a":1,"y":2}]}'
PRIVATE_SEED = "SENTINEL-private-seed"


def check(ok, *detail):
    if not ok:
        raise AssertionError(" ".join(repr(d) for d in detail)[:2500])


def private(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def document(source, ident=None):
    doc = dict(source)
    if ident:
        doc["id"] = ident
    return json.dumps(doc, separators=(",", ":"))


def tree(root, metadata=False):
    """path -> (type, mode, link target, content) of everything below root."""
    out = {}
    if metadata:
        st = root.lstat()
        out["."] = (stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode), None, None, st.st_size, st.st_mtime_ns)
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            path = Path(directory) / name
            st = path.lstat()
            link = os.readlink(path) if stat.S_ISLNK(st.st_mode) else None
            data = path.read_bytes() if stat.S_ISREG(st.st_mode) else None
            entry = (stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode), link, data)
            out[str(path.relative_to(root))] = entry + (st.st_size, st.st_mtime_ns) if metadata else entry
    return out


class Box:
    """One case directory with a private HOME and working directory."""

    def __init__(self, name):
        self.base = Path(tempfile.mkdtemp(prefix=name + ".", dir=SCRATCH))
        self.home = private(self.base / "home")
        self.cwd = private(self.base / "cwd")

    def env(self, home=UNSET, **extra):
        env = {"PATH": "/usr/bin:/bin", "TMPDIR": str(self.base), "TMP": str(self.base), "TEMP": str(self.base)}
        home = str(self.home) if home is UNSET else home
        if home is not None:
            env["HOME"] = home
        env.update(extra)
        return env

    def spawn(self, args, binary=NOKO, umask=None, pass_fds=(), **env):
        before = None if umask is None else (lambda: os.umask(umask))
        return subprocess.Popen([binary, *args], env=self.env(**env), cwd=self.cwd, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, preexec_fn=before,
                                pass_fds=pass_fds)

    def run(self, *args, binary=NOKO, umask=None, **env):
        child = self.spawn(args, binary=binary, umask=umask, **env)
        try:
            out, err = child.communicate(timeout=TIMEOUT)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        return subprocess.CompletedProcess(args, child.returncode, out, err)

    def ok(self, *args, **kw):
        r = self.run(*args, **kw)
        check(r.returncode == 0, args, r)
        return r.stdout

    def exits(self, code, stderr, *args, **kw):
        r = self.run(*args, **kw)
        check(r.returncode == code and r.stdout == b"", args, r)
        check(r.stderr == stderr if isinstance(stderr, bytes) else stderr(r.stderr), args, r)
        return r

    def write(self, name, text):
        path = self.cwd / name
        path.write_text(text)
        path.chmod(0o600)

    def register(self, source=DAILY, ident=None):
        ident = ident or source["id"]
        self.write(ident + ".json", document(source, ident))
        check(self.ok("workflow", "register", ident + ".json") == (ident + "\n").encode(), "register", ident)

    def started(self, number, name="daily", version=1):
        return (f"noko: run {number}: starting {name} version {version}\n"
                f"noko: see it again with: noko session show {number}\n").encode()

    def run_named(self, number, name="daily", *extra, **kw):
        r = self.run("run", name, *extra, **kw)
        check(r.returncode == 0 and r.stderr.startswith(self.started(number, name)), "run", number, r)
        check(json.loads(r.stdout)["id"] == str(number), r)
        return r

    def listing(self):
        return json.loads(self.ok("session", "list", "--output", "json", "--limit", "64"))

    def runs(self):
        path = self.home / RUNS
        return sorted(os.listdir(path)) if path.is_dir() else []


def journal(box, number):
    return box.home / RUNS / str(number) / f"{number:016x}" / "journal"


def row(number, name, status):
    return {"sessionId": str(number), "workflowId": name, "status": status}


class Agent:
    """The offline claude fixture with its launch grant."""

    def __init__(self, box):
        base = box.base
        for name in ("record", "work", "agent-home"):
            private(base / name)
        self.record = base / "record"
        self.claude = base / "claude"
        fixture = ROOT / "tests/direct_run/fake_claude.py"
        command = [sys.executable, "-IB", str(fixture), str(self.record)]
        self.claude.write_text("#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n')
        self.claude.chmod(0o700)
        self.grant = ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(base / "work"),
                      "--home", str(base / "agent-home")]
        models = box.home / APP / "models.conf"
        models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={MODEL}\n")
        models.chmod(0o600)

    def starts(self):
        ledger = self.record / "ledger"
        return [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []


def case_a():
    """HOME only: register and run by name."""
    box = Box("a")
    box.register()
    r = box.run("run", "daily")
    check(r.returncode == 0 and r.stderr == box.started(1), r)
    view = json.loads(r.stdout)
    check(view["id"] == "1" and view["terminal"]["cause"] == "succeeded", view)
    check(journal(box, 1).is_file(), tree(box.home).keys())
    for label, command in (("top", ("run",)), ("alias", ("workflow", "run"))):
        for name, seed, expected in (
            ("object", OBJECT_SEED, OBJECT_REPLY),
            ("numbers", r'{"z":[true,null,{"é":-0,"a":[1.2300e+02,9E-2]}],"\u0061":0}',
             '{"a":0,"z":[true,null,{"a":[1.2300e+02,9E-2],"é":-0}]}'.encode()),
        ):
            explicit = Box(f"a-json-{label}-{name}")
            explicit.register(pass_plan(seed))
            agent = Agent(explicit)
            result = explicit.run(*command, "fixture", "--output", "json")
            expect_named_json(result, expected, stderr=explicit.started(1, "fixture"))
            view = reopen_named_json(explicit, "fixture", expected_sink=seed)
            check([receipt["disposition"] for receipt in view["receipts"]] == ["success", "success"], view)
            check(all(receipt["output"] == view["terminal"]["sink"] for receipt in view["receipts"]), view)
            check(agent.starts() == [], explicit.base)

    for name, value in (("json-looking", OBJECT_SEED), ("escaped", 'quote " slash \\ LF\n雪'),
                        ("max", "雪" * 1365 + "!")):
        box = Box("a-json-" + name)
        box.register(dict(DAILY, nodes=[{"id": "seed", "kind": "literal", "text": value}]))
        result = box.run("workflow", "run", "--output=json", "daily")
        expect_named_json(result, quoted(value), stderr=box.started(1))
        view = reopen_named_json(box, "daily", expected_sink=value)
        check([receipt["disposition"] for receipt in view["receipts"]] == ["success"], view)


def pass_plan(seed):
    return {
        "format": "noko-plan-1", "id": "fixture", "entryStepId": "a",
        "nodes": [{"id": "seed", "kind": "literal", "text": seed}, {"id": "copy", "kind": "pass"}],
        "steps": [{"id": "a", "nodeId": "seed"}, {"id": "b", "nodeId": "copy"}],
        "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}],
    }


def quoted(text):
    return json.dumps(text, ensure_ascii=False).encode()


def named_line(value, status="completed", number=1):
    suffix = f',"session":{{"sessionId":"{number}"}},"sessionId":"{number}","status":"{status}"}}\n'
    return b'{"output":' + value + b',"rootOutput":' + value + suffix.encode()


def expect_named_json(result, value, *, code=0, status="completed", stderr):
    check((result.returncode, result.stdout, result.stderr) == (code, named_line(value, status), stderr), result)


def reopen_named_json(box, ident, *, version="1", number=1, summary="completed", cause="succeeded",
                      expected_sink=None, private_values=(), only_run=True):
    root = box.home / RUNS
    store = root / str(number)
    before = tree(box.base, metadata=True)
    if only_run:
        check(box.runs() == [str(number)], box.runs())
    check(sorted(store.rglob("journal")) == [journal(box, number)] and journal(box, number).is_file(), store)
    commands = (("session", "list", "--output", "json"),
                ("session", "show", str(number), "--output", "json"),
                ("workflow", "status", "--store", str(store), "--run-id", str(number)))
    views = []
    for args in commands:
        result = box.run(*args)
        check(result.returncode == 0, args, result)
        for value in (*private_values, expected_sink if expected_sink != ident else None):
            if value is not None:
                # A short literal can occur inside an unrelated metadata key.
                encoded = quoted(value) if len(value) < 4 else quoted(value)[1:-1]
                check(encoded not in result.stdout + result.stderr, "metadata disclosed content", args)
        views.append(json.loads(result.stdout))
    listed, shown, status = views
    entry = row(number, ident, summary)
    check((listed == [entry] if only_run else entry in listed)
          and shown == dict(entry, version=version, store=str(store)), listed, shown)
    check(status["id"] == str(number) and status["snapshot"].rsplit("/", 2)[1:] == [ident, version], status)
    sink = None if expected_sink is None else {
        "hash": hashlib.sha256(expected_sink.encode()).hexdigest(), "size": str(len(expected_sink.encode()))}
    check(status["terminal"]["cause"] == cause and status["terminal"]["sink"] == sink, status)
    check(tree(box.base, metadata=True) == before, "reopen changed the private tree", box.base)
    return status


def case_b():
    """Every directory the slice creates is 0700 under either umask."""
    for mask in (0o000, 0o022):
        box = Box("b")
        box.write("daily.json", document(DAILY))
        box.ok("workflow", "register", "daily.json", umask=mask)
        box.ok("run", "daily", umask=mask)
        box.ok("session", "list", umask=mask)
        directories = {name: mode for name, (kind, mode, _, _) in tree(box.home).items() if kind == stat.S_IFDIR}
        for name in (".noko", APP, APP + "/catalog", APP + "/catalog/config", APP + "/catalog/store", RUNS,
                     RUNS + "/1", RUNS + "/1/0000000000000001", RUNS + "/1/h-0000000000000001"):
            check(name in directories, name, sorted(directories))
        check(all(mode == 0o700 for mode in directories.values()), mask, directories)


def case_c():
    """Reads and a run without a catalog create nothing."""
    box = Box("c")
    check(box.ok("workflow", "list") == b"", "an absent catalog does not list as empty")
    box.exits(1, b"noko: run: no workflow is registered yet; add one with: noko workflow register FILE\n", "run", "daily")
    check(box.ok("session", "list") == b"SESSION\tWORKFLOW\tSTATUS\n", "list")
    check(box.ok("session", "latest") == b"SESSION\tWORKFLOW\tSTATUS\n", "latest")
    check(box.ok("session", "latest", "--output", "json") == b"null\n", "latest json")
    box.exits(1, b"noko session: there is no run 1\n", "session", "show", "1")
    check(tree(box.home) == {}, "a read created entries", sorted(tree(box.home)))
    for command in (("run",), ("workflow", "run")):
        refused_named_json(box, 1, b"noko: run: no workflow is registered yet; add one with: noko workflow register FILE\n",
                           *command, "fixture")


def case_d():
    """list, latest, show and resume find the run without flags."""
    box = Box("d")
    box.register()
    box.run_named(1)
    table = b"SESSION\tWORKFLOW\tSTATUS\n1\tdaily\tCompleted\n"
    check(box.ok("session", "list") == table, "list")
    check(box.ok("session", "latest") == table, "latest")
    check(box.listing() == [row(1, "daily", "completed")], box.listing())
    check(json.loads(box.ok("session", "latest", "--output", "json")) == row(1, "daily", "completed"), "latest json")
    store = str(box.home / RUNS / "1")
    shown = box.ok("session", "show", "1")
    check(shown == f"run: 1\nworkflow: daily\nversion: 1\nstatus: completed\nstore: {store}\n".encode(), shown)
    value = json.loads(box.ok("session", "show", "1", "--output", "json"))
    check(value == dict(row(1, "daily", "completed"), version="1", store=store), value)
    resumed = json.loads(box.ok("session", "resume", "1"))
    check(resumed["id"] == "1" and resumed["terminal"]["cause"] == "succeeded", resumed)
    # Filters, order, paging and usage.
    box.run_named(2)
    check(box.listing() == [row(2, "daily", "completed"), row(1, "daily", "completed")], box.listing())
    check(box.ok("session", "list", "--after", "2", "--output", "json") == b'[{"sessionId":"1","workflowId":"daily","status":"completed"}]\n', "after")
    check(box.ok("session", "list", "--workflow", "other", "--output", "json") == b"[]\n", "workflow filter")
    check(box.ok("session", "list", "--status", "not_recorded", "--output", "json") == b"[]\n", "status filter")
    check(len(json.loads(box.ok("session", "list", "--status", "completed", "--limit", "1", "--output", "json"))) == 1, "limit")
    for args in (["list", "--limit", "65"], ["list", "--limit", "0"], ["latest", "--status", "completed"],
                 ["show"], ["show", "01"], ["list", "--scope", "global"], ["list", "--bogus", "1"]):
        box.exits(2, b"noko session: error: usage\n", "session", *args)


def case_e():
    """Explicit locations keep their meaning and win."""
    box = Box("e")
    box.register()
    box.run_named(1)
    token = json.loads(box.ok("workflow", "catalog", "show", "daily"))["snapshot"]
    store = private(box.base / "explicit-store")
    before = box.runs()
    out = box.ok("run", "daily", "--store", str(store), "--run-id", "7", "--catalog-snapshot", token)
    check(json.loads(out)["id"] == "7" and (store / "0000000000000007" / "journal").is_file(), out)
    check(box.runs() == before, "the default run store changed", box.runs())

    other = Box("e-env")
    config, database = private(other.base / "config"), private(other.base / "database")
    env = {"NOKO_CATALOG_CONFIG": str(config), "NOKO_CATALOG_STORE": str(database)}
    check(other.run("workflow", "catalog", "init", **env).returncode == 0, "explicit init")
    check(tree(other.home) == {}, "the default catalog was created", sorted(tree(other.home)))
    bad = {"NOKO_CATALOG_CONFIG": str(other.base / "absent"), "NOKO_CATALOG_STORE": str(other.base / "absent")}
    r = other.run("workflow", "list", **bad)
    check(r.returncode == 1 and r.stderr == b"catalog root unavailable\n", r)
    r = other.run("run", "daily", **bad)
    check(r.returncode == 1 and r.stderr == b"noko: run: catalog unavailable\n", r)
    check(tree(other.home) == {}, "a bad variable fell back to the default", sorted(tree(other.home)))


def case_f():
    """HOME unset, and each unsafe folder is refused without repair."""
    box = Box("f")
    for home in (None, ""):
        box.exits(2, lambda e: e.startswith(b"noko: run: HOME is not set"), "run", "daily", home=home)
        box.exits(2, lambda e: e.startswith(b"noko session: HOME is not set"), "session", "list", home=home)
    folders = {".noko": "~/.noko", APP: "~/.noko/nokoapp", APP + "/catalog": "~/.noko/nokoapp/catalog",
               APP + "/catalog/config": "~/.noko/nokoapp/catalog/config",
               APP + "/catalog/store": "~/.noko/nokoapp/catalog/store", RUNS: "~/.noko/nokoapp/runs"}
    for relative, shown in folders.items():
        for shape in ("open", "link", "file"):
            box = Box("f")
            box.register()
            box.run_named(1)
            leaf = box.home / relative
            moved = box.base / "moved"
            os.rename(leaf, moved)
            if shape == "open":
                os.rename(moved, leaf)
                os.chmod(leaf, 0o755)
                word = b"must be private (mode 0700)"
            elif shape == "link":
                leaf.symlink_to(moved)
                word = b"is a link or is not a folder"
            else:
                leaf.write_bytes(b"synthetic\n")
                leaf.chmod(0o600)
                word = b"is a link or is not a folder"
            before = tree(box.base)
            wanted = b"noko: run: " + shown.encode() + b" " + word + b"\n"
            box.exits(1, wanted, "run", "daily")
            if relative in (".noko", APP, RUNS):
                box.exits(1, b"noko session: " + shown.encode() + b" " + word + b"\n", "session", "list")
            check(tree(box.base) == before, "an unsafe folder was changed", relative, shape)


def case_g():
    """Runs started at once take different numbers."""
    for round_ in range(10):
        box = Box("g")
        box.register()
        children = [box.spawn(["run", "daily"]) for _ in range(8)]
        try:
            results = [(c.communicate(timeout=TIMEOUT), c.returncode) for c in children]
        finally:
            for child in children:
                if child.poll() is None:
                    child.kill()
                    child.wait()
        numbers = []
        for (out, err), code in results:
            check(code == 0, "round", round_, code, err)
            number = int(err.split(b":")[1].split()[1])
            numbers.append(number)
            check(json.loads(out)["id"] == str(number), "round", round_, number, out)
        check(sorted(numbers) == list(range(1, 9)), "round", round_, sorted(numbers))
        for number in numbers:
            check(journal(box, number).is_file(), "round", round_, number)


def case_h():
    """First registrations on an empty HOME at once."""
    failures = []
    for label, synchronized in (("h", False), ("h-ready", True)):
        try:
            first_registrations(Box(label), synchronized)
        except Exception as error:
            failures.append(f"{label}: {type(error).__name__}: {error}")
    check(not failures, *failures)


def first_registrations(box, synchronized):
    names = ["w1", "w2", "w3", "w4"]
    for name in names:
        box.write(name + ".json", document(DAILY, name))
    launcher = """
import os
import sys

ready, release = map(int, sys.argv[1:3])
os.write(ready, b"R")
os.close(ready)
if os.read(release, 1) != b"G":
    sys.exit("registration barrier closed")
os.close(release)
os.execv(sys.argv[3], sys.argv[3:])
"""
    children = {}
    with ExitStack() as pipes:
        if synchronized:
            ready_read, ready_write = os.pipe()
            pipes.callback(os.close, ready_read)
            pipes.callback(os.close, ready_write)
            release_read, release_write = os.pipe()
            pipes.callback(os.close, release_read)
            pipes.callback(os.close, release_write)
        try:
            for name in names:
                args = ["workflow", "register", name + ".json"]
                if synchronized:
                    launch_args = ["-IB", "-c", launcher, str(ready_write), str(release_read),
                                   str(Path(NOKO).resolve()), *args]
                    children[name] = box.spawn(launch_args, binary=sys.executable,
                                               pass_fds=(ready_write, release_read))
                else:
                    children[name] = box.spawn(args)
            if synchronized:
                deadline = time.monotonic() + TIMEOUT
                for _ in names:
                    ready, _, _ = select.select([ready_read], [], [], max(0, deadline - time.monotonic()))
                    check(ready and os.read(ready_read, 1) == b"R", "registration barrier timed out")
                check(os.write(release_write, b"G" * len(names)) == len(names), "short barrier release")
            results = {name: (c.communicate(timeout=TIMEOUT), c.returncode) for name, c in children.items()}
        finally:
            for child in children.values():
                if child.poll() is None:
                    child.kill()
                child.wait()
                child.stdout.close()
                child.stderr.close()
    for name, ((out, err), code) in results.items():
        check(code == 0 and out == (name + "\n").encode(), box.base.name, name, code, out, err)
        if synchronized:
            check(err == b"", name, err)
    listing = box.run("workflow", "list")
    check(listing.returncode == 0, listing)
    if synchronized:
        check(listing.stderr == b"", listing)
    listed = listing.stdout
    check(all(name.encode() in listed for name in names), listed)


def wait_stopped(child):
    deadline = time.monotonic() + TIMEOUT
    while True:
        pid, status = os.waitpid(child.pid, os.WUNTRACED | os.WNOHANG)
        if pid:
            if not os.WIFSTOPPED(status):
                child.returncode = os.waitstatus_to_exitcode(status)
                check(False, "the driver exited instead of stopping", status)
            return
        check(time.monotonic() < deadline, "the driver never stopped")
        time.sleep(0.02)


def stopped_then_killed(child):
    """Wait for the driver's SIGSTOP, then kill the process."""
    try:
        wait_stopped(child)
    finally:
        try:
            os.kill(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait()


def case_i():
    """A kill between the number and the record leaves a truthful state."""
    box = Box("i")
    box.register()
    child = box.spawn(["run", "daily"], binary=DRIVER, RH_PAUSE_POINT="catalog_begin_selected")
    stopped_then_killed(child)
    child.stdout.close()
    child.stderr.close()
    check(box.runs() == ["1"] and not journal(box, 1).exists(), box.runs())
    check(box.listing() == [row(1, None, "not_recorded")], box.listing())
    shown = box.ok("session", "show", "1")
    check(b"status: not_recorded\n" in shown and b"note: this run was reserved but not recorded." in shown, shown)
    check(not (box.home / RUNS / "1" / "owner.lock").exists(), "a read created owner.lock")
    box.exits(1, lambda e: e.startswith(b"noko session: note: this run was reserved but not recorded."),
              "session", "resume", "1")
    box.run_named(2)


def case_j():
    """Crash cuts around the journal selection."""
    for reply in ((), ("--output=json",)):
        crash_selection(reply)


def crash_selection(reply):
    for point, state in (("create_before_select", "not_recorded"), ("create_after_select", "nonterminal")):
        box = Box("j")
        box.register()
        r = box.run("run", "daily", *reply, binary=DRIVER, RH_CRASH_POINT=point)
        check(r.returncode == 42, point, r)
        if reply:
            check(r.stdout == b"", "a crashed run published", point, r)
        check(box.listing() == [row(1, "daily", state)], point, box.listing())
        if state == "nonterminal":
            shown = box.ok("session", "show", "1")
            check(b"note: continue it with: noko session resume 1\n" in shown, shown)
            resumed = json.loads(box.ok("session", "resume", "1"))
            check(resumed["terminal"]["cause"] == "succeeded", resumed)
            check(box.listing() == [row(1, "daily", "completed")], box.listing())
        else:
            box.run_named(2)


def case_k():
    """Hand-made entries are listed truthfully and never used."""
    box = Box("k")
    box.register()
    box.ok("run", "daily")
    empty = private(box.home / RUNS / "5")
    listed = box.listing()
    check(listed == [row(5, None, "not_recorded"), row(1, "daily", "completed")], listed)
    box.run_named(6)
    check(list(empty.iterdir()) == [], "the hand-made folder changed")

    box = Box("k")
    box.register()
    runs = box.home / RUNS
    private(box.home / APP / "runs")
    target = private(box.base / "target")
    (runs / "1").symlink_to(target)
    (runs / "2").write_bytes(b"synthetic\n")
    (runs / "2").chmod(0o600)
    private(runs / "3")
    (runs / "3").chmod(0o755)
    private(runs / "4")
    private(runs / "4" / "0000000000000004")
    (runs / "4" / "0000000000000004" / "journal").symlink_to(runs / "2")
    before = tree(box.home)
    listed = box.listing()
    check(listed == [row(n, None, "unreadable") for n in (4, 3, 2, 1)], listed)
    for number in (1, 2, 3, 4):
        for verb in ("show", "resume"):
            r = box.exits(1, lambda e: e.startswith(f"noko session: ~/.noko/nokoapp/runs/{number} ".encode()),
                          "session", verb, str(number))
            check(b"not recorded" not in r.stderr and b"not_recorded" not in r.stderr, r)
    check(tree(box.home) == before, "an unsafe entry changed")
    box.run_named(5)


def case_l():
    """An unknown or deactivated workflow is explained and takes no number."""
    box = Box("l")
    box.register(ident="daily")
    box.exits(1, b'noko: run: there is no workflow "dialy"; registered: daily\n', "run", "dialy")
    for i in range(24):
        box.register(ident=f"w{i:02d}")
    r = box.exits(1, lambda e: e.startswith(b'noko: run: there is no workflow "dialy"; registered: ')
                  and e.endswith(b" and 5 more\n"), "run", "dialy")
    check(r.stderr.split(b"registered: ")[1].count(b",") == 19, r.stderr)
    box.ok("workflow", "deactivate", "daily")
    box.exits(1, b'noko: run: workflow "daily" is deactivated; turn it on with: noko workflow activate daily\n',
              "run", "daily")
    check(box.runs() == [], "a refusal took a number", box.runs())
    command = ("workflow", "run")
    refused_named_json(box, 1, lambda e: e.startswith(b'noko: run: there is no workflow "dialy"; registered: '),
                       *command, "dialy")
    refused_named_json(box, 1, b'noko: run: workflow "daily" is deactivated; turn it on with: noko workflow activate daily\n',
                       *command, "daily")
    box.ok("workflow", "activate", "daily")
    result = box.run(*command, "daily", "--output=json")
    expect_named_json(result, b'"q"', stderr=box.started(1))
    reopen_named_json(box, "daily", expected_sink="q")


def refused_named_json(box, code, stderr, *args, agent=None, extra=()):
    listing, numbers = box.listing(), box.runs()
    before = tree(box.base)
    starts = agent.starts() if agent else []
    box.exits(code, stderr, *args, "--output=json", *extra)
    check(box.listing() == listing and box.runs() == numbers, "refusal consumed a run", args)
    check(tree(box.base) == before and (not agent or agent.starts() == starts), "refusal changed private state", args)


def rejected_projection(box, ident, *extra, agent=None):
    refused_named_json(box, 1, b"noko: run: result unavailable\n", "run", ident, extra=extra, agent=agent)


NAMED_COMMANDS = (("run",), ("workflow", "run"))
BAD_REPLY = b"noko: run: result unavailable\n"
DENIED_GRANT = b"noko: run: denied\n"


def ordinal_leaf(box, ordinal):
    return box.home / APP / "catalog" / "store" / f"{ordinal:04d}"


def entry_metadata(path):
    try:
        st = path.lstat()
    except FileNotFoundError:
        return None
    return (st.st_dev, st.st_ino, st.st_mode, st.st_nlink, st.st_uid, st.st_gid,
            st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def normal_pin(pin):
    st = pin.lstat()
    check(stat.S_ISREG(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o600
          and st.st_uid == os.geteuid() and st.st_nlink == 1 and st.st_size == 0, pin, st)
    return entry_metadata(pin)


def preflight_refusal(box, pin, code, stderr, *args, existing=None, agent=None):
    root = box.home / RUNS
    check(box.listing() == [] and box.runs() == [], "fixture already has runs", box.base)
    check(entry_metadata(pin) == existing, "unexpected fixture ordinal", pin, existing)
    root_metadata = entry_metadata(root)
    before = tree(box.base)
    check(agent is None or agent.starts() == [], "fixture already launched", box.base)
    # Keep an empty stdin pipe open so a blocking read cannot return EOF.
    reader, writer = os.pipe()
    try:
        result = subprocess.run([NOKO, *args], cwd=box.cwd, env=box.env(), stdin=reader,
                                capture_output=True, timeout=10)
    finally:
        os.close(reader)
        os.close(writer)
    check((result.returncode, result.stdout, result.stderr) == (code, b"", stderr), args, result)
    after = tree(box.base)
    check(after == before, "refusal changed private state", args,
          [path for path in sorted(before.keys() | after.keys()) if before.get(path) != after.get(path)])
    check(entry_metadata(pin) == existing, "refusal changed ordinal metadata", args, pin)
    check(entry_metadata(root) == root_metadata, "refusal changed runs root metadata", args, root)
    check(box.listing() == [] and box.runs() == [], "refusal consumed a run", args)
    check(agent is None or agent.starts() == [], "refusal launched child", args)


def case_m():
    """Variables are judged against the stored version before a number is taken."""
    box = Box("m")
    box.ok("workflow", "catalog", "init")
    box.write("param.json", document(PARAM))
    version = import_summary_plan(box, PARAM, "--param", "p=x")
    box.run_named(1, "param", "--var", "p=x")
    box.write("vars.json", '{"p":"x"}')
    box.run_named(2, "param", "--variables-file", "vars.json")
    mismatch = b'noko: run: the variables do not match what workflow "param" declares\n'
    box.exits(2, mismatch, "run", "param")
    box.exits(1, b'noko: run: a variable differs from the value stored with version 1 of "param"\n',
              "run", "param", "--var", "p=y")
    check(box.runs() == ["1", "2"], box.runs())

    expect_summary(box, 2, "param", version, "completed", newest=True)
    expect_summary(box, 1, "param", version, "completed")
    check(read_only(box, box.listing) == [row(n, "param", "completed") for n in (2, 1)],
          "both required-parameter runs completed")
    store = str(journal(box, 1).parent.parent)
    status_args = ("--store", store, "--run-id", "1")
    refused = read_only(box, box.run, "workflow", "status", *status_args)
    check(refused.returncode == 1 and b"invalid_input" in refused.stderr, refused)
    native_summary(box, store, "required", "p=x")
    damaged_summaries(box, version)

    for name, source, inputs, expected in (
            ("override", dict(PARAM, parameters=[{"name": "p", "type": "text", "default": "d"}]), ["p=x"], "reduced"),
            ("default", dict(PARAM, parameters=[{"name": "p", "type": "text", "default": "d"}]), [], "full"),
            ("plain", DAILY, [], "full")):
        other = Box("m-" + name)
        other.ok("workflow", "catalog", "init")
        version = import_summary_plan(other, source, *(("--param", inputs[0]) if inputs else ()))
        ident = source["id"]
        other.run_named(1, ident, *(("--var", inputs[0]) if inputs else ()))
        reason = "overridden-default summary expected completed" if name == "override" else None
        expect_summary(other, 1, ident, version, "completed", newest=True, reason=reason)
        native_summary(other, str(journal(other, 1).parent.parent), expected, *inputs)

    cancelled_summary()
    parked_summary()
    named_json_denials()


def named_json_denials():
    for command in NAMED_COMMANDS:
        named_json_projection_denials(command)


def named_json_projection_denials(command):
    box = Box("m-json-" + "-".join(command))
    box.ok("workflow", "catalog", "init")
    if command[0] == "workflow":
        private(box.home / RUNS)
    listed = box.ok("workflow", "list")
    for index, text in enumerate(("", " \n\t", "bad\0text", "x" * 4097)):
        name = f"invalid{index}"
        box.write(name + ".json", document(dict(DAILY, nodes=[{"id": "seed", "kind": "literal", "text": text}]), name))
        result = box.run("workflow", "register", name + ".json")
        check(result.returncode == 1 and result.stdout == b"" and result.stderr, name, result)
        check(box.ok("workflow", "list") == listed and box.runs() == [] and box.listing() == [], name)

    for index, seed in enumerate((
            '{"private":', '{"private":true,"\\u0070rivate":false}', '[{"private":true}]', '"private"', '42',
            '{"private":' + '[' * 65 + 'null' + ']' * 65 + '}', '{"private":true} false')):
        ident = f"badpass{index}"
        box.register(pass_plan(seed), ident)
        pin = ordinal_leaf(box, index + 1)
        preflight_refusal(box, pin, 1, BAD_REPLY, *command, ident, "--output=json")

    # Activating an already active head acquires its exclusive fence without a run.
    pin = ordinal_leaf(box, 7)
    check(box.ok("workflow", "activate", "badpass6") == b"badpass6\n", box.base)
    preflight_refusal(box, pin, 1, BAD_REPLY, *command, "badpass6", "--output=json", existing=normal_pin(pin))

    # A default or an explicit parameter equal to authored bytes carries no provenance.
    parameter = dict(DAILY, parameters=[{"name": "p", "type": "text", "default": OBJECT_SEED}],
                     nodes=[{"id": "seed", "kind": "literal", "text": {"param": "p"}}])
    box.register(parameter, "bound")
    pin = ordinal_leaf(box, 8)
    preflight_refusal(box, pin, 1, BAD_REPLY, *command, "bound", "--output=json")
    preflight_refusal(box, pin, 1, BAD_REPLY, *command, "bound", "--output=json",
                      "--variables", json.dumps({"p": OBJECT_SEED}))

    chain = pass_plan(OBJECT_SEED)
    chain["steps"].append({"id": "c", "nodeId": "copy"})
    chain["transitions"].append({"fromStepId": "b", "target": {"kind": "local", "toStepId": "c"}})
    box.register(chain, "chain")
    preflight_refusal(box, ordinal_leaf(box, 9), 1, BAD_REPLY, *command, "chain", "--output=json")
    parameter_pass = pass_plan({"param": "p"})
    parameter_pass["parameters"] = parameter["parameters"]
    box.register(parameter_pass, "boundpass")
    preflight_refusal(box, ordinal_leaf(box, 10), 1, BAD_REPLY, *command, "boundpass", "--output=json")
    box.run_named(1, "badpass0")
    normal_pin(ordinal_leaf(box, 1))
    box.run_named(2, "boundpass")
    normal_pin(ordinal_leaf(box, 10))


def import_summary_plan(box, source, *args):
    ident = source["id"]
    box.write(ident + ".json", document(source))
    receipt = json.loads(box.ok("workflow", "catalog", "import", ident, ident + ".json", *args,
                                "--request", "%032x" % 1, "--reason", "case"))
    _, imported, version = receipt["snapshots"][0].rsplit("/", 2)
    check(imported == ident and version == "1", receipt)
    return version


def read_only(box, read, *args):
    runs = box.home / RUNS
    before = tree(runs, metadata=True)
    try:
        return read(*args)
    finally:
        check(tree(runs, metadata=True) == before, "read changed the run tree", args)


def expect_summary(box, number, ident, version, status, newest=False, reason=None):
    expected = row(number, ident, status)
    shown = json.loads(read_only(box, box.ok, "session", "show", str(number), "--output", "json"))
    store = str(journal(box, number).parent.parent)
    check(shown == dict(expected, version=version, store=store),
          reason or f"session show expected {status}", shown)
    rows = read_only(box, box.listing)
    check(expected in rows, "session list disagrees with show", rows)
    if newest:
        latest = json.loads(read_only(box, box.ok, "session", "latest", "--output", "json"))
        check(latest == expected, "session latest disagrees with show", latest)


def native_summary(box, store, kind, binding=""):
    if SUMMARY_TESTS is None:
        return
    def run_test():
        env = box.env(SUMMARY_STORE=store, SUMMARY_KIND=kind, SUMMARY_BINDING=binding)
        r = subprocess.run([SUMMARY_TESTS], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           cwd=box.cwd, env=env, timeout=TIMEOUT)
        print(f"native summary {kind} exit {r.returncode}", flush=True)
        sys.stdout.buffer.write(r.stdout)
        sys.stdout.buffer.flush()
        check(r.returncode == 0 and b"Finished 1 test" in r.stdout, "native summary regression", kind)
    read_only(box, run_test)


def damaged_summaries(original, version):
    for name in ("binding", "snapshot", "instance", "source", "journal", "missing-lock", "held-lock"):
        box = Box("m-" + name)
        private(box.home / ".noko")
        private(box.home / APP)
        runs = private(box.home / RUNS)
        shutil.copytree(original.home / RUNS / "1", runs / "1")
        expect_summary(box, 1, "param", version, "completed")
        path = journal(box, 1)
        store = path.parent.parent
        lock = store / "owner.lock"
        if name == "held-lock":
            with lock.open("rb") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                expect_summary(box, 1, "param", version, "running")
            continue
        if name == "missing-lock":
            lock.unlink()
        else:
            if name != "journal":
                path = store / "h-0000000000000001" / name
            data = path.read_bytes()
            if name == "source":
                # Change one byte in a JSON string literal, keeping the schema valid.
                changed = data.replace(b'"anchor"', b'"Anchor"', 1)
                check(changed != data and json.loads(changed)["nodes"][0]["text"] == "Anchor", "source damage fixture")
            else:
                changed = bytes([data[0] ^ 1]) + data[1:]
            path.write_bytes(changed)
        # A damaged snapshot may also remove the display ID and version.
        shown = json.loads(read_only(box, box.ok, "session", "show", "1", "--output", "json"))
        reason = f"damaged {name} must stay unreadable"
        check(shown["status"] == "unreadable", reason, shown)
        entry = row(1, shown["workflowId"], "unreadable")
        check(entry in read_only(box, box.listing), reason)
        latest = json.loads(read_only(box, box.ok, "session", "latest", "--output", "json"))
        check(latest == entry, reason, latest)


def cancelled_summary():
    box = Box("m-cancelled")
    box.ok("workflow", "catalog", "init")
    source = dict(AGENT, parameters=PARAM["parameters"],
                  nodes=[dict(AGENT["nodes"][0], text={"param": "p"}), AGENT["nodes"][1]])
    version = import_summary_plan(box, source, "--param", "p=q")
    agent = Agent(box)
    (agent.record / "mode").write_text("hold")
    held = box.spawn(["run", "ask", "--var", "p=q", *agent.grant])
    try:
        deadline = time.monotonic() + 30
        while not (agent.starts() and box.listing() == [row(1, "ask", "running")]):
            check(held.poll() is None and time.monotonic() < deadline, "parameterized agent never ran")
            time.sleep(0.05)
        held.send_signal(signal.SIGINT)
        stdout, stderr = held.communicate(timeout=TIMEOUT)
        check(held.returncode == 130 and json.loads(stdout)["terminal"]["cause"] == "cancelled", stderr, stdout)
    finally:
        if held.poll() is None:
            held.kill()
            held.wait()
    expect_summary(box, 1, "ask", version, "cancelled", newest=True)


def parked_summary():
    source = {
        "format": "noko-local-v1", "id": "wait", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                  {"id": "cp", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
        "transitions": [{"fromStepId": "start", "target": {
            "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
            "fanoutDecl": {"items": ["left", "right"], "concurrency": 1,
                           "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}}}],
    }
    typed = json.loads(document(source))
    typed["format"] = "noko-plan-1"
    typed["transitions"][0]["target"]["fanoutDecl"]["question"].update(id="publish", required=True)
    for answer in ("true", "false", "cancel"):
        box = Box("m-park-" + answer)
        box.ok("workflow", "catalog", "init")
        box.write("typed-wait.json", document(typed))
        box.exits(1, b"Unsupported\n", "workflow", "catalog", "import", "wait", "typed-wait.json",
                  "--request", "%032x" % 1, "--reason", "case")
        box.write("wait.json", document(source))
        store = private(private(box.home / RUNS) / "1")
        args = ("--store", str(store), "--run-id", "1")
        agent = Agent(box)
        grant = [*agent.grant, "--model", MODEL]
        run = json.loads(box.ok("workflow", "run", *args, *grant, "wait.json"))
        q = run["pending_question"]
        check(q["prompt"] == "Publish result?", q)
        expect_summary(box, 1, None, None, "waiting", newest=True)
        native_summary(box, str(store), "park")
        if answer == "cancel":
            box.ok("workflow", "cancel", *args)
            expect_summary(box, 1, None, None, "cancelled", newest=True)
        else:
            advanced = json.loads(box.ok("workflow", "continue", *args, *grant, "--question-id", q["id"],
                                         "--if-revision", q["revision"], "--answer", answer))
            check(not advanced.get("pending_question"), advanced)
        native_summary(box, str(store), "settled")


def model_line(number, model):
    return f"noko: run {number} uses model {model}; resume it with the same grant and --model\n".encode()


def missing_launch_grant(ident):
    return (f'noko: run: workflow "{ident}" starts agents; allow it with: '
            "--authorize-launch --claude PATH --workdir DIR --home DIR\n").encode()


def variable_mismatch(ident):
    return f'noko: run: the variables do not match what workflow "{ident}" declares\n'.encode()


def changed_grant(agent, option, value):
    grant = agent.grant.copy()
    grant[grant.index(option) + 1] = str(value)
    return grant


def named_grant_refusals(command):
    box = Box("n-grant-" + "-".join(command))
    box.register(AGENT)
    agent = Agent(box)
    link = box.base / "claude-link"
    link.symlink_to(agent.claude)
    args = (*command, "ask", "--output=json")
    pin = ordinal_leaf(box, 1)
    link_grant = changed_grant(agent, "--claude", link)
    invalid_arguments = b"noko: run: invalid arguments\n"
    for code, stderr, grant in (
            (1, missing_launch_grant("ask"), ()),
            (2, b"noko: run incomplete launch grant: --authorize-launch\n", ("--authorize-launch",)),
            (2, invalid_arguments, changed_grant(agent, "--workdir", "relative")),
            (2, invalid_arguments, changed_grant(agent, "--claude", "claude")),
            (1, DENIED_GRANT, changed_grant(agent, "--workdir", box.base / "missing-work")),
            (1, DENIED_GRANT, changed_grant(agent, "--claude", box.base / "missing-claude")),
            (1, DENIED_GRANT, link_grant),
            (1, BAD_REPLY, agent.grant)):
        preflight_refusal(box, pin, code, stderr, *args, *grant, agent=agent)
    check(box.ok("workflow", "activate", "ask") == b"ask\n", box.base)
    existing = normal_pin(pin)
    for stderr, grant in ((missing_launch_grant("ask"), ()), (DENIED_GRANT, link_grant), (BAD_REPLY, agent.grant)):
        preflight_refusal(box, pin, 1, stderr, *args, *grant, existing=existing, agent=agent)

    ident = "boundask"
    source = dict(AGENT, id=ident, parameters=[{"name": "p", "type": "text"}],
                  nodes=[dict(AGENT["nodes"][0], text={"param": "p"}), AGENT["nodes"][1]])
    import_summary_plan(box, source, "--param", "p=x")
    args = (*command, ident, "--output=json")
    pin = ordinal_leaf(box, 2)
    conflict = b'noko: run: a variable differs from the value stored with version 1 of "boundask"\n'
    for grant in ((), agent.grant):
        preflight_refusal(box, pin, 2, variable_mismatch(ident), *args, *grant, agent=agent)
        preflight_refusal(box, pin, 1, conflict, *args, "--var", "p=y", *grant, agent=agent)
    preflight_refusal(box, pin, 1, missing_launch_grant(ident), *args, "--var", "p=x", agent=agent)
    preflight_refusal(box, pin, 1, BAD_REPLY, *args, "--var", "p=x", *agent.grant, agent=agent)

    box.register(static_after_agent(), "public")
    pin = ordinal_leaf(box, 3)
    check(entry_metadata(pin) is None, pin)
    result = box.run(*command, "public", "--output=json", *agent.grant)
    expect_named_json(result, b'"public final"', stderr=box.started(1, "public") + model_line(1, MODEL))
    normal_pin(pin)
    starts = agent.starts()
    check(len(starts) == 1 and starts[0]["prompt"] == "ASK:" + PRIVATE_SEED, starts)
    argv = starts[0]["argv"]
    check(argv[argv.index("--model") + 1] == MODEL, argv)
    reopen_named_json(box, "public", expected_sink="public final", private_values=(PRIVATE_SEED,))


def surplus_grant_refusals(box, pin, args, agent, *, existing=None):
    for model in ((), ("--model", "typed-model")):
        preflight_refusal(box, pin, 1, DENIED_GRANT, *args, *agent.grant, *model,
                          existing=existing, agent=agent)


def first_literal_run(box, args, output, ident, version, agent, pin, *, package_identity=None):
    result = box.run(*args)
    stderr = box.started(1, ident, version)
    report = None
    if output:
        expect_named_json(result, b'"q"', stderr=stderr)
    else:
        check(result.returncode == 0 and result.stderr == stderr, result)
        report = json.loads(result.stdout)
        sink = {"hash": hashlib.sha256(b"q").hexdigest(), "size": "1"}
        check(report["id"] == "1" and report["terminal"]["cause"] == "succeeded"
              and report["terminal"]["sink"] == sink, report)
    if package_identity is None:
        normal_pin(pin)
    else:
        check(entry_metadata(pin) is None, "package run acquired a user ordinal", pin)
    check(box.runs() == ["1"] and sorted((box.home / RUNS).rglob("journal")) == [journal(box, 1)]
          and journal(box, 1).is_file(), box.base)
    if package_identity is not None:
        view = reopen_named_json(box, ident, version=str(version), expected_sink="q")
        snapshot, digest = package_identity
        for visible in (view,) if report is None else (view, report):
            check(visible["snapshot"] == snapshot and visible["definition"] == digest
                  and visible["planRevision"] == digest, visible)
    check(agent.starts() == [], "literal run launched child", box.base)
    expect_summary(box, 1, ident, str(version), "completed", newest=True)


def literal_grant_preflight(command, output):
    args = (*command, "daily", *output)
    plain = Box("n-plain-literal")
    plain.register()
    plain_agent = Agent(plain)
    pin = ordinal_leaf(plain, 1)
    surplus_grant_refusals(plain, pin, args, plain_agent)
    first_literal_run(plain, args, output, "daily", "1", plain_agent, pin)

    active = Box("n-active-literal")
    active.register()
    active_agent = Agent(active)
    pin = ordinal_leaf(active, 1)
    check(entry_metadata(pin) is None, pin)
    check(active.ok("workflow", "activate", "daily") == b"daily\n", active.base)
    surplus_grant_refusals(active, pin, args, active_agent, existing=normal_pin(pin))

    box = Box("n-imported-literal")
    box.ok("workflow", "catalog", "init")
    source = dict(PARAM, id="daily", requires=["db"],
                  nodes=[dict(PARAM["nodes"][0], text={"param": "p"}), dict(PARAM["nodes"][1], text="q")])
    permissions = ("--allow-dependency", "db")
    version = import_summary_plan(box, source, "--param", "p=x", *permissions)
    agent = Agent(box)
    pin = ordinal_leaf(box, 1)
    preflight_refusal(box, pin, 2, variable_mismatch("daily"), *args, *permissions, *agent.grant, agent=agent)
    conflict = b'noko: run: a variable differs from the value stored with version 1 of "daily"\n'
    preflight_refusal(box, pin, 1, conflict, *args, "--var", "p=y", *permissions, *agent.grant, agent=agent)
    args = (*args, "--var", "p=x")
    preflight_refusal(box, pin, 2, b"noko: run incomplete launch grant: --authorize-launch\n",
                      *args, *permissions, "--authorize-launch", agent=agent)
    relative = changed_grant(agent, "--workdir", "relative")
    preflight_refusal(box, pin, 2, b"noko: run: invalid arguments\n",
                      *args, *permissions, *relative, agent=agent)
    invalid_grant = changed_grant(agent, "--claude", box.base / "missing-claude")
    preflight_refusal(box, pin, 1, b"Unauthorized\n", *args, *invalid_grant, agent=agent)
    preflight_refusal(box, pin, 1, b"Unauthorized\n", *args, *permissions, "--allow-dependency", "extra",
                      *agent.grant, agent=agent)
    preflight_refusal(box, pin, 1, DENIED_GRANT, *args, *permissions, *invalid_grant, agent=agent)
    surplus_grant_refusals(box, pin, (*args, *permissions), agent)
    first_literal_run(box, (*args, *permissions), output, "daily", version, agent, pin)


def literal_bad_reply_preflight(command, output, *, installed):
    box = Box("n-package-bad-reply" if installed else "n-user-bad-reply")
    source = pass_plan('{"secret":1,"secret":2}')
    ident = source["id"]
    if installed:
        install_project_workflow(box, source)
    else:
        box.register(source)
    agent = Agent(box)
    pin = ordinal_leaf(box, 1)
    args = (*command, ident, *output)
    surplus_grant_refusals(box, pin, args, agent)
    preflight_refusal(box, pin, 1, BAD_REPLY, *args, agent=agent)


def unusable_ordinal_refusals(command):
    # Each fixture has a single damaged ordinal. The sentinel is wholly inside the Box.
    for kind in ("symlink", "dangling", "directory", "mode", "hardlink"):
        box = Box("n-pin-" + "-".join(command) + "-" + kind)
        box.register()
        pin = ordinal_leaf(box, 1)
        check(entry_metadata(pin) is None, pin)
        sentinel = box.base / "sentinel"
        sentinel.write_bytes(b"ordinal target\n")
        sentinel.chmod(0o600)
        if kind == "symlink":
            pin.symlink_to(sentinel)
        elif kind == "dangling":
            pin.symlink_to(box.base / "missing-target")
        elif kind == "directory":
            private(pin)
        elif kind == "mode":
            pin.touch()
            pin.chmod(0o640)
        else:
            os.link(sentinel, pin)
        args = (*command, "daily", "--output=json")
        existing = entry_metadata(pin)
        target = entry_metadata(sentinel)
        if kind in ("symlink", "dangling", "directory"):
            # Both open attempts fail. The first selection maps Invalid_Input to the variables diagnostic.
            preflight_refusal(box, pin, 2, variable_mismatch("daily"), *args, existing=existing)
        else:
            preflight_refusal(box, pin, 1, b"Corrupt\n", *args, existing=existing)
        if kind == "mode":
            agent = Agent(box)
            invalid_grant = changed_grant(agent, "--claude", box.base / "missing-claude")
            preflight_refusal(box, pin, 1, DENIED_GRANT, *args, *invalid_grant, existing=existing, agent=agent)
            preflight_refusal(box, pin, 1, DENIED_GRANT, *args, *agent.grant, existing=existing, agent=agent)
        check(entry_metadata(sentinel) == target, "refusal changed ordinal target metadata", kind)

    box = Box("n-needed-grant-pin-" + "-".join(command))
    box.register(static_after_agent(), "public")
    pin = ordinal_leaf(box, 1)
    check(entry_metadata(pin) is None, pin)
    pin.touch()
    pin.chmod(0o640)
    agent = Agent(box)
    preflight_refusal(box, pin, 1, b"Corrupt\n", *command, "public", "--output=json",
                      *agent.grant, existing=entry_metadata(pin), agent=agent)

    box = Box("n-held-pin-" + "-".join(command))
    box.register()
    pin = ordinal_leaf(box, 1)
    check(entry_metadata(pin) is None, pin)
    check(box.ok("workflow", "activate", "daily") == b"daily\n", box.base)
    existing = normal_pin(pin)
    args = (*command, "daily", "--output=json")
    with pin.open("r+b") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        preflight_refusal(box, pin, 1, b"In_Use\n", *args, existing=existing)
    expect_named_json(box.run(*args), b'"q"', stderr=box.started(1))
    check(normal_pin(pin) == existing, "eligible retry replaced the ordinal", pin)
    reopen_named_json(box, "daily", expected_sink="q")


def check_grant_refusals(box, ident, agent):
    root = box.home / RUNS
    listing, numbers = box.listing(), box.runs()
    root_present = os.path.lexists(root)
    before = tree(root, metadata=root_present)
    check(listing == [] and numbers == [] and agent.starts() == [], box.base, listing, numbers)
    missing = box.base / "missing-work"
    for workdir, code, stderr in (
            ("relative", 2, b"noko: run: invalid arguments\n"),
            (str(missing), 1, b"noko: run: denied\n")):
        grant = agent.grant.copy()
        grant[grant.index("--workdir") + 1] = workdir
        box.exits(code, stderr, "run", ident, *grant)
        check(agent.starts() == [] and not os.path.lexists(missing), box.base, workdir)
        check(box.listing() == listing and box.runs() == numbers, "refusal reserved a number", box.base, workdir)
        check(os.path.lexists(root) == root_present and tree(root, metadata=root_present) == before,
              "refusal changed the runs tree", box.base, workdir)


def check_first_granted_run(box, ident, agent, result):
    view = json.loads(result.stdout)
    check(view["id"] == "1" and view["terminal"]["cause"] == "succeeded", view)
    check(len(agent.starts()) == 1, "expected one fixture launch", box.base)
    check(box.runs() == ["1"] and journal(box, 1).is_file(), box.runs(), result)
    check(box.listing() == [row(1, ident, "completed")], box.base, result)
    return view


def install_project_workflow(box, definition):
    ident = definition["id"]
    source = box.base / ident
    package(source, ident, definition)
    private(box.home / ".noko")
    private(box.home / APP)
    box.ok("package", "install", str(source))
    box.ok("package", "sync", "--scope", "project")


def project_workflow_identity(box, definition):
    ident = definition["id"]
    db_path = box.home / ".noko/noko.db"
    with closing(sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True)) as db:
        installed = db.execute(
            "SELECT w.store_scope, w.store_root, w.package_name, w.package_version, w.relative_path, "
            "s.lock_digest, w.content_digest, s.generation, w.active "
            "FROM package_workflows AS w JOIN package_sync_state AS s USING (store_scope, store_root) "
            "WHERE w.workflow_id=?", (ident,)).fetchall()
    check(len(installed) == 1, installed)
    scope, root, name, version, path, lock_digest, digest, generation, active = installed[0]
    check((scope, root, name, version, active) ==
          ("project", str(box.cwd / ".noko/packages"), ident, "1.0.0", 1), installed)
    check(generation > 0 and digest == hashlib.sha256(compact(definition).encode()).hexdigest(), installed)
    # A package snapshot binds the installed source and lockfile to this scope and generation.
    authority = hashlib.sha256(b"noko-package-workflow-authority-v1\x00")
    for part in (scope, root, name, version, path, lock_digest, digest):
        encoded = part.encode()
        authority.update(len(encoded).to_bytes(8, "big"))
        authority.update(encoded)
    snapshot = f"{authority.hexdigest()[:32]}/{ident}/{generation}"
    return generation, snapshot, digest


def package_literal_grant_preflight(command, output):
    box = Box("n-package-literal")
    ident = "alpha"
    definition = literal(ident, "q")
    install_project_workflow(box, definition)
    generation, snapshot, digest = project_workflow_identity(box, definition)
    agent = Agent(box)
    pin = ordinal_leaf(box, 1)
    args = (*command, ident, *output)
    invalid_input = ("--var", "p=x")
    invalid_grant = changed_grant(agent, "--claude", box.base / "missing-claude")
    preflight_refusal(box, pin, 1, DENIED_GRANT, *args, *invalid_input, *invalid_grant, agent=agent)
    preflight_refusal(box, pin, 2, b"noko: run: invalid input\n",
                      *args, *invalid_input, *agent.grant, agent=agent)
    surplus_grant_refusals(box, pin, args, agent)
    first_literal_run(box, args, output, ident, generation, agent, pin, package_identity=(snapshot, digest))


def package_grant_preflight():
    box = Box("n-package")
    ident = PACKAGE_AGENT["id"]
    install_project_workflow(box, PACKAGE_AGENT)
    agent = Agent(box)
    generation, snapshot, digest = project_workflow_identity(box, PACKAGE_AGENT)

    check_grant_refusals(box, ident, agent)
    result = box.run("run", ident, *agent.grant)
    check(result.returncode == 0 and result.stderr == box.started(1, ident, generation) + model_line(1, MODEL), result)
    view = check_first_granted_run(box, ident, agent, result)
    check(view["snapshot"] == snapshot and view["definition"] == digest and view["planRevision"] == digest, view)
    argv = agent.starts()[0]["argv"]
    check(argv[argv.index("--model") + 1] == MODEL, argv)


def late_grant_denial(explicit=False):
    box = Box("n-late-grant")
    box.register(static_after_agent() if explicit else AGENT)
    ident = AGENT["id"]
    agent = Agent(box)
    workdir = Path(agent.grant[agent.grant.index("--workdir") + 1])
    moved = box.base / "moved-work"
    args = ["workflow", "run", ident, "--output=json"] if explicit else ["run", ident]
    child = box.spawn([*args, *agent.grant], binary=DRIVER, RH_PAUSE_POINT="named_preflight_selected")
    try:
        wait_stopped(child)
        check(box.runs() == [] and box.listing() == [] and agent.starts() == [], "preflight reserved a number")
        check(not os.path.lexists(box.home / RUNS), "preflight created the runs root")
        workdir.rename(moved)
        child.send_signal(signal.SIGCONT)
        out, err = child.communicate(timeout=TIMEOUT)
        check(child.returncode == 1 and out == b"", child.returncode, out, err)
        check(err == box.started(1, ident) + model_line(1, MODEL) + b"noko: workflow run: denied\n"
              + b"noko: run 1 was not recorded; no step was started\n", err)
        check(agent.starts() == [], "late denial launched the agent")
        check(box.runs() == ["1"] and not journal(box, 1).exists(), box.runs())
        listed = box.listing()
        check(listed == [row(1, None, "not_recorded")], listed)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
        child.stdout.close()
        child.stderr.close()
        if moved.exists():
            moved.rename(workdir)

    if explicit:
        result = box.run(*args, *agent.grant)
        check((result.returncode, result.stdout, result.stderr) ==
              (0, named_line(b'"public final"', number=2), box.started(2, ident) + model_line(2, MODEL)), result)
        reopen_named_json(box, ident, number=2, expected_sink="public final", only_run=False)
    else:
        result = box.run_named(2, ident, *agent.grant)
        check(json.loads(result.stdout)["terminal"]["cause"] == "succeeded", result)
    check(len(agent.starts()) == 1 and box.runs() == ["1", "2"] and journal(box, 2).is_file(), result)
    check(box.listing() == [row(2, ident, "completed"), row(1, None, "not_recorded")], result)


def change_before_grant_reopen(box, source, race, args, grant):
    ident = source["id"]
    catalog = box.home / APP / "catalog"
    authority = catalog / "config/catalog.authority"
    database = catalog / "store/catalog.sqlite"
    if race in ("root-replaced", "root-absent"):
        moved = catalog.rename(box.base / "old-catalog")
        if race == "root-replaced":
            box.register(source)
            for name in ("config", "store"):
                check(not (catalog / name).samefile(moved / name), race, name)
        else:
            check(not os.path.lexists(catalog), race)
    elif race in ("reservation-replaced", "database-replaced"):
        leaf = authority if race == "reservation-replaced" else database
        copy = box.base / "same-bytes"
        shutil.copyfile(leaf, copy)
        copy.chmod(0o600)
        check(not copy.samefile(leaf) and copy.read_bytes() == leaf.read_bytes(), race)
        copy.replace(leaf)
        if race == "reservation-replaced":
            # The default scope exposes the user-owned head through a fresh owner.
            shown = json.loads(box.ok("workflow", "show", ident, "--output", "json"))
            check(shown["id"] == ident and shown["sourceKind"] == "user", race, shown)
            check(shown["revision"] == 1 and shown["active"] is True and shown["definition"] == source,
                  race, shown)
    elif race == "owner-absent":
        for leaf in (authority, database):
            leaf.rename(box.base / leaf.name)
            check(not os.path.lexists(leaf), race, leaf)
    elif race == "head-replaced":
        updated = dict(source, nodes=[dict(source["nodes"][0], text="changed"), *source["nodes"][1:]])
        box.write("updated.json", document(updated))
        result = json.loads(box.ok("workflow", "update", ident, "updated.json", "--output", "json"))
        check(result["id"] == ident and result["revision"] == 2 and result["active"] is True, race, result)
    elif race == "head-deactivated":
        result = json.loads(box.ok("workflow", "deactivate", ident, "--output", "json"))
        check(result["id"] == ident and result["revision"] == 1 and result["active"] is False, race, result)
    elif race == "head-deleted":
        result = json.loads(box.ok("workflow", "delete", ident, "--output", "json"))
        check(result == {"deleted": True, "id": ident, "workflow_id": ident}, race, result)
    else:
        check(race == "package-collision", race)
        fixture = box.base / "multi"
        several(fixture, (ident, "other"))
        box.ok("package", "install", str(fixture))
        box.exits(1, b"noko: run: ambiguous visible workflow ID\n", *args, *grant)


def grant_reopen_races(explicit=False):
    source = static_after_agent() if explicit else AGENT
    ident = source["id"]
    args = ["workflow", "run", ident, "--output=json"] if explicit else ["run", ident]
    for race, diagnostic in (
            ("root-replaced", b"Conflict\n"),
            ("root-absent", b"Conflict\n"),
            ("reservation-replaced", b"Conflict\n"),
            ("database-replaced", b"Corrupt\n"),
            ("owner-absent", b"Missing\n"),
            ("head-replaced", b"Conflict\n"),
            ("head-deactivated", b"Inactive\n"),
            ("head-deleted", b"Missing\n"),
            ("package-collision", b"noko: workflow run: conflict\n")):
        box = Box("n-grant-reopen-" + race)
        box.register(source)
        agent = Agent(box)
        catalog = box.home / APP / "catalog"
        pin = catalog / "store/0001"
        runs = box.home / RUNS
        check(not os.path.lexists(pin) and not os.path.lexists(runs), race, "fixture already selected")
        child = box.spawn([*args, *agent.grant, "--model", MODEL],
                          binary=DRIVER, RH_PAUSE_POINT="named_grant_reopen")
        try:
            wait_stopped(child)
            check(not os.path.lexists(pin) and not os.path.lexists(runs) and agent.starts() == [],
                  race, "first grant check selected or started")
            for lock in ("config/catalog.authority.lock", "store/catalog.lock"):
                with (catalog / lock).open("rb") as fd:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            change_before_grant_reopen(box, source, race, args, agent.grant)
            # Deactivation and deletion take the exclusive ordinal fence themselves.
            pin_before = pin.lstat() if race in ("head-deactivated", "head-deleted") else None
            check(pin_before is not None or not os.path.lexists(pin), race, "unexpected fixture pin")
            check(not os.path.lexists(runs) and box.listing() == [] and agent.starts() == [],
                  race, "competing change reserved or started a run")
            before = tree(box.base)
            child.send_signal(signal.SIGCONT)
            out, err = child.communicate(timeout=TIMEOUT)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            child.stdout.close()
            child.stderr.close()

        if race == "package-collision":
            # The grant reopen checks the user head. Durable selection checks visibility again.
            diagnostic = (box.started(1, ident) + model_line(1, MODEL) + diagnostic
                          + b"noko: run 1 was not recorded; no step was started\n")
        check((child.returncode, out, err) == (1, b"", diagnostic), race, explicit, child.returncode, out, err)
        check(agent.starts() == [], race, "refusal launched the fixture")
        if race == "package-collision":
            check(pin.is_file() and box.runs() == ["1"] and not journal(box, 1).exists(), race, box.runs())
            check(box.listing() == [row(1, None, "not_recorded")], race, box.listing())
        else:
            check(not os.path.lexists(runs) and box.listing() == [], race, "refusal reserved a number")
            check(tree(box.base) == before, race, "reopen refusal changed the private tree")
            if pin_before is not None:
                check(os.path.samestat(pin_before, pin.lstat()), race, "reopen replaced the mutation's fence")


def case_n():
    """Agents need a grant; the configured or typed model is named once."""
    box = Box("n")
    box.register(AGENT)
    agent = Agent(box)
    pin = ordinal_leaf(box, 1)
    preflight_refusal(box, pin, 1, missing_launch_grant("ask"), "run", "ask", agent=agent)
    missing_work = box.base / "missing-work"
    check(not os.path.lexists(missing_work), missing_work)
    for workdir, code, stderr in (("relative", 2, b"noko: run: invalid arguments\n"),
                                  (missing_work, 1, DENIED_GRANT)):
        grant = changed_grant(agent, "--workdir", workdir)
        preflight_refusal(box, pin, code, stderr, "run", "ask", *grant, agent=agent)

    r = box.run("run", "ask", *agent.grant)
    check(r.returncode == 0 and r.stderr == box.started(1, "ask") + model_line(1, MODEL), r)
    check_first_granted_run(box, "ask", agent, r)
    normal_pin(pin)
    started = agent.starts()
    check(len(started) == 1 and started[0]["prompt"] == "ASK:q", started)
    argv = started[0]["argv"]
    check(argv[argv.index("--model") + 1] == MODEL, argv)
    check(argv[argv.index("--permission-mode") + 1] == "bypassPermissions", argv)

    r = box.run("run", "ask", *agent.grant, "--model", "typed-model")
    check(r.stderr.count(b"uses model") == 1 and model_line(2, "typed-model") in r.stderr, r)

    for command in NAMED_COMMANDS:
        named_grant_refusals(command)
        unusable_ordinal_refusals(command)
    literal_grant_preflight(("run",), ())
    package_literal_grant_preflight(("run",), ())
    for command in NAMED_COMMANDS:
        for output in (("--output", "json"), ("--output=json",)):
            literal_grant_preflight(command, output)
            package_literal_grant_preflight(command, output)
            literal_bad_reply_preflight(command, output, installed=False)
            literal_bad_reply_preflight(command, output, installed=True)
    print("ok case N ordinary named refusal and ordinal evidence", flush=True)

    r = box.run("run", "ask", *agent.grant, binary=DRIVER, RH_CRASH_POINT="create_after_select")
    check(r.returncode == 42 and r.stderr.count(model_line(3, MODEL)) == 1, r)
    r = box.run("session", "resume", "3", *agent.grant)
    check(r.returncode != 0 and r.stdout == b"", r)
    r = box.run("session", "resume", "3", *agent.grant, "--model", MODEL)
    check(r.returncode == 0 and json.loads(r.stdout)["terminal"]["cause"] == "succeeded", r)

    # A run without agents prints no model line.
    box.register()
    r = box.run("run", "daily")
    check(r.returncode == 0 and b"uses model" not in r.stderr, r)
    package_grant_preflight()
    print("ok case N ordinary user and package grant preflight", flush=True)
    late_grant_denial()
    print("ok case N driver late grant denial", flush=True)
    grant_reopen_races()
    named_json_agent()
    late_grant_denial(explicit=True)
    grant_reopen_races(explicit=True)
    print("ok case N driver grant reopen races", flush=True)
    named_json_limited_fds()


def named_json_limited_fds():
    # Private confirmation must keep all 41 recorded agent results pinned during replay.
    agent_count = 41
    issues = agent_count + 2
    steps = [{"id": "s0", "nodeId": "seed"},
             *[dict(AGENT["steps"][1], id=f"s{i}") for i in range(1, issues - 1)],
             {"id": f"s{issues - 1}", "nodeId": "seed"}]
    transitions = [{"fromStepId": step["id"], "target": {"kind": "local", "toStepId": following["id"]}}
                   for step, following in zip(steps, steps[1:])]
    ident = "longer"
    box = Box("n-json-limited-fds")
    box.register(dict(AGENT, id=ident, entryStepId="s0", steps=steps, transitions=transitions, maxIssues=issues))
    agent = Agent(box)

    soft_limit = 48
    parent_limits = resource.getrlimit(resource.RLIMIT_NOFILE)
    hard_limit = parent_limits[1]
    check(hard_limit == resource.RLIM_INFINITY or hard_limit > soft_limit,
          "NOFILE hard limit must exceed the child soft limit", parent_limits)
    args = ["run", ident, "--max-steps", str(issues), "--output", "json", *agent.grant]
    # exec preserves the child-only soft limit and gives the CLI the shell's PID.
    with box.spawn(["-c", 'ulimit -Sn "$1" || exit 125; shift; exec "$@"',
                    "noko-limited-fds", str(soft_limit), NOKO, *args], binary="/bin/sh") as child:
        try:
            out, err = child.communicate(timeout=75)
        finally:
            if child.poll() is None:
                child.kill()
    check(child.stdout.closed and child.stderr.closed, "limited run left capture descriptors open")
    check(resource.getrlimit(resource.RLIMIT_NOFILE) == parent_limits, "limited run changed parent NOFILE")
    result = subprocess.CompletedProcess(args, child.returncode, out, err)
    expect_named_json(result, b'"q"', stderr=box.started(1, ident) + model_line(1, MODEL))
    check(box.runs() == ["1"] and journal(box, 1).is_file(), "expected one committed run", box.runs())
    check(box.listing() == [row(1, ident, "completed")], "limited run did not commit completion", result)
    starts = agent.starts()
    check(len(starts) == agent_count, "unexpected number of fixture launches", len(starts), agent_count)
    print("ok case N named JSON under NOFILE soft limit 48", flush=True)


def static_after_agent(seed=PRIVATE_SEED):
    source = dict(AGENT)
    source["nodes"] = [dict(AGENT["nodes"][0], text=seed), AGENT["nodes"][1],
                       {"id": "final", "kind": "literal", "text": "public final"}]
    source["steps"] = [*AGENT["steps"], {"id": "end", "nodeId": "final"}]
    source["transitions"] = [*AGENT["transitions"], {
        "fromStepId": "q", "target": {"kind": "local", "toStepId": "end"}}]
    return source


def named_json_agent():
    box = Box("n-json-agent")
    box.register(AGENT)
    agent = Agent(box)
    missing = (b'noko: run: workflow "ask" starts agents; allow it with: '
               b'--authorize-launch --claude PATH --workdir DIR --home DIR\n')
    refused_named_json(box, 1, missing, "workflow", "run", "ask", agent=agent)
    rejected_projection(box, "ask", *agent.grant, agent=agent)

    source = static_after_agent({"param": "p"})
    source["parameters"] = [{"name": "p", "type": "text", "default": PRIVATE_SEED}]
    box.register(source, "public")
    r = box.run("workflow", "run", "public", "--output=json", "--var", "p=" + PRIVATE_SEED, *agent.grant)
    expect_named_json(r, b'"public final"', stderr=box.started(1, "public") + model_line(1, MODEL))
    starts = agent.starts()
    check(len(starts) == 1 and starts[0]["prompt"] == "ASK:" + PRIVATE_SEED, starts)
    argv = starts[0]["argv"]
    check(argv[argv.index("--model") + 1] == MODEL, argv)
    private_values = (PRIVATE_SEED, "answer", *(arg for arg in agent.grant if arg.startswith("/")))
    check(all(value.encode() not in r.stdout + r.stderr for value in private_values), "agent data escaped")
    view = reopen_named_json(box, "public", expected_sink="public final", private_values=private_values)
    check([receipt["disposition"] for receipt in view["receipts"]] == ["success"] * 3, view)

    crashed = box.run("run", "public", "--output=json", *agent.grant,
                      binary=DRIVER, RH_CRASH_POINT="create_after_select")
    check(crashed.returncode == 42 and crashed.stdout == b"" and crashed.stderr.count(model_line(2, MODEL)) == 1, crashed)
    check(journal(box, 2).is_file() and agent.starts() == starts, crashed)
    refused = box.run("session", "resume", "2", *agent.grant)
    check(refused.returncode != 0 and refused.stdout == b"" and agent.starts() == starts, refused)
    resumed = box.run("session", "resume", "2", *agent.grant, "--model", MODEL)
    check(resumed.returncode == 0 and json.loads(resumed.stdout)["terminal"]["cause"] == "succeeded", resumed)
    check(len(agent.starts()) == 2 and agent.starts()[0] == starts[0], box.base)
    reopen_named_json(box, "public", number=2, expected_sink="public final", private_values=private_values, only_run=False)


def case_o():
    """A live run shows running and another runs meanwhile."""
    box = Box("o")
    box.register(AGENT)
    box.register()
    agent = Agent(box)
    (agent.record / "mode").write_text("hold")
    held = box.spawn(["run", "ask", *agent.grant])
    try:
        deadline = time.monotonic() + TIMEOUT
        while not (agent.starts() and box.listing()[0]["status"] == "running"):
            check(held.poll() is None and time.monotonic() < deadline, "the held run never showed running")
            time.sleep(0.1)
        box.run_named(2)
        check(box.listing() == [row(2, "daily", "completed"), row(1, "ask", "running")], box.listing())
        held.send_signal(signal.SIGINT)
        held.communicate(timeout=TIMEOUT)
    finally:
        if held.poll() is None:
            held.kill()
            held.wait()
    check(held.returncode == 130, held.returncode)
    check(box.listing()[1] == row(1, "ask", "cancelled"), box.listing())
    named_json_outcomes()


def named_json_outcomes():
    for label, terminal_node, extra, cause in (
            ("failed", {"id": "copy", "kind": "fail"}, (), "failed"),
            ("limit", {"id": "copy", "kind": "literal", "text": "never reached"}, ("--max-steps", "1"), "step_limit")):
        box = Box("o-json-" + label)
        source = pass_plan(PRIVATE_SEED)
        source["nodes"][1] = terminal_node
        box.register(source)
        result = box.run("run", "fixture", "--output=json", *extra)
        expect_named_json(result, b"null", code=1, status="failed", stderr=box.started(1, "fixture"))
        reopen_named_json(box, "fixture", summary="failed", cause=cause, private_values=(PRIVATE_SEED,))

    for label in ("cancelled", "timed_out"):
        box = Box("o-json-" + label)
        box.register(static_after_agent())
        agent = Agent(box)
        (agent.record / "mode").write_text("hold")
        args = ["workflow", "run", "ask", "--output=json", *agent.grant]
        if label == "cancelled":
            child = box.spawn(args)
            try:
                deadline = time.monotonic() + 20
                while not (agent.starts() and box.listing() == [row(1, "ask", "running")]):
                    check(child.poll() is None and time.monotonic() < deadline, "agent never reached the live barrier")
                    time.sleep(0.05)
                child.send_signal(signal.SIGINT)
                out, err = child.communicate(timeout=TIMEOUT)
                result = subprocess.CompletedProcess(args, child.returncode, out, err)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
                child.stdout.close()
                child.stderr.close()
            code, summary, cause = 130, "cancelled", "cancelled"
        else:
            result = box.run(*args, "--deadline-ms", "5000")
            code, summary, cause = 124, "failed", "timeout"
        expect_named_json(result, b"null", code=code, status=label, stderr=box.started(1, "ask") + model_line(1, MODEL))
        check(len(agent.starts()) == 1 and agent.starts()[0]["prompt"] == "ASK:" + PRIVATE_SEED, box.base)
        reopen_named_json(box, "ask", summary=summary, cause=cause, private_values=(PRIVATE_SEED, "public final"))


def case_p():
    """Files are still files, and explicit session forms are unchanged."""
    box = Box("p")
    box.register()
    box.write("daily", document(DAILY))
    check(box.ok("run", "daily.json") == b"q\n", "file")
    check(box.ok("run", "./daily") == b"q\n", "extensionless file")
    check(box.runs() == [], "a file run took a number")
    legacy = "0b9e5a2e-3c1a-4a4a-9b1d-000000000001"
    box.exits(1, lambda e: b"session store unavailable" in e,
              "session", "resume", legacy)
    store = private(box.base / "explicit")
    box.ok("run", "daily.json", "--store", str(store), "--run-id", "1")
    listed = json.loads(box.ok("session", "list", "--store", str(store)))
    check([r["sessionId"] for r in listed] == ["1"], listed)

    package_named_replacement()
    package_named_races()
    package_named_replacement(explicit=True)
    package_named_races(explicit=True)
    named_json_package_collision()


def package_named_replacement(explicit=False):
    # Session metadata includes the store path. Keep the payload out of it.
    box = Box("package-update")
    source = box.base / "multi"
    several(source, ("alpha", "beta"))
    box.ok("package", "install", str(source))
    box.ok("package", "sync", "--scope", "project")

    def run(ident, text):
        if explicit:
            number = len(box.runs()) + 1
            db_path = box.home / ".noko/noko.db"
            with closing(sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True)) as db:
                [(generation,)] = db.execute(
                    "SELECT generation FROM package_sync_state WHERE store_scope='project' AND store_root=?",
                    (str(box.cwd / ".noko/packages"),)).fetchall()
            reply = box.run("workflow", "run", ident, "--output=json")
            check((reply.returncode, reply.stdout, reply.stderr) ==
                  (0, named_line(quoted(text), number=number), box.started(number, ident, generation)), reply)
            result = reopen_named_json(box, ident, version=str(generation), number=number,
                                       expected_sink=text, only_run=False)
        else:
            result = json.loads(box.ok("run", ident))
        digest = hashlib.sha256(compact(literal(ident, text)).encode()).hexdigest()
        sink = {"hash": hashlib.sha256(text.encode()).hexdigest(), "size": str(len(text))}
        check(result["terminal"]["cause"] == "succeeded" and result["terminal"]["sink"] == sink
              and result["receipts"][0]["output"] == sink and result["planRevision"] == digest, result)
        return result

    def evidence(result):
        number = result["id"]
        record = journal(box, int(number)).parent
        frozen = record.parent / f"h-{int(number):016x}"
        return (box.ok("session", "show", number), (record / "journal").read_bytes(),
                *((frozen / name).read_bytes() for name in ("source", "binding", "snapshot")))

    def absent(ident):
        if explicit:
            refused_named_json(box, 1, lambda e: b"no workflow" in e, "workflow", "run", ident)
        else:
            box.exits(1, lambda e: b"no workflow" in e, "run", ident)

    if explicit:
        project = box.cwd
        box.cwd = private(box.base / "another-project")
        try:
            absent("alpha")
        finally:
            box.cwd = project
    alpha = run("alpha", "alpha")
    beta = run("beta", "beta")
    original = [evidence(alpha), evidence(beta)]
    several(source, ("alpha",), {"alpha": "replacement"})
    box.ok("package", "install", str(source), "--overwrite")
    newer = run("alpha", "replacement")
    check(alpha["snapshot"].split("/")[0] != newer["snapshot"].split("/")[0], alpha, newer)
    absent("beta")
    check(original == [evidence(alpha), evidence(beta)], "replacement rewrote a pinned run")
    box.ok("package", "remove", "multi")
    for ident in ("alpha", "beta"):
        absent(ident)
    check(original == [evidence(alpha), evidence(beta)], "removal rewrote a pinned run")


def package_named_races(explicit=False):
    cases = (("replace", "named_preflight_selected"),
             ("deactivate", "catalog_begin_selected"),
             ("user-collision", "named_preflight_selected"))
    for race, point in cases:
        box = Box(race)
        source = box.base / "multi"
        several(source, ("alpha", "beta"))
        if race == "user-collision":
            box.register(ident="alpha")
        else:
            box.ok("package", "install", str(source))
        args = ["workflow", "run", "alpha", "--output=json"] if explicit else ["run", "alpha"]
        child = box.spawn(args, binary=DRIVER, RH_PAUSE_POINT=point)
        guard = box.cwd / ".noko/packages/.packages.lock"
        try:
            wait_stopped(child)
            if race in ("replace", "user-collision"):
                check(not box.runs(), "preflight reserved a number")
                several(source, ("alpha",), {"alpha": "later"})
                box.ok("package", "install", str(source), "--overwrite")
            else:
                with guard.open("rb") as fd:
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        pass
                    else:
                        check(False, "launch released the package guard before create")
                db_path = box.home / ".noko/noko.db"
                with sqlite3.connect(db_path) as db:
                    db.execute("UPDATE package_workflows SET active=0 WHERE workflow_id='alpha'")
            os.kill(child.pid, signal.SIGCONT)
            out, err = child.communicate(timeout=TIMEOUT)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            child.stdout.close()
            child.stderr.close()
        check(child.returncode == 1 and not out and b"conflict" in err, race, child.returncode, out, err)
        check(box.runs() == ["1"] and not journal(box, 1).exists(), "the rejected run was committed")
        with guard.open("rb") as fd:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        code = box.run("workflow", "status", "alpha", "--scope", "project", "--output", "json")
        check(code.returncode == 0, code)
        current = json.loads(code.stdout)
        check(current["active"] is (race != "deactivate"), current)
        if race == "deactivate":
            box.exits(1, lambda e: b"deactivated" in e, "run", "alpha")
            check(box.runs() == ["1"], "inactive selection reserved a number")
            if explicit:
                refused_named_json(box, 1, b'noko: run: workflow "alpha" is deactivated\n',
                                   "workflow", "run", "alpha")


def named_json_package_collision():
    box = Box("p-json-collision")
    box.register(ident="alpha")
    source = box.base / "multi"
    several(source, ("alpha", "beta"))
    box.ok("package", "install", str(source))
    for command in (("run",), ("workflow", "run")):
        refused_named_json(box, 1, b"noko: run: ambiguous visible workflow ID\n", *command, "alpha")

    # The package owner uses the same pre-reservation object validation.
    bad = box.base / "fixture"
    package(bad, "fixture", pass_plan('{"secret":1,"secret":2}'))
    box.ok("package", "install", str(bad))
    rejected_projection(box, "fixture")

    reviewer = static_after_agent()
    reviewer["id"] = "reviewer"
    reviewer["nodes"][1] = dict(reviewer["nodes"][1], role="reviewer")
    source = box.base / "reviewer"
    package(source, "reviewer", reviewer)
    box.ok("package", "install", str(source))
    agent = Agent(box)
    refused_named_json(box, 1, b"noko: run: denied\n", "run", "reviewer", extra=agent.grant, agent=agent)


CASES = [case_a, case_b, case_c, case_d, case_e, case_f, case_g, case_h, case_i, case_j, case_k, case_l, case_m,
         case_n, case_o, case_p]


def one(case):
    letter = case.__name__[-1].upper()
    try:
        case()
    except Exception as error:  # every failure names its case
        print(f"FAIL case {letter}: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
        return False
    print("ok case", letter, flush=True)
    return True


def main():
    selected = [c for c in CASES if ONLY is None or c.__name__[-1].upper() == ONLY]
    check(selected, "no such case", ONLY)
    with ThreadPoolExecutor(max_workers=2) as pool:
        passed = list(pool.map(one, selected))
    if not all(passed):
        sys.exit(1)
    if ONLY is None:
        print(f"run defaults CLI checks ok ({len(selected)} cases)")


if __name__ == "__main__":
    main()
