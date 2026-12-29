"""Offline installed-action cases invoked by verify:single-node-execution."""
import contextlib
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import time

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("plugin_steps", ROOT / "tests/plugin_steps/check.py")
plugin_steps = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(plugin_steps)

PLUGIN = "demo"
ACTION = "send"
SELECTOR = "acme/reader"
EXECUTABLE = "bin/fixture-run"
UNSUPPORTED = b"INVALID_EXECUTION: unsupported execution request\n"
DENIED = b"INVALID_EXECUTION: plugin executable is denied by policy\n"
TIER = b"INVALID_EXECUTION: plugin executable exceeds maximum tier\n"
PROGRAM = r'''#!/bin/sh
set -eu
printf '%s\n' "$$" >> "$NOKO_PLUGIN_STATE_DIR/starts"
payload=$(cat)
if [ -e "$NOKO_PLUGIN_CONFIG_DIR/slow" ]; then
    /bin/sh -c '
        printf "%s %s\n" "$1" "$$" > "$NOKO_PLUGIN_STATE_DIR/pair"
        if [ -e "$NOKO_PLUGIN_CONFIG_DIR/hold" ]; then
            i=0
            while [ ! -e "$NOKO_PLUGIN_STATE_DIR/release" ] && [ "$i" -lt 400 ]; do
                sleep 0.05
                i=$((i+1))
            done
        else
            exec /bin/sleep 0.4
        fi
    ' worker "$$"
    printf late > "$NOKO_PLUGIN_STATE_DIR/late"
fi
printf '[%s,42,null]\n' "$payload"
'''


def json_bytes(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def manifest(backend, *, workflow=True):
    aliases = json.dumps([SELECTOR] if workflow else [])
    return (f'id = "{PLUGIN}"\nname = "Offline fixture"\nversion = "1.0.0"\n'
            f'[[actions]]\nname = "{ACTION}"\nexecutable = "{EXECUTABLE}"\n'
            f'workflow_ids = {aliases}\nsandbox = "{backend}"\ntimeout_seconds = 10\n').encode()


class Fixture:
    def __init__(self, binary, root, spelling, backend="auto"):
        self.binary, self.root, self.spelling = binary, root, spelling
        self.home, self.cwd, self.project, self.tmp, self.store, source = (
            root / leaf for leaf in ("home", "cwd", "project", "tmp", "runs", "source")
        )
        for path in (self.home, self.cwd, self.project, self.tmp, self.store, source, source / "bin"):
            path.mkdir(mode=0o700, parents=True)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp), "NOKO_STATE_DIR": str(self.store)}
        self.source = source
        plugin_steps.write(source / "noko-plugin.toml", manifest(backend), 0o600)
        plugin_steps.write(source / EXECUTABLE, PROGRAM.encode(), 0o700)
        self.install("user")
        self.registry = plugin_steps.store_of(self.home)
        self.index = self.registry / "registry.json"
        self.installed = Path(plugin_steps.records_of(self.registry)[0]["root_path"])
        self.state = self.registry / "state" / PLUGIN
        self.config = self.registry / "config" / PLUGIN

    def install(self, scope):
        done = self.run("node", "install", PLUGIN, "--source", str(self.source), "--scope", scope,
                        cwd=self.project if scope == "project" else self.cwd)
        assert done.returncode == 0, done

    @property
    def grant(self):
        return ["--plugins", str(self.project), "--authorize-launch"]

    def run(self, *args, stdout=subprocess.PIPE, cwd=None):
        return subprocess.run([self.binary, *args], stdout=stdout, stderr=subprocess.PIPE,
                              env=self.env, cwd=cwd or self.cwd, stdin=subprocess.DEVNULL, timeout=30)

    def tail(self, more=(), *, output=True):
        grant = [self.grant[2], *self.grant[:2]] if self.spelling == ["rrun"] else self.grant
        return [*self.spelling, SELECTOR, *grant, *more, *(["--output", "json"] if output else [])]

    def runs(self):
        return {int(p.name[2:], 16) for p in self.store.glob("h-*")}

    def one_new(self, before):
        added = self.runs() - before
        assert len(added) == 1, added
        identifier, = added
        return identifier

    def pids(self):
        path = self.state / "starts"
        return [int(v) for v in path.read_text().splitlines()] if path.exists() else []

    def no_scratch(self):
        return not list(self.tmp.iterdir()) and all(
            not list(self.root.rglob(pattern)) for pattern in ("plugin-run-*", "sandbox-run-*")
        )

    def saved(self, identifier):
        status = self.run("workflow", "status", "--store", str(self.store), "--run-id", str(identifier))
        result = self.run("session", "result", str(identifier), "--store", str(self.store))
        assert status.returncode == 0 and not status.stderr, status
        return json.loads(status.stdout), result

    def snapshot(self):
        return {p.relative_to(self.root): p.read_bytes()
                for tree in (self.registry, self.store, plugin_steps.store_of(self.project))
                for p in tree.rglob("*") if p.is_file() and not p.is_symlink()}

    def refuse(self, tail, expected):
        before = self.snapshot()
        runs, pids = self.runs(), self.pids()
        result = self.run(*tail)
        assert (result.returncode, result.stdout, result.stderr) == (2, b"", expected), result
        assert self.runs() == runs and self.pids() == pids and self.snapshot() == before and self.no_scratch()

    def succeeds(self, extra=(), variables='{"z":[1,true],"a":"test"}', *, output=True):
        before, starts = self.runs(), self.pids()
        want = [json.loads(variables), 42, None]
        done = self.run(*self.tail(["--variables", variables, *extra], output=output))
        assert done.returncode == 0 and done.stderr == b"", done
        identifier = self.one_new(before)
        view, result = self.saved(identifier)
        assert view["used"] == "2" and view["terminal"]["cause"] == "succeeded", view
        assert (result.returncode, result.stdout, result.stderr) == (0, json_bytes(want), b""), result
        projection = {"output": want, "sessionId": str(identifier), "status": "completed"} if output else want
        assert done.stdout == json_bytes(projection) + b"\n", done
        assert len(self.pids()) == len(starts) + 1 and self.no_scratch()

    @contextlib.contextmanager
    def registry_edit(self, edit):
        original = self.index.read_bytes()
        records = plugin_steps.records_of(self.registry)
        edit(records[0])
        plugin_steps.publish(self.registry, records)
        try:
            yield
        finally:
            plugin_steps.write(self.index, original, 0o600)

    @contextlib.contextmanager
    def changed(self, leaf, data, mode):
        file = self.installed / leaf
        original = file.read_bytes()
        plugin_steps.write(file, data, mode)
        try:
            yield
        finally:
            plugin_steps.write(file, original, mode)


def policy_cases(fixture):
    f = fixture
    allow = ["--sandbox-allow-plugin-bin", EXECUTABLE]
    deny = ["--sandbox-deny-plugin-bin", EXECUTABLE]
    f.succeeds([*allow, "--sandbox", "auto"])
    f.succeeds([*allow, "--sandbox", "seatbelt", "--sandbox-plugin-max-tier", "admin"], output=False)
    for flags in (deny, [*deny, *allow, *deny], [*allow, *deny, *allow],
                  [*allow, *deny, "--sandbox-plugin-max-tier", "read"],
                  ["--sandbox-allow-plugin-bin", ACTION], ["--sandbox-allow-plugin-bin", "fixture-run"],
                  ["--sandbox-allow-plugin-bin", EXECUTABLE.upper()]):
        f.refuse(f.tail(flags), DENIED)
    for tier in ("read", "write"):
        f.refuse(f.tail([*allow, "--sandbox-plugin-max-tier", tier]), TIER)
    for flags in (["--sandbox", "bubblewrap"], ["--config", '{"a":1}'], ["--env", '{"A":"x"}'],
                  ["--mock-scenario", "offline"]):
        f.refuse(f.tail(flags), UNSUPPORTED)
    for tail in ([SELECTOR, *allow], [SELECTOR, *f.grant[:2]], [SELECTOR, f.grant[2]],
                 [SELECTOR, "--plugins", "relative", f.grant[2]],
                 [str(f.source / EXECUTABLE), *f.grant], [ACTION, *f.grant], ["pass", *f.grant],
                 ["noko/json-compose", *f.grant], ["noko/array-gather", *f.grant]):
        f.refuse([*f.spelling, *tail], UNSUPPORTED)
    with f.registry_edit(lambda record: record.update(trust_tier=None)):
        f.refuse(f.tail(["--sandbox-plugin-max-tier", "admin"]), UNSUPPORTED)
    with f.registry_edit(lambda record: record.update(enabled=False)):
        f.refuse(f.tail(), UNSUPPORTED)
    with f.changed(EXECUTABLE, PROGRAM.encode() + b"# changed\n", 0o700):
        f.refuse(f.tail(), UNSUPPORTED)
    for data in (manifest("bubblewrap"), manifest("auto", workflow=False)):
        with f.changed("noko-plugin.toml", data, 0o600):
            with f.registry_edit(lambda record: record.update(manifest_digest=hashlib.sha256(data).hexdigest())):
                f.refuse(f.tail(), UNSUPPORTED)
    f.install("project")
    f.refuse(f.tail(), UNSUPPORTED)
    index = plugin_steps.store_of(f.project) / "registry.json"
    plugin_steps.publish(index.parent, [])
    f.succeeds(allow)

    # Lost stdout is an error following one real action and one durable claim.
    read_end, write_end = os.pipe()
    os.close(read_end)
    before, starts = f.runs(), f.pids()
    try:
        result = f.run(*f.tail(), stdout=write_end)
    finally:
        os.close(write_end)
    assert (result.returncode, result.stderr) == (1, b"writing the result failed\n"), result
    _, saved = f.saved(f.one_new(before))
    assert saved.stdout == b"[{},42,null]" and f.pids()[:-1] == starts and f.no_scratch()


def stop_cases(f):
    f.succeeds()

    (f.config / "slow").touch()
    f.succeeds()
    late = f.state / "late"
    late.unlink()
    pair = f.state / "pair"
    pair.unlink()
    # Hold the child until timeout, with room for both shells to start and
    # report their PIDs on a loaded host. The receipt and reaping assertions
    # below still require the deadline to stop a live action.
    (f.config / "hold").touch()
    before, original = f.runs(), f.pids()
    started = time.monotonic()
    timed = f.run(*f.tail(["--sandbox-options", '{"timeoutMs":1500}']))
    elapsed = time.monotonic() - started
    assert timed.returncode == 1 and elapsed < 8, (timed, elapsed)
    identifier = f.one_new(before)
    status, saved = f.saved(identifier)
    assert timed.stdout == json_bytes({"output": None, "sessionId": str(identifier), "status": "failed"}) + b"\n", timed
    assert status["stepFailures"][0]["result"]["reason"] == "timeout" and not saved.stdout, status
    new = f.pids()
    timed_pids = plugin_steps.written_pids(pair, 2)
    assert timed_pids and new[:-1] == original and timed_pids[0] == new[-1]
    assert not plugin_steps.cs.left_alive(timed_pids, 3)
    assert not late.exists() and f.no_scratch()

    for lose_owner in (False, True):
        pair.unlink()
        before, starts = f.runs(), f.pids()
        child = subprocess.Popen([f.binary, *f.tail()], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 stdin=subprocess.DEVNULL, env=f.env, cwd=f.cwd)
        pids = []
        with plugin_steps.owned_plugin(child, pids, 2, f.state / "release", "standalone children were reaped"):
            end = time.monotonic() + 8
            while child.poll() is None and time.monotonic() < end:
                observed = plugin_steps.written_pids(pair, 2)
                if observed:
                    assert plugin_steps.below(child.pid, observed), observed
                    pids.extend(observed)
                    break
                time.sleep(0.01)
            new = f.pids()
            assert pids and new[:-1] == starts and pids[0] == new[-1], new
            identifier = f.one_new(before)
            child.send_signal(signal.SIGKILL if lose_owner else signal.SIGTERM)
            stdout, stderr = child.communicate(timeout=8)
            assert child.returncode == (-signal.SIGKILL if lose_owner else 1), (stdout, stderr)
        assert not plugin_steps.cs.failures, plugin_steps.cs.failures
        assert not late.exists() and f.pids() == new
        if not lose_owner:
            status, saved = f.saved(identifier)
            assert status["terminal"]["cause"] == "cancelled" and not saved.stdout, status
            assert stdout == json_bytes({"output": None, "sessionId": str(identifier), "status": "cancelled"}) + b"\n"
            assert f.no_scratch()
            continue

        assert not stdout
        assert not plugin_steps.no_run_folders(f)
        args = ["workflow", "resume", "--store", str(f.store), "--run-id", str(identifier)]
        wrong = f.run(*args, "--plugins", str(f.cwd), "--authorize-launch")
        assert wrong.returncode == 1 and not wrong.stdout, wrong
        resumed = f.run(*args, *f.grant)
        status, saved = f.saved(identifier)
        assert resumed.returncode == 1 and json.loads(resumed.stdout) == status, resumed
        assert status["terminal"]["cause"] == "ambiguous" and not saved.stdout, status
        assert f.pids() == new and not late.exists()


def cases(binary, scratch):
    for spelling, backend in ((["node", "run"], "auto"), (["rrun"], "seatbelt")):
        f = Fixture(binary, scratch / spelling[0], spelling, backend)
        policy_cases(f)
    stop_cases(Fixture(binary, scratch / "stop", ["rrun"]))
