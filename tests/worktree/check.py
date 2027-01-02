"""Gate for R5 work hierarchy, prerequisites and unblock.

Covers package boundaries, Lean, native tests in checked and speed modes,
seeded defects, the public consumer, wrong ID compile failures, Quint witnesses
and seeds with production replay, and real debug and speed noko executables over
private stores. Run through `raven builds run` so RAVEN_RUN_DIR is private
scratch. Evidence and complete logs stay under .raven."""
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
PKG = ROOT / "odin/workboard"
TESTS = ROOT / "tests/worktree"
OLD_TESTS = ROOT / "tests/workboard"
SEEDS = 20
STEPS = 30
CONTROLS = {
    # mutant: (unit test that must fail, replay field that must differ)
    "direct_only": ("done_bridge_and_both_paths_block_until_the_last_is_removed", "blk"),
    "generic_as_blocker": ("dependencies_are_independent_of_links_and_removal_is_exact", "blk"),
    "primary_only": ("tree_diamond_depth_edges_and_shorter_path", "read.te"),
    "wrong_removal": ("dependencies_are_independent_of_links_and_removal_is_exact", "cur.dm"),
    "stale_bypass": ("dependency_edits_change_only_the_board_version", "status"),
    "skip_accept_guard": ("signed_actions_check_transitive_readiness", "status"),
}
TOPIC = "topic:demo"


def main():
    faults = fault_controls.wanted("verify:work-tree", fault_controls.defines(
        "WORKBOARD_MUTANT", CONTROLS, "odin/workboard"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="work-tree-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="work-tree-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": git("rev-parse", "HEAD"), "steps": []}

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "vendor/raven"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--forbid", PKG / "store",
                      "--forbid", "odin/workplan", "--forbid", "odin/workcli", *shared])
    run("deps-store", [sys.executable, "-B", deps, PKG / "store", "--require", PKG, *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG / "store",
                          "--require", PKG, "--forbid", "odin/workplan", "--forbid", "odin/workcli", *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "treereplay", "--require", "odin/workplan",
                        "--require", "odin/workview", "--require", PKG,
                        "--require", "vendor/raven/quint-odin"])
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                f"{source.name} imports foreign code")
        require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                f"{source.name} imports host facilities")

    # Lean proof: no holes and no new axioms.
    lean = PKG / "proofs/WorkTree.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests in checked and speed modes with bad memory fatal.
    for package in ("workboard", "workplan", "workview", "workcli", "operator"):
        for mode in check_modes.select(("none", "speed")):
            run(f"{package}-{mode}", ["odin", "test", ROOT / "odin" / package, "-vet", f"-o:{mode}",
                                      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                      "-define:ODIN_TEST_THREADS=1", f"-out:{work}/{package}-{mode}"])
    # Seeded defects make the intended unit test fail.
    if faults:
        for mutant, (test, _) in CONTROLS.items():
            text = run("pure-control-" + mutant,
                       ["odin", "test", PKG, "-vet", "-o:none", f"-define:WORKBOARD_MUTANT={mutant}",
                        "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mutant}"], expect_fail=True)
            require(test in text, f"control {mutant} did not fail {test}")

    # Public consumer on real private directories, both modes.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,workboard,store", f"-o:{mode}", *extra,
                                       f"-out:{binary}"])
        private = work / ("consumer-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("consumer-run-" + mode, [binary, private])
        require("worktree consumer ok" in out, "consumer did not finish")

    # Wrong identifiers still do not compile, and the typed companion does.
    cases = {"comment_as_task": ("Comment_ID", "Task_ID"), "link_as_comment": ("Link_ID", "Comment_ID"),
             "raw_integer_as_task": ("u64", "Task_ID"), "string_as_topic": ("string", "Topic_ID")}
    for name, (have, want) in cases.items():
        text = run("negative-" + name, ["odin", "check", OLD_TESTS / "negative" / (name + ".odin"), "-file", "-vet"],
                   expect_fail=True)
        require(have in text and want in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", OLD_TESTS / "negative/typed_ids_ok.odin", "-file", "-vet"])

    # Quint model check and named witnesses.
    model = PKG / "tree.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json")) or sorted(evidence.glob("*.itf.json"))
    require(len(traces) >= 10, "expected a trace per named witness")
    witness_count = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    # Production replay, clean first, then each control must differ on its field.
    replay = PKG / "treereplay"
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", replay, "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    prefix_env = {**{"RAVEN_RUN_DIR": str(work)}, "NOKO_TEST_REPLAY_PREFIX": "1"}
    prefix_data = json.loads(traces[0].read_text())
    initial = prefix_data["states"][0]
    prefix_data["states"] = [initial]
    prefix = evidence / "initial-prefix.itf.json"
    prefix.write_text(json.dumps(prefix_data))
    run("prefix-requires-opt-in", [clean, prefix], env={"RAVEN_RUN_DIR": str(work)}, expect_fail=True)
    run("prefix-clean", [clean, prefix], env=prefix_env)
    initial["cur"]["ph"][0] = {"#bigint": "5"}
    corrupt = evidence / "corrupt-prefix.itf.json"
    corrupt.write_text(json.dumps(prefix_data))
    for mode, replay_options in (("ordinary", {"RAVEN_RUN_DIR": str(work)}), ("prefix", prefix_env)):
        mismatch = run("corrupt-initial-" + mode, [clean, corrupt], env=replay_options, expect_fail=True)
        require("field cur.ph:" in mismatch, "corrupted initial state did not fail its comparison")

    if faults:
        for mutant, (_, field) in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", replay, "-vet", check_modes.tool(),
                                             f"-define:WORKBOARD_MUTANT={mutant}", f"-out:{binary}"])
            failing = None
            for trace in traces:
                log = evidence / f"control-{mutant}-{trace.stem}.log"
                with log.open("x") as output:
                    result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                            env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
                if result.returncode != 0 and field in log.read_text(errors="replace"):
                    failing = trace
                    break
            require(failing is not None, f"control {mutant} never failed the {field} comparison")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), **prefix_env})
            run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
            run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(work)})
            summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}

    # Real command line journeys, debug and speed builds.
    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        exe = work / ("noko-" + label)
        run("build-noko-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                     "-vet-packages:main,workcli,workplan,workview,operator",
                                     *flags, f"-out:{exe}"])
        scratch = work / ("cli-" + label)
        scratch.mkdir(mode=0o700)
        os.chmod(scratch, 0o700)
        journey(Cli(exe, scratch, label))
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("work-tree check passed", (evidence / "summary.json").relative_to(ROOT))


class Cli:
    """One fresh process per action over a private store directory."""

    def __init__(self, exe, scratch, label):
        self.exe, self.scratch, self.label = exe, scratch, label
        self.stores = 0
        self.env = {"PATH": os.environ.get("PATH", ""), "HOME": str(scratch), "TMPDIR": str(scratch)}

    def new_store(self):
        self.stores += 1
        store = self.scratch / f"store-{self.stores}"
        store.mkdir(mode=0o700)
        os.chmod(store, 0o700)
        self.store = store
        return store

    def raw(self, args):
        held_read, held_write = os.pipe()
        try:
            return subprocess.run([str(self.exe), *args], stdin=held_read, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=self.env, cwd=self.scratch, timeout=60)
        finally:
            os.close(held_read)
            os.close(held_write)

    def version(self):
        proc = self.raw(["work", "list", "--store", str(self.store), "--topic", TOPIC, "--json"])
        return int(json.loads(proc.stdout)["store_version"])

    def read(self, action, *pos, code=0, outcome=None, reason=None):
        base = ["work", action, "--store", str(self.store), "--topic", TOPIC]
        proc = self.raw([*base, "--json", *pos])
        require(proc.returncode == code, f"{self.label}: {action} {pos}: exit {proc.returncode} != {code}: {proc.stderr[:200]!r}")
        data = json.loads(proc.stdout)
        if outcome is not None:
            require(data["outcome"] == outcome, f"{self.label}: {action} {pos}: {data['outcome']} != {outcome}")
        if reason is not None:
            require(data["reason"] == reason, f"{self.label}: {action} {pos}: reason {data['reason']} != {reason}")
        human = self.raw([*base, *pos])
        require(human.returncode == code, f"{self.label}: {action} human exit differs")
        require(human.stdout.decode().startswith(f"noko.work.{action}: "), "human header")
        return data

    def edit(self, action, *pos, expected=None, code=0, reason=None, grants=True):
        exp = self.version() if expected is None else expected
        args = ["work", action, "--store", str(self.store), "--topic", TOPIC, "--json"]
        if grants:
            args += ["--profile", "local", "--target", "local", "--operation", f"noko.work.{action}",
                     "--write", "--expected", str(exp)]
        before = (self.store / "board.img").read_bytes() if (self.store / "board.img").exists() else None
        proc = self.raw([*args, *pos])
        require(proc.returncode == code, f"{self.label}: {action} {pos}: exit {proc.returncode} != {code}: {proc.stdout[:300]!r} {proc.stderr[:200]!r}")
        if code == 2:
            return None
        data = json.loads(proc.stdout)
        if code == 0:
            require(data["outcome"] == "ok" and data["changed"] is True, f"{self.label}: {action} {pos}: {data}")
        else:
            require(data["changed"] is False, f"{self.label}: refused {action} changed")
            after = (self.store / "board.img").read_bytes() if (self.store / "board.img").exists() else None
            require(before == after, f"{self.label}: refused {action} changed the image")
        if reason is not None:
            require(data["reason"] == reason, f"{self.label}: {action} {pos}: reason {data['reason']} != {reason}")
        return data

    def create(self, kind, title, parent=None):
        pos = [kind, title] + ([str(parent)] if parent else [])
        return int(self.edit("create", *pos)["task"])

    def revision(self, root, task):
        data = self.read("tree", str(root), "9")
        for row in data["view"]["nodes"]:
            if int(row["id"]) == task:
                return int(row["revision"])
        raise ValueError(f"task {task} not below {root}")

    def magic(self):
        return (self.store / "board.img").read_bytes()[:8]


def journey(c):
    store = c.new_store()
    c.edit("register")
    root = c.create("project", "root")
    a, b = c.create("task", "a", root), c.create("task", "b", root)
    d, g = c.create("task", "d", a), c.create("task", "g", root)
    c.edit("locate", str(d), str(b))
    require(c.magic() == b"NKWB0001", "old magic before any prerequisite")
    legacy_image = (store / "board.img").read_bytes()

    # Trees, depth bounds and scope.
    full = c.read("tree", str(root), "9", outcome="ok")["view"]
    require(full["truncated"] is False and sorted(int(r["id"]) for r in full["nodes"]) == sorted([root, a, b, d, g]),
            "full tree nodes")
    require(len(full["edges"]) == 5 and sum(1 for e in full["edges"] if not e["primary"]) == 1, "diamond edges")
    zero = c.read("tree", str(root), "0", outcome="ok")["view"]
    require([int(r["id"]) for r in zero["nodes"]] == [root] and zero["truncated"] is True, "depth zero")
    one = c.read("tree", str(root), "1", outcome="ok")["view"]
    require(d not in [int(r["id"]) for r in one["nodes"]] and one["truncated"] is True, "depth one")
    require(c.raw(["work", "tree", "--store", str(store), "--topic", TOPIC, str(root), "4096"]).returncode == 2,
            "depth above the bound is usage")
    c.read("tree", "999", "1", code=1, reason="missing_task")

    # Links and prerequisites are independent graphs.
    c.edit("link", str(g), str(a))
    c.edit("link", str(g), str(a), code=1, reason="duplicate_link")
    c.edit("unlink", str(g), str(a))
    c.edit("unlink", str(g), str(a), code=1, reason="not_linked")
    c.edit("link", str(a), str(g))
    c.read("dependencies", str(a), outcome="ok")
    require(c.read("dependencies", str(a))["view"]["ready"] is True, "a link never blocks")
    c.edit("unlink", str(a), str(g))
    require(c.magic() == b"NKWB0001", "links keep the old format")

    # Prerequisites, refusals and the transitive gate.
    c.edit("depend", str(a), str(a), code=1, reason="self_dependency")
    c.edit("depend", str(a), str(d))
    require(c.magic() == b"NKWB0008", "prerequisites use the extended format")
    c.edit("depend", str(a), str(d), code=1, reason="duplicate_dependency")
    c.edit("depend", str(d), str(a), code=1, reason="dependency_cycle")
    c.edit("depend", str(b), str(a))
    c.edit("depend", str(a), "999", code=1, reason="missing_task")
    view = c.read("dependencies", str(b))["view"]
    require(view["ready"] is False and [int(x) for x in view["direct"]] == [a]
            and sorted(int(x) for x in view["blockers"]) == sorted([a, d]), "transitive blockers")
    rev_b = c.revision(root, b)
    c.edit("status", str(b), "todo", str(rev_b), code=1, reason="unsatisfied_dependency")
    c.edit("unblock", str(b), str(rev_b), code=1, reason="illegal_transition")
    c.edit("status", str(b), "blocked", str(rev_b))
    blocked_revision = c.revision(root, b)
    c.edit("unblock", str(b), str(blocked_revision), code=1, reason="unsatisfied_dependency")
    # Finish the leaf and verify that the middle task still blocks b.
    rev_d = c.revision(root, d)
    c.edit("status", str(d), "todo", str(rev_d))
    c.edit("status", str(d), "in-progress", str(c.revision(root, d)))
    c.edit("status", str(d), "done", str(c.revision(root, d)))
    require(c.read("dependencies", str(a))["view"]["ready"] is True, "a ready after the leaf is done")
    require(sorted(int(x) for x in c.read("dependencies", str(b))["view"]["blockers"]) == [a], "only a blocks b")
    c.edit("undepend", str(b), str(a))
    c.edit("undepend", str(b), str(a), code=1, reason="not_dependent")
    c.edit("unblock", str(b), str(blocked_revision))
    require(c.revision(root, b) == blocked_revision + 1, "unblock advances the task revision once")
    c.edit("unblock", str(b), str(blocked_revision), code=1, reason="stale_revision")
    c.edit("status", str(b), "blocked", str(c.revision(root, b)))
    c.edit("status", str(b), "todo", str(c.revision(root, b)))
    # Stale writes, missing grants and usage errors.
    c.edit("depend", str(b), str(g), expected=1, code=1, reason="stale_version")
    c.edit("depend", str(b), str(g), grants=False, code=1, reason="denied_profile")
    c.edit("depend", str(b), code=2)
    c.edit("depend", str(b), str(g))
    c.edit("undepend", str(b), str(g))
    c.edit("undepend", str(a), str(d))
    require(c.magic() == b"NKWB0001", "an empty table returns to the old format")
    c.read("dependencies", "999", code=1, reason="missing_task")

    # Two competing writers commit exactly one edit at one version.
    base = c.version()
    procs = [subprocess.Popen([str(c.exe), "work", "depend", "--store", str(store), "--topic", TOPIC, "--json",
                               "--profile", "local", "--target", "local", "--operation", "noko.work.depend",
                               "--write", "--expected", str(base), str(g), str(x)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=c.env, cwd=c.scratch)
             for x in (a, b)]
    codes = sorted(p.wait(timeout=60) for p in procs)
    for p in procs:
        p.stdout.close()
        p.stderr.close()
    require(codes == [0, 1], f"competing writers {codes}")
    require(c.version() == base + 1, "exactly one competing edit committed")

    # Forged images fail strict reads clearly and still list.
    require(legacy_image[:8] == b"NKWB0001", "legacy image captured")
    forged = store.parent / "forged"
    forged.mkdir(mode=0o700)
    os.chmod(forged, 0o700)
    c.store = forged
    for name, tail in (("dangling", [(a, 999)]), ("cyclic", [(a, b), (b, a)])):
        blob = b"NKWB0008" + legacy_image[8:] + len(tail).to_bytes(4, "little")
        for x, y in tail:
            blob += x.to_bytes(8, "little") + y.to_bytes(8, "little")
        (forged / "board.img").write_bytes(blob)
        os.chmod(forged / "board.img", 0o600)
        c.read("list", outcome="ok")
        bad = c.raw(["work", "tree", "--store", str(forged), "--topic", TOPIC, "--json", str(root), "1"])
        require(bad.returncode == 1 and b"corrupt_graph" in bad.stdout, f"{name} strict read")
    # Unsorted pairs and trailing bytes are plain corruption.
    blob = b"NKWB0008" + legacy_image[8:] + (2).to_bytes(4, "little")
    for x, y in ((b, a), (a, b)):
        blob += x.to_bytes(8, "little") + y.to_bytes(8, "little")
    (forged / "board.img").write_bytes(blob)
    require(c.raw(["work", "list", "--store", str(forged), "--topic", TOPIC]).returncode == 1, "unsorted pairs")
    (forged / "board.img").write_bytes(legacy_image + b"\0")
    require(c.raw(["work", "list", "--store", str(forged), "--topic", TOPIC]).returncode == 1, "trailing byte")
    c.store = store

    # Help is offline and lists the new actions.
    for action in ("tree", "dependencies", "unlink", "depend", "undepend", "unblock"):
        proc = c.raw(["work", action, "--help"])
        require(proc.returncode == 0 and f"noko.work.{action}".encode() in proc.stdout, f"help for {action}")


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
