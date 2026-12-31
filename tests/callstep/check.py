"""Real `noko call-step` acceptance on the checked and optimized executables.

Usage: python3 -B tests/callstep/check.py SCRATCH DEBUG_BINARY SPEED_BINARY

SCRATCH is a private directory the caller owns and removes. Workflows enter
through the real catalog CLI. The only agent is the offline fixture.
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
sys.path.insert(0, str(ROOT / "tests"))
from call_inputs.cases import verify as verify_call_inputs  # noqa: E402

ZERO_AUTHORITY_KEY = "%032x"


def literal(node, text):
    return {"id": node, "kind": "literal", "text": text}


def local(source, destination, **extra):
    return {"fromStepId": source, "target": {"kind": "local", "toStepId": destination, **extra}}


def workflow(ident, nodes, steps, transitions, **extra):
    document = {"format": "noko-plan-1", "id": ident, "entryStepId": "a", "nodes": nodes,
                "steps": steps, "transitions": transitions, **extra}
    return json.dumps(document, separators=(",", ":")).encode()


def step(ident, node, **extra):
    return {"id": ident, "nodeId": node, **extra}


CALLS = workflow(
    "calls",
    [literal("seed", "SENTINEL-ENTRY"), {"id": "echo", "kind": "pass"}, {"id": "stop", "kind": "fail"},
     literal("later", "SENTINEL-LATER")],
    [step("a", "seed"), step("b", "echo"), step("c", "echo"), step("d", "stop"), step("e", "later")],
    [local("a", "b"), local("b", "c", equals="SENTINEL-ENTRY"), local("b", "d", otherwise=True), local("c", "e")])
BOUND = workflow("bound", [literal("n", {"param": "p"})], [step("a", "n")], [],
                 parameters=[{"name": "p", "type": "text"}])
NEEDS = workflow("needs", [literal("n", "x")], [step("a", "n")], [], requires=["db"])
AGENT = workflow(
    "agent", [literal("seed", "SENTINEL-ENTRY"), {"id": "ask", "kind": "agent"}],
    [step("a", "seed"), step("q", "ask", input={"kind": "prefix", "value": "ASK:"})], [local("a", "q")])
REVIEWER = {"id": "ask", "kind": "agent", "role": "reviewer"}
REVIEW = workflow("review", [literal("seed", "SENTINEL-ENTRY"), REVIEWER], [step("a", "seed"), step("q", "ask")],
                  [local("a", "q")])
# A plan may only enter on a literal or fail node, so the catalog must refuse this one.
REVIEW_ENTRY = workflow("reviewfirst", [REVIEWER], [step("a", "ask")], [])
FAN = workflow(
    "fan", [literal("seed", "go"), {"id": "p", "kind": "pass"}], [step("a", "seed"), step("w", "p"), step("j", "p")],
    [{"fromStepId": "a", "target": {"kind": "fanout", "targetStepId": "w", "joinStepId": "j",
                                    "fanoutDecl": {"items": ["x"], "concurrency": 1}}}])


class Fixture:
    def __init__(self, binary, job, stack):
        self.binary, self.job, self.requests, self.run_id = binary, job, 0, 0
        job.chmod(0o700)
        for name in ("config", "store", "project", "cwd", "home", "tmp", "receipts", "record", "work", "agent-home"):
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
        models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser=fixture-call\n")
        models.chmod(0o600)
        self.claude = job / "claude"
        command = [sys.executable, "-IB", str(HERE / "fake_claude.py"), str(job / "record")]
        self.claude.write_text("#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n')
        self.claude.chmod(0o700)
        self.heads = {}

    def process(self, argv, **kw):
        return subprocess.run([self.binary, *argv], cwd=self.job / "cwd", env=self.env, pass_fds=self.fds,
                              capture_output=True, timeout=60, **kw)

    def catalog(self, *args):
        done = self.process(["workflow", "catalog", *args])
        assert done.returncode == 0, (args, done.returncode, done.stderr)
        return done.stdout

    def change(self, verb, *args):
        self.requests += 1
        out = self.catalog(verb, *args, "--request", ZERO_AUTHORITY_KEY % self.requests, "--reason", "callstep")
        return json.loads(out)["snapshots"][0]

    def write(self, name, data):
        path = self.job / "project" / name
        path.write_bytes(data)
        path.chmod(0o600)
        return name

    def publish(self, name, source, *inputs):
        self.write(name + ".json", source)
        self.heads[name] = self.change("import", name, name + ".json", *inputs)

    def next_run(self):
        self.run_id += 1
        return str(self.run_id)

    def argv(self, name, step_id, *extra, run=None, timeout="20000", steps="4", expected=None, store=None):
        return ["call-step", name, step_id, "--expected", expected or self.heads[name],
                "--store", str(store or self.job / "receipts"), "--run-id", run or self.next_run(),
                "--timeout-ms", timeout, "--max-steps", steps, *extra]

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.job / "work"),
                "--home", str(self.job / "agent-home")]

    def starts(self):
        ledger = self.job / "record" / "ledger"
        return [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []

    def rows(self):
        database = self.job / "receipts" / "callstep-v1.sqlite"
        if not database.exists():
            return []
        with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
            return db.execute("SELECT run_id, phase, status, issues, output FROM receipts ORDER BY run_id").fetchall()

    def row(self, run):
        # Rows sort by run ID, and an explicit high ID from another phase sorts last.
        found = [r for r in self.rows() if r[0] == int(run)]
        assert len(found) == 1, (run, found)
        return found[0]

    def catalog_state(self):
        state = {name: self.catalog("versions", name) for name in self.heads}
        # Export compiles without bindings, so only the plain source is compared.
        if "calls" in self.heads:
            state["source"] = self.catalog("export", "calls")
        return state

    def completes(self, argv, output):
        run = argv[argv.index("--run-id") + 1]
        done = self.process(argv)
        want = json.dumps({"output": output, "sessionId": run, "status": "completed"}, ensure_ascii=False,
                          separators=(",", ":")).encode() + b"\n"
        assert (done.returncode, done.stdout, done.stderr) == (0, want, b""), (argv, done.returncode, done.stdout, done.stderr)
        row = [r for r in self.rows() if r[0] == int(run)]
        assert row == [(int(run), 3, 1, 1, output.encode())], row

    def refused(self, argv, code, category):
        before = (self.rows(), len(self.starts()), self.catalog_state())
        done = self.process(argv)
        assert done.returncode == code and done.stdout == b"", (argv, done.returncode, done.stdout, done.stderr)
        assert done.stderr.startswith(("noko: call-step " + category).encode()), (argv, done.stderr)
        assert b"SENTINEL" not in done.stderr and str(self.job).encode() not in done.stderr, done.stderr
        assert (self.rows(), len(self.starts()), self.catalog_state()) == before, ("refusal had an effect", argv)


def success_and_inputs(fx):
    before = fx.catalog_state()
    # A non-entry step runs alone: no seed, no branch, no later step.
    text = 'hello\n"q" é'
    fx.completes(fx.argv("calls", "b", "--message-json", json.dumps(text)), text)
    nested = '{"z":[1,true,null],"a":{"y":"2","b":"1"}}'
    canonical = '{"a":{"b":"1","y":"2"},"z":[1,true,null]}'
    fx.write("message.json", nested.encode())
    fx.write("variables.json", ('{"message":' + nested + "}").encode())
    for extra in (["--message-json", nested], ["--message-json=@message.json"], ["--message-file", "message.json"],
                  ["--variables", '{"message":' + nested + "}"], ["--variables", "@variables.json"],
                  ["--variables", '{"message":"replaced"}', "--message-json", nested]):
        fx.completes(fx.argv("calls", "c", *extra), canonical)
    fx.completes(fx.argv("calls", "b"), "")
    fx.completes(fx.argv("calls", "a", "--message-json", '"ignored"'), "SENTINEL-ENTRY")
    fx.completes(fx.argv("calls", "e", steps="256"), "SENTINEL-LATER")
    fx.completes(fx.argv("bound", "a", "--variables", '{"p":"alpha"}'), "alpha")
    fx.completes(fx.argv("needs", "a", "--allow-dependency", "db"), "x")

    run = fx.next_run()
    failed = fx.process(fx.argv("calls", "d", run=run))
    want = ('{"output":null,"sessionId":"%s","status":"failed"}\n' % run).encode()
    assert (failed.returncode, failed.stdout, failed.stderr) == (1, want, b"noko: call-step step failed\n"), failed
    assert fx.row(run) == (int(run), 3, 2, 1, None), fx.row(run)
    assert fx.catalog_state() == before, "step calls changed the catalog"
    assert fx.starts() == []
    # The ordinary run still takes every original route.
    assert fx.catalog("run", "calls", "--expected", fx.heads["calls"]) == b"SENTINEL-LATER\n"


def refusals(fx):
    base = lambda *extra, **kw: fx.argv("calls", "b", *extra, **kw)
    # One reservation is final for every route.
    fx.completes(base(run="900"), "")
    for argv in (base(run="900"), fx.argv("calls", "c", run="900"), base("--message-json", '"other"', run="900")):
        fx.refused(argv, 1, "run ID already used")
    for extra in (["--mock-scenario", "m.json"], ["--prompt-variant", "short"], ["--prompt-variant", "missing"],
                  ["--resume-step-exec", "x"], ["--continue-session", "unknown"], ["--save-conversation"]):
        fx.refused(base(*extra), 2, "invalid input")
    for extra in (["--supervisor-mode"],
                  ["--workflow-definition-dir", "d"], ["--session-store", "d"], ["--artifact-root", "d"],
                  ["--output=json"], ["--sandbox", "x"], ["--container", "x"], ["--config", "x"], ["--env", "x"]):
        fx.refused(base(*extra), 2, "unsupported option")
    for selector in ("--resume-step-exec", "--continue-session"):
        fx.refused(base("--mock-scenario", "m", selector, "x"), 2, "conflicting options")
    fx.refused(base("--message-json", "1", "--message-file", "absent"), 2, "conflicting options")
    fx.refused(base(timeout="86399001"), 2, "value out of range")
    fx.refused(base(timeout="2147483648"), 2, "value out of range")
    fx.refused(base(steps="0"), 2, "value out of range")
    fx.refused(base(steps="257"), 2, "value out of range")
    for bad in ('{"message":1,"message":2}', '{"message":{"a":1,"a":2}}', "[]", "{", '{"p":1}', "@../outside", "@absent"):
        fx.refused(base("--variables", bad), 2, "invalid input")
    os.symlink("message.json", fx.job / "project" / "link.json")
    os.mkfifo(fx.job / "project" / "pipe", 0o600)
    fx.write("large.json", b'"' + b"a" * (1 << 20) + b'"')
    fx.write("over.json", b'"' + b"a" * 4097 + b'"')
    for name in ("link.json", "pipe", "large.json", "over.json"):
        fx.refused(base("--message-file", name), 2, "invalid input")
    fx.completes(base("--message-json", json.dumps("a" * 4096)), "a" * 4096)

    fx.refused(fx.argv("calls", "zz"), 2, "invalid selection")
    fx.refused(fx.argv("calls", "echo"), 2, "invalid selection")
    fx.refused(fx.argv("bound", "a", expected=fx.heads["calls"]), 2, "invalid selection")
    fx.refused(fx.argv("calls", "b", expected=fx.heads["calls"] + "9"), 2, "invalid selection")
    fx.refused(fx.argv("bound", "a", "--variables", '{"p":"beta"}'), 2, "invalid selection")
    fx.refused(fx.argv("bound", "a"), 2, "invalid selection")
    fx.refused(fx.argv("bound", "a", "--variables", '{"p":"alpha","q":"1"}'), 2, "invalid selection")
    fx.refused(fx.argv("needs", "a"), 1, "denied")
    fx.refused(fx.argv("needs", "a", "--allow-dependency", "db", "--allow-dependency", "other"), 1, "denied")
    fx.refused(base(*fx.grant()), 2, "incomplete launch grant")
    fx.refused(base("--authorize-launch"), 2, "incomplete launch grant")
    fx.refused(fx.argv("fan", "w"), 2, "unsupported step")
    fx.refused(fx.argv("fan", "j"), 2, "unsupported step")
    # A source the catalog rejects never becomes a callable head.
    fx.write("broken.json", CALLS.replace(b'"calls"', b'"broken"').replace(b'"entryStepId":"a"', b'"entryStepId":"zz"'))
    rejected = fx.process(["workflow", "catalog", "import", "broken", "broken.json", "--request",
                           ZERO_AUTHORITY_KEY % 1000, "--reason", "callstep"])
    assert rejected.returncode != 0, rejected
    fx.refused(fx.argv("broken", "a", expected=fx.heads["calls"].replace("/calls/", "/broken/")), 2, "invalid selection")
    fx.write("reviewfirst.json", REVIEW_ENTRY)
    rejected = fx.process(["workflow", "catalog", "import", "reviewfirst", "reviewfirst.json", "--request",
                           ZERO_AUTHORITY_KEY % 1001, "--reason", "callstep"])
    assert (rejected.returncode, rejected.stdout, rejected.stderr) == (1, b"", b"Invalid_Input\n"), rejected
    fx.refused(fx.argv("reviewfirst", "a", *fx.grant(), expected=fx.heads["calls"].replace("/calls/", "/reviewfirst/")),
               2, "invalid selection")
    shared = fx.job / "shared"
    shared.mkdir()
    shared.chmod(0o755)
    fx.refused(base(store=shared), 1, "receipt store refused")


def lifecycle(fx):
    old = fx.heads["calls"]
    fx.write("calls2.json", CALLS.replace(b"SENTINEL-LATER", b"SENTINEL-NEXT!"))
    updated = fx.change("update", "calls", "calls2.json", "--expected", old)
    fx.heads["calls"] = updated
    fx.refused(fx.argv("calls", "b", expected=old), 2, "invalid selection")
    fx.completes(fx.argv("calls", "e"), "SENTINEL-NEXT!")
    deleted = fx.change("delete", "calls", "--expected", updated)
    head = fx.heads.pop("calls")
    fx.refused(fx.argv("calls", "b", expected=head), 2, "invalid selection")
    restored = fx.change("restore", "calls", old, "--expected", deleted)
    fx.heads["calls"] = restored
    fx.refused(fx.argv("calls", "b", expected=old), 2, "invalid selection")
    # No pin survived the calls above, so the owner can still change the head.
    fx.completes(fx.argv("calls", "e"), "SENTINEL-LATER")


def agent(fx):
    fx.refused(fx.argv("agent", "q"), 1, "denied")
    # An agent anywhere in the plan needs approval even when a literal is selected.
    fx.refused(fx.argv("agent", "a"), 1, "denied")
    # An explicit launch grant never admits reviewer work, selected directly or not.
    fx.refused(fx.argv("review", "q", *fx.grant()), 1, "denied")
    fx.refused(fx.argv("review", "a", *fx.grant()), 1, "denied")
    fx.completes(fx.argv("agent", "a", *fx.grant()), "SENTINEL-ENTRY")
    assert fx.starts() == []

    run = fx.next_run()
    fx.completes(fx.argv("agent", "q", "--message-json", '"hi"', *fx.grant(), run=run), "answer")
    assert [s.get("prompt") for s in fx.starts()] == ["ASK:hi"], fx.starts()
    fx.refused(fx.argv("agent", "q", "--message-json", '"hi"', *fx.grant(), run=run), 1, "run ID already used")
    assert b"ASK:" not in (fx.job / "receipts" / "callstep-v1.sqlite").read_bytes()

    # The model is fixed. A complete grant cannot override it from the command line
    # or from a workflow source, and neither attempt starts an agent.
    for override in (["--model", "other-model"], ["--model=other-model"]):
        fx.refused(fx.argv("agent", "q", *override, *fx.grant()), 2, "unknown option")
    # Flowplan admits no agent as the entry step, so a literal feeds it.
    routed = workflow("routed", [{"id": "l", "kind": "literal", "text": "x"},
                                 {"id": "ask", "kind": "agent", "model": "other-model"}],
                      [step("a", "l"), step("b", "ask")],
                      [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}])
    fx.write("routed.json", routed)
    rejected = fx.process(["workflow", "catalog", "import", "routed", "routed.json", "--request",
                           ZERO_AUTHORITY_KEY % 1001, "--reason", "callstep"])
    assert rejected.returncode != 0, rejected
    # Control: the same source without the model field imports, so the field caused the refusal.
    fx.write("unrouted.json", routed.replace(b'"routed"', b'"unrouted"').replace(b',"model":"other-model"', b""))
    fx.catalog("import", "unrouted", "unrouted.json", "--request", ZERO_AUTHORITY_KEY % 1002, "--reason", "callstep")
    unpublished = fx.heads["agent"].replace("/agent/", "/routed/")
    fx.refused(fx.argv("routed", "a", *fx.grant(), expected=unpublished), 2, "invalid selection")

    mode = fx.job / "record" / "mode"
    mode.write_text("fail")
    run = fx.next_run()
    done = fx.process(fx.argv("agent", "q", *fx.grant(), run=run))
    want = ('{"output":null,"sessionId":"%s","status":"failed"}\n' % run).encode()
    assert (done.returncode, done.stdout) == (1, want), done
    assert len(fx.starts()) == 2 and fx.row(run) == (int(run), 3, 2, 1, None)

    mode.write_text("hold")
    run = fx.next_run()
    done = fx.process(fx.argv("agent", "q", *fx.grant(), run=run, timeout="3000"))
    assert (done.returncode, done.stdout, done.stderr) == (124, b"", b"noko: call-step timed out\n"), done
    assert len(fx.starts()) == 3 and fx.row(run) == (int(run), 3, 4, 1, None)

    run = fx.next_run()
    argv = fx.argv("agent", "q", *fx.grant(), run=run)
    child = subprocess.Popen([fx.binary, *argv], cwd=fx.job / "cwd", env=fx.env, pass_fds=fx.fds,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 30
        while len(fx.starts()) < 4 and time.monotonic() < deadline and child.poll() is None:
            time.sleep(0.02)
        assert len(fx.starts()) == 4, "the fixture never started"
        # A concurrent caller cannot take the reserved run ID or launch again.
        fx.refused(argv, 1, "run ID already used")
        assert child.poll() is None, "the owner ended during the concurrent call"
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=30)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    assert (child.returncode, out, err) == (130, b"", b"noko: call-step cancelled\n"), (child.returncode, out, err)
    assert fx.row(run) == (int(run), 3, 3, 1, None), fx.row(run)
    # Every started fixture process has been joined and reaped.
    for entry in fx.starts():
        try:
            os.kill(entry["pid"], 0)
        except ProcessLookupError:
            continue
        raise AssertionError(("a child survived", entry["pid"]))
    mode.unlink()
    fx.refused(fx.argv("agent", "q", *fx.grant(), run=run), 1, "run ID already used")


def output_failure(fx):
    run = fx.next_run()
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        done = subprocess.run([fx.binary, *fx.argv("calls", "e", run=run)], cwd=fx.job / "cwd", env=fx.env,
                              pass_fds=fx.fds, stdout=write_end, stderr=subprocess.PIPE, timeout=60)
    finally:
        os.close(write_end)
    assert done.returncode == 1 and done.stderr == b"noko: call-step output failed\n", done
    fx.refused(fx.argv("calls", "e", run=run), 1, "run ID already used")


def verify(label, binary, scratch):
    job = Path(tempfile.mkdtemp(prefix=label + ".", dir=scratch))
    with ExitStack() as stack:
        fx = Fixture(str(binary), job, stack)
        help_done = fx.process(["call-step", "--help"])
        assert help_done.returncode == 0 and help_done.stdout.startswith(b"usage: noko call-step "), help_done
        fx.catalog("init")
        fx.publish("calls", CALLS)
        fx.publish("bound", BOUND, "--param", "p=alpha")
        fx.publish("needs", NEEDS, "--allow-dependency", "db")
        fx.publish("agent", AGENT)
        fx.publish("review", REVIEW)
        fx.publish("fan", FAN)
        success_and_inputs(fx)
        refusals(fx)
        lifecycle(fx)
        agent(fx)
        output_failure(fx)
        verify_call_inputs(fx)
    print(f"callstep {label}: acceptance passed with {fx.run_id} run IDs and {len(fx.starts())} fixture starts")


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
