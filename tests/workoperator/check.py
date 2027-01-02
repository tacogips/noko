"""Gate for the local work operator (`noko work`).

Runs through `.raven/raven builds run` so RAVEN_RUN_DIR names a private,
Raven-managed run directory for every binary and scratch store; when started
directly it re-executes itself that way. Complete logs, the seeded traces,
exit statuses and a summary stay under .raven/work-operator-check.*.

Stages: package boundaries, Lean, native tests (checked and speed, plus the
seeded decision faults), Quint model and fixed-seed replay through the real
decide with wrong-command and stale-accept controls, then real debug and
speed `noko` executables driven one fresh process per action over real
private stores. Nothing here uses the network, a provider or user state.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests/workoperator"
SEEDS = 20
STEPS = 30
CANARY = "CANARY-work-8f1c2d9a"
FIXED = "noko work: error: writing the result failed\n"
STATUS_ORDER = ["proposed", "backlog", "todo", "in-progress", "waiting-user", "pending_review",
                "approved-for-merge", "verifying-integration", "blocked", "done", "cancelled"]
PKGS = {
    "workplan": ROOT / "odin/workplan",
    "workview": ROOT / "odin/workview",
    "workcli": ROOT / "odin/workcli",
}
# decision fault -> (native test that must fail, replay field that must differ)
CONTROLS = {
    "wrong_command": ("every_edit_dispatches_its_own_command", "cmd"),
    "stale_accept": ("stale_version_precedes_object_lookup", "kind"),
    "swap_dependency": ("every_edit_dispatches_its_own_command", "cmd"),
}


class Gate:
    def __init__(self):
        self.run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="work-operator-check.", dir=ROOT / ".raven"))
        self.work = Path(tempfile.mkdtemp(prefix="work-operator-bin.", dir=self.run_dir)).resolve()
        self.summary = {"steps": [], "journeys": {}}
        print("evidence", self.evidence.relative_to(ROOT), flush=True)

    def run(self, name, argv, env=None, expect_fail=False):
        log = self.evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=2400, env=merged, cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        self.summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                      "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-3000:])
        return text


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


# --------------------------------------------------------------------------
# Stage 1: package boundaries, proofs, native tests, Quint replay and controls.

def static_stages(g, faults):
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    common = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "odin/pdfcli", "--forbid", "vendor/raven"]
    store = "odin/workboard/store"
    g.run("deps-workplan", [sys.executable, "-B", deps, "odin/workplan", "--require", "odin/workboard",
                            "--forbid", store, "--forbid", "odin/operator", "--forbid", "odin/workview",
                            "--forbid", "odin/workcli", *common])
    g.run("deps-workview", [sys.executable, "-B", deps, "odin/workview", "--require", "odin/workboard",
                            "--forbid", store, "--forbid", "odin/operator", "--forbid", "odin/workplan",
                            "--forbid", "odin/workcli", *common])
    g.run("deps-workcli", [sys.executable, "-B", deps, "odin/workcli", "--require", "odin/workplan",
                           "--require", "odin/workview", "--require", store, "--require", "odin/operator", *common])
    g.run("deps-replay", [sys.executable, "-B", deps, "odin/workplan/replay", "--require", "odin/workplan",
                          "--require", "vendor/raven/quint-odin", "--forbid", store])
    g.run("deps-operator", [sys.executable, "-B", deps, "odin/operator", "--forbid", "odin/workplan",
                            "--forbid", "odin/workview", "--forbid", "odin/workcli", "--forbid", store, *common])
    g.run("deps-noko", [sys.executable, "-B", deps, "odin/cmd/noko", "--require", "odin/workcli",
                        "--require", "odin/operator"])
    # The pure packages carry no host facility at all.
    for name in ("workplan", "workview"):
        for source in sorted(PKGS[name].glob("*.odin")):
            text = source.read_text()
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
            require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time|c|net)|vendor:|base:intrinsics)', text, re.M) is None,
                    f"{source.name} imports host facilities")
    for source in sorted(PKGS["workcli"].glob("*.odin")):
        text = source.read_text()
        require(not re.search(r"(core:os|os\.(get_env|environment|exec)|posix\.(system|execv|fork|popen))", text),
                f"{source.name} reaches for the environment or a subprocess")
        require(re.search(r'"core:(net|nbio)|vendor:', text) is None, f"{source.name} imports the network")

    lean = ROOT / "odin/workplan/proofs/WorkPlan.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    g.run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    for name, path in PKGS.items():
        for mode in check_modes.select(("none", "speed")):
            g.run(f"native-{name}-{mode}", ["odin", "test", path, "-vet", f"-o:{mode}",
                  "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                  f"-out:{g.work}/native-{name}-{mode}"])
    for mutant, (test, _) in CONTROLS.items() if faults else ():
        text = g.run("native-control-" + mutant, ["odin", "test", PKGS["workplan"], "-vet", "-o:none",
                     f"-define:WORKPLAN_MUTANT={mutant}", "-define:ODIN_TEST_THREADS=1",
                     f"-out:{g.work}/native-control-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")
    g.run("operator-native", ["odin", "test", ROOT / "odin/operator", "-vet", "-o:none",
          "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{g.work}/operator-native"])

    # Quint: invariants, one named witness per tag and refusal class, fixed seeds.
    model = PKGS["workplan"] / "model.qnt"
    g.run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = g.run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                            "--out-itf", str(g.evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(g.evidence.glob("*_run*.itf.json"))
    declared = set(re.findall(r"(?m)^  run (\w+_run) =", model.read_text()))
    require({path.name[: -len('.itf.json')] for path in traces} == declared and len(declared) >= 46,
            f"witness traces differ from the model: {sorted(declared)}")
    for seed in range(1, SEEDS + 1):
        target = g.evidence / f"seed-{seed}.itf.json"
        g.run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                       "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                       "--out-itf", str(target)])
        traces.append(target)
    g.summary["seeds"] = {"count": SEEDS, "steps": STEPS, "witnesses": len(traces) - SEEDS}

    clean = g.work / "replay-clean"
    g.run("replay-build-clean", ["odin", "build", PKGS["workplan"] / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    g.run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(g.work)})
    for mutant, (_, field) in CONTROLS.items() if faults else ():
        binary = g.work / ("replay-" + mutant)
        g.run("replay-build-" + mutant, ["odin", "build", PKGS["workplan"] / "replay", "-vet", check_modes.tool(),
                                           f"-define:WORKPLAN_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = g.evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, RAVEN_RUN_DIR=str(g.work)), timeout=900)
            if result.returncode != 0 and field in log.read_text(errors="replace"):
                failing = trace
                break
        require(failing is not None, f"control {mutant} never failed the {field} comparison")
        minimized = g.evidence / f"minimized-{mutant}.itf.json"
        g.run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
              env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(g.work)})
        g.run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env={"RAVEN_RUN_DIR": str(g.work)})
        g.run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(g.work)})
        g.summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    if faults:
        g.run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(g.work)})


# --------------------------------------------------------------------------
# Stage 2: real executables, one fresh process per action, over real stores.

def snap(path):
    seen = {}
    for name in sorted(os.listdir(path)):
        st = os.lstat(os.path.join(path, name))
        digest = ""
        if stat.S_ISREG(st.st_mode):
            with open(os.path.join(path, name), "rb") as handle:
                digest = hashlib.sha256(handle.read()).hexdigest()
        seen[name] = (st.st_mode, st.st_ino, st.st_size, st.st_nlink, digest)
    return seen


ROW = re.compile(r'^( *)item (\d+) (\w+) (\S+) rev=(\d+) pos=(\d+) depth=(\d+)( anchor)?(?: anomalies=(\S+))? "(.*)"$')


class Journey:
    def __init__(self, g, exe, label):
        self.g, self.exe, self.label = g, Path(exe), label
        self.base = (g.work / ("journey-" + label)).resolve()
        self.base.mkdir(mode=0o700)
        self.home = self.base / "home"
        self.cwd = self.base / "cwd"
        self.sentinels = self.base / "sentinels"
        for d in (self.home, self.cwd, self.sentinels):
            d.mkdir(mode=0o700)
        (self.sentinels / "keep.txt").write_text("sentinel " + CANARY)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.base),
                    "NOKO_CANARY": CANARY, "ANTHROPIC_API_KEY": CANARY}
        self.version = {}
        self.calls = 0
        self.forbidden = [str(self.base).encode(), CANARY.encode(), b"/Users", b"No such file", b"errno",
                          b"Permission denied", b"\x1b", b"\xc2\x9b", b"\xe2\x80\xae", b"\xe2\x80\xa8"]

    # -- process plumbing --------------------------------------------------
    def new_store(self, name, mode=0o700):
        path = self.base / name
        path.mkdir(mode=0o700)
        os.chmod(path, mode)
        self.version[str(path)] = 0
        return path

    def run(self, args, stdout=subprocess.PIPE, pre=None, extra_forbid=()):
        self.calls += 1
        held_read, held_write = os.pipe()
        try:
            proc = subprocess.run([str(self.exe), *args], stdin=held_read, stdout=stdout, stderr=subprocess.PIPE,
                                  env=self.env, cwd=self.cwd, preexec_fn=pre, timeout=60)
        finally:
            os.close(held_read)
            os.close(held_write)
        out = proc.stdout or b""
        for blob in (out, proc.stderr):
            for bad in (*self.forbidden, *extra_forbid):
                require(bad not in blob, f"{self.label}: output leaked {bad!r} for {args[:2]}")
        return proc

    def obj(self, proc, code):
        require(proc.returncode == code, f"{self.label}: exit {proc.returncode} != {code}: {proc.stdout[:300]!r} {proc.stderr[:300]!r}")
        require(proc.stderr == b"", f"{self.label}: stderr {proc.stderr!r}")
        text = proc.stdout.decode()
        require(text.endswith("}\n") and text.count("\n") == 1, "json is one line")
        data = json.loads(text)
        require(data["schema"] == "noko.work.v1", "schema")
        return data

    def usage(self, args):
        proc = self.run(args)
        require(proc.returncode == 2 and proc.stdout == b"" and proc.stderr.startswith(b"noko work: usage: "),
                f"{self.label}: usage expected for {args[:3]}: {proc.returncode} {proc.stderr!r}")
        return proc

    # -- reads ---------------------------------------------------------------
    def read(self, store, topic, action, *pos, want="ok", reason=None, code=None):
        """Run one read in both formats; compare them and require no effect."""
        before = snap(store)
        args = lambda extra: ["work", action, "--store", str(store), "--topic", topic, *extra, *pos]
        j = self.obj(self.run(args(["--json"])), 0 if want in ("ok", "empty") else 1 if code is None else code)
        human = self.run(args([]))
        require(human.returncode == (0 if want in ("ok", "empty") else 1), "human exit differs from json exit")
        text = human.stdout.decode()
        first = text.splitlines()[0]
        require(first.startswith(f"noko.work.{action}: {want}"), f"{self.label}: {first!r} vs {want}")
        require(j["outcome"] == want and j["operation"] == f"noko.work.{action}" and j["topic"] == topic,
                f"{self.label}: {action} outcome {j['outcome']} != {want}")
        if reason is not None:
            require(j["reason"] == reason, f"{self.label}: reason {j['reason']} != {reason}")
        require(snap(store) == before, f"{self.label}: a read changed the store directory")
        if j["view"] is not None:
            self.same_projection(j, text, action)
        return j

    def same_projection(self, j, text, action):
        view = j["view"]
        lines = text.splitlines()
        if view["kind"] in ("list", "lanes"):
            rows = [m for m in (ROW.match(line) for line in lines) if m]
            require(len(rows) == len(view["rows"]), "human and json row counts differ")
            for m, r in zip(rows, view["rows"]):
                title_ok = r["title"].isprintable() and '"' not in r["title"] and "\\" not in r["title"]
                got = (m.group(2), m.group(3), m.group(4), m.group(5), m.group(6), int(m.group(7)),
                       m.group(8) is not None, (m.group(9) or "").split(",") if m.group(9) else [])
                want = (r["id"], r["kind"], r["status"], r["revision"], r["position"], r["depth"], r["anchor"], r["anomalies"])
                require(got == want, f"human row {got} != json row {want}")
                if title_ok:
                    require(m.group(10) == r["title"], "titles differ")
                if view["kind"] == "lanes":
                    require(len(m.group(1)) == min(2 * r["depth"], 64), "indent differs from depth")
            require(f"anchor: {view['anchor']}" in lines and f"items: {view['items']}" in lines, "header lines")
            lane = "lanes: " + " ".join(f"{s}={view['counts'][s]}" for s in STATUS_ORDER)
            require(lane in lines, "lane counts line")
            require(list(view["counts"]) == STATUS_ORDER, "lane order in json")
            require(sum(view["counts"].values()) == view["items"], "counts add up")
            require(sum(1 for r in view["rows"] if not r["anchor"]) == view["items"], "items exclude the anchor")
            if view["kind"] == "lanes":
                require(not any(r["anchor"] for r in view["rows"]), "lanes must omit anchors")
                order = [STATUS_ORDER.index(r["status"]) for r in view["rows"]]
                require(order == sorted(order), "lane rows are grouped in canonical lane order")
        else:
            d = view
            placements = [line for line in lines if line.startswith("placement: ")]
            want = [f"placement: parent={p['parent']} position={p['position']} {'primary' if p['primary'] else 'secondary'}"
                    for p in d["placements"]]
            require(placements == want, f"placements {placements} != {want}")
            anc = [line for line in lines if line.startswith("ancestors:")][0]
            require(anc.split() == ["ancestors:", *d["ancestors"]], "ancestors differ")
            for c in d["comments"]:
                tag = f"comment: {c['id']}" + (f" reply={c['reply']}" if c["reply"] else "") + (f" promoted={c['promoted']}" if c["promoted"] else "")
                require(any(line.startswith(tag + ' "') for line in lines), f"comment line {tag}")
            for l in d["incoming"]:
                require(f"link-in: {l['id']} from={l['from']}" in lines, "incoming link line")
            for l in d["outgoing"]:
                require(f"link-out: {l['id']} to={l['to']}" in lines, "outgoing link line")
            require(f"suppressed: {d['suppressed']}" in lines, "suppressed line")

    def ids(self, j):
        return [r["id"] for r in j["view"]["rows"]]

    # -- edits ---------------------------------------------------------------
    def grant(self, action, expected, profile="local", target="local", operation=None, write=True):
        args = ["--profile", profile, "--target", target, "--operation", operation or f"noko.work.{action}"]
        if write:
            args.append("--write")
        if expected is not None:
            args += ["--expected", str(expected)]
        return args

    def edit(self, store, topic, action, *pos, expected=None, want="ok", reason=None, as_json=True):
        key = str(store)
        cur = self.version[key]
        exp = cur if expected is None else expected
        before = snap(store)
        args = ["work", action, "--store", key, "--topic", topic, *(["--json"] if as_json else []),
                *self.grant(action, exp), *pos]
        proc = self.run(args)
        j = self.obj(proc, 0 if want in ("ok", "unchanged") else 1)
        require(j["outcome"] == want, f"{self.label}: {action} {pos}: outcome {j['outcome']} ({j['reason']}) != {want}")
        if reason is not None:
            require(j["reason"] == reason, f"{self.label}: {action} {pos}: reason {j['reason']} != {reason}")
        after = snap(store)
        if want == "ok":
            require(j["changed"] is True and j["store_version"] == str(cur + 1), f"{self.label}: version after {action}: {j}")
            require(set(after) == {"board.img"}, f"{self.label}: unexpected directory entries {sorted(after)}")
            require(after["board.img"][0] == stat.S_IFREG | 0o600 and after["board.img"][3] == 1, "image mode or links")
            old = before.get("board.img")
            require(old is None or old[1] != after["board.img"][1], "image was not atomically replaced")
            self.version[key] = cur + 1
        else:
            require(after == before, f"{self.label}: {action} {pos}: {want} changed the store directory")
            require(j["changed"] is False, "changed must be false")
            if j["store_version"] is not None:
                require(j["store_version"] == str(cur), f"{self.label}: reported version {j['store_version']} != {cur}")
        return j


def build_binaries(g, faults):
    exes = {}
    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        out = g.work / f"noko-{label}"
        g.run(f"build-noko-{label}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
              "-vet-packages:main,workcli,workplan,workview,operator", *flags, f"-out:{out}"])
        exes[label] = out
    forge = g.work / "forge"
    g.run("build-forge", ["odin", "build", TESTS / "forge", "-vet", check_modes.tool(), f"-out:{forge}"])
    for mutant in ("wrong_command",) if faults else ():
        out = g.work / f"noko-mutant-{mutant}"
        g.run(f"build-noko-mutant-{mutant}", ["odin", "build", ROOT / "odin/cmd/noko", "-o:none",
              f"-define:WORKPLAN_MUTANT={mutant}", f"-out:{out}"])
        exes["mutant-" + mutant] = out
    return exes, forge


def offline_stage(j, exe_label):
    """Help, version, root discovery and every malformed argv: exact, offline, no effect."""
    ghost = j.base / "never-created"
    before_tree = (snap(j.home), snap(j.cwd), snap(j.sentinels), sorted(os.listdir(j.base)))
    for flag in ("--help", "-h"):
        proc = j.run(["work", flag])
        require(proc.returncode == 0 and proc.stderr == b"", "work help")
        text = proc.stdout.decode()
        for action in ("register", "create", "retitle", "move", "locate", "unlocate", "status", "link", "comment",
                       "promote", "list", "lanes", "show", "assign", "deliver", "reject", "retry", "supersede", "accept",
                       "reopen", "handover-show"):
            require(f"noko.work.{action}" in text, f"work help lacks {action}")
        require(text == j.run(["work", flag]).stdout.decode(), "help is deterministic")
        require(proc.stdout == j.run(["work", "--help"]).stdout, "-h equals --help")
    for action in ("register", "create", "retitle", "move", "locate", "unlocate", "status", "link", "comment",
                   "promote", "list", "lanes", "show", "assign", "deliver", "reject", "retry", "supersede", "accept",
                   "reopen", "handover-show"):
        proc = j.run(["work", action, "--help"])
        require(proc.returncode == 0 and proc.stderr == b"" and f"noko.work.{action}".encode() in proc.stdout
                and b"example:" in proc.stdout, f"{action} --help")
    root = j.run(["--help"])
    require(root.returncode == 0 and b"noko.work.create" in root.stdout and b"noko.pdf.text" in root.stdout, "root help lists work")
    ver = j.run(["--version"])
    require(ver.returncode == 0 and re.fullmatch(rb"noko \S+ \(odin\)\n", ver.stdout), "version")
    require(j.run(["work"]).returncode == 2, "work without action")
    S = str(ghost)
    bad = [
        ["work", "bogus"], ["work", "List"], ["work", "list"], ["work", "list", "--store", S],
        ["work", "list", "--store", "relative", "--topic", "topic:a"],
        ["work", "list", "--store", S + "/../x", "--topic", "topic:a"],
        ["work", "list", "--store", S + "//x", "--topic", "topic:a"],
        ["work", "list", "--store", S, "--topic", "Topic:a"], ["work", "list", "--store", S, "--topic", "topic:A"],
        ["work", "list", "--store", S, "--topic", "topic:" + "a" * 65],
        ["work", "list", "--store", S, "--topic", "topic:a", "--topic", "topic:a"],
        ["work", "list", "--store", S, "--topic", "topic:a", "--json", "--json"],
        ["work", "list", "--store", S, "--topic", "topic:a", "--write"],
        ["work", "list", "--store", S, "--topic", "topic:a", "--expected", "1"],
        ["work", "list", "--store", S, "--topic", "topic:a", "--profile", "local"],
        ["work", "list", "--store", S, "--topic", "topic:a", "extra"],
        ["work", "list", "--help", "--store", S], ["work", "list", "--store"],
        ["work", "show", "--store", S, "--topic", "topic:a", "0"],
        ["work", "show", "--store", S, "--topic", "topic:a", "007"],
        ["work", "show", "--store", S, "--topic", "topic:a", "18446744073709551616"],
        ["work", "show", "--store", S, "--topic", "topic:a", "-1"],
        ["work", "show", "--store", S, "--topic", "topic:a", "1", "2"],
        ["work", "create", "--store", S, "--topic", "topic:a", "epic", "x"],
        ["work", "create", "--store", S, "--topic", "topic:a", "topic", "x"],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", ""],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "   "],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "x" * 4097],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "a\x1b[2Jb"],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "a\u009bb"],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "a‮b"],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "a\nb"],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", b"a\xffb"],
        ["work", "create", "--store", S, "--topic", "topic:a", "task", "x", "0"],
        ["work", "status", "--store", S, "--topic", "topic:a", "1", "bogus", "0"],
        ["work", "status", "--store", S, "--topic", "topic:a", "1", "todo", "00"],
        ["work", "status", "--store", S, "--topic", "topic:a", "1", "todo"],
        ["work", "locate", "--store", S, "--topic", "topic:a", "1", "none"],
        ["work", "register", "--store", S, "--topic", "topic:a", "--expected", "01"],
        ["work", "register", "--store", S, "--topic", "topic:a", "--expected", "18446744073709551616"],
        ["work", "comment", "--store", S, "--topic", "topic:a", "1", "x", "0"],
        ["work", "link", "--store", S, "--topic", "topic:a", "1"],
    ]
    for args in bad:
        args = [a if isinstance(a, bytes) else a for a in args]
        j.usage(args)
    require(not ghost.exists(), "a rejected argv created a store")
    # Missing or mismatched authority never opens a store: the denial wins over the absent directory.
    denied = [
        ("register", [], "denied_profile"),
        ("register", ["--profile", "local", "--target", "local", "--operation", "noko.work.register", "--expected", "0"], "denied_write"),
        ("register", ["--profile", "local", "--target", "local", "--operation", "noko.work.create", "--write", "--expected", "0"], "denied_operation"),
        ("register", ["--profile", "local", "--target", "local", "--operation", "register", "--write", "--expected", "0"], "denied_operation"),
        ("register", ["--profile", "remote", "--target", "local", "--operation", "noko.work.register", "--write", "--expected", "0"], "denied_profile"),
        ("register", ["--profile", "local", "--target", "remote", "--operation", "noko.work.register", "--write", "--expected", "0"], "denied_target"),
        ("register", ["--profile", "local", "--target", "local", "--operation", "noko.work.register", "--write"], "denied_version"),
        ("create", ["--profile", "local", "--target", "local", "--operation", "noko.work.retitle", "--write", "--expected", "0"], "denied_operation"),
    ]
    for action, flags, reason in denied:
        pos = ["task", "x"] if action == "create" else []
        proc = j.run(["work", action, "--store", S, "--topic", "topic:a", "--json", *flags, *pos])
        data = j.obj(proc, 1)
        require(data["outcome"] == "denied" and data["reason"] == reason, f"denied {action} {flags}: {data}")
    require(not ghost.exists(), "a denied edit opened or created a store")
    after_tree = (snap(j.home), snap(j.cwd), snap(j.sentinels), sorted(os.listdir(j.base)))
    require(before_tree == after_tree, "offline stage changed HOME, cwd, sentinels or the base directory")


def journey(g, label, exe, forge):
    j = Journey(g, exe, label)
    offline_stage(j, label)
    A, B = "topic:alpha", "topic:beta"

    # ---- absent and anchorless topics, duplicates, stale ---------------------
    s = j.new_store("main")
    for action, pos in (("list", ()), ("lanes", ()), ("show", ("1",))):
        r = j.read(s, A, action, *pos, want="missing_topic", reason="missing_topic")
        require(r["store_version"] == "0" and r["view"] is None, "missing topic projects nothing")
    require(os.listdir(s) == [], "reads of an absent topic created files")
    r = j.edit(s, A, "register")
    require(r["store_version"] == "1" and r["task"] is None, "register")
    for action, pos in (("list", ()), ("lanes", ()), ("show", ("1",))):
        j.read(s, A, action, *pos, want="no_anchor", reason="no_anchor")
    j.edit(s, A, "register", want="unchanged")  # duplicate keeps the version
    j.edit(s, A, "register", expected=0, want="stale_store", reason="stale_version")
    r = j.edit(s, A, "create", "project", "Root")
    require(r["task"] == "2" and r["revision"] == "0", f"first create returns anchor 1 and item 2: {r}")
    r = j.edit(s, A, "create", "task", "Child", "2")
    require(r["task"] == "3", "child id")
    r = j.edit(s, A, "create", "task", "Second")
    require(r["task"] == "4", "second id")
    r = j.edit(s, B, "create", "task", "Beta one")
    require(r["task"] == "6", "second topic gets anchor 5 and item 6")
    # Topic isolation, list order, lane membership and list/detail consistency.
    la, lb = j.read(s, A, "list"), j.read(s, B, "list")
    require(j.ids(la) == ["1", "2", "3", "4"] and la["view"]["anchor"] == "1" and la["view"]["items"] == 3, f"alpha list {la['view']}")
    require(j.ids(lb) == ["5", "6"] and lb["view"]["anchor"] == "5", "beta list")
    na = j.read(s, A, "lanes")
    require(j.ids(na) == ["2", "3", "4"] and [r["depth"] for r in na["view"]["rows"]] == [0, 1, 0], "alpha lanes order and depth")
    nb = j.read(s, B, "lanes")
    require(j.ids(nb) == ["6"], "beta lanes")
    require(la["store_version"] == na["store_version"] == "5", "versions agree across reads")
    # Status policy, stale revision, fenced lanes.
    r = j.edit(s, A, "status", "4", "todo", "0")
    require(r["revision"] == "1" and r["task"] == "4", "status result")
    j.edit(s, A, "status", "4", "in-progress", "0", want="stale_task", reason="stale_revision")
    j.edit(s, A, "status", "2", "done", "0", want="rejected", reason="illegal_transition")
    j.edit(s, A, "status", "2", "pending_review", "0", want="rejected", reason="illegal_transition")
    j.edit(s, A, "status", "2", "approved-for-merge", "0", want="rejected", reason="illegal_transition")
    j.edit(s, A, "status", "99", "todo", "0", want="missing_task", reason="missing_task")
    j.edit(s, A, "status", "6", "todo", "0", want="rejected", reason="scope_mismatch")  # beta item through alpha
    lanes = j.read(s, A, "lanes")
    require(j.ids(lanes) == ["2", "3", "4"] and lanes["view"]["counts"]["todo"] == 1 and lanes["view"]["counts"]["backlog"] == 2,
            "lanes after status")
    d4 = j.read(s, A, "show", "4")["view"]
    require(d4["row"]["status"] == "todo" and d4["row"]["revision"] == "1", "detail agrees with list")
    # Directed links: invalid relationships.
    r = j.edit(s, A, "link", "3", "4")
    require(r["link"] == "1", "link id")
    j.edit(s, A, "link", "3", "4", want="rejected", reason="duplicate_link")
    j.edit(s, A, "link", "3", "3", want="rejected", reason="self_link")
    j.edit(s, A, "link", "4", "3", want="rejected", reason="link_cycle")
    j.edit(s, A, "link", "3", "6", want="rejected", reason="scope_mismatch")
    j.edit(s, A, "link", "3", "99", want="missing_task", reason="missing_task")
    d3 = j.read(s, A, "show", "3")["view"]
    d4 = j.read(s, A, "show", "4")["view"]
    require(d3["outgoing"] == [{"id": "1", "to": "4"}] and d3["incoming"] == [], "outgoing link at the source")
    require(d4["incoming"] == [{"id": "1", "from": "3"}] and d4["outgoing"] == [], "incoming link at the target")
    # Comments, replies and one-time promotion.
    r = j.edit(s, A, "comment", "3", "first note")
    require(r["comment"] == "1", "comment id")
    r = j.edit(s, A, "comment", "3", "a reply", "1")
    require(r["comment"] == "2", "reply id")
    j.edit(s, A, "comment", "4", "wrong reply", "1", want="rejected", reason="scope_mismatch")
    j.edit(s, A, "comment", "3", "ghost reply", "99", want="rejected", reason="missing_comment")
    r = j.edit(s, A, "promote", "3", "1")
    require(r["task"] == "7" and r["revision"] == "0", f"promotion creates one child: {r}")
    j.edit(s, A, "promote", "3", "1", want="rejected", reason="already_promoted")
    j.edit(s, A, "promote", "4", "2", want="rejected", reason="scope_mismatch")
    j.edit(s, A, "promote", "3", "99", want="rejected", reason="missing_comment")
    d3 = j.read(s, A, "show", "3")["view"]
    require([(c["id"], c["reply"], c["promoted"]) for c in d3["comments"]] == [("1", None, "7"), ("2", "1", None)], "comment projection")
    d7 = j.read(s, A, "show", "7")["view"]
    require(d7["row"]["status"] == "backlog" and d7["ancestors"] == ["3", "2", "1"], "promoted child sits under its task")
    require(d7["row"]["title"] == "first note", "promotion title comes from the comment")
    lanes = j.read(s, A, "lanes")
    require(j.ids(lanes) == ["2", "3", "7", "4"] and [r["depth"] for r in lanes["view"]["rows"]] == [0, 1, 2, 0], "indents after promotion")
    # Placements, unplacement, secondary cycle, move.
    j.edit(s, A, "locate", "7", "4")
    d7 = j.read(s, A, "show", "7")["view"]
    require([(p["parent"], p["primary"]) for p in d7["placements"]] == [("3", True), ("4", False)], "ordered placements")
    j.edit(s, A, "locate", "7", "4", want="unchanged")
    j.edit(s, A, "locate", "2", "4")
    j.edit(s, A, "locate", "4", "3", want="rejected", reason="cycle")  # cycle through a secondary edge
    j.edit(s, A, "unlocate", "7", "4")
    j.edit(s, A, "unlocate", "7", "4", want="rejected", reason="not_located")
    j.edit(s, A, "unlocate", "2", "4")
    j.edit(s, A, "move", "7", "none")
    d7 = j.read(s, A, "show", "7")["view"]
    require(d7["placements"] == [] and d7["ancestors"] == [], "unplaced item has no placement")
    lanes = j.read(s, A, "lanes")
    require("7" in j.ids(lanes), "unplaced item stays in its lane")
    j.edit(s, A, "move", "7", "3")
    j.edit(s, A, "move", "2", "3", want="rejected", reason="cycle")
    j.edit(s, A, "move", "7", "6", want="rejected", reason="scope_mismatch")
    j.edit(s, A, "move", "7", "99", want="missing_task", reason="missing_task")
    j.edit(s, A, "retitle", "6", "stolen", want="rejected", reason="scope_mismatch")
    j.edit(s, A, "create", "task", "foreign child", "6", want="rejected", reason="scope_mismatch")
    before_rev = int(j.read(s, A, "show", "2")["view"]["row"]["revision"])
    r = j.edit(s, A, "retitle", "2", "Root v2")
    require(r["revision"] == str(before_rev + 1), "retitle bumps the revision by one")
    shown = j.read(s, A, "show", "2")["view"]
    require(shown["row"]["title"] == "Root v2", "retitle visible in detail")
    # Foreign detail reveals nothing.
    foreign = j.read(s, A, "show", "6", want="rejected", reason="scope_mismatch")
    require(foreign["view"] is None, "foreign detail has no content")
    j.read(s, A, "show", "99", want="missing_task", reason="missing_task")
    # Beta is untouched by every alpha edit above.
    lb2 = j.read(s, B, "list")
    require(lb2["view"]["rows"] == lb["view"]["rows"], "topic isolation: beta rows changed")
    # Every task: list, lanes and detail agree on kind, status, revision.
    lst = {r["id"]: r for r in j.read(s, A, "list")["view"]["rows"]}
    for r in j.read(s, A, "lanes")["view"]["rows"]:
        det = j.read(s, A, "show", r["id"])["view"]["row"]
        for f in ("kind", "status", "revision", "anomalies", "title", "position"):
            require(lst[r["id"]][f] == r[f] == det[f], f"task {r['id']} field {f} differs across views")
    # Two competing writers at the same version: exactly one wins.
    key = str(s)
    cur = j.version[key]
    procs = []
    for name in ("race-x", "race-y"):
        args = ["work", "create", "--store", key, "--topic", A, "--json", *j.grant("create", cur), "task", name]
        procs.append(subprocess.Popen([str(exe), *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=j.env, cwd=j.cwd))
    results = []
    for p in procs:
        out, err = p.communicate(timeout=60)
        require(err == b"", "race stderr")
        results.append(json.loads(out))
    outcomes = [r["outcome"] for r in results]
    loser = [o for o in outcomes if o != "ok"]
    require(outcomes.count("ok") == 1 and len(loser) == 1 and loser[0] in ("busy", "stale_store"), f"two writers: {outcomes}")
    j.version[key] = cur + 1
    titles = [r["title"] for r in j.read(s, A, "list")["view"]["rows"]]
    require(sum(t.startswith("race-") for t in titles) == 1, "exactly one competing edit landed")
    j.edit(s, A, "retitle", "2", "stale retitle", expected=cur, want="stale_store", reason="stale_version")

    # ---- location cap of 20 --------------------------------------------------
    c = j.new_store("cap")
    j.edit(c, "topic:cap", "create", "task", "Cap")
    for n in range(20):
        j.edit(c, "topic:cap", "create", "folder", f"F{n + 1}")
    for n in range(19):
        j.edit(c, "topic:cap", "locate", "2", str(3 + n))
    j.edit(c, "topic:cap", "locate", "2", "22", want="rejected", reason="location_cap")
    j.edit(c, "topic:cap", "locate", "2", "3", want="unchanged")
    cap = j.read(c, "topic:cap", "show", "2")["view"]
    require(len(cap["placements"]) == 20 and sum(p["primary"] for p in cap["placements"]) == 1, "20 placements, one primary")

    # ---- unsafe stores ---------------------------------------------------------
    def fresh(name):
        st = j.new_store(name)
        j.edit(st, A, "register")
        j.edit(st, A, "create", "task", "x")
        return st

    def expect_unsafe(st, label, want="unsafe", extra=()):
        before = snap(st) if os.path.isdir(st) and not os.path.islink(st) else None
        for action, pos in (("list", ()), ("show", ("2",))):
            proc = j.run(["work", action, "--store", str(st), "--topic", A, "--json", *pos], extra_forbid=extra)
            data = j.obj(proc, 1)
            require(data["outcome"] == want and data["view"] is None, f"{label}: {action} -> {data['outcome']}/{data['reason']}")
        proc = j.run(["work", "retitle", "--store", str(st), "--topic", A, "--json", *j.grant("retitle", 2), "2", "new"], extra_forbid=extra)
        data = j.obj(proc, 1)
        require(data["outcome"] == want and data["changed"] is False, f"{label}: edit -> {data['outcome']}")
        if before is not None:
            require(snap(st) == before, f"{label}: an unsafe store changed")

    st = fresh("loose-dir")
    os.chmod(st, 0o755)
    expect_unsafe(st, "loose directory")
    os.chmod(st, 0o700)
    st = fresh("loose-image")
    os.chmod(st / "board.img", 0o644)
    expect_unsafe(st, "loose image")
    st = fresh("hard-link")
    os.link(st / "board.img", j.sentinels / "hard")
    expect_unsafe(st, "hard link")
    st = fresh("image-symlink")
    os.rename(st / "board.img", j.sentinels / "real.img")
    os.symlink(j.sentinels / "real.img", st / "board.img")
    expect_unsafe(st, "image symlink")
    real = fresh("symlink-target")
    link = j.base / "leaf-link"
    os.symlink(real, link)
    expect_unsafe(link, "symlink leaf")
    anc = j.base / "ancestor-link"
    os.symlink(j.base, anc)
    expect_unsafe(anc / "symlink-target", "symlink ancestor")
    proc = j.run(["work", "list", "--store", str(j.base / "no-such-store"), "--topic", A, "--json"])
    data = j.obj(proc, 1)
    require(data["outcome"] == "io" and data["reason"] == "store_missing" and not (j.base / "no-such-store").exists(), "missing store")
    plain = j.base / "plain-file"
    plain.write_text("x")
    data = j.obj(j.run(["work", "list", "--store", str(plain), "--topic", A, "--json"]), 1)
    require(data["outcome"] == "unsafe", "a file is not a store")

    # ---- malformed images ------------------------------------------------------
    good = (j.base / "main" / "board.img").read_bytes()
    variants = {
        "truncated": good[:-1], "trailing": good + b"\x00", "garbage": b"not an image at all",
        "empty": b"", "bad-magic": bytes([good[0] ^ 0xFF]) + good[1:], "half": good[: len(good) // 2],
    }
    for name, data_bytes in variants.items():
        st = j.new_store("bad-" + name)
        img = st / "board.img"
        img.write_bytes(data_bytes)
        os.chmod(img, 0o600)
        before = snap(st)
        for args in (["work", "list", "--store", str(st), "--topic", A, "--json"],
                     ["work", "register", "--store", str(st), "--topic", A, "--json", *j.grant("register", 0)]):
            data = j.obj(j.run(args), 1)
            require(data["outcome"] in ("corrupt", "unsupported") and data["view"] is None and data["changed"] is False,
                    f"{name}: {data['outcome']}")
        require(snap(st) == before, f"{name}: malformed image was modified")

    # ---- hostile stored text and corrupt hierarchy ---------------------------
    h = j.new_store("hostile")
    forged = subprocess.run([str(forge), str(h)], capture_output=True, timeout=60)
    require(forged.returncode == 0, f"forge failed: {forged.stderr!r}")
    j.version[str(h)] = 6
    hl = j.read(h, A, "lanes")
    flags = {r["id"]: r["anomalies"] for r in hl["view"]["rows"]}
    require(flags == {"2": ["cycle"], "3": ["cycle"], "4": ["missing-parent"], "5": []}, f"lane anomalies {flags}")
    hli = j.read(h, A, "list")
    require({r["id"]: r["anomalies"] for r in hli["view"]["rows"] if not r["anchor"]} == flags, "list flags match lanes")
    for tid, want in flags.items():
        det = j.read(h, A, "show", tid)["view"]
        require(det["row"]["anomalies"] == want and len(det["ancestors"]) <= 8, f"detail flags for {tid}: {det['row']['anomalies']}")
    hostile = j.read(h, A, "show", "5")["view"]
    require("\x1b" in hostile["row"]["title"] and "‮" in hostile["row"]["title"], "stored text is decoded only inside JSON strings")
    require("\x1b" in hostile["comments"][0]["body"], "stored comment keeps its bytes in JSON decoding")
    for fmt in ([], ["--json"]):
        for action, pos in (("list", ()), ("lanes", ()), ("show", ("5",))):
            raw = j.run(["work", action, "--store", str(h), "--topic", A, *fmt, *pos])
            require(raw.returncode == 0, "hostile read")
    hb = j.read(h, B, "lanes")
    require(j.ids(hb) == ["7"] and hb["view"]["rows"][0]["anomalies"] == [], "clean beta beside a corrupt alpha")
    before = snap(h)
    j.edit(h, A, "comment", "5", "more", want="corrupt", reason="corrupt_graph")
    require(snap(h) == before, "an edit on a corrupt graph changed bytes")
    j.edit(h, B, "retitle", "7", "still blocked", want="corrupt", reason="corrupt_graph")

    # ---- broken output ----------------------------------------------------------
    s2 = j.new_store("broken-output")
    j.edit(s2, A, "register")
    closed = j.run(["work", "list", "--store", str(s2), "--topic", A], stdout=subprocess.DEVNULL, pre=lambda: os.close(1))
    require(closed.returncode == 1 and closed.stderr == FIXED.encode(), f"closed stdout: {closed.returncode} {closed.stderr!r}")
    read_end, write_end = os.pipe()
    os.close(read_end)
    args = ["work", "create", "--store", str(s2), "--topic", A, *j.grant("create", j.version[str(s2)]), "task", "once"]
    broken = j.run(args, stdout=write_end)
    os.close(write_end)
    require(broken.returncode == 1 and broken.stderr == FIXED.encode(), f"broken pipe: {broken.returncode} {broken.stderr!r}")
    j.version[str(s2)] += 1  # the edit happened exactly once; it is never replayed
    again = j.read(s2, A, "list")
    require(again["store_version"] == str(j.version[str(s2)]) and again["view"]["items"] == 1, "write failure replayed or lost the edit")

    # ---- unchanged outside ------------------------------------------------------
    require(snap(j.sentinels)["keep.txt"][4] == hashlib.sha256(("sentinel " + CANARY).encode()).hexdigest(), "sentinel changed")
    require(os.listdir(j.home) == [] and os.listdir(j.cwd) == [], "HOME or cwd written")
    g.summary["journeys"][label] = {"processes": j.calls}
    print(f"journey {label}: {j.calls} processes", flush=True)
    return j


def mutant_control(g, exe, label):
    """The binary built with the wrong-command fault must fail the retitle journey step."""
    j = Journey(g, exe, label)
    s = j.new_store("ctl")
    A = "topic:alpha"
    j.edit(s, A, "create", "task", "before")
    try:
        j.edit(s, A, "retitle", "2", "after")
        shown = j.read(s, A, "show", "2")["view"]["row"]["title"]
        failed = shown != "after"
    except (ValueError, KeyError, json.JSONDecodeError):
        failed = True
    require(failed, "the wrong-command fault went unnoticed by the retitle journey")
    g.summary["journeys"][label] = {"detected": True}


def main():
    if "RAVEN_RUN_DIR" not in os.environ:
        raven = ROOT / ".raven/raven"
        require(raven.exists(), "build .raven/raven first (mise run noko:raven)")
        os.chdir(ROOT)
        os.execv(str(raven), [str(raven), "builds", "run", "--", sys.executable, "-B", str(Path(__file__).resolve())])
    os.chdir(ROOT)
    g = Gate()
    faults = fault_controls.wanted("verify:work-operator", fault_controls.defines(
        "WORKPLAN_MUTANT", dict.fromkeys([*CONTROLS, "wrong_command"]), PKGS["workplan"]))
    static_stages(g, faults)
    exes, forge = build_binaries(g, faults)
    for label in check_modes.select(("debug", "speed")):
        journey(g, label, exes[label], forge)
    if faults:
        mutant_control(g, exes["mutant-wrong_command"], "mutant-wrong_command")
    (g.evidence / "summary.json").write_text(json.dumps(g.summary, indent=2))
    print("work operator check passed", (g.evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
