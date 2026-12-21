#!/usr/bin/env python3
"""Real `noko workflow` runs of the five durable protocol profiles.

usage: check.py WORK_DIR NOKO_BINARY [NOKO_BINARY ...]

Each case builds fresh synthetic peers from tests/protocol_routes/child.py (one
private launcher per route, an empty private workdir, a private scratch parent)
and drives the real CLI through run, inspect, model set, cancel, a killed owner
and resume. The peer records what it saw beside itself. There is no provider,
credential, network or user data. Only paths under WORK_DIR are created.
"""
import json
import os
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHILD = (HERE.parent / "protocol_routes" / "child.py").read_text(encoding="utf-8")
# Gate: the reply waits for a release file, so a turn can be held and then ended.
GATE = '''
def gate():
    if "gate" not in OPTIONS:
        return
    note(kind="gate", pid=os.getpid())
    end = time.time() + 30
    while time.time() < end and not os.path.exists(SELF + ".release"):
        time.sleep(0.01)


def reply_text(prompt):
    gate()
'''
CHILD = CHILD.replace("\ndef reply_text(prompt):\n", GATE, 1)
if "gate()" not in CHILD:
    sys.exit("child.py layout changed: gate not installed")

ROUTES = {
    # profile: (model one, model two, options the peer needs)
    "pi-rpc": ("openai/model-one", "openai/model-two", ""),
    "cursor-acp": ("cursor-model-1", "cursor-model-2", "models"),
    "kiro-acp": ("kiro-model:1", "kiro-model:2", "models"),
    "opencode-acp": ("opencode/model-1", "opencode/model-2", ""),
    "muse-acp": ("muse-model.1", "muse-model.2", ""),
}
WF = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "askn", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "askn"}, {"id": "a", "nodeId": "ag"}, {"id": "b", "nodeId": "ag"},
              {"id": "end", "nodeId": "cp"}],
    "transitions": [
        {"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}},
        {"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}},
        {"fromStepId": "b", "target": {"kind": "local", "toStepId": "end"}},
    ],
}
FAILURES = []
CHECKED = [0]
COUNTER = [0]
PROCS = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print("FAIL:", what, file=sys.stderr, flush=True)
    return cond


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


class Case:
    def __init__(self, root, binary, routes=("pi-rpc",), scenario="ok", options=None):
        COUNTER[0] += 1
        self.binary = binary
        self.base = root / f"case{COUNTER[0]:04d}"
        self.base.mkdir(mode=0o755)
        self.store = self.base / "store"
        self.store.mkdir(mode=0o700)
        self.work = self.base / "work"
        self.work.mkdir(mode=0o700)
        os.chmod(self.work, 0o700)
        self.routes = list(routes)
        self.exe, self.scratch = {}, {}
        for route in self.routes:
            d = self.base / ("bin-" + route)
            d.mkdir(mode=0o755)
            self.exe[route] = d / "peer"
            self.exe[route].write_text(f"#!{sys.executable} -I\n" + CHILD, encoding="utf-8")
            os.chmod(self.exe[route], 0o700)
            self.scratch[route] = self.base / ("scratch-" + route)
            self.scratch[route].mkdir(mode=0o700)
            os.chmod(self.scratch[route], 0o700)
            opt = ROUTES[route][2] if options is None else options
            self.scenario(route, scenario, opt)
        self.wf = self.base / "wf.json"
        self.wf.write_text(json.dumps(WF))
        home = self.base / "caller-home"
        home.mkdir(mode=0o700)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "NOKO_PROTOCOL_CANARY": "secret-canary"}

    def scenario(self, route, name, options=""):
        Path(str(self.exe[route]) + ".scenario").write_text((name + " " + options).strip() + "\n", encoding="utf-8")

    def release(self, route):
        Path(str(self.exe[route]) + ".release").write_text("")

    def obs(self, route):
        path = Path(str(self.exe[route]) + ".obs")
        if not path.exists():
            return []
        return [json.loads(row) for row in path.read_text(encoding="utf-8").splitlines() if row]

    def starts(self, route):
        return [r for r in self.obs(route) if r.get("kind") == "start"]

    def grant(self, models=None, default=None, routes=None):
        routes = routes or self.routes
        models = models or {}
        g = ["--authorize-launch", "--workdir", str(self.work), "--default-profile", default or routes[0]]
        for route in routes:
            g += ["--profile", route, str(self.exe[route]), str(self.scratch[route]),
                  "--grant-model", models.get(route, ROUTES[route][0])]
        return g

    def args(self, verb, rid, grant=(), *tail):
        return ["workflow", verb, "--store", str(self.store), "--run-id", str(rid), *grant, *tail]

    def run(self, args, timeout=60):
        return subprocess.run([self.binary, *args], capture_output=True, text=True, timeout=timeout, env=self.env)

    def spawn(self, args):
        p = subprocess.Popen([self.binary, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                             env=self.env, start_new_session=True)
        PROCS.append(p)
        return p

    def inspect(self, rid):
        r = self.run(["workflow", "model", "inspect", "--store", str(self.store), "--run-id", str(rid)])
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def store_bytes(self):
        return {str(p.relative_to(self.store)): p.read_bytes() for p in sorted(self.store.rglob("*")) if p.is_file()}


def wait_for(fn, timeout=30):
    end = time.time() + timeout
    while time.time() < end:
        if fn():
            return True
        time.sleep(0.01)
    return False


def pid_gone(pid):
    def gone():
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        return False
    return wait_for(gone, 10)


def no_children(c, route):
    return list(c.scratch[route].iterdir()) == [] and list(c.work.iterdir()) == []


def prompts(c, route):
    return [r for r in c.obs(route) if r.get("kind") == "cmd" and r.get("name") in ("prompt", "session/prompt")]


def set_models(c, route):
    return [r.get("model") for r in c.obs(route) if r.get("kind") == "cmd" and r.get("name") in ("set_model", "session/set_model")]


def case_start_complete_status(root, binary):
    """Every route, two distinct models each, completes with joined peers."""
    for route, (m1, m2, _) in ROUTES.items():
        for model in (m1, m2):
            c = Case(root, binary, (route,))
            r = c.run(c.args("run", 3, c.grant({route: model}), str(c.wf)))
            view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
            check(r.returncode == 0 and view.get("terminal", {}).get("cause") == "succeeded",
                  f"{route} {model} completes: {r.returncode} {r.stderr!r}")
            starts = c.starts(route)
            check(len(starts) == 2 and len({s["pid"] for s in starts}) == 2, f"{route} two fresh peers: {len(starts)}")
            for s in starts:
                check(pid_gone(s["pid"]), f"{route} peer {s['pid']} joined")
                if route in ("pi-rpc", "muse-acp"):
                    check(model in s["argv"], f"{route} launch names the granted model: {s['argv']}")
                else:
                    check(s["argv"] == ["acp"], f"{route} launches acp only: {s['argv']}")
            check(len(prompts(c, route)) == 2, f"{route} two prompts")
            if route != "opencode-acp" and route != "muse-acp":
                check(set_models(c, route) == [model, model], f"{route} selects exactly the granted model: {set_models(c, route)}")
            check(no_children(c, route), f"{route} leaves no scratch child and an empty workdir")
            ri, v = c.inspect(3)
            tuples = v.get("profiles", [])
            check(ri.returncode == 0 and len(tuples) == 1 and tuples[0].get("profile") == route
                  and tuples[0].get("model") == model and tuples[0].get("effort") == "unset",
                  f"{route} inspect shows the sealed tuple: {ri.stdout!r}")
            check(str(c.base) not in ri.stdout and "secret-canary" not in ri.stdout, f"{route} inspect leaks no path")
            blob = b"".join(c.store_bytes().values())
            check(str(c.exe[route]).encode() not in blob and b"secret-canary" not in blob, f"{route} store holds no launcher path")
            st = c.run(c.args("status", 3))
            check(st.returncode == 0 and st.stdout.startswith("{") and "succeeded" in st.stdout, f"{route} final status: {st.stdout!r} {st.stderr!r}")


def case_live_switch(root, binary):
    c = Case(root, binary, ("pi-rpc", "cursor-acp"), options="gate")
    c.scenario("cursor-acp", "ok", "models gate")
    c.release("cursor-acp")
    p = c.spawn(c.args("run", 5, c.grant(), str(c.wf)))
    check(wait_for(lambda: any(r.get("kind") == "gate" for r in c.obs("pi-rpc"))), "step a is held on the default route")
    ri, v = c.inspect(5)
    check([x["profile"] for x in v.get("profiles", [])] == ["pi-rpc", "cursor-acp"], f"sealed catalog: {ri.stdout!r}")
    rs = c.run(["workflow", "model", "set", "--store", str(c.store), "--run-id", "5", "--if-revision", "0",
                "--step", "b", "--profile", "cursor-acp"])
    check(rs.returncode == 0, f"switch accepted: {rs.stderr!r}")
    # A profile outside the sealed catalog is refused and changes nothing.
    rs = c.run(["workflow", "model", "set", "--store", str(c.store), "--run-id", "5", "--if-revision", "1",
                "--step", "b", "--profile", "kiro-acp"])
    check((rs.returncode, rs.stderr) == (1, err("model set", "unauthorized_profile")), f"unsealed profile: {rs.stderr!r}")
    c.release("pi-rpc")
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"switched run completes: {p.returncode} {e!r}")
    check(len(c.starts("pi-rpc")) == 1 and len(c.starts("cursor-acp")) == 1, "step a on pi, step b on cursor")
    pa, pb = prompts(c, "pi-rpc"), prompts(c, "cursor-acp")
    check(len(pa) == 1 and len(pb) == 1 and pb[0]["size"] > pa[0]["size"], "step b receives the projected predecessor output")
    check(set_models(c, "cursor-acp") == [ROUTES["cursor-acp"][0]], "cursor receives its own granted model")
    for route in c.routes:
        check(no_children(c, route), f"{route} clean after the switch")


def case_cancel_blocked(root, binary):
    for route in ROUTES:
        c = Case(root, binary, (route,), scenario="hold")
        p = c.spawn(c.args("run", 6, c.grant(), str(c.wf)))
        check(wait_for(lambda: any(r.get("kind") == "hold" for r in c.obs(route))), f"{route} turn is blocked")
        pid = c.starts(route)[0]["pid"]
        cr = c.run(c.args("cancel", 6))
        out, e = p.communicate(timeout=60)
        view = json.loads(out) if out.startswith("{") else {}
        check(p.returncode == 130 and view.get("terminal", {}).get("cause") == "cancelled",
              f"{route} cancelled while blocked: {p.returncode} {e!r} cancel={cr.returncode} {cr.stderr!r}")
        check(pid_gone(pid), f"{route} peer joined after cancel")
        check(len(c.starts(route)) == 1, f"{route} no relaunch after cancel")
        check(no_children(c, route), f"{route} scratch removed after cancel")


def case_crash_and_resume(root, binary):
    for route in ROUTES:
        c = Case(root, binary, (route,), scenario="hold")
        p = c.spawn(c.args("run", 8, c.grant(), str(c.wf)))
        check(wait_for(lambda: any(r.get("kind") == "hold" for r in c.obs(route))), f"{route} turn outstanding")
        peer = c.starts(route)[0]["pid"]
        os.killpg(p.pid, signal.SIGKILL)  # the owner dies with its turn outstanding
        p.communicate(timeout=30)
        try:
            os.kill(peer, signal.SIGKILL)
        except ProcessLookupError:
            pass
        check(pid_gone(peer), f"{route} orphan peer is gone")
        before = c.store_bytes()
        # Denied reopens change nothing and launch nothing.
        m2 = ROUTES[route][1]
        cases = {
            "different model": c.args("resume", 8, c.grant({route: m2})),
        }
        for label, args in cases.items():
            r = c.run(args)
            check(r.returncode in (1, 2) and r.stdout == "", f"{route} resume {label} is refused: {r.returncode} {r.stderr!r}")
        exe_bytes = c.exe[route].read_bytes()
        c.exe[route].write_bytes(exe_bytes + b"\n# changed\n")
        os.chmod(c.exe[route], 0o700)
        r = c.run(c.args("resume", 8, c.grant()))
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "denied")), f"{route} replaced executable: {r.returncode} {r.stderr!r}")
        c.exe[route].write_bytes(exe_bytes)
        os.chmod(c.exe[route], 0o700)
        check(c.store_bytes() == before, f"{route} denied reopens leave durable bytes unchanged")
        check(len(c.starts(route)) == 1, f"{route} denied reopens launch nothing")
        # The exact grant reopens; the outstanding turn is never relaunched.
        r = c.run(c.args("resume", 8, c.grant()))
        check(len(c.starts(route)) == 1, f"{route} reopen starts no duplicate peer: {r.returncode} {r.stderr!r}")
        check(len(prompts(c, route)) == 1, f"{route} the prompt was sent once")
        # Resume without any grant is the existing safety-only path. It never launches.
        r = c.run(c.args("resume", 8))
        check(len(c.starts(route)) == 1 and len(prompts(c, route)) == 1, f"{route} grantless resume launches nothing: {r.returncode}")


def case_refusals(root, binary):
    route = "pi-rpc"
    c = Case(root, binary, (route, "cursor-acp"))
    empty = c.store_bytes()
    g = c.grant()
    usage = {
        "missing model grant": c.args("run", 9, g[:-2], str(c.wf)),
        "sentinel model": c.args("run", 9, c.grant({route: "pi"}), str(c.wf)),
        "pi without slash": c.args("run", 9, c.grant({route: "noslash"}), str(c.wf)),
        "model on a fixed id": c.args("run", 9, ["--authorize-launch", "--workdir", str(c.work), "--default-profile", "claude",
                                                 "--profile", "claude", str(c.exe[route]), str(c.scratch[route]),
                                                 "--grant-model", "m"], str(c.wf)),
        "duplicate id other model": c.args("run", 9, [*g, "--profile", route, str(c.exe[route]), str(c.scratch[route]),
                                                      "--grant-model", ROUTES[route][1]], str(c.wf)),
        "legacy model flag": c.args("run", 9, [*g, "--model", "x"], str(c.wf)),
        "default outside the set": c.args("run", 9, c.grant(default="muse-acp"), str(c.wf)),
        "model detached": c.args("run", 9, ["--grant-model", "a/b", *g], str(c.wf)),
    }
    for label, args in usage.items():
        r = c.run(args)
        check(r.returncode == 2 and r.stdout == "", f"usage refusal {label}: {r.returncode} {r.stderr!r}")
    # Denied authority: exit 1, empty stdout, no store write, no launch.
    (c.work / "leftover").write_text("x")
    r = c.run(c.args("run", 9, g, str(c.wf)))
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")), f"non-empty workdir: {r.returncode} {r.stderr!r}")
    (c.work / "leftover").unlink()
    os.chmod(c.scratch[route], 0o755)
    r = c.run(c.args("run", 9, g, str(c.wf)))
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")), f"open scratch parent: {r.returncode}")
    os.chmod(c.scratch[route], 0o700)
    os.chmod(c.exe[route], 0o722)
    r = c.run(c.args("run", 9, g, str(c.wf)))
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")), f"writable launcher: {r.returncode}")
    os.chmod(c.exe[route], 0o700)
    inside = c.work / "scratch"
    inside.mkdir(mode=0o700)
    bad = c.grant()
    bad[bad.index(str(c.scratch[route]))] = str(inside)
    r = c.run(c.args("run", 9, bad, str(c.wf)))
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")), f"scratch inside workdir: {r.returncode}")
    inside.rmdir()
    # An invalid unused entry still denies the whole set.
    os.chmod(c.exe["cursor-acp"], 0o722)
    r = c.run(c.args("run", 9, g, str(c.wf)))
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")), f"invalid unused entry: {r.returncode}")
    os.chmod(c.exe["cursor-acp"], 0o700)
    # The durable store never equals, holds or sits inside the workdir or a private root.
    inner = c.scratch[route] / "inner-store"
    inner.mkdir(mode=0o700)
    outer = c.base / "outer-store"
    outer.mkdir(mode=0o700)
    held = outer / "scratch"
    held.mkdir(mode=0o700)
    held_grant = c.grant()
    held_grant[held_grant.index(str(c.scratch[route]))] = str(held)
    overlaps = {
        "store equals the workdir": (c.work, g),
        "store equals a private root": (c.scratch[route], g),
        "store inside a private root": (inner, g),
        "store holds a private root": (outer, held_grant),
    }
    for label, (store, grant) in overlaps.items():
        args = ["workflow", "run", "--store", str(store), "--run-id", "9", *grant, str(c.wf)]
        r = c.run(args)
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")), f"{label}: {r.returncode} {r.stderr!r}")
    check(list(c.work.iterdir()) == [] and list(inner.iterdir()) == [] and list(held.iterdir()) == []
          and list(outer.iterdir()) == [held], "store overlap refusals write nothing")
    inner.rmdir()
    check(c.store_bytes() == empty, "every refusal leaves the store untouched")
    for rt in c.routes:
        check(c.starts(rt) == [], f"{rt} was never launched by a refusal")
    # A model name never selects a profile.
    r = c.run(c.args("run", 9, [*g, "--profile", "openai/model-one"], str(c.wf)))
    check(r.returncode == 2, f"a model name is not a profile: {r.returncode}")


def case_peer_failures(root, binary):
    for route in ROUTES:
        for scenario in ("tool", "denied", "eof", "model_reject"):
            if scenario == "tool" and route != "pi-rpc":
                continue
            if scenario == "model_reject" and route in ("opencode-acp", "muse-acp"):
                continue  # these routes never select a model over the wire
            c = Case(root, binary, (route,), scenario=scenario)
            r = c.run(c.args("run", 4, c.grant(), str(c.wf)), timeout=60)
            view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
            cause = view.get("terminal", {}).get("cause")
            check(r.returncode != 0 and cause not in (None, "succeeded"), f"{route} {scenario} fails closed: {r.returncode} {cause}")
            for s in c.starts(route):
                check(pid_gone(s["pid"]), f"{route} {scenario} peer joined")
            check(len(c.starts(route)) == 1, f"{route} {scenario} is not retried")
            check(no_children(c, route), f"{route} {scenario} leaves no child")


def main():
    work = Path(sys.argv[1])
    binaries = sys.argv[2:]
    if not work.is_absolute() or not binaries or not all(os.path.isabs(b) for b in binaries):
        sys.exit("usage: check.py ABSOLUTE_WORK_DIR ABSOLUTE_NOKO [ABSOLUTE_NOKO ...]")
    work.mkdir(mode=0o700, exist_ok=True)
    for index, binary in enumerate(binaries):
        root = work / f"build{index}"
        root.mkdir(mode=0o700)
        for name, fn in list(globals().items()):
            if not name.startswith("case_") or not callable(fn):
                continue
            try:
                fn(root, binary)
            except Exception as exc:
                check(False, f"{name} raised {exc!r} for {binary}")
            for p in PROCS:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                try:
                    p.communicate(timeout=30)
                except subprocess.TimeoutExpired:
                    check(False, "an owner outlived its case")
            PROCS.clear()
    print(f"checked={CHECKED[0]} failures={len(FAILURES)}")
    sys.exit(1 if FAILURES else 0)


main()
