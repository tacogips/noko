#!/usr/bin/env python3
"""Black box checks of container steps (docs/migration/noko-container-steps.md
section 14).

    check.py pure CONSUMER SCRATCH      grammar table, launch arguments and the
                                        outcome table against references
    check.py records DRIVER SCRATCH     the base binary and its stores
    check.py process BINARY SCRATCH     runs against the fake engine: BINARY is
                                        the runhost driver or noko; crash cuts
                                        need the driver
    check.py noko NOKO DRIVER SCRATCH   the other CLI surfaces
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

The expected values are written here. The engine is fake_engine.py, never a real
one. Everything runs below SCRATCH with its own HOME. No provider, network or
user file is touched."""
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402

# The harness of the command checks: private HOME, store and binary.
_spec = importlib.util.spec_from_file_location("command_checks", ROOT / "tests" / "command_steps" / "check.py")
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

BASE_COMMIT = "9b6f091c003b09ae7ef76bc98b7a0dd85127aa21"
PYTHON = sys.executable
if any(c.isspace() for c in PYTHON):
    interpreter = private_scratch(ROOT, plain=True) / "python"
    interpreter.symlink_to(PYTHON)
    PYTHON = str(interpreter)
ENDPOINT = "unix:///private/fake.sock"
IMAGE_ID = "sha256:" + "a" * 64
INFO_FORMAT = "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}"
IMAGE_FORMAT = '{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}'
NAME = re.compile(r"noko-[0-9a-f]{32}\Z")
# macOS and Python add these to any process, also to one started with nothing.
PLATFORM_VARIABLES = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING"}


# ---------------------------------------------------------------- the fixture

# Seconds a case waits for its fake guest to appear.
GUEST_SECONDS = 120
# Seconds a teardown waits for a guest asked to stop; the longest guest that
# does not look for the request ends within 60 s by itself.
STOP_SECONDS = 90


class Box(cs.Home):
    """A command Home with a private directory holding the fake engine."""

    def __init__(self, binary, scratch, name, engine_dir="bin"):
        super().__init__(binary, scratch, name)
        self.bin = self.root / engine_dir
        for part in (self.bin, self.bin / "boxes", self.bin / "marks"):
            part.mkdir(mode=0o700)
        self.engine = self.bin / "docker"
        self.engine.write_text("#!%s -IB\n%s" % (PYTHON, (HERE / "fake_engine.py").read_text()))
        self.engine.chmod(0o700)
        # Guests seen to have ended. Such a number is never probed again.
        self.retired = set()

    def env(self, extra):
        env = super().env({"PATH": "%s:/usr/bin:/bin" % self.bin, "DOCKER_HOST": ENDPOINT,
                           "NOKO_CONTAINER_MIN_FREE_MIB": "1"})
        for key, value in (extra or {}).items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = value
        return env

    def grant(self):
        return ["--containers", "--authorize-launch"]

    def behave(self, **answers):
        (self.bin / "behavior.json").write_text(json.dumps(answers))

    def calls(self):
        path = self.bin / "calls.jsonl"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines()]

    def verbs(self, since=0):
        return [c["verb"] for c in self.calls()[since:]]

    def runs(self):
        return [c for c in self.calls() if c["verb"] == "run"]

    def guests(self):
        """Process ids of the guests whose box is still listed and alive."""
        out = []
        for box in (self.bin / "boxes").iterdir():
            try:
                pid = int(box.read_text() or "0")
            except (FileNotFoundError, ValueError):
                continue
            if pid <= 0 or pid in self.retired:
                continue
            if cs.alive(pid):
                out.append(pid)
            else:
                self.retired.add(pid)
        return out

    def retire(self, pid):
        """Forgets an ended guest, also in the box that names it, so that no
        later removal signals the process group of its number."""
        self.retired.add(pid)
        for box in (self.bin / "boxes").iterdir():
            try:
                if box.read_text() == str(pid):
                    box.unlink()
            except FileNotFoundError:
                pass

    def gone(self, pid, seconds=5):
        """True when the guest ends in time. Nothing is signalled."""
        if cs.left_alive([pid], seconds):
            return False
        self.retired.add(pid)
        return True

    def stop(self, what, left=None):
        """Asks every guest of the case to end, by the file the stubborn ones
        look for, and waits for the listed ones."""
        left = sorted(set(self.guests()) | (self.released_ids() - self.retired)) if left is None else left
        (self.bin / "stop").write_text("")
        expect(not cs.left_alive(left, STOP_SECONDS), "%s: guests survive the stop %r" % (what, left))
        self.retired.update(left)

    def released_ids(self):
        return {int(mark.name.removeprefix("released."))
                for mark in (self.bin / "marks").glob("released.*")}

    def released(self):
        """The listed guests that run their actions. A guest that is only listed
        still ends with its client, so a case kills no client before this."""
        return [pid for pid in self.guests() if (self.bin / "marks" / ("released.%d" % pid)).exists()]

    def wait_guest(self, seconds=None):
        end = time.monotonic() + (GUEST_SECONDS if seconds is None else seconds)
        while True:
            found = self.released()
            if found:
                return found[0]
            if time.monotonic() > end:
                raise RuntimeError("no guest started in %s" % self.root)
            time.sleep(0.05)

    def close(self, what, leftover=False):
        """Stops what is still listed. A guest nobody expected is a failure."""
        left = self.guests()
        released = self.released_ids() - self.retired
        try:
            expect(bool(left) == leftover, "%s: guests left %r" % (what, left))
        finally:
            self.stop(what, sorted(set(left) | released))

    def empty_store(self):
        return not any(p.name != "owner.lock" for p in self.store.iterdir())

    def write_plan(self, nodes, transitions=None, name="plan.json"):
        ids = [n["id"] for n in nodes]
        if transitions is None:
            transitions = [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}}
                           for a, b in zip(ids, ids[1:])]
        path = self.root / name
        path.write_text(json.dumps({"format": "noko-plan-2", "id": "t", "entryStepId": ids[0], "nodes": nodes,
                                    "steps": [{"id": i, "nodeId": i} for i in ids], "transitions": transitions}))
        return str(path)

    def plan(self, *containers, name="plan.json"):
        """A literal step followed by the given container nodes in a chain."""
        nodes = [{"id": "s", "kind": "literal", "text": "from the first step"}]
        nodes += [{"id": "c%d" % i, "kind": "container", "container": c} for i, c in enumerate(containers)]
        return self.write_plan(nodes, name=name)

    def private(self, path, text):
        path.parent.mkdir(mode=0o700, exist_ok=True)
        path.parent.chmod(0o700)
        path.write_text(text)
        path.chmod(0o600)

    def registry(self, default, profiles):
        lines = ['default = "%s"\n' % default] if default else []
        for name, (runtime, image) in profiles.items():
            lines.append('\n[profiles.%s]\nruntime = "%s"\nimage = "%s"\n' % (name, runtime, image))
        self.private(self.root / "home" / ".noko" / "containers.toml", "".join(lines))

    def start(self, plan, *flags, env=None):
        return subprocess.Popen(self.argv("run", [*self.grant(), *flags, plan]), env=self.env(env), cwd=self.root,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                stdin=subprocess.DEVNULL)


def box(*actions, output="stdout", **more):
    return {"runtime": "docker", "image": "tools:1", "command": [str(a) for a in actions], "output": output, **more}


def failure(done):
    return (view(done).get("stepFailures") or [{}])[0].get("result")


# ---------------------------------------------------------------- pure

def pure(consumer, scratch):
    def run(mode):
        return subprocess.run([consumer, mode], capture_output=True, text=True, timeout=TIMEOUT)

    got = run("grammar")
    last = got.stdout.strip().splitlines()[-1:] or [""]
    expect(got.returncode == 0 and last[0].endswith(" 0") and int(last[0].split()[0]) > 500,
           "plan and registry take the same names and images " + describe(got))

    hexa = "a" * 64
    want = ["/self", "__container-client", "/c", "2", "A", "B", "/r/docker", "--host=unix:///s", "--config=/c",
            "run", "--rm", "--pull=never", "--read-only", "--privileged=false", "--cap-drop=ALL",
            "--security-opt=no-new-privileges", "--no-healthcheck", "--restart=no", "--log-driver=none",
            "--name=noko-" + "0" * 32, "--label=noko.run=0000000000000007", "--cpus=4", "--memory=4096m",
            "--memory-swap=4096m", "--pids-limit=512", "--env-file=/dev/fd/3", "--workdir=/w", "--entrypoint=sh",
            "--interactive", "--network=none", "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777", "--",
            "sha256:" + hexa, "-c", "x"]
    got = run("client")
    expect(got.returncode == 0 and got.stdout.splitlines() == want, "launch arguments " + describe(got))

    rows = []
    for status in ("Not_Launched", "Ended", "Cancelled", "Lost"):
        for kind in ("Exited", "Signalled", "Spawn_Failed", "Timed_Out"):
            for code in (0, 1, 125):
                for removed in (False, True):
                    own = status == "Ended" and kind == "Exited" and code != 125
                    needs = status != "Not_Launched" and not own
                    if status == "Not_Launched":
                        outcome = "Not_Launched"
                    elif own:
                        outcome = "Result"
                    elif status == "Lost" or not removed:
                        outcome = "Lost"
                    elif status == "Cancelled":
                        outcome = "Stopped"
                    else:
                        outcome = "Timed_Out" if kind == "Timed_Out" else "Engine_Failed"
                    rows.append("%s %s %d %s %s %s" % (status, kind, code, str(removed).lower(),
                                                        str(needs).lower(), outcome))
    got = run("settle")
    expect(got.returncode == 0 and got.stdout.splitlines() == rows, "the outcome table " + describe(got))


# ---------------------------------------------------------------- process

def case_values(binary, scratch):
    h = Box(binary, scratch, "values")
    plan = h.plan(box("cat"), box("say", "second", output="report"), box("exit", 3, output="status", accept="any"))
    done = h.run(plan)
    expect(done.returncode == 0 and cause(done) == "succeeded", "a chain of containers succeeds " + describe(done))
    runs = h.runs()
    literal = hashlib.sha256(b"from the first step").hexdigest()
    expect(len(runs) == 3 and [r["stdin"] for r in runs[:2]] == [literal, literal],
           "stdin is the earlier result %r" % runs)
    expect(all(set(c["env"]) <= PLATFORM_VARIABLES for c in h.calls()),
           "the engine client has no environment %r" % [c["env"] for c in h.calls()])
    expect(len({r["name"] for r in runs}) == 3 and all(NAME.match(r["name"]) for r in runs), "one name per step")
    stored = cs.results(h)
    expect(b"from the first step" in stored and b"exited:3" in stored and
           any(b'"stdout":"second"' in r for r in stored), "results are stored %r" % stored)
    status = h.call("status")
    expect(status.returncode == 0 and status.stdout == done.stdout, "status needs no flag " + describe(status))
    h.close("values")


def case_arguments(binary, scratch):
    h = Box(binary, scratch, "arguments", engine_dir="engine bin")
    plan = h.plan(box("say", "ok", "ignore", "a b", "$HOME", "", "*", cwd="/srv/work",
                      workspace={"mode": "ephemeral"}, resources={"cpuMax": 2, "memoryMaxMb": 64, "pidsMax": 16},
                      env=[{"name": "A", "value": "1 $HOME"}]))
    done = h.run(plan)
    expect(cause(done) == "succeeded", "arguments " + describe(done))
    calls = h.calls()
    expect([c["verb"] for c in calls] == ["info", "image inspect", "run"], "three engine calls %r" % h.verbs())
    if len(calls) == 3:
        config = calls[0]["argv"][1]
        head = ["--host=" + ENDPOINT, config]
        expect(config.startswith("--config=%s/noko-container-" % (h.root / "tmp")),
               "a private client directory " + config)
        expect(not Path(config[len("--config="):]).exists(), "the client directory is removed")
        expect(calls[0]["argv"] == head + ["info", "--format", INFO_FORMAT], "info %r" % calls[0]["argv"])
        expect(calls[1]["argv"] == head + ["image", "inspect", "--format", IMAGE_FORMAT, "--", "tools:1"],
               "image inspect %r" % calls[1]["argv"])
        want = head + ["run", "--rm", "--pull=never", "--read-only", "--privileged=false", "--cap-drop=ALL",
                       "--security-opt=no-new-privileges", "--no-healthcheck", "--restart=no", "--log-driver=none",
                       "--name=" + calls[2]["name"], "--label=noko.run=0000000000000007", "--cpus=2", "--memory=64m",
                       "--memory-swap=64m", "--pids-limit=16", "--env-file=/dev/fd/3", "--workdir=/srv/work",
                       "--entrypoint=say", "--interactive", "--network=none",
                       "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777", "--tmpfs=/workspace:rw,nosuid,nodev,mode=1777",
                       "--", IMAGE_ID, "ok", "ignore", "a b", "$HOME", "", "*"]
        expect(calls[2]["argv"] == want, "run %r" % calls[2]["argv"])
        expect(calls[2]["fd3"] == "A=1 $HOME\n", "the variables arrive on descriptor 3 %r" % calls[2]["fd3"])
    h.close("arguments")


def case_fanout(binary, scratch):
    h = Box(binary, scratch, "fanout")
    nodes = [{"id": "s", "kind": "literal", "text": "items"},
             {"id": "w", "kind": "container", "container": box("meet", 2, "cat")},
             {"id": "j", "kind": "container", "container": box("cat")}]
    path = h.write_plan(nodes, [{"fromStepId": "s", "target": {
        "kind": "fanout", "targetStepId": "w", "joinStepId": "j",
        "fanoutDecl": {"items": ["item-a", "item-b"], "concurrency": 2}}}])
    done = h.run(path)
    expect(done.returncode == 0 and cause(done) == "succeeded", "two containers at once " + describe(done))
    expect(len({r["name"] for r in h.runs()}) == 3, "each item has its own name %r" % h.runs())
    joined = [r for r in cs.results(h) if b"item-a" in r and b"item-b" in r]
    expect(joined and joined[0].index(b"item-a") < joined[0].index(b"item-b"), "joined in order %r" % cs.results(h))
    h.close("fanout")


def case_selection(binary, scratch):
    h = Box(binary, scratch, "selection")
    h.registry("tools", {"tools": ("docker", "tools:1")})
    base = {"command": ["say", "x"], "output": "stdout"}
    plan = h.plan(dict(base), {**base, "profile": "tools"}, {**base, "profile": "tools", "image": "other:3"},
                  {**base, "runtime": "docker", "image": "direct:4"})
    done = h.run(plan)
    expect(cause(done) == "succeeded" and len(h.runs()) == 4, "every selection runs " + describe(done))
    images = sorted(c["argv"][-1] for c in h.calls() if c["verb"] == "image inspect")
    expect(images == ["direct:4", "other:3", "tools:1"], "one inspect for each image %r" % images)
    expect(h.verbs().count("info") == 1, "one info for one runner %r" % h.verbs())
    h.close("selection")


def refusal_rows():
    """(name, plan members, set up, environment, reason, names the node)."""
    plain = {"runtime": "docker", "image": "tools:1"}

    def answers(**more):
        return lambda h: h.behave(**more)

    def bad_config(h):
        h.registry("tools", {"tools": ("docker", "tools:1")})
        h.private(h.root / "home" / ".noko" / "config.toml", "[sandbox.default_container]\nimage = 2\n")

    def bad_registry(h):
        h.private(h.root / "home" / ".noko" / "containers.toml", "not a registry")

    return [
        ("no_default", {}, None, None, "no_default", True),
        ("profile_unavailable", {"profile": "gone"}, None, None, "profile_unavailable", True),
        ("invalid_config", {}, bad_config, None, "invalid_config", True),
        ("registry_unreadable", {"profile": "tools"}, bad_registry, None, "registry_unreadable", True),
        ("podman", {"runtime": "podman", "image": "x"}, None, None, "podman_unsupported", True),
        ("apple", {"runtime": "apple-container", "image": "x"}, None, None, "apple_unsupported", True),
        ("endpoint", plain, None, {"DOCKER_HOST": "tcp://127.0.0.1:1"}, "endpoint_refused", False),
        ("runner_missing", plain, None, {"PATH": "/usr/bin:/bin"}, "runner_missing", True),
        ("runner_untrusted", plain, lambda h: h.engine.chmod(0o775), None, "runner_untrusted", True),
        ("storage_config", plain, None, {"NOKO_CONTAINER_MIN_FREE_MIB": "0"}, "storage_config", True),
        ("engine_unavailable", plain, answers(info_exit=1), None, "engine_unavailable", True),
        ("engine_limits", plain, answers(info="linux true false true true\n/var/lib/docker\n"), None,
         "engine_limits", True),
        ("image_missing", plain, answers(image_exit=1), None, "image_missing", True),
        ("image_unsupported", plain, answers(image="sha256:" + "a" * 64 + " linux 1\n"), None,
         "image_unsupported", True),
        ("storage_low", plain, None, {"NOKO_CONTAINER_MIN_FREE_MIB": "1048576"}, "storage_low", True),
    ]


def case_refusals(binary, scratch):
    for name, members, setup, env, reason, node in refusal_rows():
        h = Box(binary, scratch, "no_" + name)
        if name == "storage_low" and shutil.disk_usage(h.root).free >= 1 << 40:
            print("container_steps: storage_low not exercised, the volume has 1 TiB free", flush=True)
            continue
        if setup:
            setup(h)
        done = h.run(h.plan({"command": ["say", "x"], "output": "stdout", **members}), env=env)
        line = "container_unavailable%s reason=%s" % (" node=c0" if node else "", reason)
        expect(done.returncode == 1 and line in done.stderr, name + " is refused " + describe(done))
        expect(h.empty_store() and "run" not in h.verbs(), "%s creates nothing %r" % (name, h.verbs()))
    h = Box(binary, scratch, "no_secret")
    plan = h.plan(box("say", "x", env=[{"name": "K", "secret": "MY_SECRET"}]))
    for env, word in ((None, "secret_missing"), ({"MY_SECRET": "short"}, "secret_invalid")):
        done = h.run(plan, env=env)
        expect(done.returncode == 1 and word + " node=c0 name=MY_SECRET" in done.stderr, word + " " + describe(done))
    expect(h.empty_store() and not h.calls(), "a secret refusal contacts no engine")


def case_consent(binary, scratch):
    h = Box(binary, scratch, "consent")
    plan = h.plan(box("say", "x"))

    def refused(done, what, word=""):
        expect(done.returncode != 0 and word in done.stderr + done.stdout, what + " " + describe(done))
        expect(h.empty_store() and not h.calls(), "%s creates nothing and calls no engine %r" % (what, h.verbs()))

    refused(h.run(plan, grant=[]), "no flag", "denied")
    refused(h.run(plan, grant=["--authorize-launch"]), "only --authorize-launch")
    refused(h.run(plan, grant=["--containers"]), "no --authorize-launch")
    plain = h.root / "plain.json"
    plain.write_text('{"format":"noko-plan-1","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"s"}]}')
    refused(h.run(str(plain)), "the flag for a plan without containers", "denied")
    for name, flags in (("--pause-uncertain", ["--pause-uncertain"]), ("--durable-window", ["--durable-window"]),
                        ("a monitored run", ["--stall-seconds", "60", "--max-replacements", "1"])):
        refused(h.run(plan, *flags), name)


def case_failure(binary, scratch):
    h = Box(binary, scratch, "failure")
    done = h.run(h.plan(box("say", "partial-output", "exit", 5)))
    result = failure(done) or {}
    expect(done.returncode == 1 and cause(done) == "failed" and result.get("status") == "exited" and
           result.get("code") == 5 and "stdout" not in result, "exit 5 " + describe(done))
    expect("partial-output" not in done.stdout + done.stderr, "a failure shows no output")
    expect("rm" not in h.verbs(), "--rm removed the container %r" % h.verbs())
    h.close("failure")


def case_engine_error(binary, scratch):
    for name, command in (("engine_error", box("say", "x")),
                          ("engine_error_any", box("say", "x", output="status", accept="any"))):
        h = Box(binary, scratch, name)
        h.behave(run="error")
        done = h.run(h.plan(command))
        expect(cause(done) == "failed" and failure(done) == {"status": "engine_failed", "stage": "run"},
               name + " " + describe(done))
        expect(h.verbs().count("rm") == 1 and not list((h.bin / "boxes").iterdir()), "%s: one rm %r" % (name, h.verbs()))


def case_not_removed(binary, scratch):
    h = Box(binary, scratch, "not_removed")
    h.behave(run="error", rm_fail=True, ls_fail=True)
    done = h.run(h.plan(box("say", "x")))
    expect(done.returncode == 1 and cause(done) == "ambiguous", "an unconfirmed removal " + describe(done))
    expect(h.verbs().count("rm") == 1 and h.verbs().count("container ls") == 1, "both probes %r" % h.verbs())


def removals(h, since=0):
    return [c["argv"][-1] for c in h.calls()[since:] if c["verb"] == "rm"]


def case_timeout(binary, scratch):
    h = Box(binary, scratch, "timeout")
    try:
        done = h.run(h.plan(box("stubborn", timeoutMs=15000)))
        result = failure(done) or {}
        expect(cause(done) == "failed" and result.get("status") == "timed_out", "a timeout " + describe(done))
        expect(removals(h) == [r["name"] for r in h.runs()] and len(h.runs()) == 1,
               "one rm of that name %r" % h.verbs())
        released = h.released_ids()
        expect(len(released) == 1, "timeout released exactly one guest")
        expect(all(h.gone(pid) for pid in sorted(released)), "the timed out guest survived removal")
    finally:
        h.close("timeout")


def case_stopping(binary, scratch, how):
    h = Box(binary, scratch, how)
    plan = h.plan(box("stubborn"))
    flags = ["--deadline-ms", "30000"] if how == "run_deadline" else []
    child = h.start(plan, *flags)
    try:
        with cs.owned_driver(child, [], list, how):
            guest = h.wait_guest()
            if how == "cancel":
                expect(h.call("cancel").returncode in (0, 1), "cancel is accepted")
            elif how == "sigint":
                child.send_signal(signal.SIGINT)
            out, err = child.communicate(timeout=TIMEOUT)
        done = subprocess.CompletedProcess([], child.returncode, out, err)
        want = "timeout" if how == "run_deadline" else "cancelled"
        expect(cause(done) == want, how + " " + describe(done))
        expect(h.released_ids() == {guest}, how + " released exactly the observed guest")
        expect(h.gone(guest), how + " removes the container")
        expect(removals(h) == [r["name"] for r in h.runs()] and len(h.runs()) == 1, how + " one rm %r" % h.verbs())
    finally:
        # A failed case leaves no listed guest either.
        h.close(how)


def killed(h, plan, env=None, mark=None):
    """A real SIGKILL of noko while the guest runs. The guest lives on; a case
    whose guest does not ends here, before any lookup, resume or removal."""
    child = h.start(plan, env=env)
    try:
        with cs.owned_driver(child, [], list, "killed"):
            guest = h.wait_guest()
            if mark:
                cs.wait_file(h.bin / "marks" / mark)
            child.kill()
            out, err = child.communicate(timeout=TIMEOUT)
        time.sleep(0.5)
        survives = cs.alive(guest)
        if not survives:
            h.retire(guest)
        expect(survives, "a container outlives its owner")
        if not survives:
            raise RuntimeError("the container ended with its owner")
    except BaseException:
        h.stop("killed")
        raise
    return guest, out + err


def case_killed_once(binary, scratch):
    h = Box(binary, scratch, "killed_once")
    guest, _ = killed(h, h.plan(box("stubborn")))
    try:
        done = h.call("resume", *h.grant())
        expect(cause(done) == "ambiguous" and len(h.runs()) == 1, "it is not repeated " + describe(done))
        expect(h.gone(guest), "the resume removes the leftover")
    finally:
        h.close("killed_once")


def case_settle_only(binary, scratch):
    """What a start would refuse must not keep a leftover alive."""
    h = Box(binary, scratch, "settle_only")
    h.registry("", {"later": ("docker", "tools:2")})
    plan = h.plan(box("stubborn", env=[{"name": "K", "secret": "MY_SECRET"}]),
                  {"profile": "later", "command": ["say", "x"], "output": "stdout"})
    guest, _ = killed(h, plan, env={"MY_SECRET": cs.SECRET})
    try:
        h.registry("", {})
        before = len(h.calls())
        done = h.call("resume", *h.grant(), env={"NOKO_CONTAINER_MIN_FREE_MIB": "0"})
        expect(cause(done) == "ambiguous", "settled without what a start needs " + describe(done))
        expect(h.gone(guest), "the leftover is removed")
        expect(h.verbs(before) == ["rm"], "only a removal %r" % h.verbs(before))
    finally:
        h.close("settle_only")


def case_killed_repeat(binary, scratch):
    h = Box(binary, scratch, "killed_repeat")
    guest, _ = killed(h, h.plan(box("first", "done", repeatable=True)), mark="first")
    try:
        done = h.call("resume", *h.grant())
        expect(cause(done) == "succeeded", "a repeatable step repeats " + describe(done))
        order = [(c["verb"], c.get("name") or c["argv"][-1]) for c in h.calls() if c["verb"] in ("run", "rm")]
        names = {name for _, name in order}
        expect([verb for verb, _ in order] == ["run", "rm", "run"] and len(names) == 1, "run, rm, run %r" % order)
        expect(h.gone(guest), "the first container is gone")
    finally:
        h.close("killed_repeat")


def case_sweep_fails(binary, scratch):
    h = Box(binary, scratch, "sweep_fails")
    killed(h, h.plan(box("stubborn", repeatable=True)))
    try:
        stored = h.snapshot()
        h.behave(rm_fail=True, ls_fail=True)
        done = h.call("resume", *h.grant())
        expect(done.returncode == 1 and "container_unavailable node=c0 reason=engine_unavailable" in done.stderr,
               "an unconfirmed removal refuses the resume " + describe(done))
        expect(h.snapshot() == stored and len(h.runs()) == 1, "nothing is written or started")
    finally:
        h.close("sweep_fails", leftover=True)


def case_other_engine(binary, scratch):
    h = Box(binary, scratch, "other_engine")
    # If a faulty resume restarts the guest, it must reach the refusal
    # assertions without waiting for another stubborn process to expire.
    killed(h, h.plan(box("first", "unexpected restart", repeatable=True)), mark="first")
    try:
        stored, before = h.snapshot(), len(h.calls())
        done = h.call("resume", *h.grant(), env={"DOCKER_HOST": "unix:///private/other.sock"})
        expect(done.returncode == 1 and "denied" in done.stderr, "another engine is refused " + describe(done))
        expect(h.snapshot() == stored and len(h.calls()) == before, "no change and no engine call %r" % h.verbs(before))
    finally:
        h.close("other_engine", leftover=True)


def case_secret(binary, scratch, kill):
    h = Box(binary, scratch, "secret_%s" % kill)
    canary = cs.SECRET
    actions = ["env", "TOKEN"] + (["sleep", "60"] if kill else [])
    plan = h.plan(box(*actions, env=[{"name": "TOKEN", "secret": "MY_SECRET"}]))
    env = {"MY_SECRET": canary}
    if kill:
        child = h.start(plan, env=env)
        try:
            h.wait_guest()
            listing = subprocess.run(["/bin/ps", "-axo", "command="], capture_output=True, timeout=TIMEOUT).stdout
        finally:
            child.kill()
            out, err = child.communicate(timeout=TIMEOUT)
        after = h.call("resume", *h.grant(), env=env)
        output = (out + err + after.stdout + after.stderr).encode() + listing
    else:
        done = h.run(plan, env=env)
        status = h.call("status")
        output = (done.stdout + done.stderr + status.stdout + status.stderr).encode()
        expect(cause(done) == "succeeded", "the secret step succeeds " + describe(done))
        expect(any(b"value=" + b"*" * len(canary) == r for r in cs.results(h)),
               "the guest saw the secret and the result is masked %r" % cs.results(h))
    runs = h.runs()
    expect(len(runs) == 1 and runs[0]["fd3"] == "TOKEN=%s\n" % canary, "the secret arrives on descriptor 3")
    expect(all(canary not in " ".join(c["argv"]) and "TOKEN" not in c["env"] for c in h.calls()),
           "no engine argument or variable holds the secret")
    expect(canary.encode() not in output, "no output or process list holds the secret")
    expect(canary.encode() not in cs.blobs(h), "no stored file holds the secret")
    for path in (h.root / "tmp").rglob("*"):
        expect(not path.is_file() or canary.encode() not in path.read_bytes(), "a file below TMPDIR holds it %s" % path)
    h.close("secret")


def case_mixed(binary, scratch):
    h = Box(binary, scratch, "mixed")
    nodes = [{"id": "s", "kind": "literal", "text": "x"},
             {"id": "k", "kind": "command", "command": h.recorder("say", "from-command", output="stdout")},
             {"id": "c", "kind": "container", "container": box("cat")}]
    path = h.write_plan(nodes)
    both = ["--containers", "--commands", str(h.work), "--authorize-launch"]
    denied = h.run(path, grant=["--containers", "--authorize-launch"])
    expect(denied.returncode == 1 and "denied" in denied.stderr and h.empty_store() and not h.calls(),
           "--containers alone is denied " + describe(denied))
    done = h.run(path, grant=both)
    expect(cause(done) == "succeeded" and len(h.starts()) == 1 and len(h.runs()) == 1 and
           h.runs()[0]["stdin"] == hashlib.sha256(b"from-command").hexdigest(),
           "one consent for both " + describe(done))
    h.close("mixed")


def case_crash(driver, scratch, point, repeatable):
    h = Box(driver, scratch, "crash_%s_%s" % (point.replace(":", "_"), repeatable))
    name = "crash_%s_%s" % (point, repeatable)
    cs.crashed(h, point, h.plan(box("say", "done", repeatable=repeatable)), result=b"done")
    before = len(h.runs())
    expect(before == (1 if point.startswith(("after_result_sync", "after_receipt_commit")) else 0),
           "%s starts before recovery %d" % (name, before))
    stored, calls = h.snapshot(), len(h.calls())
    reserved = point.startswith("after_reserve")
    committed = point.startswith("after_receipt_commit")
    needs_grant = reserved or point.startswith(("after_dispatch", "after_result_sync")) and repeatable
    if needs_grant:
        denied = h.call("resume")
        expect(denied.returncode == 1 and "denied" in denied.stderr, name + " resume needs the flag " + describe(denied))
        denied = h.call("resume", *h.grant(), env={"DOCKER_HOST": "unix:///private/other.sock"})
        expect(denied.returncode == 1 and "denied" in denied.stderr, name + " another engine " + describe(denied))
        expect(h.snapshot() == stored and len(h.calls()) == calls, name + " a refusal changes nothing")
    if needs_grant or committed:
        done = h.call("resume", *h.grant())
    else:
        done = h.call("resume")
        expect(len(h.calls()) == calls, name + " settles without the engine %r" % h.verbs(calls))
    after = len(h.runs())
    if reserved or committed:
        expect(cause(done) == "succeeded" and after == 1, name + " runs exactly once " + describe(done))
    elif repeatable:
        expect(cause(done) == "succeeded" and after == before + 1, name + " is repeated " + describe(done))
    else:
        expect(cause(done) == "ambiguous" and after == before, name + " is never repeated " + describe(done))
    h.close(name)


def case_deadline_after_kill(driver, scratch):
    """A passed deadline with the grant removes the leftover and starts nothing.
    The driver's scripted clock decides, so no run expires before the kill."""
    h = Box(driver, scratch, "late")
    guest, _ = killed(h, h.plan(box("stubborn", repeatable=True)))
    try:
        env = {"RH_FAKE_NOW": "exact", "RH_FAKE_STRICT": "immediate", "RH_FAKE_EVIDENCE": str(h.root / "clock"),
               "RH_STORE": str(h.store), "RH_RUN_ID": "7"}
        before = len(h.calls())
        done = h.call("resume", *h.grant(), env=env)
        expect(cause(done) == "timeout" and len(h.runs()) == 1, "the deadline ends the run " + describe(done))
        expect(h.verbs(before) == ["rm"], "one removal %r" % h.verbs(before))
        expect(h.gone(guest), "the leftover is removed")
    finally:
        h.close("late")


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_values,), (case_arguments,), (case_fanout,), (case_selection,), (case_refusals,),
             (case_consent,), (case_failure,), (case_engine_error,), (case_not_removed,), (case_timeout,),
             (case_killed_once,), (case_settle_only,), (case_killed_repeat,), (case_sweep_fails,),
             (case_other_engine,), (case_secret, False), (case_secret, True), (case_mixed,)]
    cases += [(case_stopping, how) for how in ("cancel", "sigint", "run_deadline")]
    if driver:
        points = ("after_reserve:2", "after_dispatch:2", "after_result_sync", "after_receipt_commit:2")
        cases += [(case_crash, p, r) for p in points for r in (False, True)]
        cases.append((case_deadline_after_kill,))

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    cs.collected_jobs(one, cases)


# ---------------------------------------------------------------- records

def base_driver(scratch):
    """The driver of the base commit. Unavailable means failed."""
    work = Path(tempfile.mkdtemp(prefix="old.", dir=scratch))
    archive = subprocess.run(["git", "-C", str(ROOT), "archive", BASE_COMMIT, "odin"],
                             capture_output=True, timeout=TIMEOUT)
    if archive.returncode != 0:
        raise RuntimeError("the base commit is unavailable: %r" % archive.stderr)
    with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
        tar.extractall(work, filter="data")
    (work / "vendor").symlink_to(ROOT / "vendor")
    out = work / "driver"
    built = subprocess.run(["odin", "build", str(work / "odin/runhost/tests/driver"), *cs.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-out:" + str(out)],
                           capture_output=True, text=True, timeout=TIMEOUT, cwd=work)
    if built.returncode != 0:
        raise RuntimeError("the base driver does not build: " + built.stderr[-800:])
    return str(out)


def records(driver, scratch):
    old = base_driver(scratch)
    h = Box(driver, scratch, "store")
    cs.crashed(h, "after_dispatch:2", h.plan(box("say", "x")))
    stored = h.snapshot()
    h.binary = old
    for verb in ("status", "resume"):
        done = h.call(verb)
        expect(done.returncode == 1 and "invalid_plan" in done.stderr, "the base binary refuses %s %s" % (verb, describe(done)))
    expect(h.snapshot() == stored, "the base binary leaves the store unchanged")

    command = Box(old, scratch, "old_command")
    plan = cs.Home.plan(command, command.recorder("say", "old", output="stdout"))
    cs.crashed(command, "after_dispatch:2", plan, grant=cs.Home.grant(command))
    command.binary = str(Path(driver).resolve())
    done = command.call("resume")
    expect(cause(done) == "ambiguous" and not command.starts(), "a command store resumes " + describe(done))

    data = Box(old, scratch, "old_data")
    plan = data.write_plan([{"id": "s", "kind": "literal", "text": "{}"},
                            {"id": "c", "kind": "data", "data": {"op": "noko/json-compose", "config": {"payload": {}}}}])
    cs.crashed(data, "after_dispatch:2", plan, grant=[])
    data.binary = str(Path(driver).resolve())
    done = data.call("resume")
    expect(cause(done) == "succeeded", "a data store resumes " + describe(done))


# ---------------------------------------------------------------- noko

def case_surfaces(noko, scratch):
    h = Box(noko, scratch, "surfaces")
    plan = h.plan(box("say", "x"))

    def call(args, fds=()):
        env = h.env(None)
        if fds:
            cs.fd_env(env, fds)
        return subprocess.run([h.binary, *args], env=env, cwd=h.root, capture_output=True, text=True, pass_fds=fds,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    done = call(["workflow", "validate", "--check-agent", "--file", plan])
    expect(done.returncode == 0 and view(done).get("stepKinds") == [{"node": "c0", "kind": "container"}],
           "validate lists the container step " + describe(done))
    for args in (["workflow", "run", plan], ["workflow", "run", "--file", plan],
                 ["node", "run", "container", "--config", "{}"]):
        done = call(args)
        expect(done.returncode != 0 and h.empty_store(), "refused %r %s" % (args, describe(done)))
    done = call(["node", "list", "--output", "json"])
    expect(done.returncode == 0 and '"container"' not in done.stdout, "node list " + describe(done))
    expect(not h.calls(), "no surface above reaches the engine %r" % h.verbs())

    # Catalog start, call-step and event start run stored catalog snapshots
    # only, and the catalog takes no container plan.
    for part in ("config", "project"):
        (h.root / part).mkdir(mode=0o700)
    (h.root / "project" / "t.json").write_text(Path(plan).read_text())
    (h.root / "project" / "t.json").chmod(0o600)
    with cs.fixture_fds(h.root) as fds:
        expect(call(["workflow", "catalog", "init"], fds).returncode == 0, "the catalog is created")
        before = call(["workflow", "catalog", "list"], fds).stdout
        done = call(["workflow", "catalog", "import", "t", "t.json", "--request", "2" * 32, "--reason", "container"], fds)
        expect(done.returncode == 1 and "Invalid_Input" in done.stderr and
               call(["workflow", "catalog", "list"], fds).stdout == before,
               "the catalog refuses a container plan " + describe(done))

    done = h.run(plan)
    expect(cause(done) == "succeeded" and len(h.runs()) == 1, "the source run " + describe(done))
    stored = h.snapshot()
    done = call(["workflow", "rerun", "--store", str(h.store), "--run-id", "8", "--from-run", "7", "--from-step", "c0"])
    expect(done.returncode != 0 and h.snapshot() == stored and len(h.runs()) == 1, "rerun refuses " + describe(done))
    h.close("surfaces")


def one_case(name, binary, scratch):
    """One named group, for the mutation controls."""
    if name in ("cancel", "sigint", "run_deadline"):
        case_stopping(binary, scratch, name)
        return
    table = {"values": case_values, "other_engine": case_other_engine, "killed_repeat": case_killed_repeat,
             "settle_only": case_settle_only, "timeout": case_timeout}
    table[name](binary, scratch)


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
    elif len(sys.argv) == 5 and sys.argv[1] == "noko":
        mode = "noko"
        binary, scratch = str(Path(sys.argv[2]).resolve()), Path(sys.argv[4]).resolve()
    elif len(sys.argv) == 4 and sys.argv[1] in ("pure", "records", "process"):
        mode, binary, scratch = sys.argv[1], str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
    else:
        sys.exit(__doc__)
    if any(c.isspace() for c in PYTHON):
        sys.exit("container_steps: the fake engine needs a Python path without spaces, got " + PYTHON)
    scratch.mkdir(parents=True, exist_ok=True)
    if mode.startswith("case "):
        one_case(sys.argv[2], binary, scratch)
    else:
        {"pure": pure, "records": records, "process": process, "noko": case_surfaces}[mode](binary, scratch)
    print("container_steps %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


if __name__ == "__main__":
    main()
