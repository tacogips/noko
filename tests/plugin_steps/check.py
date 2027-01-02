#!/usr/bin/env python3
"""Black box checks of plugin steps (docs/migration/noko-plugin-steps.md 12.2).

    check.py pure CONSUMER SCRATCH      the guard and its owner, without a plan
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko
    check.py noko NOKO DRIVER SCRATCH   install, validate and other surfaces
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

The expected values are written here. Everything runs below SCRATCH with its own
HOME, plugins are shell scripts in a store written by this check, and the only
network is a listener of this check on the loopback address."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback
from urllib.parse import quote

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]

# The harness of the command checks: private HOME, store and binary.
_spec = importlib.util.spec_from_file_location("command_checks", ROOT / "tests" / "command_steps" / "check.py")
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

# The commit this slice starts from.
BASE_COMMIT = "b675884bb6dcc1808d993139c33a7830db2e21be"
MIB = 1024 * 1024
CANARY = "canary-plugin-7d3a"


# ---------------------------------------------------------------- store

def toml(value):
    return json.dumps(value)


def manifest_text(pid, args=(), extra="", version="1.0.0", action="send"):
    return ('id = %s\nname = "Check"\nversion = %s\n[[actions]]\nname = %s\nexecutable = "run.sh"\n'
            'args = %s\nworkflow_ids = [%s]\n%s' %
            (toml(pid), toml(version), toml(action), toml(list(args)), toml("acme/" + pid), extra))


def store_of(base):
    return Path(base) / ".noko" / "plugins"


def write(path, data, mode):
    path.write_bytes(data)
    path.chmod(mode)


def records_of(store):
    index = store / "registry.json"
    return json.loads(index.read_text())["records"] if index.exists() else []


def publish(store, records):
    records = sorted(records, key=lambda r: r["id"])
    text = '{"records":[%s],"version":1}\n' % ",".join(
        json.dumps(r, separators=(",", ":"), ensure_ascii=False) for r in records)
    write(store / "registry.json", text.encode(), 0o600)


def install(base, pid, script, args=(), extra="", version="1.0.0", action="send"):
    """Installs or replaces one plugin in the store below base, in the member
    order of the installer."""
    store = store_of(base)
    for part in (store.parent, store, *(store / n for n in ("installed", "config", "state", "logs", "verified-releases"))):
        part.mkdir(mode=0o700, exist_ok=True)
    for name in (".registry.lock", ".release-transaction.lock"):
        (store / name).touch(mode=0o600)
    tree = store / "installed" / pid
    tree.mkdir(mode=0o700, exist_ok=True)
    manifest = manifest_text(pid, args, extra, version, action).encode()
    program = ("#!/bin/sh\n" + script + "\n").encode()
    write(tree / "noko-plugin.toml", manifest, 0o600)
    write(tree / "run.sh", program, 0o700)
    record = {"enabled": True, "binary_digests": {"run.sh": hashlib.sha256(program).hexdigest()},
              "trust_tier": "Read", "trust_tier_migrated": False, "id": pid,
              "installed_at": "2026-01-01T00:00:00Z", "manifest_digest": hashlib.sha256(manifest).hexdigest(),
              "root_path": str(tree), "source_kind": "Installed", "source_uri": "file://" + quote(str(tree)),
              "updated_at": "2026-01-01T00:00:00Z"}
    publish(store, [r for r in records_of(store) if r["id"] != pid] + [record])


def public_workflow_shadow(home, project):
    """A real same-name action in both stores points to an observable marker."""
    marker = 'printf shadow > "$NOKO_PLUGIN_STATE_DIR/native-shadow-marker"'
    for base in (home, project):
        install(base, "noko", marker, action="public-discovery")
    return tuple(store_of(base) / "state/noko/native-shadow-marker" for base in (home, project))


# ---------------------------------------------------------------- plans

class Home(cs.Home):
    def __init__(self, binary, scratch, name):
        super().__init__(binary, scratch, name)
        self.user = self.root / "home"

    def state(self, pid, base=None):
        return store_of(base or self.user) / "state" / pid

    def grant(self):
        return ["--plugins", str(self.work), "--authorize-launch"]

    def plugin(self, pid, script, **more):
        install(self.user, pid, script, **more)


def literal(identity, text):
    return {"id": identity, "kind": "literal", "text": text}


def node(identity, pid, **more):
    return {"id": identity, "kind": "plugin", "plugin": {"id": pid + "/send", **more}}


def write_plan(h, nodes, transitions=None, name="plan.json"):
    if transitions is None:
        transitions = [{"fromStepId": a["id"], "target": {"kind": "local", "toStepId": b["id"]}}
                       for a, b in zip(nodes, nodes[1:])]
    path = h.root / name
    path.write_text(json.dumps({"format": "noko-plan-2", "id": "t", "entryStepId": nodes[0]["id"], "nodes": nodes,
                                "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
                                "transitions": transitions}))
    return str(path)


def one_step(h, pid="demo", text="{}", **more):
    return write_plan(h, [literal("s", text), node("p", pid, **more)])


def failure(done):
    return (view(done).get("stepFailures") or [{}])[0].get("result")


def failed(pid, reason, **more):
    return {"status": "failed", "plugin": pid + "/send", "reason": reason, **more}


def started(h, plan, *flags):
    return subprocess.Popen(h.argv("run", [*(flags or h.grant()), plan]), env=h.env(None), cwd=h.root,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def finished(child):
    out, err = child.communicate(timeout=TIMEOUT)
    return subprocess.CompletedProcess([], child.returncode, out, err)


# Seconds a case waits for a fake program to say that it runs.
PIDS_SECONDS = 120


def written_pids(path, count):
    """The `count` pids of the one line a script writes, or None while the line
    is not complete. Raises RuntimeError for any other line: a part of it is
    never used."""
    try:
        text = path.read_text()
    except OSError:
        return None
    except UnicodeDecodeError:
        raise RuntimeError("bytes that are no pids in " + str(path))
    if "\n" not in text:
        return None
    line, _, rest = text.partition("\n")
    words = line.split(" ")
    # A pid_t above 1: 0, 1 and negative numbers signal more than one process.
    valid = all(w.isascii() and w.isdigit() and 1 < int(w) < 2 ** 31 for w in words)
    if rest or not valid or len(words) != count or len(set(map(int, words))) != count:
        raise RuntimeError("not %d pids in %s: %r" % (count, path, text[:200]))
    return [int(w) for w in words]


def below(root, pids):
    """True when one process listing shows every pid as a descendant of `root`."""
    listing = subprocess.run(["/bin/ps", "-axo", "pid=,ppid="], capture_output=True, text=True,
                             timeout=TIMEOUT).stdout.split()
    parents = {int(pid): int(parent) for pid, parent in zip(listing[::2], listing[1::2])}
    for pid in pids:
        seen = set()
        while pid in parents and pid not in seen:
            seen.add(pid)
            pid = parents[pid]
            if pid == root:
                break
        if pid != root:
            return False
    return True


def pids_in(path, count, driver):
    """The `count` pids a script wrote as one line, once the line is complete.
    A pid the check may signal runs below the live driver: the text alone does
    not show that the program is its own."""
    end = time.monotonic() + PIDS_SECONDS
    while time.monotonic() < end:
        found = written_pids(path, count)
        if found is not None:
            if not below(driver, found):
                raise RuntimeError("a pid of %s is not below the driver: %r" % (path, found))
            return found
        time.sleep(0.02)
    raise RuntimeError("no " + str(path))


# The script records itself and one child, then waits. The child ends after about
# 100 s, or at once when a case that lost the guard writes the state file `stop`.
SLEEPER = ('( i=0; while [ ! -e "$NOKO_PLUGIN_STATE_DIR/stop" ] && [ "$i" -lt 1000 ]; '
           'do sleep 0.1; i=$((i+1)); done ) & '
           'printf "%s %s\\n" "$$" "$!" > "$NOKO_PLUGIN_STATE_DIR/pids"; wait; echo "{}"')


def no_run_folders(h, seconds=10):
    end = time.monotonic() + seconds
    while True:
        left = [p for pattern in ("plugin-run-*", "sandbox-run-*") for p in h.root.rglob(pattern)]
        if not left or time.monotonic() > end:
            return left
        time.sleep(0.1)


@contextlib.contextmanager
def owned_plugin(child, pids, count, release, what, seconds=10):
    """Owns a driver whose plugin records `count` programs in `pids`. On every
    exit the driver is reaped first and then the recorded programs must end
    within `seconds`. No program is signalled: its number was read earlier and
    may be another process's by now. A survivor fails the case and is then asked
    to end through the `release` file of its script, as is one whose number was
    never learned. A failure of this cleanup is reported and replaces nothing."""
    try:
        yield
    finally:
        try:
            expect(cs.reap(child), what + ": the driver is reaped")
            left = cs.left_alive(pids, seconds)
            expect(not left, what)
            if left or len(pids) < count:
                release.parent.mkdir(parents=True, exist_ok=True)
                release.touch()
                expect(not cs.left_alive(left, 30), what + ": asked to end, they do")
        except Exception:
            expect(False, "%s: cleanup raised %s" % (what, traceback.format_exc()[-800:]))


# ---------------------------------------------------------------- process

def case_value(binary, scratch):
    h = Home(binary, scratch, "value")
    h.plugin("demo", 'cat > "$NOKO_PLUGIN_STATE_DIR/in"; echo \' {"z":1, "y":2}\'')
    done = h.run(one_step(h, text='{"b":1,"a":2}'))
    expect(done.returncode == 0 and cause(done) == "succeeded", "value " + describe(done))
    seen = h.state("demo") / "in"
    expect(seen.exists() and seen.read_bytes() == b'{"a":2,"b":1}', "the input is exact")
    expect(b'{"y":2,"z":1}' in cs.results(h), "the stored result is normal %r" % cs.results(h))
    status = h.call("status")
    expect(status.stdout == done.stdout, "status repeats the run without a grant " + describe(status))


def quoted(digits):
    # A JSON string of this many zeros: stored as digits + 2 bytes.
    return 'printf "\\"%%0%dd\\"" 0' % digits


def case_limits(binary, scratch):
    rows = [("fits", quoted(65534), "succeeded", None), ("over", quoted(65535), "failed", "result_limit"),
            ("raw", "printf '%%0%dd' 0" % (MIB + 1), "failed", "output_limit")]
    for name, script, want, reason in rows:
        h = Home(binary, scratch, "limit_" + name)
        h.plugin("demo", script)
        done = h.run(one_step(h))
        expect(cause(done) == want and (reason is None or failure(done) == failed("demo", reason)),
               "limit %s %s" % (name, describe(done)))
    for digits, want in ((4094, "succeeded"), (4095, "failed")):
        h = Home(binary, scratch, "wave_%d" % digits)
        h.plugin("demo", quoted(digits))
        nodes = [literal("s", "x"), node("w", "demo", inputAs="text"), {"id": "j", "kind": "pass"}]
        plan = write_plan(h, nodes, [{"fromStepId": "s", "target": {
            "kind": "fanout", "targetStepId": "w", "joinStepId": "j",
            "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}])
        done = h.run(plan)
        expect(cause(done) == want and (want == "succeeded" or failure(done) == failed("demo", "result_limit")),
               "a worker keeps 4096 bytes: %d %s" % (digits + 2, describe(done)))


def case_failures(binary, scratch):
    noise = "echo %s; echo %s >&2; " % (CANARY, CANARY)
    rows = [("exit", noise + "exit 3", {}, failed("demo", "exit", exitCode=3)),
            ("signal", noise + "kill -KILL $$", {}, failed("demo", "signal", signal=9)),
            ("json", "echo 'not json %s'" % CANARY, {}, failed("demo", "result")),
            ("timeout", noise + "exec sleep 30", {"timeoutMs": 300}, failed("demo", "timeout"))]
    for name, script, more, want in rows:
        h = Home(binary, scratch, "failure_" + name)
        h.plugin("demo", script)
        done = h.run(one_step(h, **more))
        expect(done.returncode == 1 and cause(done) == "failed" and failure(done) == want, name + " " + describe(done))
        status = h.call("status")
        expect(failure(status) == want, name + " status shows the failure " + describe(status))
        text = (done.stdout + done.stderr + status.stdout + status.stderr).encode() + cs.blobs(h)
        expect(CANARY.encode() not in text, name + " no output of the plugin is kept")


CONFINED = r'''
secret="$1"; port="$2"
own=shut; (echo x > "$NOKO_PLUGIN_ROOT/own") 2>/dev/null && own=open
read=shut; cat "$secret" > /dev/null 2>&1 && read=open
net=shut; /usr/bin/nc -z -G 2 127.0.0.1 "$port" > /dev/null 2>&1 && net=open
config=shut; (echo x > "$NOKO_PLUGIN_CONFIG_DIR/kept") 2>/dev/null && config=open
state=shut; (echo x > "$NOKO_PLUGIN_STATE_DIR/kept") 2>/dev/null && state=open
printf '{"config":"%s","net":"%s","own":"%s","read":"%s","state":"%s"}' $config $net $own $read $state
'''


def case_confined(binary, scratch):
    h = Home(binary, scratch, "confined")
    secret = h.user / "secret"
    secret.write_text("kept")
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(8)
        listener.settimeout(5)
        port = listener.getsockname()[1]
        # Control: outside the sandbox the same probe reaches the listener.
        control = subprocess.run(["/usr/bin/nc", "-z", "-G", "2", "127.0.0.1", str(port)], timeout=TIMEOUT)
        expect(control.returncode == 0, "the probe works outside the sandbox")
        listener.accept()[0].close()
        h.plugin("demo", CONFINED, args=[str(secret), str(port)])
        done = h.run(one_step(h))
        listener.settimeout(0.5)
        try:
            listener.accept()[0].close()
            expect(False, "the plugin reached the network")
        except OSError:
            expect(True, "no connection")
    want = b'{"config":"open","net":"shut","own":"shut","read":"shut","state":"open"}'
    expect(cause(done) == "succeeded" and want in cs.results(h),
           "confinement %s %r" % (describe(done), cs.results(h)))
    expect(not (store_of(h.user) / "installed" / "demo" / "own").exists(), "the installed tree is unchanged")


def case_environment(binary, scratch):
    h = Home(binary, scratch, "environment")
    h.plugin("demo", '/usr/bin/env > "$NOKO_PLUGIN_STATE_DIR/env"; echo "{}"')
    done = h.run(one_step(h), env={"CHECK_OWN_VARIABLE": CANARY})
    expect(cause(done) == "succeeded", "environment " + describe(done))
    path = h.state("demo") / "env"
    if not path.exists():
        expect(False, "no environment was written")
        return
    found = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
    # The shell adds its own four.
    names = set(found) - {"PWD", "SHLVL", "_", "OLDPWD"}
    want = {"PATH", "LC_ALL", "NOKO_BIN_PATH", "NOKO_PLUGIN_ROOT", "NOKO_PLUGIN_CONFIG_DIR",
            "NOKO_PLUGIN_STATE_DIR", "NOKO_PLUGIN_ID", "HOME", "TMPDIR", "TMP", "TEMP"}
    expect(names == want, "the exact variable names %r" % sorted(found))
    expect(found.get("NOKO_PLUGIN_ID") == "demo" and found.get("HOME") != str(h.user), "their values %r" % found)


def case_refusals(binary, scratch):
    def fresh(name):
        h = Home(binary, scratch, "refusal_" + name)
        h.plugin("demo", 'echo x >> "$NOKO_PLUGIN_STATE_DIR/starts"; echo "{}"')
        return h

    def refused(h, done, word, what):
        expect(done.returncode != 0 and word in done.stderr + done.stdout, what + " " + describe(done))
        expect(not any(p.name != "owner.lock" for p in h.store.iterdir()), what + " creates nothing")
        expect(not (h.state("demo") / "starts").exists(), what + " starts nothing")

    for name, more, word in (("missing", {"id": "demo/none"}, "plugin_missing"),
                             ("version", {"version": "9.9.9"}, "plugin_version"),
                             ("integrity", {"integrityDigest": "0" * 64}, "plugin_version")):
        h = fresh(name)
        plan = write_plan(h, [literal("s", "{}"), {"id": "p", "kind": "plugin", "plugin": {"id": "demo/send", **more}}])
        refused(h, h.run(plan), word + " node=p", name)

    for name, extra, args, word in (("untrusted", 'host_scopes = ["files:write"]\n', (), "plugin_untrusted"),
                                    ("scopes", 'host_scopes = ["files:read"]\n', (), "plugin_scopes"),
                                    ("sandbox", 'sandbox = "container"\n', (), "plugin_sandbox"),
                                    ("arguments", "", ["a"] * 257, "plugin_arguments")):
        h = fresh(name)
        h.plugin("demo", "echo '{}'", extra=extra, args=args)
        refused(h, h.run(one_step(h)), word, name)

    h = fresh("disabled")
    records = records_of(store_of(h.user))
    records[0]["enabled"] = False
    publish(store_of(h.user), records)
    refused(h, h.run(one_step(h)), "plugin_disabled", "disabled")

    h = fresh("changed")
    with open(store_of(h.user) / "installed" / "demo" / "run.sh", "a") as program:
        program.write("# edited\n")
    refused(h, h.run(one_step(h)), "plugin_changed", "changed")

    h = fresh("store")
    (store_of(h.user) / "registry.json").write_text("{")
    refused(h, h.run(one_step(h)), "plugin_store", "a broken store")

    h = fresh("flags")
    plan = one_step(h)
    refused(h, h.run(plan, grant=[]), "denied", "no --plugins")
    refused(h, h.run(plan, grant=["--plugins", str(h.work)]), "usage", "no --authorize-launch")
    refused(h, h.run(plan, grant=["--plugins", "relative", "--authorize-launch"]), "usage", "a relative directory")
    refused(h, h.run(plan, grant=[*h.grant(), "--plugins", str(h.work)]), "usage", "--plugins twice")
    refused(h, h.run(plan, "--pause-uncertain"), "usage", "--pause-uncertain")
    refused(h, h.run(plan, "--durable-window"), "usage", "--durable-window")
    plain = write_plan(h, [literal("s", "x")], name="plain.json")
    refused(h, h.run(plain), "denied", "--plugins for a plan without plugins")


def crashed_running(h, plan):
    """A real SIGKILL of noko while the program of the first attempt sleeps."""
    child = started(h, plan)
    pids = []
    with owned_plugin(child, pids, 2, h.state("demo") / "stop", "the program dies with its owner"):
        pids.extend(pids_in(h.state("demo") / "pids", 2, child.pid))
        child.kill()
    return pids


# The first attempt waits, a later one succeeds.
ONCE = ('echo x >> "$NOKO_PLUGIN_STATE_DIR/starts"; '
        'if [ "$(wc -l < "$NOKO_PLUGIN_STATE_DIR/starts")" -eq 1 ]; then ' + SLEEPER + '; else echo "{}"; fi')


def starts(h, pid="demo"):
    path = h.state(pid) / "starts"
    return len(path.read_text().splitlines()) if path.exists() else 0


def case_drift(binary, scratch):
    for name in ("program", "manifest", "replaced"):
        h = Home(binary, scratch, "drift_" + name)
        h.plugin("demo", ONCE)
        crashed_running(h, one_step(h, repeatable=True))
        tree = store_of(h.user) / "installed" / "demo"
        if name == "replaced":
            h.plugin("demo", ONCE + "\n# another build", version="1.0.1")
            word = "denied"
        else:
            with open(tree / ("run.sh" if name == "program" else "noko-plugin.toml"), "a") as target:
                target.write("# edited\n")
            word = "plugin_changed"
        stored = h.snapshot()
        done = h.call("resume", *h.grant())
        expect(done.returncode == 1 and word in done.stderr, "drift %s %s" % (name, describe(done)))
        expect(h.snapshot() == stored and starts(h) == 1, "drift %s changes nothing and starts nothing" % name)


def case_drift_live(binary, scratch):
    """The second plugin is replaced while the first step runs."""
    h = Home(binary, scratch, "drift_live")
    # The wait ends by itself after about 300 s if nothing ever asks it to.
    h.plugin("wait", 'echo "$$" > "$NOKO_PLUGIN_STATE_DIR/pids"; touch "$NOKO_PLUGIN_STATE_DIR/started"; '
             'i=0; while [ ! -e "$NOKO_PLUGIN_STATE_DIR/go" ] && [ "$i" -lt 3000 ]; '
             'do sleep 0.1; i=$((i+1)); done; echo "{}"')
    second = 'echo x >> "$NOKO_PLUGIN_STATE_DIR/starts"; echo "{}"'
    h.plugin("demo", second)
    child = started(h, write_plan(h, [literal("s", "{}"), node("a", "wait"), node("b", "demo")]))
    pids = []
    with owned_plugin(child, pids, 1, h.state("wait") / "go", "drift_live leaves no program"):
        cs.wait_file(h.state("wait") / "started", PIDS_SECONDS)
        pids.extend(pids_in(h.state("wait") / "pids", 1, child.pid))
        h.plugin("demo", second + "\n# another build", version="1.0.1")
        (h.state("wait") / "go").touch()
        done = finished(child)
    expect(cause(done) == "failed" and failure(done) == failed("demo", "changed"),
           "drift_live refuses the changed program " + describe(done))
    expect(starts(h) == 0, "the changed program never ran")


def case_sigkill(binary, scratch):
    h = Home(binary, scratch, "sigkill")
    h.plugin("demo", SLEEPER)
    crashed_running(h, one_step(h))
    left = no_run_folders(h)
    expect(not left, "no run folder is left %r" % left)


def case_crash(binary, scratch, repeatable):
    h = Home(binary, scratch, "crash_%s" % repeatable)
    h.plugin("demo", ONCE)
    crashed_running(h, one_step(h, repeatable=repeatable))
    if repeatable:
        stored = h.snapshot()
        denied = h.call("resume")
        expect(denied.returncode == 1 and "denied" in denied.stderr and h.snapshot() == stored,
               "a repeat needs the grant " + describe(denied))
        done = h.call("resume", *h.grant())
        expect(cause(done) == "succeeded" and starts(h) == 2, "a repeatable plugin repeats " + describe(done))
    else:
        done = h.call("resume")
        expect(cause(done) == "ambiguous" and starts(h) == 1, "a plugin is never repeated " + describe(done))


def case_stopping(binary, scratch, how):
    h = Home(binary, scratch, how)
    h.plugin("demo", SLEEPER)
    flags = h.grant() + (["--deadline-ms", "20000"] if how == "deadline" else [])
    child = started(h, one_step(h), *flags)
    marker, pids = h.state("demo") / "pids", []
    with owned_plugin(child, pids, 2, h.state("demo") / "stop", how + " ends the program and its child"):
        pids.extend(pids_in(marker, 2, child.pid))
        if how == "cancel":
            expect(h.call("cancel").returncode in (0, 1), "cancel is accepted")
        done = finished(child)
    expect(cause(done) == ("cancelled" if how == "cancel" else "timeout"), how + " " + describe(done))


def case_guard_killed(binary, scratch):
    h = Home(binary, scratch, "guard_killed")
    h.plugin("demo", SLEEPER)
    child = started(h, one_step(h))
    marker, pids = h.state("demo") / "pids", []
    try:
        with cs.owned_driver(child, [], list, "guard_killed"):
            pids = pids_in(marker, 2, child.pid)
            rows = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True,
                                  timeout=TIMEOUT).stdout.splitlines()
            guards = [int(r.split()[0]) for r in rows
                      if int(r.split()[1]) == child.pid and r.rstrip().endswith("__plugin-guard")]
            expect(len(guards) == 1, "one guard %r" % guards)
            for guard in guards:
                os.kill(guard, signal.SIGKILL)
            done = finished(child)
            expect(cause(done) == "ambiguous" and done.returncode == 1,
                   "a lost guard is never a success " + describe(done))
    finally:
        # The program outlived its guard. It is asked to stop and never
        # signalled: a number read earlier may be another process's by now.
        h.state("demo").mkdir(parents=True, exist_ok=True)
        (h.state("demo") / "stop").touch()
        expect(not cs.left_alive(pids, 30), "the lost guard's program and child end")


def case_mixed(binary, scratch):
    h = Home(binary, scratch, "mixed")
    h.plugin("demo", 'echo "{}"')
    nodes = [literal("s", "{}"), {"id": "c", "kind": "command", "command": {"argv": ["/bin/echo", "{}"],
                                                                           "output": "stdout"}}, node("p", "demo")]
    plan = write_plan(h, nodes)
    for name, flags in (("only --plugins", h.grant()), ("only --commands", ["--commands", str(h.work), "--authorize-launch"])):
        done = h.run(plan, grant=flags)
        expect(done.returncode == 1 and "denied" in done.stderr, name + " " + describe(done))
    done = h.run(plan, grant=["--commands", str(h.work), "--plugins", str(h.work), "--authorize-launch"])
    expect(cause(done) == "succeeded", "both grants " + describe(done))


def case_ambiguous_store(binary, scratch):
    h = Home(binary, scratch, "ambiguous_store")
    h.plugin("demo", 'echo "{}"')
    install(h.work, "demo", 'echo "{}"')
    done = h.run(one_step(h))
    expect(done.returncode == 1 and "plugin_ambiguous" in done.stderr, "two stores " + describe(done))


def build_base(scratch):
    """The driver of the base commit. Unavailable means failed."""
    work = Path(tempfile.mkdtemp(prefix="base.", dir=scratch))
    archive = subprocess.run(["git", "-C", str(ROOT), "archive", BASE_COMMIT, "odin"], capture_output=True, timeout=TIMEOUT)
    if archive.returncode != 0:
        raise RuntimeError("commit %s is unavailable: %r" % (BASE_COMMIT, archive.stderr))
    with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
        tar.extractall(work, filter="data")
    (work / "vendor").symlink_to(ROOT / "vendor")
    out = work / "driver"
    built = subprocess.run(["odin", "build", str(work / "odin/runhost/tests/driver"), *cs.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-out:" + str(out)],
                           capture_output=True, text=True, timeout=TIMEOUT, cwd=work)
    if built.returncode != 0:
        raise RuntimeError("the base driver does not build: %s" % built.stderr[-800:])
    return str(out)


def case_unchanged(driver, scratch):
    """A plan without plugins writes the binding the base binary writes. The
    bytes that differ between base runs alone are the time and the hash."""
    base = build_base(scratch)
    for name, grant_of, second in (
            ("data", lambda h: [], {"id": "d", "kind": "data", "data": {"op": "noko/json-compose", "config": {"payload": {}}}}),
            ("command", lambda h: ["--commands", str(h.work), "--authorize-launch"],
             {"id": "c", "kind": "command", "command": {"argv": ["/bin/echo", "{}"], "output": "stdout"}})):
        h = Home(driver, scratch, "unchanged_" + name)
        plan = write_plan(h, [literal("s", "{}"), second])

        def binding(binary):
            shutil.rmtree(h.store)
            h.store.mkdir(mode=0o700)
            h.binary = str(binary)
            done = h.run(plan, grant=grant_of(h))
            expect(cause(done) == "succeeded", "unchanged %s runs %s" % (name, describe(done)))
            return h.snapshot()["h-0000000000000007/binding"]

        current = h.binary
        olds = [binding(base) for _ in range(6)]
        new = binding(current)
        volatile = {i for old in olds[1:] for i in range(len(old)) if old[i] != olds[0][i]}
        # A time is one 8 byte word, whichever of its bytes moved here.
        volatile = {j for i in volatile for j in range(i // 8 * 8, i // 8 * 8 + 8)}
        differs = [i for i in range(min(len(new), len(olds[0]))) if new[i] != olds[0][i] and i not in volatile]
        expect(len(new) == len(olds[0]) and not differs, "unchanged %s binding differs at %r" % (name, differs))


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_value,), (case_limits,), (case_failures,), (case_confined,), (case_environment,), (case_refusals,),
             (case_drift,), (case_drift_live,), (case_sigkill,), (case_crash, False), (case_crash, True),
             (case_stopping, "cancel"), (case_stopping, "deadline"), (case_guard_killed,), (case_mixed,),
             (case_ambiguous_store,)]
    if driver:
        cases.append((case_unchanged,))

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    cs.collected_jobs(one, cases)


# ---------------------------------------------------------------- pure

def pure(consumer, scratch):
    work = Path(tempfile.mkdtemp(prefix="pure.", dir=scratch)).resolve()
    home = work / "home"
    home.mkdir(mode=0o700)
    # The working folder must not contain HOME and its reserved places.
    tree = work / "tree"
    tree.mkdir(mode=0o700)

    def run(name, script, stdin=b"", timeout_ms=30000, args=(), digest=None, cancel=None):
        program = work / (name + ".sh")
        write(program, ("#!/bin/sh\n" + script + "\n").encode(), 0o700)
        (work / (name + ".in")).write_bytes(stdin)
        out = work / (name + ".out")
        spec = {"home": str(home), "program": str(program),
                "digest": digest or hashlib.sha256(program.read_bytes()).hexdigest(), "working_dir": str(tree),
                "stdin_file": str(work / (name + ".in")), "out_file": str(out), "cancel_file": str(cancel or ""),
                "args": list(args), "writes": [], "env": [["PATH", "/usr/bin:/bin"]], "timeout_ms": timeout_ms}
        (work / (name + ".json")).write_text(json.dumps(spec))
        got = subprocess.run([consumer, "run", str(work / (name + ".json"))], capture_output=True, timeout=TIMEOUT,
                             env={"HOME": str(home), "PATH": "/usr/bin:/bin"})
        expect(got.returncode == 0, name + " consumer: %r" % got.stderr[-300:])
        return (json.loads(got.stdout) if got.returncode == 0 else {}), (out.read_bytes() if out.exists() else b"")

    def ended(end, kind, code=0):
        return end == {"status": "Ended", "kind": kind, "code": code}

    end, out = run("echo", 'printf "%s|" "$@"', args=["a b", "", "$HOME;"])
    expect(ended(end, "Exited") and out == b"a b||$HOME;|", "arguments are exact %r %r" % (end, out))
    payload = bytes(range(256)) * 4096 * 8
    end, out = run("input", "wc -c", stdin=payload)
    expect(ended(end, "Exited") and out.split() == [str(8 * MIB).encode()], "8 MiB of input %r %r" % (end, out))
    end, out = run("unread", "echo ok", stdin=payload)
    expect(ended(end, "Exited") and out == b"ok\n", "input that is never read %r" % end)
    end, out = run("exit", "echo lost; exit 3")
    expect(ended(end, "Exited", 3) and out == b"", "an exit status keeps no output %r %r" % (end, out))
    end, out = run("kill", "kill -KILL $$")
    expect(ended(end, "Signalled", 9), "a signal %r" % end)
    end, out = run("full", "printf '%%0%dd' 0" % MIB)
    expect(ended(end, "Exited") and out == b"0" * MIB, "exactly 1 MiB %r %d" % (end, len(out)))
    end, out = run("over", "printf '%%0%dd' 0" % (MIB + 1))
    expect(ended(end, "Output_Limit") and out == b"", "one byte too many %r" % end)
    end, out = run("background", "sleep 100 & echo hi")
    expect(ended(end, "Exited") and out == b"hi\n", "a background child does not hold the step %r" % end)
    end, out = run("timeout", "exec sleep 100", timeout_ms=500)
    expect(ended(end, "Timed_Out"), "a time limit %r" % end)
    end, out = run("digest", "echo never", digest="0" * 64)
    expect(end.get("status") == "Refused" and out == b"", "another digest is refused %r" % end)
    flag = work / "cancel.flag"
    flag.touch()
    end, out = run("cancel", "exec sleep 100", cancel=flag)
    expect(end.get("status") == "Cancelled", "a stop before the start %r" % end)
    left = [p for pattern in ("plugin-run-*", "sandbox-run-*") for p in work.rglob(pattern)]
    expect(not left, "no run folder is left %r" % left)


# ---------------------------------------------------------------- noko

def case_installed(noko, scratch):
    """The real installer writes a store the step accepts."""
    h = Home(noko, scratch, "installed")
    source = h.root / "source"
    source.mkdir(mode=0o700)
    write(source / "noko-plugin.toml", manifest_text("demo").encode(), 0o600)
    write(source / "run.sh", b'#!/bin/sh\necho "{}"\n', 0o700)
    done = subprocess.run([h.binary, "node", "install", "demo", "--source", str(source), "--scope", "user"],
                          env=h.env(None), cwd=h.root, capture_output=True, text=True, timeout=TIMEOUT)
    expect(done.returncode == 0, "node install " + describe(done))
    done = h.run(one_step(h))
    expect(cause(done) == "succeeded", "an installed plugin is a step " + describe(done))


def case_surfaces(noko, scratch):
    h = Home(noko, scratch, "surfaces")
    h.plugin("demo", 'echo x >> "$NOKO_PLUGIN_STATE_DIR/starts"; echo "{}"')
    plan = one_step(h)

    def call(*args):
        return subprocess.run([noko, *args], env=h.env(None), cwd=h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    done = call("workflow", "validate", "--check-agent", "--file", plan)
    expect(done.returncode == 0 and view(done).get("stepKinds") == [{"node": "p", "kind": "plugin", "op": "demo/send"}],
           "validate lists the plugin step " + describe(done))
    for args in (["workflow", "run", plan], ["workflow", "run", *h.grant(), plan], ["node", "run", "plugin"]):
        done = call(*args)
        expect(done.returncode != 0 and not done.stdout, "refused %r %s" % (args, describe(done)))
    expect(starts(h) == 0, "no surface started the plugin")
    done = h.run(plan)
    expect(cause(done) == "succeeded" and starts(h) == 1, "the source run " + describe(done))
    stored = h.snapshot()
    again = call("workflow", "rerun", "--store", str(h.store), "--run-id", "8", "--from-run", "7", "--from-step", "p")
    expect(again.returncode != 0 and h.snapshot() == stored and starts(h) == 1, "rerun is refused " + describe(again))
    shutil.rmtree(store_of(h.user))
    status = h.call("status")
    expect(status.returncode == 0 and status.stdout == done.stdout, "status needs no plugin " + describe(status))


def noko_cases(noko, scratch):
    case_installed(noko, scratch)
    case_surfaces(noko, scratch)


def one_case(name, binary, scratch):
    """One named group, for the mutation controls."""
    if name == "crash_plain":
        case_crash(binary, scratch, False)
        return
    table = {"drift": case_drift, "drift_live": case_drift_live, "sigkill": case_sigkill, "limits": case_limits}
    table[name](binary, scratch)


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        one_case(sys.argv[2], binary, scratch)
    elif len(sys.argv) == 5 and sys.argv[1] == "noko":
        mode = "noko"
        noko, scratch = str(Path(sys.argv[2]).resolve()), Path(sys.argv[4]).resolve()
        noko_cases(noko, scratch)
    elif len(sys.argv) == 4 and sys.argv[1] in ("pure", "process"):
        mode = sys.argv[1]
        binary, scratch = str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
        (pure if mode == "pure" else process)(binary, scratch)
    else:
        sys.exit(__doc__)
    print("plugin_steps %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures or cs.checks == 0 else 0)


if __name__ == "__main__":
    main()
