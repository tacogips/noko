"""Gate for the local session handover request: package boundaries, source gates,
the Lean proof, the public consumer and the shipped CLI in checked and speed
builds, the Quint model with replay, and mutation controls. Run through
`raven builds run` so RAVEN_RUN_DIR names private scratch. All data is synthetic
and offline. Complete logs and a summary stay under .raven."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/sessionhandover"
BOARD = ROOT / "odin/workboard"
TESTS = ROOT / "tests/sessionhandover"
MODEL = BOARD / "session.qnt"
WITNESSES = ["round_run", "replay_run", "race_run", "refusal_run", "withdraw_run", "cancel_run",
             "cancel_first_run", "supersede_run", "deliver_run", "crash_old_run", "crash_new_run"]
STATUSES = ["Ok", "Existing", "Replayed", "Unbound", "Wrong_Task", "Bad_Signature", "Not_Authorized",
            "Run_Mismatch", "Stale_Version", "Stale_Attempt", "Inactive", "Already_Bound", "No_Pending",
            "IO", "Indeterminate"]
SEEDS = 20
STEPS = 25
OPERATION = "noko.session.handover"

# (name, file under odin/workboard, old, new, divergence the replay must print)
MUTANTS = [
    ("cancellation", "session.odin", "case !g.active: return .Refuse_Inactive", "",
     r"field status: expected (Inactive|Stale_Attempt) actual \S+"),
    ("multiplicity", "session.odin", "case g.pending == 1: return .Existing", "case g.pending == 1: return .Create",
     r"field status: expected Existing actual \S+"),
    ("revision", "session.odin", "case expected != s.version || in_.version != expected: return .Stale_Version", "",
     r"field status: expected Stale_Version actual \S+"),
    ("session", "session.odin", "case !g.identity: return .Refuse_Identity", "",
     r"field status: expected Run_Mismatch actual \S+"),
    ("authority", "session.odin", "case !g.authority: return .Refuse_Authority", "",
     r"field status: expected Not_Authorized actual \S+"),
]
# (name, old, new) applied to the model. Each must break `safe`.
MODEL_MUTANTS = [
    ("multiplicity", 'else if (s.pend != 0) "Existing"', 'else if (false) "Existing"'),
    ("cancellation", "s.bound != 0 and s.bound == s.att and s.active and not(s.cancelled)",
     "s.bound != 0 and s.bound == s.att and s.active"),
    ("revision", 'else if (signedVer != s.ver) "Stale_Version"', 'else if (false) "Stale_Version"'),
    ("first-receipt", 'val s = if (st == "Ok") commit(cur, why) else cur',
     'val s = if (st == "Ok" or st == "Existing") commit(cur, why) else cur'),
    ("stage", "val committed = cut > 4\n    val s = if (committed)", "val committed = cut > 4\n    val s = if (cut > 3)"),
]


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


class Gate:
    def __init__(self):
        raw = os.environ.get("RAVEN_RUN_DIR")
        if not raw:
            sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
        (ROOT / ".raven").mkdir(exist_ok=True)
        self.evidence = Path(tempfile.mkdtemp(prefix="session-handover-check.", dir=ROOT / ".raven"))
        self.work = Path(tempfile.mkdtemp(prefix="session-handover-bin.", dir=Path(raw).resolve())).resolve()
        os.chmod(self.work, 0o700)
        for name in ("home", "xdg", "tmp"):
            (self.work / name).mkdir(mode=0o700)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.work / "home"),
                    "XDG_CONFIG_HOME": str(self.work / "xdg"), "TMPDIR": str(self.work / "tmp")}
        self.summary = {"steps": []}
        print("evidence", self.evidence.relative_to(ROOT), flush=True)

    def run(self, name, argv, env=None, expect_fail=False, timeout=1800):
        log = self.evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=timeout, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        self.summary["steps"].append({"name": name, "exit": result.returncode,
                                      "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if (result.returncode != 0) != expect_fail:
            raise RuntimeError(name + " failed:\n" + text[-3000:])
        return text

    def scratch(self, name):
        path = self.work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path


def sources(directory):
    return [p for p in sorted(directory.glob("*.odin")) if not p.name.endswith("_test.odin")]


def boundaries(g):
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    g.run("deps-owner", [sys.executable, "-B", deps, PKG, "--require", BOARD, "--require", BOARD / "store",
                         "--require", "odin/runstore", "--require", "odin/runstate", "--forbid", "odin/runhost",
                         "--forbid", "odin/workcli", "--forbid", "odin/operator", "--forbid", "odin/cmd"])
    for package in (BOARD, BOARD / "store"):
        extra = ["--forbid", BOARD / "store"] if package == BOARD else []
        g.run("deps-" + package.name, [sys.executable, "-B", deps, package, "--forbid", "odin/runstore",
                                       "--forbid", "odin/runstate", "--forbid", "odin/runhost", *extra])
    g.run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG])
    # Store writes are reachable in the product only through the owner.
    for source in (ROOT / "odin").rglob("*.odin"):
        if source.name.endswith("_test.odin") or PKG in source.parents or BOARD / "store" == source.parent:
            continue
        require(re.search(r"\bstore\.session_apply\b", source.read_text()) is None,
                f"{source.relative_to(ROOT)} writes session records directly")
    # No fixture literals, answer tables or second dispatch in the product.
    for source in sources(PKG) + [BOARD / "session.odin", BOARD / "store/session_darwin.odin"]:
        text = source.read_text()
        for banned in ("fixture", "first reason", "second reason", "topic:session", "private_key_set_bytes",
                       "ed25519.sign"):
            require(banned not in text, f"{source.name} holds test material {banned}")
    main = (ROOT / "odin/cmd/noko/main.odin").read_text()
    require(main.count("sessionhandover.process_main(args[3:])") == 1, "one dispatch hook")
    require(main.index("sessionhandover.process_main") < main.index("runhost.session_main(args[2:])"),
            "the hook precedes the session host")


def proof(g):
    lean = BOARD / "proofs/SessionHandover.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    g.run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])


def image(board):
    return hashlib.sha256((board / "board.img").read_bytes()).hexdigest()


def tree(directory):
    """Every entry below a directory with its mode and, for files, its digest."""
    entries = []
    for path in sorted(directory.rglob("*")):
        info = path.lstat()
        digest = hashlib.sha256(path.read_bytes()).hexdigest() if stat.S_ISREG(info.st_mode) else ""
        entries.append((str(path.relative_to(directory)), info.st_mode, digest))
    return entries


class Cli:
    def __init__(self, g, label, noko, consumer):
        self.g, self.noko, self.consumer = g, noko, consumer
        self.base = g.work / ("env-" + label)
        g.run("setup-" + label, [consumer, "setup", self.base], env=g.env)
        self.board, self.runs = self.base / "board", self.base / "runs"

    def process(self, args, cwd=None):
        return subprocess.run([str(a) for a in args], capture_output=True, env=self.g.env,
                              cwd=cwd or self.g.work, timeout=60)

    def sign(self, session, reason="manual", sinks=0):
        out = self.process([self.consumer, "sign", self.base, session, reason, sinks])
        require(out.returncode == 0, f"signer failed {out.stderr!r}")
        request, signature, version = out.stdout.decode().split()
        return {"request": request, "signature": signature, "version": version}

    def show(self, session):
        out = self.process([self.consumer, "show", self.base, session])
        require(out.returncode == 0, f"reader failed {out.stderr!r}")
        lines = out.stdout.decode().splitlines()
        return lines[0].split()[1:], None if lines[1] == "none" else json.loads(lines[1])

    def argv(self, session, signed, *extra, store=None, run_store=None, **change):
        grant = {"profile": "local", "target": "local", "operation": OPERATION,
                 "expected": signed["version"], "topic": "topic:session"}
        grant.update(change)
        args = [self.noko, "session", "handover", session, "--store", store or self.board,
                "--run-store", run_store or self.runs, "--write",
                "--request", signed["request"], "--signature", signed["signature"]]
        for key, value in grant.items():
            if value is not None:
                args += ["--" + key, value]
        return [*args, *extra]

    def refuse(self, args, code, slug):
        before = image(self.board)
        out = self.process(args)
        require(out.returncode == code and out.stdout == b"", f"{slug}: {out.returncode} {out.stdout!r} {out.stderr!r}")
        require(out.stderr == f"noko session handover: error: {slug}\n".encode(), f"{slug}: stderr {out.stderr!r}")
        require(image(self.board) == before, f"{slug}: refusal changed the board")


def journeys(g, label, noko, consumer):
    cli = Cli(g, label, noko, consumer)
    for flag in ("--help", "-h"):
        out = cli.process([noko, "session", "handover", flag])
        require(out.returncode == 0 and out.stdout.startswith(b"usage: noko session handover ") and out.stderr == b"", "help")
    before_facts, pending = cli.show(7)
    require(pending is None, "nothing pending")
    # Only the board is ever written. Run files must not move, appear or change.
    runs_before = tree(cli.runs)
    require(runs_before, "the run root holds the synthetic sessions")

    signed = cli.sign(7)
    good = cli.argv("7", signed)
    for name, change in (("profile", {"profile": "other"}), ("target", {"target": "remote"}),
                         ("operation", {"operation": "noko.work.deliver"}), ("expected", {"expected": None})):
        cli.refuse(cli.argv("7", signed, **change), 1, "denied")
    cli.refuse([a for a in good if a != "--write"], 1, "denied")
    at = good.index("--run-store")
    cli.refuse(good[:at] + good[at + 2:], 2, "usage")
    for extra in (["--principal", "root"], ["--immediate"], ["--execute"], ["--destination", "x"], ["--scope", "remote"]):
        cli.refuse(cli.argv("7", signed, *extra), 1, "unsupported")
    for extra in (["--bogus"], ["extra"], ["--reason", "a", "--reason", "b"], ["--sink", "command:rm"],
                  ["--output", "yaml"], ["--task", "0"], ["--reason", "x" * 4097]):
        cli.refuse(cli.argv("7", signed, *extra), 2, "usage")
    cli.refuse(cli.argv("7", signed, topic="topic:other"), 1, "signed-mismatch")
    cli.refuse(cli.argv("7", signed, expected=str(int(signed["version"]) + 1)), 1, "signed-mismatch")
    cli.refuse(cli.argv("7", signed, run_store="../runs"), 1, "unsafe-run-store")
    cli.refuse(cli.argv("07", signed), 2, "usage")
    cli.refuse(cli.argv("7", dict(signed, request=signed["request"] + "00")), 2, "usage")
    forged = dict(signed, signature=("0" if signed["signature"][0] != "0" else "1") + signed["signature"][1:])
    cli.refuse(cli.argv("7", forged), 1, "bad-signature")
    cli.refuse(cli.argv("9", signed), 1, "signed-mismatch")
    cli.refuse(cli.argv("7", signed, "--reason", "other"), 1, "signed-mismatch")
    cli.refuse(cli.argv("7", signed, "--sink", "file"), 1, "signed-mismatch")
    cli.refuse(cli.argv("7", signed, "--task", "3"), 1, "task-mismatch")
    cli.refuse(cli.argv("7", signed, run_store=cli.board), 1, "unsafe-run-store")
    cli.refuse(cli.argv("7", signed, run_store=cli.base / "absent"), 1, "unsafe-run-store")
    cli.refuse(cli.argv("7", signed, store=cli.base / "absent"), 1, "unsafe-store")
    cli.refuse(cli.argv("7", signed, "--working-dir", "../elsewhere"), 1, "working-directory")

    # Relative stores resolve against --working-dir from another process directory.
    args = cli.argv("7", signed, "--working-dir", cli.base, "--task=2", "--scope=local", store="board",
                    run_store="runs")
    out = cli.process(args)
    require(out.returncode == 0 and out.stderr == b"", f"request failed {out.stderr!r}")
    record = json.loads(out.stdout)
    require(list(record) == ["requestId", "taskId", "attemptId", "reason", "immediate", "target", "sinks",
                             "requestedAt"], f"field order {list(record)}")
    require(re.fullmatch("handover-request-[0-9a-f]{32}", record["requestId"]), "identifier")
    require(record["taskId"] == "2" and record["reason"] == "manual" and record["immediate"] is False
            and record["target"] is None and record["sinks"] == [], f"record {record}")
    require(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", record["requestedAt"]), "time")
    after_facts, read = cli.show(7)
    require(read == record, "independent reopen differs")
    require(int(after_facts[0]) == int(before_facts[0]) + 1 and after_facts[1:4] == before_facts[1:4]
            and after_facts[5] == before_facts[5], f"unrelated history moved {before_facts} {after_facts}")

    committed = image(cli.board)
    replay = cli.process(good)
    require(replay.returncode == 0 and json.loads(replay.stdout) == record, "original replay")
    changed = cli.sign(7, "different", 4)
    again = cli.process(cli.argv("7", changed, "--reason=different", "--sink", "gitRef", "--output=json"))
    require(again.returncode == 0 and json.loads(again.stdout) == record, "changed input must return the first receipt")
    text = cli.process(cli.argv("7", cli.sign(7), "--output", "text"))
    require(text.returncode == 0 and text.stdout.decode().startswith("pending requestId=" + record["requestId"] + " taskId=2 ")
            and text.stdout.count(b"\n") == 1, f"text {text.stdout!r}")
    require(image(cli.board) == committed, "replays wrote")

    # Sink order, the alias and hostile reason text on the other session.
    reason = "line\nbreak \"q\" \x1b[2J \u202e é"
    other = cli.sign(9, reason, 10)
    out = cli.process(cli.argv("9", other, "--reason", reason, "--sink", "store", "--sink", "file", "--sink", "store"))
    require(out.returncode == 0, f"sinks {out.stderr!r}")
    require(b"\x1b" not in out.stdout and "\u202e".encode() not in out.stdout and out.stdout.count(b"\n") == 1, "escaping")
    record_b = json.loads(out.stdout)
    require(record_b["sinks"] == ["file", "store"] and record_b["reason"] == reason and record_b["taskId"] == "3", "sinks")
    require(cli.show(9)[1] == record_b and cli.show(7)[1] == record, "sessions are independent")
    require(tree(cli.runs) == runs_before, "a request changed the run root")
    require(sorted(os.listdir(cli.board)) == ["board.img"], "a request left an effect beside the board image")

    races(g, label, noko, consumer)
    broken_output(g, label, noko, consumer)


def races(g, label, noko, consumer):
    for round_no in range(3):
        cli = Cli(g, f"{label}-race-{round_no}", noko, consumer)
        before = int(cli.show(7)[0][0])
        first, second = cli.sign(7, "left"), cli.sign(7, "right")
        procs = [subprocess.Popen([str(a) for a in cli.argv("7", s, "--reason", r)], stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=g.env, cwd=g.work)
                 for s, r in ((first, "left"), (second, "right"))]
        results = [(p, *p.communicate(timeout=60)) for p in procs]
        winners = [out for p, out, _ in results if p.returncode == 0]
        require(len(winners) == 1, f"race winners {[(p.returncode, e) for p, _, e in results]}")
        for p, out, err in results:
            if p.returncode != 0:
                # A loser is busy or stale. Its board read may also meet the rename.
                require(out == b"" and err.split()[-1] in (b"busy", b"stale-version", b"board-unavailable",
                                                           b"unsafe-store"), f"loser {err!r}")
        facts, record = cli.show(7)
        require(int(facts[0]) == before + 1 and record == json.loads(winners[0]), "one stable winner")


def broken_output(g, label, noko, consumer):
    cli = Cli(g, label + "-broken", noko, consumer)
    signed = cli.sign(7)
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        proc = subprocess.run([str(a) for a in cli.argv("7", signed)], stdout=write_end, stderr=subprocess.PIPE,
                              env=g.env, cwd=g.work, timeout=60)
    finally:
        os.close(write_end)
    require(proc.returncode == 1 and proc.stderr == b"noko session handover: error: output\n", "broken output")
    record = cli.show(7)[1]
    require(record is not None, "lost output must not undo the commit")
    again = cli.process(cli.argv("7", signed))
    require(again.returncode == 0 and json.loads(again.stdout) == record, "retry after lost output")

    # Process loss leaves the old image or the complete new one.
    for round_no, delay in enumerate((0.0, 0.002, 0.008, 0.03)):
        cli = Cli(g, f"{label}-kill-{round_no}", noko, consumer)
        signed = cli.sign(7)
        before = int(cli.show(7)[0][0])
        proc = subprocess.Popen([str(a) for a in cli.argv("7", signed)], stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=g.env, cwd=g.work)
        try:
            proc.wait(timeout=delay)
        except subprocess.TimeoutExpired:
            proc.send_signal(signal.SIGKILL)
            proc.wait(timeout=60)
        facts, record = cli.show(7)
        require(int(facts[0]) == before + (record is not None), "torn state after process loss")
        again = cli.process(cli.argv("7", signed))
        require(again.returncode == 0 and (record is None or json.loads(again.stdout) == record), "retry after loss")


def plain(value):
    return int(value["#bigint"]) if isinstance(value, dict) and "#bigint" in value else value


def model(g):
    faults = fault_controls.wanted("verify:session-handover", [
        *((name, ROOT / "odin/workboard" / filename, old) for name, filename, old, *_ in MUTANTS),
        *((f"model {name}", MODEL, old) for name, old, _ in MODEL_MUTANTS),
    ])
    g.run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
    out = g.run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match", "_run$",
                                    "--out-itf", str(g.evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces, seen = [], set()
    for name in WITNESSES:
        found = sorted(g.evidence.glob(name + "*.itf.json"))
        require(found, "no trace for witness " + name)
        traces.extend(found)
        seen |= {plain(s["status"]) for s in json.loads(found[0].read_text())["states"]}
    for status in STATUSES:
        require(status in seen, "witnesses never reach " + status)
    for seed in range(1, SEEDS + 1):
        target = g.evidence / f"seed-{seed}.itf.json"
        g.run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
                                     "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                     "--out-itf", str(target)])
        traces.append(target)
    text = MODEL.read_text()
    for name, old, new in MODEL_MUTANTS if faults else ():
        require(text.count(old) == 1, "model mutant " + name + " no longer matches")
        mutant = g.work / f"session-{name}.qnt"
        mutant.write_text(text.replace(old, new))
        g.run("quint-mutant-typecheck-" + name, ["quint", "typecheck", mutant])
        log = g.run("quint-mutant-" + name, ["quint", "run", mutant, "--backend", "rust", "--invariant", "safe",
                                             "--max-steps", str(STEPS), "--max-samples", "20000", "--seed", "1"],
                    expect_fail=True)
        require(re.search("violat", log, re.I), "model mutant failed for another reason " + name)

    replay_env = {"RAVEN_RUN_DIR": str(g.work)}
    binaries = {}
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = g.work / ("replay-" + mode)
        g.run("replay-build-" + mode, ["odin", "build", TESTS / "model", "-vet",
                                       "-vet-packages:main,fixture,sessionhandover,workboard,store",
                                       f"-o:{mode}", *extra, f"-out:{binary}"])
        g.run("replay-" + mode, [binary, *traces], env=replay_env)
        binaries[mode] = binary

    # Production mutants must build and diverge. The first failing prefix is shrunk.
    for name, filename, old, new, expect in MUTANTS if faults else ():
        tree = g.scratch("mutant-" + name)
        shutil.copytree(ROOT / "odin", tree / "odin", ignore=shutil.ignore_patterns("proofs"))
        for name_in_tree in ("vendor", "examples"):
            (tree / name_in_tree).symlink_to(ROOT / name_in_tree, target_is_directory=True)
        shutil.copytree(TESTS / "model", tree / "tests/sessionhandover/model")
        shutil.copytree(TESTS / "fixture", tree / "tests/sessionhandover/fixture")
        target = tree / "odin/workboard" / filename
        source = target.read_text()
        require(source.count(old) == 1, "mutant " + name + " no longer matches")
        target.write_text(source.replace(old, new))
        binary = tree / "replay"
        g.run("mutant-build-" + name, ["odin", "build", tree / "tests/sessionhandover/model", "-o:none", "-debug",
                                       f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = g.evidence / f"mutant-{name}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, **replay_env), timeout=900, cwd=ROOT)
            if result.returncode != 0 and re.search(expect, log.read_text(errors="replace")):
                failing = trace
                break
        require(failing is not None, f"mutant {name} never diverged as {expect}")
        small = g.evidence / f"minimized-{name}.itf.json"
        g.run("shrink-" + name, [ROOT / ".raven" / "raven", "quint", "shrink", failing, small, "--runner", binary],
              env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
        g.run("minimized-" + name + "-fails", [binary, small], env=replay_env, expect_fail=True)
        g.run("minimized-" + name + "-clean", [binaries["none"], small], env=replay_env)
        shutil.rmtree(tree)


def main():
    os.chdir(ROOT)
    g = Gate()
    boundaries(g)
    proof(g)
    for label, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        consumer, noko = g.work / ("consumer-" + label), g.work / ("noko-" + label)
        g.run("build-consumer-" + label, ["odin", "build", TESTS / "consumer", "-vet",
                                          "-vet-packages:main,fixture,sessionhandover,workboard,store,workplan",
                                          *flags, f"-out:{consumer}"])
        g.run("build-noko-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                      "-vet-packages:main,sessionhandover,workboard,store,workplan", *flags,
                                      f"-out:{noko}"])
        out = g.run("consumer-cases-" + label, [consumer, "cases", g.scratch("cases-" + label)], env=g.env)
        require("sessionhandover consumer ok" in out, "consumer did not finish")
        journeys(g, label, noko, consumer)
    model(g)
    (g.evidence / "summary.json").write_text(json.dumps(g.summary, indent=2))
    print("session handover check passed", (g.evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired, json.JSONDecodeError) as error:
        print("session handover check failed:", error, file=sys.stderr)
        sys.exit(1)
