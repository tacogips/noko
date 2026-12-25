"""Real `noko run` and `noko workflow-call` acceptance on one executable.

Usage: python3 -B tests/direct_run/acceptance.py SCRATCH DEBUG_BINARY SPEED_BINARY

SCRATCH is a private directory the caller owns and removes. Catalog workflows
enter through the real catalog CLI. The only agent is the offline fixture.
"""
import json
import os
import shlex
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

REQUEST_KEY = "%032x"
MODEL = "claude-sonnet-5-6"


def literal(node, text):
    return {"id": node, "kind": "literal", "text": text}


def step(ident, node, **extra):
    return {"id": ident, "nodeId": node, **extra}


def local(source, destination):
    return {"fromStepId": source, "target": {"kind": "local", "toStepId": destination}}


def workflow(ident, nodes, steps, transitions, **extra):
    document = {"format": "noko-plan-1", "id": ident, "entryStepId": "a", "nodes": nodes,
                "steps": steps, "transitions": transitions, **extra}
    return json.dumps(document, separators=(",", ":")).encode()


ASK = {"id": "ask", "kind": "agent"}
ASK_STEP = step("q", "ask", input={"kind": "prefix", "value": "ASK:"})
CALLER = workflow("caller", [literal("n", "SENTINEL-CALLER")], [step("a", "n")], [])
PLAIN = workflow("plain", [literal("n", "SENTINEL-PLAIN")], [step("a", "n")], [])
TWO = workflow("two", [literal("seed", "SENTINEL-FIRST"), literal("end", "SENTINEL-LAST")],
               [step("a", "seed"), step("b", "end")], [local("a", "b")])
BOUND = workflow("bound", [literal("n", {"param": "p"}), ASK], [step("a", "n"), ASK_STEP], [local("a", "q")],
                 parameters=[{"name": "p", "type": "text"}])
AGENT = workflow("agent", [literal("seed", "SENTINEL-ENTRY"), ASK], [step("a", "seed"), ASK_STEP],
                 [local("a", "q")])


class Fixture:
    def __init__(self, binary, job, stack):
        self.binary, self.job, self.requests, self.run_id = binary, job, 0, 0
        job.chmod(0o700)
        for name in ("config", "store", "project", "cwd", "home", "tmp", "receipts", "durable", "record", "work",
                     "agent-home"):
            (job / name).mkdir(mode=0o700)
            (job / name).chmod(0o700)
        self.fds = stack.enter_context(fixture_fds(job))
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(job / "home"), "XDG_CONFIG_HOME": str(job / "home" / ".config"),
                    "TMPDIR": str(job / "tmp"), "TMP": str(job / "tmp"), "TEMP": str(job / "tmp")}
        fd_env(self.env, self.fds)
        # No model name is built in: the grant takes the user's configured default.
        for part in ("home/.noko", "home/.noko/nokoapp"):
            (job / part).mkdir(mode=0o700)
            (job / part).chmod(0o700)
        models = job / "home" / ".noko" / "nokoapp" / "models.conf"
        models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={MODEL}\n")
        models.chmod(0o600)
        self.claude = job / "claude"
        command = [sys.executable, "-IB", str(HERE / "fake_claude.py"), str(job / "record")]
        self.claude.write_text("#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n')
        self.claude.chmod(0o700)
        self.heads = {}

    def process(self, argv):
        return subprocess.run([self.binary, *argv], cwd=self.job / "cwd", env=self.env, pass_fds=self.fds,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=60)

    def spawn(self, argv):
        return subprocess.Popen([self.binary, *argv], cwd=self.job / "cwd", env=self.env, pass_fds=self.fds,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def catalog(self, *args):
        done = self.process(["workflow", "catalog", *args])
        assert done.returncode == 0, (args, done.returncode, done.stderr)
        return done.stdout

    def write(self, directory, name, data):
        path = self.job / directory / name
        path.write_bytes(data)
        path.chmod(0o600)
        return name

    def publish(self, name, source, *inputs):
        self.write("project", name + ".json", source)
        self.requests += 1
        out = self.catalog("import", name, name + ".json", *inputs, "--request", REQUEST_KEY % self.requests,
                           "--reason", "direct")
        self.heads[name] = json.loads(out)["snapshots"][0]

    def next_run(self):
        self.run_id += 1
        return str(self.run_id)

    def grant(self, model=False):
        tokens = ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.job / "work"),
                  "--home", str(self.job / "agent-home")]
        return tokens + (["--model", MODEL] if model else [])

    def durable(self, run=None):
        return ["--store", str(self.job / "durable"), "--run-id", run or self.next_run()]

    def bound(self, *extra, run=None, expected=None):
        return ["run", "bound", *self.durable(run), "--catalog-snapshot", expected or self.heads["bound"], *extra]

    def call(self, target, *extra, caller="caller", run=None, timeout="20000", caller_expected=None,
             target_expected=None):
        return ["workflow-call", caller, target,
                "--caller-expected", caller_expected or self.heads[caller],
                "--target-expected", target_expected or self.heads[target],
                "--store", str(self.job / "receipts"), "--run-id", run or self.next_run(),
                "--timeout-ms", timeout, "--max-steps", "8", *extra]

    def starts(self):
        ledger = self.job / "record" / "ledger"
        return [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []

    def rows(self):
        database = self.job / "receipts" / "callstep-v1.sqlite"
        if not database.exists():
            return []
        with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
            return db.execute("SELECT run_id, phase, status, issues, output FROM receipts ORDER BY run_id").fetchall()

    def effects(self):
        stores = sorted(str(p.relative_to(self.job)) for name in ("durable", "receipts")
                        for p in (self.job / name).rglob("*"))
        return (stores, self.rows(), len(self.starts()), {n: self.catalog("versions", n) for n in self.heads})

    def refused(self, argv, code=2):
        before = self.effects()
        done = self.process(argv)
        assert done.returncode == code and done.stdout == b"", (argv, done.returncode, done.stdout, done.stderr)
        assert done.stderr.startswith(("noko: " + argv[0]).encode()), (argv, done.stderr)
        assert b"SENTINEL" not in done.stderr and str(self.job).encode() not in done.stderr, done.stderr
        assert self.effects() == before, ("refusal had an effect", argv)


def help_and_dispatch(fx):
    for command in ("run", "workflow-call"):
        done = fx.process([command, "--help"])
        assert done.returncode == 0 and done.stdout.startswith(("usage: noko " + command + " ").encode()), done
        assert b"--supervisor-mode" not in done.stdout
        fx.refused([command])


def unsupported_and_conflicts(fx):
    fx.write("cwd", "plain.json", PLAIN)
    flags = (["--mock-scenario", "m"], ["--resume-step-exec", "x"], ["--continue-session", "x"],
             ["--prompt-variant", "v"], ["--supervisor-mode"], ["--endpoint", "u"], ["--session-store", "d"],
             ["--stall-timeout-ms", "1"], ["--output", "jsonl"])
    for extra in flags:
        fx.refused(["run", "plain.json", *extra])
        fx.refused(["run", "plain.json", *fx.durable(), *extra])
        fx.refused(fx.call("plain", *extra))
    for extra in (["--timeout-ms", "1", "--deadline-ms", "1"], ["--mock-scenario", "m", "--resume-step-exec", "x"],
                  ["--timeout-ms", "0"], ["--max-steps", "257"], ["--variables", "{}"], ["--var", "a=b"],
                  ["--authorize-launch"]):
        fx.refused(["run", "plain.json", *extra])
    fx.refused(fx.call("plain", "--message-json", "1", "--message-file", "absent"))


def standalone_and_durable(fx):
    fx.write("cwd", "plain.json", PLAIN)
    for extra in ([], ["--timeout-ms", "20000"], ["--max-steps", "4"]):
        done = fx.process(["run", "plain.json", *extra])
        assert (done.returncode, done.stdout) == (0, b"SENTINEL-PLAIN\n"), done
    run = fx.next_run()
    done = fx.process(["run", "plain.json", *fx.durable(run)])
    assert done.returncode == 0 and json.loads(done.stdout)["id"] == run, done

    fx.write("cwd", "agent.json", AGENT)
    before = len(fx.starts())
    done = fx.process(["run", "agent.json", *fx.grant(model=True)])
    assert (done.returncode, done.stdout) == (0, b"answer\n"), done
    assert [s["prompt"] for s in fx.starts()[before:]] == ["ASK:SENTINEL-ENTRY"], fx.starts()

    mode = fx.job / "record" / "mode"
    mode.write_text("hold")
    done = fx.process(["run", "agent.json", "--timeout-ms", "2000", *fx.grant(model=True)])
    assert done.returncode != 0 and done.stdout == b"", done
    done = fx.process(["run", "agent.json", *fx.durable(), "--timeout-ms", "3000", *fx.grant(model=True)])
    assert done.returncode == 124, done
    interrupted(fx, ["run", "agent.json", *fx.durable(), *fx.grant(model=True)])
    mode.unlink()


def interrupted(fx, argv):
    count = len(fx.starts())
    child = fx.spawn(argv)
    try:
        deadline = time.monotonic() + 30
        while len(fx.starts()) == count and time.monotonic() < deadline and child.poll() is None:
            time.sleep(0.02)
        assert len(fx.starts()) == count + 1, "the fixture never started"
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=30)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    assert child.returncode == 130, (argv, child.returncode, out, err)
    return out, err


def catalog_variables(fx):
    fx.write("project", "wrong.json", b'{"p":"file"}')
    fx.write("project", "right.json", b'{"p":"alpha"}')
    # A readable file outside the project, so only the path escape refuses it.
    fx.write("project", "../outside", b'{"p":"alpha"}')
    for extra in (["--variables", '{"p":"alpha"}'], ["--variables", "@right.json"],
                  ["--variables-file", "right.json"], ["--var", "p=alpha"],
                  ["--variables", '{"p":"inline"}', "--variables-file", "right.json"],
                  ["--variables", '{"p":"inline"}', "--variables-file", "wrong.json", "--var", "p=alpha"]):
        before = len(fx.starts())
        done = fx.process(fx.bound(*extra, *fx.grant(model=True)))
        assert done.returncode == 0, (extra, done)
        assert [s["prompt"] for s in fx.starts()[before:]] == ["ASK:alpha"], (extra, fx.starts())
    for bad in (["--variables", "{"], ["--variables", "[]"], ["--variables", '{"p":1}'],
                ["--variables", '{"p":"a","p":"b"}'], ["--variables", "@absent"],
                ["--variables-file", "../outside"], ["--var", "p=1"], ["--var", "p"]):
        fx.refused(fx.bound(*bad, *fx.grant(model=True)))
    fx.refused(["run", "plain", *fx.durable(), "--catalog-snapshot", fx.heads["bound"]])
    absent = fx.heads["bound"].replace("/bound/", "/absent/")
    before = len(fx.starts())
    done = fx.process(["run", "absent", *fx.durable(), "--catalog-snapshot", absent, *fx.grant(model=True)])
    assert done.returncode != 0 and len(fx.starts()) == before, done
    stale = fx.heads["bound"] + "9"
    before = len(fx.starts())
    done = fx.process(fx.bound("--var", "p=alpha", *fx.grant(model=True), expected=stale))
    assert done.returncode != 0 and len(fx.starts()) == before, done
    done = fx.process(fx.bound("--var", "p=beta", *fx.grant(model=True)))
    assert done.returncode != 0 and len(fx.starts()) == before, done


def reported(fx, argv, code, status, output):
    run = argv[argv.index("--run-id") + 1]
    done = fx.process(argv)
    want = json.dumps({"output": output, "sessionId": run, "status": status}, separators=(",", ":")).encode() + b"\n"
    assert (done.returncode, done.stdout) == (code, want), (argv, done.returncode, done.stdout, done.stderr)
    row = [r for r in fx.rows() if r[0] == int(run)]
    assert len(row) == 1 and row[0][1] == 3, row


def call_refuses_bad_inputs(fx):
    for bad in (["--variables", "@absent"], ["--variables", "@../outside"], ["--variables", "[]"],
                ["--variables", '{"p":1}'], ["--variables", '{"p":"a","p":"b"}'], ["--message-json", "{"],
                ["--message-json", "@absent"], ["--message-file", "absent"], ["--message-file", "../outside"]):
        fx.refused(fx.call("plain", *bad))


def call_binds_variables(fx):
    for extra in (["--variables", '{"p":"alpha"}'], ["--variables", "@right.json"]):
        before = len(fx.starts())
        reported(fx, fx.call("bound", *extra, *fx.grant()), 0, "completed", "answer")
        assert [s["prompt"] for s in fx.starts()[before:]] == ["ASK:alpha"], (extra, fx.starts())
    fx.refused(fx.call("bound", "--variables", '{"p":"beta"}', *fx.grant()))
    fx.refused(fx.call("bound", "--variables", '{"p":"alpha","message":"hi"}', *fx.grant()))


def calls(fx):
    head = fx.heads["plain"]
    # A missing or stale caller leaves the receipt store untouched.
    absent = fx.heads["caller"].replace("/caller/", "/absent/")
    fx.refused(fx.call("plain", caller="absent", caller_expected=absent))
    fx.refused(fx.call("plain", caller_expected=fx.heads["caller"] + "9"))
    assert not list((fx.job / "receipts").iterdir()), "a refused caller touched the receipt store"
    call_refuses_bad_inputs(fx)
    reported(fx, fx.call("plain"), 0, "completed", "SENTINEL-PLAIN")
    reported(fx, fx.call("plain", "--message-json", '"ignored"'), 0, "completed", "SENTINEL-PLAIN")
    fx.write("project", "message.json", b'"ignored"')
    reported(fx, fx.call("plain", "--message-file", "message.json"), 0, "completed", "SENTINEL-PLAIN")
    reported(fx, fx.call("two"), 0, "completed", "SENTINEL-LAST")
    call_binds_variables(fx)
    fx.refused(fx.call("two", "--message-json", '"hi"'))

    fx.refused(fx.call("plain", target_expected=head + "9"))
    fx.refused(fx.call("absent", target_expected=head.replace("/plain/", "/absent/")))
    other = "f" * 32 if not head.startswith("f" * 32) else "e" * 32
    fx.refused(fx.call("plain", target_expected=other + head[32:]))
    fx.refused(fx.call("caller", caller="caller"))
    fx.refused(fx.call("plain", "--variables", "{"))

    run = fx.next_run()
    reported(fx, fx.call("plain", run=run), 0, "completed", "SENTINEL-PLAIN")
    fx.refused(fx.call("plain", run=run), 1)
    fx.refused(fx.call("two", run=run), 1)

    fx.refused(fx.call("agent"), 1)
    before = len(fx.starts())
    reported(fx, fx.call("agent", *fx.grant()), 0, "completed", "answer")
    started = fx.starts()[before:]
    assert [s["prompt"] for s in started] == ["ASK:SENTINEL-ENTRY"], started
    argv = started[0]["argv"]
    assert argv[argv.index("--model") + 1] == MODEL and argv[argv.index("--effort") + 1] == "medium", argv

    mode = fx.job / "record" / "mode"
    mode.write_text("hold")
    run = fx.next_run()
    reported(fx, fx.call("agent", *fx.grant(), run=run, timeout="3000"), 124, "timed_out", None)
    # The spent run ID stays closed and a new one recovers.
    mode.unlink()
    fx.refused(fx.call("agent", *fx.grant(), run=run), 1)
    reported(fx, fx.call("agent", *fx.grant()), 0, "completed", "answer")
    mode.write_text("hold")
    run = fx.next_run()
    out, _ = interrupted(fx, fx.call("agent", *fx.grant(), run=run))
    assert json.loads(out) == {"output": None, "sessionId": run, "status": "cancelled"}, out
    mode.unlink()
    for entry in fx.starts():
        try:
            os.kill(entry["pid"], 0)
        except ProcessLookupError:
            continue
        raise AssertionError(("a child survived", entry["pid"]))


def verify(label, binary, scratch):
    job = Path(tempfile.mkdtemp(prefix=label + ".", dir=scratch))
    with ExitStack() as stack:
        fx = Fixture(str(binary), job, stack)
        fx.catalog("init")
        fx.publish("caller", CALLER)
        fx.publish("plain", PLAIN)
        fx.publish("two", TWO)
        fx.publish("agent", AGENT)
        fx.publish("bound", BOUND, "--param", "p=alpha")
        help_and_dispatch(fx)
        unsupported_and_conflicts(fx)
        standalone_and_durable(fx)
        catalog_variables(fx)
        calls(fx)
    print(f"direct run {label}: acceptance passed with {fx.run_id} run IDs and {len(fx.starts())} fixture starts")


def main(argv):
    if not __debug__:
        raise RuntimeError("Assertions are required")
    if len(argv) != 4:
        raise SystemExit(__doc__)
    scratch, debug, speed = (Path(a).resolve(strict=True) if a else "" for a in argv[1:])
    assert debug != speed, "the debug and speed binaries must differ"
    for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
        verify(label, binary, scratch)


if __name__ == "__main__":
    main(sys.argv)
