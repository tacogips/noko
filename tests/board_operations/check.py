"""Gate for the public board operations over the default local board.

Runs through `.raven/raven builds run` so RAVEN_RUN_DIR names a private run
directory for binaries and synthetic homes. Logs, traces and a summary stay
under .raven/board-operations-check.*.

Stages: package boundaries, the Lean placement proof with a negative control,
native tests in checked and speed modes with a seeded election defect, Quint
witnesses and fixed seed replay through the production planner and SQLite
store with the same defect as mutant, then real checked and optimized `noko`
processes over private homes. Nothing uses the network or user state.

Usage: check.py OPTIMIZED_NOKO
"""
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests/board_operations"
BOARD = ROOT / "odin/workboard"
SEEDS = 20
STEPS = 30
WITNESSES = 9
CAP = 20
MUTANT = "wrong_election"
MUTANT_TEST = "public_root_move_elects_the_least_survivor"
LANES = ["proposed", "backlog", "todo", "in-progress", "waiting-user", "pending_review",
         "approved-for-merge", "verifying-integration", "blocked", "done", "cancelled"]
ACTIONS = ["list", "show", "create", "move", "locate", "unlocate", "status", "comment", "promote", "link", "view"]
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
TIME = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{9}\+00:00")
FIELDS = {"id", "kind", "title", "status", "revision", "created_at", "updated_at", "drone_links", "note_links"}
NO_ANCHOR = b"invalid input: topic has no board anchor yet; create it with board create --topic\n"
NOT_FOUND = b"item not found\n"


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


class Gate:
    def __init__(self):
        scratch = os.environ.get("RAVEN_RUN_DIR")
        if not scratch:
            sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="board-operations-check.", dir=ROOT / ".raven"))
        self.work = Path(tempfile.mkdtemp(prefix="board-operations.", dir=scratch)).resolve()
        self.summary = {"steps": []}
        print("evidence", self.evidence.relative_to(ROOT), flush=True)

    def run(self, name, argv, env=None, expect_fail=False):
        log = self.evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=2400, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        self.summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                      "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-3000:])
        return text


def boundaries(g):
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    hosts = []
    for name in ("adapter", "cmd", "aicli", "flowapi", "runhost", "runstore", "runstate", "tui", "planhost"):
        hosts += ["--forbid", "odin/" + name]
    local = "odin/workboard/localdb"
    g.run("deps-localdb", [sys.executable, "-B", deps, local, "--require", "odin/workboard/store",
                           "--require", "odin/topics/store", "--forbid", "odin/workcli", "--forbid", "odin/workplan",
                           *hosts])
    for package in ("workboard", "workplan", "workview"):
        g.run("deps-" + package, [sys.executable, "-B", deps, "odin/" + package, "--forbid", local,
                                  "--forbid", "odin/workboard/store", "--forbid", "odin/workcli", *hosts])
    g.run("deps-workcli", [sys.executable, "-B", deps, "odin/workcli", "--require", local, *hosts])


def proofs(g, faults):
    lean = BOARD / "proofs/BoardOps.lean"
    text = lean.read_text()
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    g.run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    if faults:
        wrong = "a.2 > b.2 ∨"
        require(text.count("a.2 < b.2 ∨") == 1, "election order spelled once")
        control = g.work / "BoardOps.lean"
        control.write_text(text.replace("a.2 < b.2 ∨", wrong))
        g.run("lean-wrong-election", [ROOT / ".raven/raven", "lean", "prove", control], expect_fail=True)


def native(g, faults):
    flags = ["-vet", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for package in ("workboard", "workplan", "workview", "workcli"):
        for mode in check_modes.select(("none", "speed")):
            g.run(f"native-{package}-{mode}", ["odin", "test", ROOT / "odin" / package, *flags, f"-o:{mode}",
                                               f"-out:{g.work}/native-{package}-{mode}"])
    if faults:
        text = g.run("native-control", ["odin", "test", BOARD, "-vet", "-o:none", f"-define:WORKBOARD_MUTANT={MUTANT}",
                                        "-define:ODIN_TEST_THREADS=1", f"-out:{g.work}/native-control"],
                     expect_fail=True)
        require(MUTANT_TEST in text, "the election mutant did not fail its test")


def model(g, faults):
    source = BOARD / "board_ops.qnt"
    g.run("quint-check", [ROOT / ".raven/raven", "quint", "check", source])
    witnesses = g.run("quint-witnesses", ["quint", "test", source, "--backend", "rust", "--match", "_run$",
                                          "--out-itf", str(g.evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(g.evidence.glob("*_run*.itf.json"))
    require(len(traces) >= WITNESSES, f"expected a trace per witness, found {len(traces)}")
    for seed in range(1, SEEDS + 1):
        target = g.evidence / f"seed-{seed}.itf.json"
        g.run(f"quint-seed-{seed}", ["quint", "run", source, "--backend", "rust", "--invariant", "safe",
                                     "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                     "--out-itf", str(target)])
        traces.append(target)
    regression = TESTS / "regressions/wrong_election.itf.json"

    scratch = {"RAVEN_RUN_DIR": str(g.work)}
    binaries = {}
    builds = list(check_modes.select((("clean-none", ["-o:none"]), ("clean-speed", ["-o:speed"]))))
    if faults:
        builds.append(("mutant", [check_modes.tool(), f"-define:WORKBOARD_MUTANT={MUTANT}"]))
    for label, flags in builds:
        binaries[label] = g.work / ("replay-" + label)
        g.run("replay-build-" + label, ["odin", "build", TESTS / "replay", "-vet", *flags,
                                        f"-out:{binaries[label]}"])
    for label in check_modes.select(("clean-none", "clean-speed")):
        g.run("replay-" + label, [binaries[label], *traces, regression], env=scratch)

    if not faults:
        return
    mutant = binaries["mutant"]
    text = g.run("regression-mutant", [mutant, regression], expect_fail=True, env=scratch)
    require("field places:" in text, "the regression failed for the wrong reason")
    failing = None
    for trace in traces:
        log = g.evidence / f"control-{trace.stem}.log"
        with log.open("x") as output:
            result = subprocess.run([str(mutant), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                    env=dict(os.environ, **scratch), timeout=900)
        if result.returncode != 0 and "field places:" in log.read_text(errors="replace"):
            failing = trace
            break
    require(failing is not None, "no generated trace exposed the election mutant")
    minimized = g.evidence / "minimized-wrong-election.itf.json"
    g.run("shrink", [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", mutant],
          env={"RAVEN_RUNNER_BIN": str(mutant), **scratch})
    g.run("minimized-mutant-fails", [mutant, minimized], expect_fail=True, env=scratch)
    g.run("minimized-clean", [binaries[f"clean-{check_modes.last()}"], minimized], env=scratch)
    g.summary["replay"] = {"witnesses": WITNESSES, "seeds": SEEDS, "steps": STEPS, "failing": failing.name}


# --------------------------------------------------------------------------
# Real executables, one fresh process per action, over private homes.

class Home:
    def __init__(self, g, exe, name):
        self.exe = exe
        self.base = g.work / name
        self.base.mkdir(mode=0o700)
        self.home, self.cwd = self.base / "home", self.base / "cwd"
        for d in (self.home, self.cwd):
            d.mkdir(mode=0o700)
        self.db = self.home / ".noko/nokoapp/tasks/tasks.sqlite"

    def env(self, home=None):
        return {"PATH": "/usr/bin:/bin", "HOME": str(self.home) if home is None else home,
                "TMPDIR": str(self.base)}

    def start(self, *args, home=None):
        return subprocess.Popen([str(self.exe), *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=self.env(home), cwd=self.cwd)

    def call(self, *args, home=None):
        return subprocess.run([str(self.exe), *args], stdin=subprocess.DEVNULL, capture_output=True,
                              env=self.env(home), cwd=self.cwd, timeout=60)

    def ok(self, *args):
        proc = self.call("board", *args)
        require(proc.returncode == 0 and proc.stderr == b"", f"{args}: {proc.returncode} {proc.stderr!r}")
        return proc.stdout.decode()

    def fail(self, message, *args, home=None):
        before = self.image()
        proc = self.call("board", *args, home=home)
        require((proc.returncode, proc.stdout, proc.stderr) == (1, b"", message),
                f"{args}: {proc.returncode} {proc.stdout!r} {proc.stderr!r} != {message!r}")
        require(self.image() == before, f"{args}: a refusal changed the board")

    def silent(self, *args):
        require(self.ok(*args) == "", f"{args} printed output")

    def image(self):
        return self.db.read_bytes() if self.db.is_file() and not self.db.is_symlink() else None

    def rows(self, sql):
        connection = sqlite3.connect(f"file:{self.db}?mode=ro", uri=True)
        try:
            return connection.execute(sql).fetchall()
        finally:
            connection.close()

    def json(self, *args):
        out = self.ok(*args, "--output", "json")
        require(out.endswith("\n") and out.count("\n") == 1, "json is one line")
        return json.loads(out)

    def item(self, item):
        value = self.json("show", item)
        check_item(value)
        return value

    def made(self, *args):
        """A create, status or promote line. Returns the new or edited ID."""
        out = self.ok(*args)
        match = re.fullmatch(r"(" + UUID.pattern + r") (.*) (\S+) revision (\d+)\n", out, re.S)
        require(match, f"item line {out!r}")
        return match.group(1)


def check_item(value):
    require(set(value) == FIELDS, f"item fields {sorted(value)}")
    require(UUID.fullmatch(value["id"]), "public id")
    require(value["kind"] in ("Topic", "Folder", "Project", "Task"), "kind")
    require(value["status"] in LANES and type(value["revision"]) is int, "status and revision")
    require(TIME.fullmatch(value["created_at"]) and TIME.fullmatch(value["updated_at"]), "dates")
    require(value["drone_links"] == [] and value["note_links"] == [], "links")


def journey(g, exe, label):
    h = Home(g, exe, "journey-" + label)

    # Help and usage stay offline.
    for args in (["--help"], ["-h"], ["create", "--help"], ["view", "-h"]):
        text = h.ok(*args)
        require(all(f"noko board {name}" in text for name in ACTIONS), "help lists every action")
    for args in (["unknown"], ["create"], ["create", "--title", "t"], ["move", "x"], ["show"],
                 ["status", "x", "done", "--expected-revision", "-1"], ["list", "--topic", "a", "--expected", "1"]):
        proc = h.call("board", *args)
        require(proc.returncode == 2 and proc.stdout == b"" and proc.stderr.startswith(b"noko board: usage: "),
                f"usage {args}: {proc.returncode} {proc.stderr!r}")

    # A fresh home reads as empty and nothing is created.
    require(h.json("list") == {"items": []} and h.ok("list") == "", "empty list")
    require(h.json("list", "--status", "done") == {"items": []}, "empty filtered list")
    for args in (["list", "--topic", "general"], ["view", "topic:general"], ["show", "malformed"],
                 ["list", "--parent", "malformed"], ["promote", "malformed"], ["move", "x", "--root"]):
        h.fail(NOT_FOUND, *args)
    h.fail(NOT_FOUND, "create", "--topic", "unknown", "--title", "t")
    h.fail(b"invalid topic id\n", "create", "--topic", "Bad Slug", "--title", "t")
    for home in ("", "relative"):
        h.fail(b"board store needs an absolute HOME\n", "list", home=home)
    require(os.listdir(h.home) == [], "a read or refusal created storage")

    # A configured topic without an anchor explains how to create one.
    shown = h.call("topic", "show", "general")
    require(shown.returncode == 0 and shown.stderr == b"", f"topic show: {shown.returncode} {shown.stderr!r}")
    require(json.loads(shown.stdout)["id"] == "topic:general", f"topic show: {shown.stdout!r}")
    require(not h.db.exists(), "a topic read created the board")
    for args in (["list", "--topic", "general"], ["view", "topic:general"]):
        h.fail(NO_ANCHOR, *args)
    require(not h.db.exists(), "a read created the board")

    # Creation, both slug spellings, initial lanes and kinds in any argument order.
    first = h.made("create", "--topic", "general", "--title", "fixture")
    require(os.stat(h.db).st_mode & 0o777 == 0o600 and os.stat(h.db.parent).st_mode & 0o777 == 0o700, "modes")
    everything = h.json("list")["items"]
    require([i["id"] for i in everything] == sorted(i["id"] for i in everything), "public id order")
    anchors = [i for i in everything if i["kind"] == "Topic"]
    require(len(everything) == 2 and len(anchors) == 1 and anchors[0]["title"] == "general", "one anchor")
    root = anchors[0]["id"]
    odd = 'q"uote\\back café\nsecond-line \U0001F600'
    second = h.made("create", "--status", "Review", "--title", odd, "--kind", "folder", "--topic", "topic:general")
    value = h.item(second)
    require((value["title"], value["status"], value["kind"], value["revision"]) == (odd, "pending_review", "Folder", 0),
            f"initial lane {value}")
    require(value["created_at"] == value["updated_at"], "one clock sample")
    require(sum(i["kind"] == "Topic" for i in h.json("list")["items"]) == 1, "anchor stays unique")
    h.fail(b"invalid input: an ordinary request cannot record approval\n",
           "create", "--topic", "general", "--title", "t", "--status", "approved-for-merge")
    h.fail(b"invalid input: title must be 1 to 4096 bytes of text\n", "create", "--topic", "general", "--title", " ")

    # Text, JSON and view shapes.
    line = f"{first} fixture backlog revision 0\n"
    require(h.ok("show", first) == line and h.ok("show", first, "--output", "text") == line, "text show")
    view = h.json("view", "topic:general")
    require([lane["status"] for lane in view["lanes"]] == LANES, "lane order")
    require(all(set(lane) == {"status", "items"} for lane in view["lanes"]), "lane shape")
    require(view == h.json("view", root), "view by id")
    require([i["id"] for i in view["lanes"][1]["items"]] == [first], "backlog lane")
    text = h.ok("view", root).split("\n")
    require(text[0] == "proposed: " and text[1] == f"backlog: {first} fixture", f"view text {text[:2]}")
    require([i["id"] for i in h.json("list", "--topic", "general")["items"]] == [first, second], "children")
    require([i["id"] for i in h.json("list", "--topic", "general", "--status", "review")["items"]] == [second],
            "lane filter")
    require([i["id"] for i in h.json("list", "--status", "pending-review")["items"]] == [second],
            "unscoped lane filter")
    third = h.made("create", "--topic", "general", "--title", "third")
    lane_line = h.ok("view", root, "--output", "text").split("\n")[1]
    require(lane_line == f"backlog: {first} fixture, {third} third", f"view lane with two items {lane_line!r}")

    # Placement: cycles, the location cap, election and silent no-ops.
    a = h.made("create", "--parent", root, "--title", "a")
    b = h.made("create", "--title", "b", "--parent", a)
    h.fail(b"cycle detected\n", "move", a, "--parent", b)
    h.fail(b"cycle detected\n", "locate", a, "--parent", a)
    h.fail(b"topic cannot be a child\n", "locate", root, "--parent", a)
    h.fail(NOT_FOUND, "move", a, "--parent", "00000000-0000-7000-8000-000000000000")
    target = h.made("create", "--parent", root, "--title", "target")
    before = h.item(target)
    parents = [h.made("create", "--parent", root, "--title", f"p{n}") for n in range(CAP)]
    for parent in parents[:CAP - 1]:
        h.silent("locate", target, "--parent", parent)
    h.fail(b"location limit exceeded\n", "locate", target, "--parent", parents[CAP - 1])
    image = h.image()
    h.silent("locate", "--parent", parents[0], target)
    h.silent("unlocate", target, "--parent", parents[CAP - 1])
    h.silent("unlocate", target, "--parent", "00000000-0000-7000-8000-000000000000")
    require(h.image() == image, "a duplicate or absent edge published")
    h.silent("move", target, "--root")
    require(target not in [i["id"] for i in h.json("list", "--parent", root)["items"]], "primary removed")
    require(target in [i["id"] for i in h.json("list", "--parent", parents[0])["items"]], "secondary kept")
    h.silent("move", target, "--parent", parents[1])
    for parent in parents[:CAP - 1]:
        h.silent("unlocate", target, "--parent", parent)
    require(h.item(target) == before, "placement changed revision or dates")
    require(target in [i["id"] for i in h.json("list")["items"]], "unplaced items stay listed")

    # Status: lane aliases, repeated lanes and revision checks.
    revision = 0
    for alias, lane in (("todo", "todo"), ("InProgress", "in-progress"), ("in_progress", "in-progress"),
                        ("waiting_user", "waiting-user"), ("pending-review", "pending_review"),
                        ("done", "done"), ("Cancelled", "cancelled"), ("proposed", "proposed")):
        out = h.ok("status", "--expected-revision", str(revision), a, alias)
        revision += 1
        require(out == f"{a} a {lane} revision {revision}\n", f"status {alias}: {out!r}")
    changed = h.item(a)
    require(changed["updated_at"] > changed["created_at"], "status updates the date")
    h.fail(b"revision mismatch\n", "status", a, "done", "--expected-revision", "0")
    h.fail(b"invalid input: an ordinary request cannot record approval\n",
           "status", a, "verifying_integration", "--expected-revision", str(revision))

    # Comments, replies and single promotion, with IDs fed to later processes.
    comment = h.ok("comment", a, "--body", "subtask").strip()
    require(UUID.fullmatch(comment), "comment id")
    reply = h.ok("comment", "--reply-to", comment, "--body", "a reply", a).strip()
    require(UUID.fullmatch(reply) and reply != comment, "reply id")
    unrelated = b"invalid input: parent comment belongs to another item or is absent\n"
    h.fail(unrelated, "comment", b, "--body", "x", "--reply-to", comment)
    h.fail(unrelated, "comment", a, "--body", "x", "--reply-to", "00000000-0000-7000-8000-000000000000")
    h.fail(NOT_FOUND, "comment", a, "--body", "x", "--reply-to", "malformed")
    child = h.made("promote", comment)
    require(h.item(child)["title"] == "subtask" and h.item(child)["status"] == "backlog", "promoted child")
    require([i["id"] for i in h.json("list", "--parent", a)["items"]] == [b, child], "child under owner")
    h.fail(b"comment already promoted\n", "promote", comment)
    require(h.item(a) == changed, "comments changed the owner")
    h.fail(b"invalid input: body must be 1 to 4096 bytes of text\n", "comment", a, "--body", " ")

    # A second configured topic reads the default topic store, then owns its own
    # anchor. No placement may cross from one topic to the other.
    configured = h.call("topic", "create", "side")
    require(configured.returncode == 0, f"topic create: {configured.stderr!r}")
    image = h.image()
    h.fail(NO_ANCHOR, "view", "topic:side")
    require(h.image() == image, "a topic read published")
    beside = h.made("create", "--topic", "side", "--title", "beside")
    require([i["id"] for i in h.json("list", "--topic", "topic:side")["items"]] == [beside], "side children")
    require(sorted(i["title"] for i in h.json("list")["items"] if i["kind"] == "Topic") == ["general", "side"],
            "one anchor per topic")
    foreign_parent = b"invalid input: parent belongs to another topic\n"
    h.fail(foreign_parent, "move", a, "--parent", beside)
    h.fail(foreign_parent, "locate", beside, "--parent", a)

    # Persisted rows agree with the output.
    listed_ids = sorted(i["id"] for i in h.json("list")["items"])
    require([r[0] for r in h.rows("SELECT public FROM noko_board_items ORDER BY public")] == listed_ids, "rows")
    require(len(h.rows("SELECT public FROM noko_board_comments")) == 2, "comment rows")
    require(sorted(os.listdir(h.db.parent)) == ["tasks.sqlite"], "no residue")

    # Two writers with one revision: exactly one wins.
    racers = [h.start("board", "status", b, lane, "--expected-revision", "0") for lane in ("todo", "blocked")]
    outcomes = sorted((p.communicate(timeout=60)[1], p.returncode) for p in racers)
    require(outcomes == [(b"", 0), (b"revision mismatch\n", 1)], f"race {outcomes}")

    # A commit blocked by a reader fails without changing anything.
    # POSIX drops every lock this process holds on a file when it closes any
    # descriptor of it, so the image is never read while the reader is open.
    image = h.image()
    reader = sqlite3.connect(h.db, isolation_level=None)
    reader.execute("BEGIN")
    reader.execute("SELECT count(*) FROM noko_board").fetchall()
    proc = h.call("board", "status", b, "done", "--expected-revision", "1")
    reader.execute("ROLLBACK")
    reader.close()
    require((proc.returncode, proc.stdout, proc.stderr) == (1, b"", b"board store is busy\n"),
            f"blocked commit: {proc.returncode} {proc.stdout!r} {proc.stderr!r}")
    require(h.image() == image, "a blocked commit changed the board")
    h.ok("status", b, "done", "--expected-revision", "1")

    # Explicit forms never fall back to the default board.
    proc = h.call("board", "list", "--store", str(h.base / "absent"), "--topic", "topic:general")
    require(proc.returncode == 1 and proc.stderr.startswith(b"noko board: error: "), "explicit store")

    unsafe_stores(g, exe, label)


def unsafe_stores(g, exe, label):
    unsafe = b"board store directory or files are not private\n"
    create = ["create", "--topic", "general", "--title", "t"]

    def seeded(name):
        h = Home(g, exe, f"unsafe-{name}-{label}")
        h.made(*create)
        return h

    h = seeded("mode")
    os.chmod(h.db, 0o644)
    h.fail(unsafe, "list")
    h.fail(unsafe, *create)

    h = seeded("symlink")
    moved = h.base / "moved.sqlite"
    shutil.move(h.db, moved)
    os.symlink(moved, h.db)
    original = moved.read_bytes()
    h.fail(unsafe, "list")
    h.fail(unsafe, *create)
    require(moved.read_bytes() == original, "a symlink target changed")

    h = seeded("hardlink")
    os.link(h.db, h.base / "alias.sqlite")
    h.fail(unsafe, *create)

    h = seeded("directory")
    os.chmod(h.db.parent, 0o755)
    h.fail(unsafe, "list")

    h = seeded("foreign")
    h.db.unlink()
    other = sqlite3.connect(h.db)
    other.execute("CREATE TABLE other (x)")
    other.commit()
    other.close()
    os.chmod(h.db, 0o600)
    h.fail(b"board store schema is unsupported\n", "list")
    h.fail(b"board store schema is unsupported\n", *create)

    h = seeded("garbage")
    h.db.write_bytes(b"not a database" * 100)
    h.fail(b"board store data is invalid\n", "list")
    h.fail(b"board store data is invalid\n", *create)

    h = seeded("binding")
    edit = sqlite3.connect(h.db)
    edit.execute("DELETE FROM noko_board_items WHERE task=2")
    edit.commit()
    edit.close()
    h.fail(b"board store data is invalid\n", "list")
    h.fail(b"board store data is invalid\n", *create)


def main():
    faults = fault_controls.wanted("verify:board-operations", [
        ("Lean election order", BOARD / "proofs/BoardOps.lean", "a.2 < b.2 ∨"),
        *fault_controls.defines("WORKBOARD_MUTANT", (MUTANT,), BOARD),
    ])
    require(len(sys.argv) == 2, "usage: check.py OPTIMIZED_NOKO")
    os.chdir(ROOT)
    optimized = Path(sys.argv[1]).resolve()
    g = Gate()
    try:
        boundaries(g)
        proofs(g, faults)
        native(g, faults)
        model(g, faults)
        checked = g.work / "noko-checked"
        g.run("build-checked", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,workcli,workplan,workview",
                                "-debug", "-o:none", f"-out:{checked}"])
        for label, exe in (("checked", checked), ("optimized", optimized)):
            journey(g, exe, label)
            g.summary.setdefault("journeys", []).append(label)
            print("journey", label, "ok", flush=True)
    finally:
        (g.evidence / "summary.json").write_text(json.dumps(g.summary, indent=1))


if __name__ == "__main__":
    main()
