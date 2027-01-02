"""Gate for board external references and filtered lists (`noko board`).

Runs through `.raven/raven builds run` so RAVEN_RUN_DIR names a private run
directory for binaries and scratch stores. Logs, traces and a summary stay
under .raven/board-links-check.*.

Stages: package boundaries, Lean, native tests in checked and speed modes with
seeded faults, the typed consumer on real files, wrong-ID compile failures,
Quint witnesses and fixed-seed replay through the production planner, store
and projection with targeted mutants, then real debug and speed `noko`
executables over private stores. Nothing uses the network or user state.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests/boardlinks"
BOARD = ROOT / "odin/workboard"
SEEDS = 20
STEPS = 30
WITNESSES = 13
A, B = "topic:alpha", "topic:beta"
NATIVE = {
    "workboard": BOARD,
    "store": BOARD / "store",
    "workplan": ROOT / "odin/workplan",
    "workview": ROOT / "odin/workview",
    "workcli": ROOT / "odin/workcli",
}
# mutant -> (package and test that must fail, replay field that must differ)
# premature_publish has its native control in the consumer.
CONTROLS = {
    "swapped_kinds": ("workboard", "external_references_are_sorted_separated_and_idempotent", "cur.refs"),
    "duplicate_bump": ("workboard", "external_references_are_sorted_separated_and_idempotent", "changed"),
    "stale_bypass": ("workboard", "external_refusals_change_nothing", "res"),
    "foreign_leak": ("workview", "selection_intersects_topic_placement_and_current_status", "res"),
    "primary_only": ("workview", "selection_intersects_topic_placement_and_current_status", "rows"),
    "ignored_status": ("workview", "selection_intersects_topic_placement_and_current_status", "rows"),
    "premature_publish": (None, "cut version", "cur.ver"),
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


class Gate:
    def __init__(self):
        self.run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="board-links-check.", dir=ROOT / ".raven"))
        self.work = Path(tempfile.mkdtemp(prefix="board-links-bin.", dir=self.run_dir)).resolve()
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
    hosts += ["--forbid", "vendor/miko"]
    shared = [*hosts, "--forbid", "vendor/raven"]
    store = "odin/workboard/store"

    def check(name, package, *args):
        g.run("deps-" + name, [sys.executable, "-B", deps, package, *args])

    check("workboard", "odin/workboard", "--forbid", store, "--forbid", "odin/workplan",
          "--forbid", "odin/workview", "--forbid", "odin/workcli", *shared)
    check("workplan", "odin/workplan", "--require", "odin/workboard", "--forbid", store,
          "--forbid", "odin/workview", "--forbid", "odin/workcli", *shared)
    check("workview", "odin/workview", "--require", "odin/workboard", "--forbid", store,
          "--forbid", "odin/workplan", "--forbid", "odin/workcli", *shared)
    check("workcli", "odin/workcli", "--require", store, "--require", "odin/workplan",
          "--require", "odin/workview", *shared)
    check("consumer", "tests/boardlinks/consumer", "--require", store, "--require", "odin/workboard",
          "--forbid", "odin/workcli", *shared)
    check("replay", "tests/boardlinks/replay", "--require", store, "--require", "odin/workplan",
          "--require", "vendor/raven/quint-odin", "--forbid", "odin/workcli", *hosts)
    check("noko", "odin/cmd/noko", "--require", "odin/workcli")

    # The pure packages carry no host facility and no machine path.
    for package in (BOARD, ROOT / "odin/workplan", ROOT / "odin/workview"):
        for source in sorted(package.glob("*.odin")):
            text = source.read_text()
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                    f"{source.name} imports foreign code")
            # The package name must end there. core:crypto is not core:c.
            require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time|c|net)["/]|vendor:|base:intrinsics)', text, re.M) is None,
                    f"{source.name} imports host facilities")
    for source in (BOARD / "external.odin", ROOT / "odin/workcli/board.odin"):
        require(re.search(r'"(/Users|/home|/tmp|/var|~/)', source.read_text()) is None, f"{source.name} holds a host path")


def proofs(g):
    lean = BOARD / "proofs/External.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    g.run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])


def native(g, faults):
    flags = ["-vet", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for name, path in NATIVE.items():
        for mode in check_modes.select(("none", "speed")):
            g.run(f"native-{name}-{mode}", ["odin", "test", path, *flags, f"-o:{mode}",
                                            f"-out:{g.work}/native-{name}-{mode}"])
    for mutant, (package, test, _) in CONTROLS.items() if faults else ():
        if package is None:
            continue
        text = g.run("native-control-" + mutant,
                     ["odin", "test", NATIVE[package], "-vet", "-o:none", f"-define:WORKBOARD_MUTANT={mutant}",
                      "-define:ODIN_TEST_THREADS=1", f"-out:{g.work}/native-control-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")


def consumer(g, faults):
    def build_and_run(label, flags, expect_fail=False):
        binary = g.work / ("consumer-" + label)
        g.run("consumer-build-" + label, ["odin", "build", TESTS / "consumer", "-vet",
                                          "-vet-packages:main,workboard,store,workview", *flags, f"-out:{binary}"])
        scratch = g.work / ("consumer-scratch-" + label)
        scratch.mkdir(mode=0o700)
        os.chmod(scratch, 0o700)
        return g.run("consumer-run-" + label, [binary, scratch], expect_fail=expect_fail)

    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        require("board link consumer ok" in build_and_run(label, flags), "consumer did not finish")
    if faults:
        text = build_and_run("premature-publish", ["-o:none", "-define:WORKBOARD_MUTANT=premature_publish"],
                             expect_fail=True)
        require(CONTROLS["premature_publish"][1] in text, "premature publication failed for the wrong reason")


def negatives(g):
    cases = {
        "comment_as_link_task": ("Comment_ID", "Task_ID"),
        "raw_integer_as_parent": ("u64", "Task_ID"),
        "integer_as_kind": ("u8", "Target_Kind"),
        "private_edit": ("do_external",),
    }
    for name, words in cases.items():
        text = g.run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"],
                     expect_fail=True)
        require(all(word in text for word in words), f"{name} failed for the wrong reason")
    g.run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])


def model(g, faults):
    source = BOARD / "external.qnt"
    g.run("quint-check", [ROOT / ".raven/raven", "quint", "check", source])
    witnesses = g.run("quint-witnesses", ["quint", "test", source, "--backend", "rust", "--match", "_run$",
                                          "--out-itf", str(g.evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(g.evidence.glob("*_run*.itf.json"))
    require(len(traces) >= WITNESSES, f"expected a trace per witness, found {len(traces)}")
    count = len(traces)
    for seed in range(1, SEEDS + 1):
        target = g.evidence / f"seed-{seed}.itf.json"
        g.run(f"quint-seed-{seed}", ["quint", "run", source, "--backend", "rust", "--invariant", "safe",
                                     "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                     "--out-itf", str(target)])
        traces.append(target)
    g.summary["coverage"] = {"witnesses": count, "seeds": SEEDS, "steps_per_seed": STEPS}

    scratch = {"RAVEN_RUN_DIR": str(g.work)}
    clean = g.work / "replay-clean"
    g.run("replay-build-clean", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    g.run("replay-clean", [clean, *traces], env=scratch)
    prefix_env = {**scratch, "NOKO_TEST_REPLAY_PREFIX": "1"}
    prefix_data = json.loads(traces[0].read_text())
    initial = prefix_data["states"][0]
    prefix_data["states"] = [initial]
    prefix = g.evidence / "initial-prefix.itf.json"
    prefix.write_text(json.dumps(prefix_data))
    g.run("prefix-requires-opt-in", [clean, prefix], env=scratch, expect_fail=True)
    g.run("prefix-clean", [clean, prefix], env=prefix_env)
    initial["cur"]["ver"] = {"#bigint": "999"}
    corrupt = g.evidence / "corrupt-prefix.itf.json"
    corrupt.write_text(json.dumps(prefix_data))
    for mode, replay_options in (("ordinary", scratch), ("prefix", prefix_env)):
        mismatch = g.run("corrupt-initial-" + mode, [clean, corrupt], env=replay_options, expect_fail=True)
        require("field cur.ver:" in mismatch, "corrupted initial state did not fail its comparison")

    for mutant, (_, _, field) in CONTROLS.items() if faults else ():
        binary = g.work / ("replay-" + mutant)
        g.run("replay-build-" + mutant, ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(),
                                         f"-define:WORKBOARD_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = g.evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, **scratch), timeout=900)
            diagnostic = log.read_text(errors="replace")
            if result.returncode != 0 and f"field {field}:" in diagnostic:
                failing = trace
                break
        require(failing is not None, f"control {mutant} never failed the {field} comparison")
        minimized = g.evidence / f"minimized-{mutant}.itf.json"
        g.run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
              env={"RAVEN_RUNNER_BIN": str(binary), **prefix_env})
        shrunk = g.run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env=scratch)
        failure = re.search(r"step \d+ (action .+ kind \w+)", diagnostic)
        require(failure is not None and failure[1] in shrunk and f"field {field}:" in shrunk,
                f"minimized {mutant} did not preserve its failure")
        g.run("minimized-" + mutant + "-clean", [clean, minimized], env=scratch)
        g.summary.setdefault("controls", {})[mutant] = {"trace": failing.name,
                                                       "minimized": str(minimized.relative_to(ROOT))}
    if faults:
        g.run("replay-clean-final", [clean, *traces], env=scratch)


# --------------------------------------------------------------------------
# Real executables, one fresh process per action, over private stores.

def snap(path):
    seen = {}
    for name in sorted(os.listdir(path)):
        st = os.lstat(os.path.join(path, name))
        with open(os.path.join(path, name), "rb") as handle:
            seen[name] = (st.st_mode, st.st_ino, st.st_nlink, handle.read())
    return seen


class Journey:
    def __init__(self, g, exe, label):
        self.exe, self.label = exe, label
        self.base = g.work / ("journey-" + label)
        self.base.mkdir(mode=0o700)
        self.home, self.tmp = self.base / "home", self.base / "tmp"
        for d in (self.home, self.tmp):
            d.mkdir(mode=0o700)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.tmp)}
        self.cwds = []
        self.version = {}
        self.calls = 0

    def new_store(self, name):
        path = self.base / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        self.version[str(path)] = 0
        return str(path)

    def cwd(self):
        """Every process starts in its own empty directory and leaves it empty."""
        self.calls += 1
        path = self.base / f"cwd-{self.calls}"
        path.mkdir(mode=0o700)
        self.cwds.append(path)
        return path

    def run(self, *args):
        return subprocess.run([str(self.exe), *args], stdin=subprocess.DEVNULL, capture_output=True,
                              env=self.env, cwd=self.cwd(), timeout=60)

    def grant(self, action, expected):
        return ["--profile", "local", "--target", "local", "--operation", "noko.work." + action,
                "--write", "--expected", str(expected)]

    # -- work spelling -------------------------------------------------------
    def work(self, store, topic, action, *tail, want="ok", expected=None):
        cur = self.version[store]
        before = snap(store)
        head = ["work", action, "--store", store, "--topic", topic, "--json"]
        if action not in ("list", "show", "lanes"):
            head += self.grant(action, cur if expected is None else expected)
        proc = self.run(*head, *tail)
        require(proc.stderr == b"", f"{self.label}: work {action} stderr {proc.stderr!r}")
        data = json.loads(proc.stdout)
        require(data["outcome"] == want, f"{self.label}: work {action} {tail}: {data['outcome']}/{data['reason']} != {want}")
        require(proc.returncode == (0 if want in ("ok", "unchanged", "empty") else 1), f"{self.label}: work exit {action}")
        if data["changed"]:
            self.version[store] = cur + 1
            require(data["store_version"] == str(cur + 1), f"{self.label}: version after {action}")
        else:
            require(snap(store) == before, f"{self.label}: work {action} {tail} without change wrote")
        return data

    # -- board spelling ------------------------------------------------------
    def board_link(self, store, topic, task, kind, target, expected=None, changed=True):
        cur = self.version[store]
        before = snap(store)
        proc = self.run("board", "link", "--store", store, "--topic", topic, task, "--" + kind, target,
                        *self.grant("link", cur if expected is None else expected))
        require((proc.returncode, proc.stdout, proc.stderr) == (0, b"", b""),
                f"{self.label}: board link: {proc.returncode} {proc.stderr!r}")
        if changed:
            self.version[store] = cur + 1
            after = snap(store)
            require(set(after) == {"board.img"} and after != before, f"{self.label}: link did not publish")
            require(after["board.img"][3][:8] == b"NKWB0004", "wrapped schema")
        else:
            require(snap(store) == before, f"{self.label}: duplicate rewrote the store")

    def refused(self, store, diagnostic, *args):
        before = snap(store)
        proc = self.run("board", *args)
        require(proc.returncode == 1 and proc.stdout == b"", f"{self.label}: {args[:2]} exit {proc.returncode}")
        require(proc.stderr.startswith(b"noko board: error: " + diagnostic.encode()) and proc.stderr.count(b"\n") == 1,
                f"{self.label}: {args} -> {proc.stderr!r} != {diagnostic}")
        require(snap(store) == before, f"{self.label}: refusal changed the store")

    def read(self, store, action, *args):
        """Board JSON and text of one read, compared with each other, without effect."""
        before = snap(store)
        js = self.run("board", action, "--store", store, *args, "--output", "json")
        text = self.run("board", action, "--store", store, *args)
        for proc in (js, text):
            require(proc.returncode == 0 and proc.stderr == b"", f"{self.label}: board {action} {args}: {proc.stderr!r}")
        require(js.stdout == self.run("board", action, "--store", store, *args, "--output", "json").stdout,
                "board output is deterministic")
        require(snap(store) == before, f"{self.label}: a read changed the store")
        require(js.stdout.count(b"\n") == 1, "json is one line")
        data = json.loads(js.stdout)
        items = data["items"] if action == "list" else [data]
        lines = text.stdout.decode().split("\n")
        require(lines[0] == "store-version: " + data["store_version"] and lines[-1] == "", "text header")
        want = []
        for item in items:
            title = item["title"].replace("\\", "\\\\").replace('"', '\\"')
            want.append(f'item {item["id"]} {item["kind"]} {item["status"]} revision {item["revision"]} "{title}"')
            for kind in ("drone", "note"):
                for target in item[kind + "_links"]:
                    escaped = target.replace("\\", "\\\\").replace('"', '\\"')
                    want.append(f'  {kind} "{escaped}"')
        require(lines[1:-1] == want, f"{self.label}: text {lines[1:-1]} != {want}")
        return data

    def listed(self, store, *args):
        return {item["id"] for item in self.read(store, "list", *args)["items"]}


def journey(g, exe, label):
    j = Journey(g, exe, label)
    s = j.new_store("main")

    # Help and usage never open or create a store.
    ghost = str(j.base / "never-created")
    helps = [j.run("board", *a) for a in (("--help",), ("-h",), ("link", "--help"), ("show", "--help"), ("list", "--help"))]
    for proc in helps:
        require(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == helps[0].stdout, "board help")
    require(b"noko board link" in helps[0].stdout, "board help content")
    work_help = j.run("work", "--help")
    require(work_help.returncode == 0 and b"noko board" not in work_help.stdout, "work help is separate")
    link = ["link", "--store", ghost, "--topic", A]
    listing = ["list", "--store", ghost]
    bad = [
        [], ["create"], [*link, "1"], [*link, "1", "--drone", "a", "--note", "b"], [*link, "--drone", "a"],
        [*link, "1", "2", "--drone", "a"], [*link, "1", "--drone"], [*link, "1", "--drone", "a", "--drone", "b"],
        [*link, "1", "--drone", ""], [*link, "1", "--drone", "a\x1bb"], [*link, "01", "--drone", "a"],
        listing, [*listing, "--topic", A, "--scope", A], [*listing, "--topic", A, "--parent", "1"],
        [*listing, "--topic", "alpha"], [*listing, "--topic", A, "--status", "nope"],
        [*listing, "--topic", A, "--output", "yaml"], [*listing, "--topic", A, "--write"],
        ["show", "--store", ghost, "--topic", A], ["list", "--store", "relative", "--topic", A],
    ]
    for args in bad:
        proc = j.run("board", *args)
        require(proc.returncode == 2 and proc.stdout == b"" and proc.stderr.startswith(b"noko board: usage: "),
                f"{label}: usage expected for {args}: {proc.returncode} {proc.stderr!r}")
    both = j.run("work", "link", "--store", ghost, "--topic", A, "--drone", "a", "--note", "b", "1")
    require(both.returncode == 2 and both.stderr.startswith(b"noko work: usage: "), "work link exclusivity")
    require(not os.path.exists(ghost), "a rejected argv created a store")

    # Two topics through the ordinary spelling.
    require(j.work(s, A, "create", "project", "Root")["task"] == "2", "anchor then item")
    require(j.work(s, A, "create", "task", "Child", "2")["task"] == "3", "child")
    require(j.work(s, A, "create", "task", "Shared")["task"] == "4", "second root")
    require(j.work(s, B, "create", "task", "Beta")["task"] == "6", "second topic")
    j.work(s, A, "create", "task", "Grand", "3")
    with open(os.path.join(s, "board.img"), "rb") as handle:
        require(handle.read(8) == b"NKWB0001", "schema before the first reference")

    # Both spellings write one board. Order of writing is reversed from sorted order.
    shared = "shared-target"
    odd = 'q"uote\\back café-\U0001F600'
    drones = ["zulu", "/etc/passwd", "../../up", shared, odd]
    notes = ["https://example.invalid/x?y=1", shared]
    j.board_link(s, A, "3", "drone", drones[0])
    j.work(s, A, "link", "--drone", drones[1], "3")
    for target in drones[2:]:
        j.board_link(s, A, "3", "drone", target)
    j.work(s, A, "link", "--note", notes[0], "3")
    j.board_link(s, A, "3", "note", notes[1])
    j.board_link(s, B, "6", "note", "beta-only")

    def expect_links(item, d, n):
        require(item["drone_links"] == sorted(d) and item["note_links"] == sorted(n),
                f"{label}: item {item['id']} links {item['drone_links']} {item['note_links']}")

    expect_links(j.read(s, "show", "--topic", A, "3"), drones, notes)
    expect_links(j.read(s, "show", "--topic", A, "2"), [], [])
    expect_links(j.work(s, A, "show", "3")["view"]["row"], drones, notes)
    for row in j.work(s, A, "list", want="ok")["view"]["rows"]:
        expect_links(row, drones if row["id"] == "3" else [], notes if row["id"] == "3" else [])
    everything = {item["id"]: item for item in j.read(s, "list", "--scope", A)["items"]}
    require(set(everything) == {"1", "2", "3", "4", "7"}, f"scope list {sorted(everything)}")
    for item_id, item in everything.items():
        expect_links(item, drones if item_id == "3" else [], notes if item_id == "3" else [])
    human = j.run("work", "show", "--store", s, "--topic", A, "3")
    require(human.returncode == 0 and b'  drone "zulu"\n' in human.stdout and b'  note "shared-target"\n' in human.stdout,
            "work text shows references")

    # Duplicates are a no-op in fresh processes and never rewrite the image.
    j.board_link(s, A, "3", "drone", "zulu", changed=False)
    j.board_link(s, A, "3", "note", notes[0], changed=False)
    j.work(s, A, "link", "--drone", odd, "3", want="unchanged")

    # Task-to-task links keep their meaning.
    j.work(s, A, "link", "3", "4")
    j.work(s, A, "link", "3", "4", want="rejected")
    j.work(s, A, "link", "4", "3", want="rejected")
    require(j.work(s, A, "show", "3")["view"]["outgoing"] == [{"id": "1", "to": "4"}], "internal link")
    expect_links(j.read(s, "show", "--topic", A, "3"), drones, notes)

    # Parent and status filters read actual item state.
    require(j.listed(s, "--topic", A) == {"2", "4"}, "direct children of the anchor")
    require(j.listed(s, "--scope", A, "--parent", "2") == {"3"}, "grandchildren are excluded")
    j.work(s, A, "locate", "4", "2")
    require(j.listed(s, "--scope", A, "--parent", "2") == {"3", "4"}, "secondary placement counts")
    j.work(s, A, "status", "3", "todo", "0")
    for spelling in ("todo", "Todo"):
        require(j.listed(s, "--scope", A, "--parent", "2", "--status", spelling) == {"3"}, spelling)
    j.work(s, A, "status", "3", "in-progress", "1")
    for spelling in ("in-progress", "in_progress", "InProgress"):
        require(j.listed(s, "--scope", A, "--status", spelling) == {"3"}, spelling)
    require(j.listed(s, "--scope", A, "--parent", "2", "--status", "todo") == set(), "old status is gone")
    require(j.listed(s, "--scope", A, "--status", "review") == set(), "empty result")
    rows = j.work(s, A, "list", "--parent", "2", "--status", "backlog")["view"]["rows"]
    require([r["id"] for r in rows] == ["4"], "work filter spelling")
    j.work(s, A, "unlocate", "4", "2")
    require(j.listed(s, "--scope", A, "--parent", "2") == {"3"}, "unlocated item leaves the parent")
    j.work(s, A, "move", "7", "2")
    require(j.listed(s, "--scope", A, "--parent", "2") == {"3", "7"}, "moved grandchild becomes a child")
    require(j.listed(s, "--scope", A, "--parent", "3") == set(), "moved item leaves its old parent")
    j.work(s, A, "move", "7", "3")
    require(j.listed(s, "--scope", A, "--parent", "2") == {"3"}, "moved back below the child")
    require(j.listed(s, "--topic", B) == {"6"}, "topic isolation")
    expect_links(j.read(s, "show", "--topic", B, "6"), [], ["beta-only"])

    # A registered topic without an anchor refuses a list and gains no anchor.
    j.work(s, "topic:empty", "register")
    j.refused(s, "no_anchor", "list", "--store", s, "--topic", "topic:empty")

    # Refusals leave the store exactly as it was.
    v = j.version[s]
    at = lambda topic, task: ["link", "--store", s, "--topic", topic, task, "--drone", "new"]
    j.refused(s, "missing_task", *at(A, "99"), *j.grant("link", v))
    j.refused(s, "rejected (scope_mismatch)", *at(A, "6"), *j.grant("link", v))
    j.refused(s, "stale_store (stale_version)", *at(A, "3"), *j.grant("link", v - 1))
    j.refused(s, "stale_store (stale_version)", "link", "--store", s, "--topic", A, "3", "--drone", "zulu",
              *j.grant("link", v - 1))
    j.refused(s, "denied (denied_profile)", *at(A, "3"))
    j.refused(s, "denied (denied_write)", *at(A, "3"), "--profile", "local", "--target", "local",
              "--operation", "noko.work.link", "--expected", str(v))
    j.refused(s, "denied (denied_operation)", *at(A, "3"), *j.grant("comment", v))
    j.refused(s, "denied (denied_target)", *at(A, "3"), "--profile", "local", "--target", "elsewhere",
              "--operation", "noko.work.link", "--write", "--expected", str(v))
    j.refused(s, "denied (denied_operation)", *at(A, "3"), "--profile", "local", "--target", "local",
              "--write", "--expected", str(v))
    j.refused(s, "denied (denied_version)", *at(A, "3"), "--profile", "local", "--target", "local",
              "--operation", "noko.work.link", "--write")
    j.refused(s, "missing_task", "show", "--store", s, "--topic", A, "99")
    j.refused(s, "rejected (scope_mismatch)", "show", "--store", s, "--topic", A, "6")
    j.refused(s, "rejected (scope_mismatch)", "list", "--store", s, "--scope", A, "--parent", "6")
    j.refused(s, "missing_task", "list", "--store", s, "--scope", A, "--parent", "99")
    j.refused(s, "missing_topic", "list", "--store", s, "--topic", "topic:none")
    os.chmod(s, 0o755)
    j.refused(s, "unsafe", *at(A, "3"), *j.grant("link", v))
    os.chmod(s, 0o700)
    missing = j.run("board", "list", "--store", ghost, "--topic", A)
    require(missing.returncode == 1 and b"store_missing" in missing.stderr and not os.path.exists(ghost), "missing store")

    # Two processes at one version: exactly one link lands.
    procs = [subprocess.Popen([str(exe), "board", "link", "--store", s, "--topic", A, "4", "--note", name,
                               *j.grant("link", v)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=j.env, cwd=j.cwd()) for name in ("race-x", "race-y")]
    results = []
    for proc in procs:
        out, err = proc.communicate(timeout=60)
        results.append((proc.returncode, out, err))
    losers = [err for code, _, err in results if code != 0]
    require(len(losers) == 1 and (b" busy" in losers[0] or b" stale_store" in losers[0]), f"two writers: {results}")
    j.version[s] = v + 1
    require(len(j.read(s, "show", "--topic", A, "4")["note_links"]) == 1, "exactly one competing link")

    # References survive later ordinary edits.
    j.work(s, A, "retitle", "3", "Child v2")
    after = j.read(s, "show", "--topic", A, "3")
    expect_links(after, drones, notes)
    require(after["title"] == "Child v2" and after["store_version"] == str(j.version[s]), "final state")

    require(all(os.listdir(d) == [] for d in j.cwds), "a working directory was written")
    require(os.listdir(j.home) == [], "HOME was written")
    g.summary.setdefault("journeys", {})[label] = {"processes": j.calls}
    print(f"journey {label}: {j.calls} processes", flush=True)


def executables(g):
    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        exe = g.work / f"noko-{label}"
        g.run("build-noko-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                      "-vet-packages:main,workcli,workplan,workview,workboard,store",
                                      *flags, f"-out:{exe}"])
        journey(g, exe, label)


def main():
    if "RAVEN_RUN_DIR" not in os.environ:
        raven = ROOT / ".raven/raven"
        require(raven.exists(), "build .raven/raven first (mise run noko:raven)")
        os.chdir(ROOT)
        os.execv(str(raven), [str(raven), "builds", "run", "--", sys.executable, "-B", str(Path(__file__).resolve())])
    os.chdir(ROOT)
    g = Gate()
    faults = fault_controls.wanted("verify:board-links", fault_controls.defines(
        "WORKBOARD_MUTANT", CONTROLS, "odin/workboard", "odin/workview"))
    boundaries(g)
    proofs(g)
    native(g, faults)
    consumer(g, faults)
    negatives(g)
    model(g, faults)
    executables(g)
    (g.evidence / "summary.json").write_text(json.dumps(g.summary, indent=2))
    print("board links check passed", (g.evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
