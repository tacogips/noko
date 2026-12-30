"""Offline launch-value observations shared by the direct and GraphQL gates."""
import copy
import hashlib
import json
import os
import select
import struct
from contextlib import closing
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
VALUES = {"prefix": "BOUND:", "data": {"nest": [True, None, -7, {"snow": "雪\n"}], "active": False}}
PATCH = {"shared-agent": {"agentSandbox": "read-only"}}
PROJECTION = json.dumps(VALUES["data"], ensure_ascii=False, separators=(",", ":"), sort_keys=True)
PERMISSIONS = ["plan", "acceptEdits", "plan"]


def encoded(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def typed_workflow():
    return {
        "format": "noko-plan-1", "id": "launch-values", "entryStepId": "start",
        "parameters": [{"name": "prefix", "type": "text"}, {"name": "data", "type": "json"}],
        "nodes": [
            {"id": "seed", "kind": "literal", "text": "TRAP"},
            {"id": "trap-agent", "kind": "agent", "agentSandbox": "read-only"},
            {"id": "payload", "kind": "literal", "text": {"param": "data"}},
            {"id": "shared-agent", "kind": "agent", "agentSandbox": "workspace-write"},
            {"id": "sibling-agent", "kind": "agent", "agentSandbox": "workspace-write"},
        ],
        "steps": [
            {"id": "start", "nodeId": "seed"},
            {"id": "trap", "nodeId": "trap-agent"},
            {"id": "chosen", "nodeId": "payload"},
            {"id": "first", "nodeId": "shared-agent", "input": {"kind": "prefix", "value": {"param": "prefix"}}},
            {"id": "sibling", "nodeId": "sibling-agent"},
            {"id": "last", "nodeId": "shared-agent"},
        ],
        "transitions": [local(a, b) for a, b in zip(
            ["start", "trap", "chosen", "first", "sibling"], ["trap", "chosen", "first", "sibling", "last"])],
    }


def local(a, b):
    return {"fromStepId": a, "target": {"kind": "local", "toStepId": b}}


def pure_cycle():
    return {
        "format": "noko-plan-1", "id": "cycle", "entryStepId": "start", "maxIssues": 256,
        "nodes": [{"id": "seed", "kind": "literal", "text": "x"}, {"id": "p", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "again", "nodeId": "p"}],
        "transitions": [local("start", "again"), local("again", "start")],
    }


def wave(dynamic=False):
    return {
        "format": "noko-plan-2" if dynamic else "noko-plan-1", "id": "wave", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": '["left","right"]'},
                  {"id": "agent", "kind": "agent", "agentSandbox": "read-only"},
                  {"id": "join", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "worker", "nodeId": "agent"},
                  {"id": "done", "nodeId": "join"}],
        "transitions": [{"fromStepId": "start", "target": {
            "kind": "fanout", "targetStepId": "worker", "joinStepId": "done",
            "fanoutDecl": {"concurrency": 2, **({"itemsFrom": ""} if dynamic else {"items": ["left", "right"]})},
        }}],
    }


def launch_controls(variables=VALUES, patch=PATCH):
    return ["--entry-step", "chosen", "--variables", encoded(variables), "--node-patch", encoded(patch),
            "--max-concurrency", "1", "--default-timeout-ms", "10000", "--deadline-ms", "30000"]


def tree(root):
    return {p.relative_to(root).as_posix(): (p.lstat().st_mode,
            p.readlink() if p.is_symlink() else p.read_bytes() if p.is_file() else None)
            for p in root.rglob("*")}


class Case:
    def __init__(self, binary, scratch, source, rules=(), default=None):
        self.binary = Path(binary).resolve(strict=True)
        self.root = Path(tempfile.mkdtemp(prefix="launch-values.", dir=scratch)).resolve()
        self.home = self.root / "home"
        self.store = self.root / "store"
        self.launcher_home = self.root / "agent-home"
        self.scratch = self.root / "tmp"
        for directory in (self.home, self.store, self.launcher_home, self.scratch):
            directory.mkdir(mode=0o700)
        self.source = self.root / "source.json"
        self.source.write_text(encoded(source), encoding="utf-8")
        self.source.chmod(0o600)
        self.exe = self.root / "launcher"
        fixture = ROOT / "odin/flowrun/tests/claude_fixture.py"
        self.exe.write_text(f"#!{sys.executable}\n" + fixture.read_text())
        self.exe.chmod(0o700)
        self.script(rules, default)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin",
                    **{name: str(self.scratch) for name in ("TMPDIR", "TMP", "TEMP")}}

    def script(self, rules=(), default=None):
        (self.launcher_home / "script.json").write_text(encoded({
            "rules": list(rules), "default": default or {"action": "reply", "text": "offline reply"},
        }))

    def grant(self):
        return ["--authorize-launch", "--claude", self.exe, "--home", self.launcher_home, "--workdir", self.root]

    def base(self, run=1):
        return ["--store", self.store, "--run-id", str(run)]

    def args(self, controls, *, grant=False, run=1, absolute=False):
        return ["run", self.source if absolute else self.source.name, *self.base(run), *controls,
                *(self.grant() if grant else ())]

    def run(self, args, *, timeout=50, extra_env=None):
        return subprocess.run([str(self.binary), *map(str, args)], env=dict(self.env, **(extra_env or {})), cwd=self.root,
                              input=b"", capture_output=True, timeout=timeout)

    def status(self, run=1, verb="status"):
        out = self.run(["workflow", verb, *self.base(run)])
        assert out.returncode == 0, (verb, out)
        return json.loads(out.stdout)

    def launches(self):
        log = self.launcher_home / "launches.log"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.is_file() else []

    def host(self, run=1):
        return self.store / f"h-{run:016x}"


def permission(row):
    return row["argv"][row["argv"].index("--permission-mode") + 1]


def dispatch_observations(case, observation="launch", *, source=None):
    starts = case.launches()
    assert [row["prompt"] for row in starts] == ["BOUND:" + PROJECTION, "offline reply", "offline reply"], (
        observation, "entry and typed payload", [row["prompt"] for row in starts])
    assert [permission(row) for row in starts] == PERMISSIONS, (observation, "node-scoped sandbox", starts)
    state = case.status()
    assert state["terminal"]["cause"] == "succeeded" and state["used"] == "4", (observation, state)
    assert state["receipts"][0]["key"][:2] == ["1", "2"], (
        observation, "first issued ticket uses chosen", state["receipts"][0])
    authored = case.source.read_bytes() if source is None else source
    assert case.host().joinpath("source").read_bytes() == authored
    assert state["planRevision"] == hashlib.sha256(authored).hexdigest()
    return state


def assert_denied(case, controls, grant=True):
    before = tree(case.root)
    out = case.run(case.args(controls, grant=grant))
    assert out.returncode != 0 and out.stdout == b"" and tree(case.root) == before, (controls, out)


def tamper_reopen(case):
    host = case.host()
    record = host / "launch-values"
    original = record.read_bytes()
    # Each framed numeric field, plus the entry, patch, value and executable
    # commitment, must independently fail canonical hydration or the saved pin.
    single_field_changes = []
    for offset in (8, *(40 + 8 * i + 7 for i in range(9))):
        data = bytearray(original)
        data[offset] ^= 1
        single_field_changes.append(bytes(data))
    for broken in (original[:-1], original + b"\0", b"NKOLVAL9" + original[8:],
                   original.replace(b"BOUND:", b"OTHER:"), original.replace(b"chosen", b"absent"),
                   original.replace(b"shared-agent", b"sibling-agent"), *single_field_changes, None):
        if broken is None:
            record.unlink()
        else:
            record.write_bytes(broken)
        before = tree(case.root)
        out = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert out.returncode != 0 and tree(case.root) == before, ("record tampering", broken, out)
        if not record.exists():
            record.touch(mode=0o600)
        record.write_bytes(original)
    for p in (host / "source", host / "instance", host / "identity", *case.store.glob("w-*-*")):
        if not p.exists():
            continue
        name = p.name
        normal = p.read_bytes()
        p.write_bytes(bytes([normal[0] ^ 1]) + normal[1:])
        before = tree(case.root)
        out = case.run(["workflow", "status", *case.base()])
        assert out.returncode != 0 and tree(case.root) == before, (name, out)
        p.write_bytes(normal)
    identity = host / "identity"
    if identity.exists():
        saved = identity.read_bytes()
        identity.unlink()
        before = tree(case.root)
        out = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert out.returncode != 0 and tree(case.root) == before, ("missing typed identity", out)
        identity.touch(mode=0o600)
        identity.write_bytes(saved)
    record.chmod(0o644)
    before = tree(case.root)
    out = case.run(["workflow", "status", *case.base()])
    assert out.returncode != 0 and tree(case.root) == before, ("foreign mode", out)
    record.chmod(0o600)


def direct_cases(binary, scratch, *, short=False):
    case = Case(binary, scratch, typed_workflow())
    out = case.run(case.args(launch_controls(), grant=True))
    assert out.returncode == 0, out
    state = dispatch_observations(case)
    if short:
        return case, state

    reordered = {"data": dict(reversed(list(VALUES["data"].items()))), "prefix": VALUES["prefix"]}
    same = Case(binary, scratch, typed_workflow())
    out = same.run(same.args(launch_controls(reordered), grant=True))
    assert out.returncode == 0 and dispatch_observations(same)["planInstance"] == state["planInstance"], out

    different = copy.deepcopy(VALUES)
    different["data"]["nest"][0] = "true"
    changed = Case(binary, scratch, typed_workflow())
    out = changed.run(changed.args(launch_controls(different), grant=True))
    assert out.returncode == 0 and changed.status()["planInstance"] != state["planInstance"], ("typed leaf", out)
    assert changed.launches()[0]["prompt"] == "BOUND:" + PROJECTION.replace("[true,", '["true",', 1)

    default = Case(binary, scratch, typed_workflow())
    out = default.run(default.args(launch_controls()[2:], grant=True))
    assert out.returncode == 0 and [row["prompt"] for row in default.launches()][0] == "TRAP", ("authored entry", out)

    precedence = Case(binary, scratch, typed_workflow())
    (precedence.root / "vars.json").write_text(encoded({"prefix": "file", "data": VALUES["data"]}))
    controls = ["--entry-step", "chosen", "--variables", '{"prefix":"inline"}', "--variables-file", "vars.json",
                "--var", "prefix=BOUND:", "--node-patch", encoded(PATCH)]
    # The resolver of the existing variables file route uses the local project.
    out = precedence.run(precedence.args(controls, grant=True))
    assert out.returncode == 0 and dispatch_observations(precedence)["used"] == "4", ("source precedence", out)

    for flag, value in [
        ("--entry-step", "unknown"), ("--entry-step", "first"),
        ("--variables", '{"prefix":"x"}'),
        ("--variables", '{"prefix":false,"data":{}}'),
        ("--variables", '{"prefix":"x","data":{"a":[{"x":1,"\\u0078":2}]}}'),
        ("--variables", '{"prefix":"x","data":9223372036854775808}'),
        ("--variables", '{"prefix":"x","data":1e0}'),
        ("--node-patch", '{"unknown":{}}'),
        ("--node-patch", '{"shared-agent":{"prompt":"bad"}}'),
        ("--node-patch", '{"shared-agent":{"agentSandbox":null}}'),
        ("--node-patch", '{"shared-agent":{"agentSandbox":"danger-full-access"}}'),
        ("--node-patch", '{"trap-agent":{"agentSandbox":"workspace-write"}}'),
        ("--node-patch", '{"shared-agent":{"executionBackend":"unbound"}}'),
        ("--max-concurrency", "3"), ("--max-loop-iterations", "4294967296"),
        ("--default-timeout-ms", "0"),
    ]:
        denied = Case(binary, scratch, typed_workflow())
        controls = launch_controls()
        if flag in controls:
            controls[controls.index(flag) + 1] = value
        else:
            controls.extend([flag, value])
        assert_denied(denied, controls)
    nested = wave()
    nested["steps"] += [{"id": "child", "nodeId": "agent"}, {"id": "child-join", "nodeId": "join"}]
    nested["transitions"].append({"fromStepId": "worker", "target": {
        "kind": "fanout", "targetStepId": "child", "joinStepId": "child-join",
        "fanoutDecl": {"items": ["x", "y"], "concurrency": 2},
    }})
    assert_denied(Case(binary, scratch, nested), ["--max-concurrency", "1"])

    conflict = Case(binary, scratch, pure_cycle())
    assert_denied(conflict, ["--disable-default-loop-guard", "--max-steps", "3"], grant=False)
    assert_denied(conflict, ["--disable-default-loop-guard", "--max-loop-iterations", "2"], grant=False)

    for switches, used in [
        (["--max-loop-iterations", "2"], 4),
        (["--max-loop-iterations", "2", "--max-steps", "3"], 3),
        (["--disable-default-loop-guard", "--deadline-ms", "1200000"], 256),
    ]:
        cycle = Case(binary, scratch, pure_cycle())
        out = cycle.run(cycle.args(switches), timeout=500 if used == 256 else 50)
        assert out.returncode != 0 and out.stdout, ("loop limit", out)
        ended = json.loads(out.stdout)
        assert ended["terminal"]["cause"] == "step_limit" and int(ended["used"]) == used, ("loop limit", ended)
        assert not cycle.launches()
    tamper_reopen(case)
    return case, state


def wait_for(paths, child):
    end = time.monotonic() + 20
    directory = os.open(paths[0].parent, os.O_RDONLY)
    try:
        with closing(select.kqueue()) as events:
            watch = select.kevent(directory, filter=select.KQ_FILTER_VNODE,
                                  flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=select.KQ_NOTE_WRITE)
            events.control([watch], 0, 0)
            while not all(path.exists() for path in paths):
                remain = end - time.monotonic()
                assert child.poll() is None and remain > 0, ("fixture barrier", paths, child.poll())
                events.control(None, 1, min(0.5, remain))
    finally:
        os.close(directory)


def width_cases(binary, scratch):
    for dynamic in (False, True):
        for limit in (1, 2):
            # Runtime item encoding can include JSON string quotes. The two
            # exact forms name the same fixture barriers.
            rules = [{"prompt": prompt, "action": "gate", "key": item, "text": item.upper()}
                     for item in ("left", "right") for prompt in (item, encoded(item))]
            case = Case(binary, scratch, wave(dynamic), rules, {"action": "exit", "code": 95})
            command = [str(binary), *map(str, case.args(["--max-concurrency", str(limit)], grant=True))]
            home = case.launcher_home
            with subprocess.Popen(command, env=case.env, cwd=case.root, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                try:
                    left, right = home / "launch-left", home / "launch-right"
                    wait_for([left, right] if limit == 2 else [left], child)
                    if limit == 1:
                        assert not right.exists(), ("width one", dynamic)
                        # Read the selected journal while the first worker owns
                        # its barrier. A wave cannot reserve this item early.
                        journal = (case.store / "0000000000000001" / "journal").read_bytes()
                        assert journal and len(case.launches()) == 1, ("width one starts", dynamic)
                        (home / "release-left").touch()
                        wait_for([right], child)
                    else:
                        # Settle the second item first. Ordered join must still
                        # publish left then right.
                        assert len(case.launches()) == 2, ("width two overlap", dynamic)
                    (home / "release-right").touch()
                    (home / "release-left").touch()
                    stdout, stderr = child.communicate(timeout=30)
                    assert child.returncode == 0, ("width", dynamic, limit, stdout, stderr)
                finally:
                    (home / "release-left").touch()
                    (home / "release-right").touch()
                    if child.poll() is None:
                        child.terminate()
                        child.communicate(timeout=15)
            result = json.loads(stdout)
            expected = b'["LEFT","RIGHT"]'
            assert result["terminal"]["sink"]["hash"] == hashlib.sha256(expected).hexdigest(), (
                "ordered join", dynamic, limit, result)


def timeout_cases(binary, scratch, *, first_only=False):
    source = typed_workflow()
    rules = [{"prompt": "BOUND:" + PROJECTION, "action": "stall", "key": "slow"}]
    scenarios = ((0, 800, 20000), (800, 20000, 30000), (0, 20000, 1600))
    for explicit, default, root in (scenarios[:1] if first_only else scenarios):
        workflow = copy.deepcopy(source)
        if explicit:
            workflow["steps"][3]["timeoutMs"] = explicit
        case = Case(binary, scratch, workflow, rules)
        controls = launch_controls()
        controls[controls.index("--default-timeout-ms") + 1] = str(default)
        controls[controls.index("--deadline-ms") + 1] = str(root)
        began = time.monotonic()
        out = case.run(case.args(controls, grant=True))
        elapsed = time.monotonic() - began
        cap = min(explicit or default, root)
        assert out.stdout and elapsed < cap / 1000 + 7, ("step timeout", out, elapsed)
        state = json.loads(out.stdout)
        terminal = state["terminal"]
        assert len(case.launches()) == 1 and state["used"] == "2", ("timeout evidence", state)
        if root == cap:
            assert out.returncode == 124 and terminal["cause"] == "timeout", ("root timeout", state)
        else:
            # Claude reports no terminal result after its interrupted turn.
            # Reaping proves cleanup, while the journal preserves uncertainty.
            assert out.returncode == 1 and terminal["cause"] == "ambiguous" and terminal["uncertain"], (
                "step timeout preserves uncertainty", state)
            assert elapsed < root / 1000
        assert (case.launcher_home / "terminated-slow").exists(), ("timed worker joined", state)


def wait_stopped(child):
    """Wait for the owned driver's SIGSTOP handshake."""
    end = time.monotonic() + 25
    while time.monotonic() < end:
        pid, status = os.waitpid(child.pid, os.WNOHANG | os.WUNTRACED)
        if pid:
            if os.WIFSTOPPED(status):
                return
            child.returncode = os.waitstatus_to_exitcode(status)
            raise AssertionError(("driver exited before pause", child.returncode, child.stderr.read()))
        time.sleep(0.01)
    raise AssertionError("driver missed its pause")


def stale_fences(driver, scratch):
    import signal

    for cut, initialized in (("effective_prelock", False), ("observed", True)):
        case = Case(driver, scratch, typed_workflow())
        if initialized:
            out = case.run(case.args(launch_controls(), grant=True, run=2))
            assert out.returncode == 0, out
        command = [str(driver), *map(str, case.args(launch_controls(), grant=True))]
        env = dict(case.env, RH_CUT_PAUSE=cut)
        with subprocess.Popen(command, cwd=case.root, env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                wait_stopped(child)
                case.source.write_bytes(case.source.read_bytes() + b" ")
                before = tree(case.root)
                child.send_signal(signal.SIGCONT)
                stdout, stderr = child.communicate(timeout=30)
                assert child.returncode != 0 and not stdout and tree(case.root) == before, (
                    "stale source fence", cut, stdout, stderr)
                assert (case.store / "owner.lock").exists() == initialized, cut
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=15)


def recover_cases(driver, scratch):
    for cut, starts in (("effective_published", 0), ("effective_agent_receipt", 1)):
        case = Case(driver, scratch, typed_workflow())
        crashed = case.run(case.args(launch_controls(), grant=True), extra_env={"RH_CUT_EXIT": cut})
        assert crashed.returncode == 42 and len(case.launches()) == starts, ("recovery cut", cut, crashed)
        pin = (case.host() / "instance").read_bytes()
        frozen = (case.host() / "launch-values").read_bytes()
        source = case.source.read_bytes()
        # A fresh process sees different current source defaults and still
        # resumes the published snapshot and its bound values.
        revised = typed_workflow()
        revised["parameters"][0]["default"] = "WRONG-PREFIX:"
        case.source.write_text(encoded(revised))
        if starts == 0:
            initial = (case.store / "0000000000000001" / "journal").read_bytes()
            assert len(initial) == 224, ("publication before issue", len(initial))
        wrong_grant = case.exe.read_bytes()
        case.exe.write_bytes(wrong_grant + b"\n")
        before = tree(case.root)
        refused = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert refused.returncode != 0 and tree(case.root) == before, ("changed executable", refused)
        case.exe.write_bytes(wrong_grant)
        resumed = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert resumed.returncode == 0, ("rehydrated resume", cut, resumed)
        after = dispatch_observations(case, cut, source=source)
        assert after["planInstance"] == pin.hex()
        assert (case.host() / "launch-values").read_bytes() == frozen
        before = tree(case.root)
        again = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert again.returncode == 0 and tree(case.root) == before, ("completed recovery is idempotent", again)
        # Terminal resume must check the supplied grant before its early return.
        case.exe.write_bytes(wrong_grant + b"\n")
        before = tree(case.root)
        refused = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert (refused.returncode != 0 and b"denied" in refused.stderr and
                tree(case.root) == before), ("completed recovery refused a changed grant", refused)
        case.exe.write_bytes(wrong_grant)

        # A canonical zero-input media manifest cannot accompany effective
        # launch values. Keep the effective record and journal byte-identical.
        media_dir = case.host() / "media-inputs"
        media_dir.mkdir(mode=0o700)
        manifest = media_dir / "manifest"
        manifest.touch(mode=0o600)
        root = case.store.stat()
        owner = hashlib.sha256(b"noko-media-owner-1" + struct.pack("<Q", os.geteuid())).digest()
        configuration = hashlib.sha256(b"fixture configuration").digest()
        manifest.write_bytes(b"NOKOMED1" + struct.pack("<QQQ", root.st_dev, root.st_ino, 1) +
                             owner + hashlib.sha256(source).digest() + pin + configuration + b"\0")
        before = tree(case.root)
        refused = case.run(["workflow", "resume", *case.base(), *case.grant()])
        assert (refused.returncode != 0 and b"corrupt_validate" in refused.stdout + refused.stderr and
                tree(case.root) == before), ("effective and media records coexist", refused)
        manifest.unlink()
        media_dir.rmdir()


def expiry_before_issue(driver, scratch):
    case = Case(driver, scratch, typed_workflow())
    opts = launch_controls()
    opts[opts.index("--deadline-ms") + 1] = "2000"
    elapsed = {"RH_CLOCK": "2000,2000,1,0", "RH_STORE": str(case.store), "RH_RUN_ID": "1"}
    out = case.run(case.args(opts, grant=True), extra_env=elapsed)
    assert out.returncode == 124 and not case.launches(), ("expired before any start", out)
    state = json.loads(out.stdout)
    assert state["used"] == "0" and state["terminal"]["cause"] == "timeout", ("expired before issue", state)


def independent_step_clocks(binary, scratch):
    rules = [
        {"prompt": "BOUND:" + PROJECTION, "action": "gate", "key": "one", "text": "for sibling"},
        {"prompt": "for sibling", "action": "gate", "key": "two", "text": "for last"},
    ]
    case = Case(binary, scratch, typed_workflow(), rules)
    options = launch_controls()
    options[options.index("--default-timeout-ms") + 1] = "1600"
    command = [str(binary), *map(str, case.args(options, grant=True))]
    home = case.launcher_home
    with subprocess.Popen(command, cwd=case.root, env=case.env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            for key in ("one", "two"):
                wait_for([home / ("launch-" + key)], child)
                time.sleep(0.9)  # intentional dwell of one already-started effect
                (home / ("release-" + key)).touch()
            stdout, stderr = child.communicate(timeout=30)
            assert child.returncode == 0 and len(case.launches()) == 3, (
                "independent step clocks", stdout, stderr)
        finally:
            for key in ("one", "two"):
                (home / ("release-" + key)).touch()
            if child.poll() is None:
                child.terminate()
                child.communicate(timeout=15)


def pins_for_controls(binary, scratch):
    source = {
        "format": "noko-plan-1", "id": "pins", "entryStepId": "start",
        "nodes": [{"id": "a", "kind": "literal", "text": "a"}, {"id": "b", "kind": "literal", "text": "b"}],
        "steps": [{"id": "start", "nodeId": "a"}, {"id": "alternate", "nodeId": "b"}],
        "transitions": [local("start", "alternate")],
    }
    rows = [
        [],
        ["--entry-step", "start"],
        ["--entry-step", "alternate"],
        ["--variables", "{}"],
        ["--node-patch", '{"a":{}}'],
        ["--max-concurrency", "1"],
        ["--max-concurrency", "2"],
        ["--max-loop-iterations", "5"],
        ["--max-steps", "5"],
        ["--disable-default-loop-guard"],
        ["--disable-default-loop-guard=false"],
        ["--default-timeout-ms", "2000"],
        ["--deadline-ms", "10000"],
    ]
    pins = {}
    for row in rows:
        case = Case(binary, scratch, source)
        # An explicit empty patch keeps the launch opted in with no additional
        # override. The row with one known node measures an empty inner patch.
        base = [] if "--node-patch" in row else ["--node-patch", "{}"]
        out = case.run(case.args([*base, *row]))
        assert out.returncode == 0, ("pin witness did not execute", row, out)
        pin = json.loads(out.stdout)["planInstance"]
        assert pin not in pins, ("pin component", row, pins.get(pin))
        pins[pin] = row
