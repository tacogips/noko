#!/usr/bin/env python3
"""End-to-end launch-profile checks against the built noko CLI.

usage: check.py ABSOLUTE_PATH_TO_NOKO

Drives `noko workflow run|resume|model inspect|model set` with three offline
protocol fakes (fake_provider.py installed as `claude`, `codex` and `agy`).
No network, no account, no terminal. Every launch is observed independently
through the fake's own records: the model it negotiated, the effort, its
complete environment, its home directory at start and the exact prompt text.
Synchronization uses the fakes' rendezvous files and process exit, never
sleeps as evidence. Scratch lives under the Raven run directory.
"""
import functools
import hashlib
import json
import os
import re
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

if len(sys.argv) not in (2, 3) or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [ABSOLUTE_PATH_TO_DRIVER_NOKO]")
BIN = sys.argv[1]
DRIVER = sys.argv[2] if len(sys.argv) == 3 else None
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
import sources  # noqa: E402

WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="launch-profiles-", dir=active_run() or (ROOT / ".raven").resolve(strict=True))))
CANARY = "canary-7f3a9c"
ENV = {"PATH": "/usr/bin:/bin", "NOKO_CANARY_SECRET": CANARY}
MODELS = {"claude": sources.CURRENT, "codex": "fake-codex-model", "agy": "fake-agy-model"}
FAKE = (Path(__file__).resolve().parent / "fake_provider.py").read_text()

failures = []
checked = 0
procs = []


# Variables the interpreter or macOS itself adds to a child process. They are
# not provider launch grants; production filtering is untouched and everything
# else must match the granted set exactly.
INTERPRETER_EXTRAS = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING", "PWD", "OLDPWD", "SHLVL", "_"}


def granted_env(env):
    return {k: v for k, v in env.items() if k not in INTERPRETER_EXTRAS}


def fixture_text(body, interpreter=None, force_wrapper=False):
    """Executable text that runs `body` under the logical interpreter path.

    The logical sys.executable is used (never its realpath). A path with
    whitespace or a long shebang cannot appear in a `#!` line, so a fixed
    /bin/sh header re-executes the interpreter from a quoted path; the same
    line is a harmless string expression in Python.
    """
    interpreter = interpreter or sys.executable
    plain = (not force_wrapper and len(interpreter) < 100
             and not any(ch.isspace() for ch in interpreter))
    if plain:
        return f"#!{interpreter}\n{body}"
    if any(ch in interpreter for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixture header")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, timeout=60, env=None, binary=None):
    return subprocess.run([binary or BIN, *args], capture_output=True, text=True, timeout=timeout, env=env or ENV)


def spawn(args):
    p = subprocess.Popen([BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV,
                         start_new_session=True)
    procs.append(p)
    return p


def wait_for(path, timeout=30):
    end = time.time() + timeout
    while time.time() < end:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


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


class Case:
    n = 0

    def __init__(self):
        Case.n += 1
        self.dir = WORK / f"case{Case.n}"
        self.dir.mkdir()
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.rec = self.dir / "record"
        self.rec.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir(mode=0o700)
        self.priv = self.dir / "priv"
        self.priv.mkdir(mode=0o700)
        # Codex roots must sit inside the workdir; agy roots must not.
        self.roots = {"claude": self.priv / "claude", "codex": self.wd / "codex-root", "agy": self.priv / "agy"}
        self.exe = {}
        for role in MODELS:
            self.roots[role].mkdir(mode=0o700)
            os.chmod(self.roots[role], 0o700)
            d = self.dir / f"bin-{role}"
            d.mkdir()
            exe = d / role
            exe.write_text(fixture_text(FAKE.replace("__RECORD__", str(self.rec))))
            exe.chmod(0o755)
            self.exe[role] = exe
        self.wf = self.dir / "wf.json"
        self.wf.write_text(json.dumps(WF))
        self.expect_claude(MODELS["claude"])

    def expect_claude(self, model):
        """The fake claude replies only for this exact model and medium effort."""
        (self.rec / "expect-claude").write_text(json.dumps({"--model": model, "--effort": "medium"}))

    def grant(self, default="claude", roles=("claude", "codex", "agy"), models=MODELS):
        """The profile grant. A role absent from `models` gets no --grant-model."""
        g = ["--authorize-launch", "--workdir", str(self.wd), "--default-profile", default]
        for r in roles:
            g += ["--profile", r, str(self.exe[r]), str(self.roots[r])]
            if r in models:
                g += ["--grant-model", models[r]]
        return g

    def base(self, rid):
        return ["--store", str(self.store), "--run-id", str(rid)]

    def launches(self):
        log = self.rec / "launches.log"
        if not log.exists():
            return []
        return [json.loads(line) for line in log.read_text().splitlines() if line.strip()]

    def inspect(self, rid, binary=None):
        r = run(["workflow", "model", "inspect", *self.base(rid)], binary=binary)
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def set(self, rid, rev, steps, profile, binary=None):
        args = ["workflow", "model", "set", *self.base(rid), "--if-revision", str(rev)]
        for s in steps:
            args += ["--step", s]
        args += ["--profile", profile]
        r = run(args, binary=binary)
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def write_wf(self, wf):
        path = self.dir / "wf2.json"
        path.write_text(json.dumps(wf))
        return path

    def hold(self, role):
        (self.rec / f"hold-{role}").write_text("")

    def release(self, role):
        (self.rec / f"release-{role}").write_text("")


def tuple_of(entry):
    return None if entry is None else (entry["profile"], entry["model"])


def verify_isolation(c, x):
    """Route-appropriate isolated environment of one observed launch.

    Claude and Codex homes are direct fresh children of their private root.
    Antigravity's Miko adapter lays out HOME/TMP/TMPDIR itself, but always
    inside its own fresh child of the private root.
    """
    role = x["role"]
    env = granted_env(x["env"])
    root = c.roots[role]
    home = Path(env["HOME"]) if "HOME" in env else None
    if role == "agy":
        child = None
        if home is not None:
            for parent in home.parents:
                if parent.parent == root:
                    child = parent
                    break
            if home.parent == root:
                child = home
        check(child is not None and child.name.startswith("c-"),
              f"agy HOME is confined under its fresh child of the private root: {home}")
        for var in ("TMP", "TMPDIR"):
            if var in env:
                t = Path(env[var])
                check(root in t.parents, f"agy {var} stays under the private root: {t}")
    else:
        check(home is not None and home.parent == root and home.name.startswith("c-"),
              f"{role} home is a fresh child of its private root: {home}")
        check(x["home_listing"] == [], f"{role} child starts empty: {x['home_listing']}")
    check(CANARY not in json.dumps(x) and "NOKO_CANARY_SECRET" not in env, f"no ambient secret reaches {role}")


def exact_claude_argv(argv, model):
    """Exactly one `--model model` and one `--effort medium`, in no other spelling."""
    for flag, value in (("--model", model), ("--effort", "medium")):
        at = [i for i, a in enumerate(argv) if a == flag]
        if len(at) != 1 or argv[at[0] + 1:at[0] + 2] != [value] or any(a.startswith(flag + "=") for a in argv):
            return False
    return True


def verify_route(c, x):
    """Negotiated model, effort and environment of one launch of its route."""
    role = x["role"]
    check(x["model"] == MODELS[role], f"{role} negotiates its sealed model: {x['model']}")
    if role == "agy":
        check(x["effort"] is None, f"agy receives no effort: {x['effort']}")
    else:
        check(x["effort"] == "medium", f"{role} runs at medium effort: {x['effort']}")
    verify_isolation(c, x)
    env = granted_env(x["env"])
    if role == "claude":
        check(exact_claude_argv(x["argv"], MODELS["claude"]), f"claude argv names one model and effort: {x['argv']}")
        check(x["cwd"] == str(c.wd), f"claude runs in the granted workdir: {x['cwd']}")
        check(set(env) == {"HOME", "PATH"}, f"claude env is exactly HOME and PATH: {sorted(env)}")
    if role == "codex":
        check(env.get("CODEX_HOME") == env.get("HOME"), "codex HOME equals CODEX_HOME")
        check(set(env) == {"HOME", "CODEX_HOME"} and "NOKO_CANARY_SECRET" not in env,
              f"codex env is exactly HOME and CODEX_HOME: {sorted(env)}")


def case_live_selection_and_race():
    """Hold a live turn, race two conflicting sets, retry the winner, finish."""
    c = Case()
    c.hold("claude")
    p = spawn(["workflow", "run", *c.base(7), *c.grant(), str(c.wf)])
    check(wait_for(c.rec / "launch-claude"), "step a launches on the default profile")
    kids = sorted(c.roots["claude"].iterdir())
    check(len(kids) == 1 and kids[0].name.startswith("c-7-") and kids[0].parent == c.roots["claude"],
          f"live dispatch owns exactly one fresh child of its private root: {[k.name for k in kids]}")
    r, v = c.inspect(7)
    check(r.returncode == 0 and v.get("mode") == "profiles" and v.get("model_revision") == "0", f"inspect while owner is live: {r.stderr!r}")
    check([x["profile"] for x in v.get("profiles", [])] == ["claude", "codex", "agy"], f"sealed tuples: {v.get('profiles')}")
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(tuple_of(steps["a"]["last_dispatched"]) == ("claude", MODELS["claude"]) and steps["b"]["last_dispatched"] is None,
          f"last dispatched is null before Dispatch: {steps}")
    # Two conflicting requests at one revision: exactly one winner.
    results = []
    ps = [subprocess.Popen([BIN, "workflow", "model", "set", *c.base(7), "--if-revision", "0", "--step", "b", "--profile", prof],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV) for prof in ("codex", "agy")]
    for q, prof in zip(ps, ("codex", "agy")):
        out, e = q.communicate(timeout=60)
        results.append((prof, q.returncode, out, e))
    winners = [x for x in results if x[1] == 0]
    check(len(winners) == 1, f"one winner of the race: {[(x[0], x[1], x[3]) for x in results]}")
    loser = [x for x in results if x[1] != 0]
    check(len(loser) == 1 and loser[0][3] in (err("model set", "stale_revision"), err("model set", "unknown_model_request")),
          f"the loser is refused: {loser}")
    win = winners[0][0]
    r, v = c.set(7, 0, ["b"], win)
    check(r.returncode == 0 and v.get("result", {}).get("outcome") == "duplicate" and v["result"]["revision"] == "1",
          f"exact retry returns the original revision: {r.stdout!r} {r.stderr!r}")
    r, v = c.inspect(7)
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(v.get("model_revision") == "1" and tuple_of(steps["b"]["desired"]) == (win, MODELS[win])
          and tuple_of(steps["a"]["desired"]) == ("claude", MODELS["claude"]), f"desired per step: {steps}")
    check(tuple_of(steps["a"]["last_dispatched"]) == ("claude", MODELS["claude"]), "live step a is unchanged")
    c.release("claude")
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"run completes: {p.returncode} {e!r}")
    ls = c.launches()
    check([x["role"] for x in ls] == ["claude", win], f"launch order and providers: {[x['role'] for x in ls]}")
    if len(ls) == 2:
        a, b = ls
        check(a["model"] == MODELS["claude"] and b["model"] == MODELS[win], f"models received: {a['model']} {b['model']}")
        check(f"claude:{MODELS['claude']}:1" in b["prompt"], f"b receives the projected predecessor output: {b['prompt']!r}")
        check(b["prompt"] != a["prompt"], "each turn starts fresh with its own projected bytes")
        for x in ls:
            env = granted_env(x["env"])
            check(CANARY not in json.dumps(x), f"no ambient canary reaches {x['role']}")
            check("NOKO_CANARY_SECRET" not in env, f"no ambient variable reaches {x['role']}")
            verify_isolation(c, x)
        check(a["effort"] in ("medium", None) and set(granted_env(a["env"])) == {"HOME", "PATH"}, f"claude env: {sorted(a['env'])}")
        if win == "codex":
            check(granted_env(b["env"]).get("CODEX_HOME") == b["env"]["HOME"], "codex HOME equals CODEX_HOME")
    for role, root in c.roots.items():
        check(list(root.iterdir()) == [], f"teardown removed every child under the {role} root")
    blob = b"".join(f.read_bytes() for f in c.store.rglob("*") if f.is_file())
    check(CANARY.encode() not in blob, "no canary in durable state")
    for path in (str(c.dir), "/bin/", str(c.exe["claude"])):
        check(path.encode() not in (c.store / f"h-{7:016x}" / "models.hist").read_bytes(), f"history stores no path {path[-12:]}")
    r, v = c.inspect(7)
    check(r.returncode == 0 and r.stdout.count(str(c.dir)) == 0 and CANARY not in r.stdout, "inspect emits no path or secret")
    return c


def case_limits_and_refusals():
    c = Case()
    c.hold("codex")
    p = spawn(["workflow", "run", *c.base(8), *c.grant("codex", ("codex", "agy")), str(c.wf)])
    check(wait_for(c.rec / "launch-codex"), "default codex profile launches step a")
    r, v = c.set(8, 0, ["b"], "claude")
    check(r.returncode == 1 and r.stderr == err("model set", "unauthorized_profile"), f"unsealed target is refused: {r.stderr!r}")
    r, v = c.set(8, 0, ["b"], "codex")
    check(r.returncode == 1 and r.stderr == err("model set", "no_change"), f"all-no-op request is refused: {r.stderr!r}")
    r, v = c.set(8, 1, ["b"], "agy")
    check(r.returncode == 1 and r.stderr == err("model set", "future_revision"), f"future revision: {r.stderr!r}")
    r, v = c.set(8, 0, ["start"], "agy")
    check(r.returncode == 1, f"non-agent step is refused: {r.stderr!r}")
    r, v = c.set(8, 0, ["b", "b"], "agy")
    check(r.returncode == 2, f"repeated step is usage: {r.returncode}")
    # 64 successful requests, then the 65th is refused; the first stays idempotent.
    for i in range(64):
        prof = "agy" if i % 2 == 0 else "codex"
        r, v = c.set(8, i, ["b"], prof)
        if r.returncode != 0:
            check(False, f"request {i + 1} accepted: {r.stderr!r}")
            break
    r, v = c.set(8, 64, ["b"], "agy")
    check(r.returncode == 1 and r.stderr == err("model set", "exhausted"), f"65th request exhausted: {r.stderr!r}")
    r, v = c.set(8, 0, ["b"], "agy")
    check(r.returncode == 0 and v["result"]["outcome"] == "duplicate", "first request is still an exact retry after exhaustion")
    r, v = c.set(8, 1, ["b"], "claude")
    check(r.returncode == 1, "stale request is refused")
    r, v = c.inspect(8)
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(v.get("model_revision") == "64" and tuple_of(steps["b"]["desired"]) == ("codex", MODELS["codex"]),
          f"refused stale and unauthorized requests changed nothing: {v.get('model_revision')} {steps.get('b')}")
    # Release the held Codex turn and require a clean, orphan-free completion.
    c.release("codex")
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"released run completes cleanly: {p.returncode} {e!r}")
    check([x["role"] for x in c.launches()] == ["codex", "codex"],
          f"step b follows its final desired profile: {[x['role'] for x in c.launches()]}")
    homes = [x["env"].get("HOME") for x in c.launches()]
    check(len(homes) == 2 and homes[0] != homes[1] and None not in homes,
          "each dispatch of the same provider gets its own fresh private child")


def case_fixture_portability():
    """A fixture interpreter path with whitespace or a long shebang still runs."""
    base = WORK / "with space"
    base.mkdir()
    script = base / "probe"
    body = "import sys\nprint('ok', len(sys.argv) - 1)\n"
    plain_env = {"PATH": "/usr/bin:/bin"}
    for force in (False, True):
        script.write_text(fixture_text(body, force_wrapper=force))
        script.chmod(0o755)
        r = subprocess.run([str(script), "x", "y z"], capture_output=True, text=True, timeout=30, env=plain_env)
        check((r.returncode, r.stdout) == (0, "ok 2\n"), f"fixture runs from a path with spaces (wrapper={force}): {r.returncode} {r.stderr!r}")
    long_dir = base / ("d" * 120)
    long_dir.mkdir()
    fake_py = long_dir / "python"
    fake_py.symlink_to(os.path.realpath(sys.executable))
    text = fixture_text(body, interpreter=str(fake_py))
    script.write_text(text)
    r = subprocess.run([str(script), "x"], capture_output=True, text=True, timeout=30, env=plain_env)
    check((r.returncode, r.stdout) == (0, "ok 1\n"), f"long and spaced interpreter path uses the wrapper: {r.returncode} {r.stderr!r}")
    check(text.startswith("#!/bin/sh\n"), "wrapper chosen for a long path")
    check(fixture_text(body, interpreter="/usr/bin/python3").startswith("#!/usr/bin/python3\n"), "short plain path stays a direct shebang")


def case_invalid_grants():
    c = Case()
    base = ["workflow", "run", *c.base(9)]
    # Wrong default (not in the catalog) and every malformed spelling are usage.
    r = run([*base, *c.grant("agy", ("claude", "codex")), str(c.wf)])
    check(r.returncode == 2 and r.stdout == "", f"default outside the catalog: {r.returncode} {r.stderr!r}")
    mixed = run([*base, *c.grant(), "--claude", str(c.exe["claude"]), str(c.wf)])
    check(mixed.returncode == 2, "mixed legacy and profile syntax is usage")
    # Preflight failures happen before anything durable exists.
    os.chmod(c.roots["claude"], 0o755)
    r = run([*base, *c.grant(), str(c.wf)])
    check((r.returncode, r.stderr) == (1, err("run", "denied")), f"group-readable private root: {r.returncode} {r.stderr!r}")
    os.chmod(c.roots["claude"], 0o700)
    outside = c.priv / "codex-outside"
    outside.mkdir(mode=0o700)
    g = c.grant()
    g[g.index(str(c.roots["codex"]))] = str(outside)
    r = run([*base, *g, str(c.wf)])
    check((r.returncode, r.stderr) == (1, err("run", "denied")), f"codex root outside the workdir: {r.returncode}")
    agy_bad = c.dir / "bin-agy" / "not-agy"
    agy_bad.write_bytes(c.exe["agy"].read_bytes())
    agy_bad.chmod(0o755)
    g = c.grant()
    g[g.index(str(c.exe["agy"]))] = str(agy_bad)
    r = run([*base, *g, str(c.wf)])
    check((r.returncode, r.stderr) == (1, err("run", "denied")), f"agy executable name: {r.returncode}")
    link = c.dir / "link-claude"
    link.symlink_to(c.exe["claude"])
    g = c.grant()
    g[g.index(str(c.exe["claude"]))] = str(link)
    r = run([*base, *g, str(c.wf)])
    check((r.returncode, r.stderr) == (1, err("run", "denied")), f"non-canonical executable path: {r.returncode}")
    check(c.launches() == [], "no provider started by any refused grant")
    check(not any(c.store.iterdir()), "refused grants leave no durable state")
    # A non-private workdir is refused before any durable state when a Codex
    # entry exists (alone or unused beside a default), never after Dispatch.
    os.chmod(c.wd, 0o755)
    for default, roles in (("codex", ("codex",)), ("claude", ("claude", "codex"))):
        r = run([*base, *c.grant(default, roles), str(c.wf)])
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "denied")),
              f"0755 workdir with codex {roles}: {r.returncode} {r.stderr!r}")
    check(not any(c.store.iterdir()), "0755 workdir with codex leaves no journal or Dispatch")
    check(not any(c.roots["codex"].iterdir()), "0755 workdir with codex creates no child home")
    check(c.launches() == [], "0755 workdir with codex starts no provider")
    # Without a Codex entry the same workdir is not denied at preflight.
    c3 = Case()
    os.chmod(c3.wd, 0o755)
    r = run(["workflow", "run", *c3.base(10), *c3.grant("claude", ("claude", "agy")), str(c3.wf)])
    check(r.returncode == 0, f"0755 workdir without codex is admitted: {r.returncode} {r.stderr!r}")
    # The private workdir with the same Codex grants still succeeds.
    c2 = Case()
    r = run(["workflow", "run", *c2.base(9), *c2.grant(), str(c2.wf)])
    check(r.returncode == 0, f"0700 workdir with codex succeeds: {r.returncode} {r.stderr!r}")
    c4 = Case()
    r = run(["workflow", "run", *c4.base(12), *c4.grant("codex", ("codex",)), str(c4.wf)])
    check(r.returncode == 0, f"0700 workdir with codex only succeeds: {r.returncode} {r.stderr!r}")


def case_resume_after_kill():
    """Interrupt a held owner, select while no owner exists, resume elsewhere."""
    c = Case()
    c.hold("claude")
    p = spawn(["workflow", "run", *c.base(11), *c.grant(), str(c.wf)])
    check(wait_for(c.rec / "launch-claude"), "step a is live")
    p.send_signal(signal.SIGKILL)
    p.communicate(timeout=30)
    before = len(c.launches())
    r, v = c.set(11, 0, ["a", "b"], "agy")
    check(r.returncode == 0 and v.get("result", {}).get("outcome") == "appended" and v["result"]["revision"] == "1",
          f"control works with no owner: {r.returncode} {r.stdout!r} {r.stderr!r}")
    # A replaced binary is refused on resume, before any recovery mutation.
    c.exe["codex"].write_text(c.exe["codex"].read_text() + "\n# replaced\n")
    r = run(["workflow", "resume", *c.base(11), *c.grant()])
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "denied")), f"replaced binary: {r.returncode} {r.stderr!r}")
    c.exe["codex"].write_text(c.exe["codex"].read_text().replace("\n# replaced\n", ""))
    # A grant with a missing entry is also refused.
    r = run(["workflow", "resume", *c.base(11), *c.grant(roles=("claude", "codex"))])
    check((r.returncode, r.stderr) == (1, err("resume", "denied")), f"incomplete grant: {r.returncode}")
    r = run(["workflow", "resume", *c.base(11), *c.grant("codex")])
    check((r.returncode, r.stderr) == (1, err("resume", "denied")), f"different default: {r.returncode}")
    check(len(c.launches()) == before, "denied resumes launch nothing")
    r = run(["workflow", "resume", *c.base(11), *c.grant()])
    after = c.launches()
    check(r.returncode == 1, f"missing receipt of the dispatched step ends uncertain, not success: {r.returncode} {r.stderr!r}")
    view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(view.get("terminal", {}).get("cause") == "ambiguous", f"resume reports the ambiguous terminal: {r.stdout[:200]!r}")
    check(len(after) == before and sum(1 for x in after if x["role"] == "claude") == 1,
          "the committed Dispatch of step a is never reissued and no unapproved dispatch follows")
    r2, v2 = c.inspect(11)
    check(r2.returncode == 0 and v2.get("model_revision") == "1", f"history survives reopen: {r2.stderr!r}")


def case_all_three_routes():
    """Each route is driven end to end: Codex then Antigravity, then Claude."""
    c = Case()
    c.hold("codex")
    p = spawn(["workflow", "run", *c.base(21), *c.grant("codex"), str(c.wf)])
    check(wait_for(c.rec / "launch-codex"), "step a launches on codex")
    r, v = c.set(21, 0, ["b"], "agy")
    check(r.returncode == 0 and v.get("result", {}).get("outcome") == "appended", f"select agy for b: {r.stderr!r}")
    c.release("codex")
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"codex then agy run completes: {p.returncode} {e!r}")
    ls = c.launches()
    check([x["role"] for x in ls] == ["codex", "agy"], f"routes in order: {[x['role'] for x in ls]}")
    for x in ls:
        verify_route(c, x)
    if len(ls) == 2:
        check(f"codex:{MODELS['codex']}" in ls[1]["prompt"], f"agy receives the projected codex output: {ls[1]['prompt']!r}")
    for role, root in c.roots.items():
        check(list(root.iterdir()) == [], f"teardown removed every child under the {role} root")

    d = Case()
    p = spawn(["workflow", "run", *d.base(22), *d.grant(), str(d.wf)])
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"claude-only run completes: {p.returncode} {e!r}")
    ls = d.launches()
    check([x["role"] for x in ls] == ["claude", "claude"], f"claude route twice: {[x['role'] for x in ls]}")
    for x in ls:
        verify_route(d, x)


def case_crash_leftover_in_private_root():
    """A crashed turn's directory in the private root is never reused or touched."""
    c = Case()
    stale = c.roots["claude"] / "c-23-leftover"
    stale.mkdir(mode=0o700)
    marker = stale / "marker"
    marker.write_text("stale")
    p = spawn(["workflow", "run", *c.base(23), *c.grant(), str(c.wf)])
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"run is not blocked by crash leftovers: {p.returncode} {e!r}")
    ls = c.launches()
    check(len(ls) == 2 and all(Path(x["env"]["HOME"]).parent != stale for x in ls) and
          len({x["env"]["HOME"] for x in ls}) == 2, "dispatches use fresh children, never the leftover")
    check(marker.read_text() == "stale" and sorted(k.name for k in c.roots["claude"].iterdir()) == ["c-23-leftover"],
          "the leftover is neither inspected nor removed and nothing else remains")


def case_tampered_history_anchor():
    """A bad historical anchor digest with a recomputed checksum fails closed."""
    import hashlib
    c = Case()
    c.hold("claude")
    p = spawn(["workflow", "run", *c.base(24), *c.grant(), str(c.wf)])
    check(wait_for(c.rec / "launch-claude"), "step a is live")
    r, v = c.set(24, 0, ["b"], "codex")
    check(r.returncode == 0, f"select codex for b: {r.stderr!r}")
    hist = c.store / f"h-{24:016x}" / "models.hist"
    data = bytearray(hist.read_bytes())
    row0 = 8 + 8 + 32 + 32 + 4  # magic, run id, definition, policy, count
    digest_at = row0 + 4 + 8  # row revision, anchor revision
    data[digest_at] ^= 0xFF
    data[-32:] = hashlib.sha256(bytes(data[:-32])).digest()
    with open(hist, "r+b") as handle:  # in place: same file identity
        handle.write(bytes(data))
    r, v = c.inspect(24)
    check(r.returncode == 1 and r.stdout == "", f"inspect refuses the tampered history: {r.returncode} {r.stderr!r}")
    r, v = c.set(24, 1, ["b"], "agy")
    check(r.returncode == 1 and v == {}, f"set refuses the tampered history: {r.returncode} {r.stderr!r}")
    c.release("claude")
    out, e = p.communicate(timeout=60)
    check(p.returncode != 0, f"owner fails closed before the next dispatch: {p.returncode}")
    check([x["role"] for x in c.launches()] == ["claude"], f"no provider launched from tampered history: {[x['role'] for x in c.launches()]}")


def driver_run(args, crash):
    return subprocess.run([DRIVER, *args], capture_output=True, text=True, timeout=60,
                          env=dict(ENV, RH_CRASH_POINT=crash))


def case_safe_boundary_resume():
    """Owner dies right after step a's receipt; select b; resume in a new process."""
    if DRIVER is None:
        check(False, "driver build supplied for safe-boundary cuts")
        return
    best = None
    for n in range(1, 6):
        c = Case()
        r = driver_run(["workflow", "run", *c.base(31), *c.grant(), str(c.wf)], f"after_receipt_commit:{n}")
        got = len(c.launches())
        if r.returncode == 42 and got == 1:
            best = c
        if r.returncode != 42 or got >= 2:
            break
    check(best is not None, "a cut after step a's receipt and before step b's dispatch exists")
    if best is None:
        return
    c = best
    hist = c.store / f"h-{31:016x}"
    r, v0 = c.inspect(31)
    check(r.returncode == 0 and v0.get("terminal") is not True, f"run is interrupted, not terminal: {r.stderr!r}")
    journal = {f.name: f.read_bytes() for f in hist.iterdir() if f.is_file() and f.name != "models.hist"}
    r, v = c.set(31, 0, ["b"], "agy")
    check(r.returncode == 0 and v.get("result", {}).get("outcome") == "appended", f"select with no owner: {r.stderr!r}")
    steps = {s["step"]: s for s in c.inspect(31)[1].get("steps", [])}
    check(tuple_of(steps["a"]["last_dispatched"]) == ("claude", MODELS["claude"]) and steps["b"]["last_dispatched"] is None
          and tuple_of(steps["b"]["desired"]) == ("agy", MODELS["agy"]), f"per-step state before resume: {steps}")
    # Drift in the unused codex grant alone denies the resume.
    codex = c.exe["codex"].read_text()
    c.exe["codex"].write_text(codex + "\n# drift\n")
    r = run(["workflow", "resume", *c.base(31), *c.grant()])
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "denied")) and len(c.launches()) == 1,
          f"drift in an unused grant denies resume: {r.returncode} {r.stderr!r}")
    c.exe["codex"].write_text(codex)
    r = run(["workflow", "resume", *c.base(31), *c.grant()])
    check(r.returncode == 0, f"resume in another process completes: {r.returncode} {r.stderr!r}")
    ls = c.launches()
    check([x["role"] for x in ls] == ["claude", "agy"], f"old result kept, next dispatch on the new profile: {[x['role'] for x in ls]}")
    if len(ls) == 2:
        check(f"claude:{MODELS['claude']}" in ls[1]["prompt"], f"b receives a's accepted output: {ls[1]['prompt']!r}")
        verify_route(c, ls[1])
    # "receipt" is the atomically replaced head pointer (renameat per commit),
    # so it is not append-only; every other file is journal evidence and must
    # keep its earlier bytes as an exact prefix.
    evidence = {n: d for n, d in journal.items() if n != "receipt"}
    check(len(evidence) > 0, f"append-only journal evidence was captured: {sorted(journal)}")
    check("receipt" in journal and (hist / "receipt").is_file(), "the replaced head receipt still exists after resume")
    for name, data in evidence.items():
        now = (hist / name).read_bytes()
        check(now[:len(data)] == data, f"journal prefix {name[:12]} is unchanged by select and resume")
    steps = {s["step"]: s for s in c.inspect(31)[1].get("steps", [])}
    check(tuple_of(steps["a"]["desired"]) == ("claude", MODELS["claude"]), "untouched step a keeps its profile")


def case_history_publication_cuts():
    """A requester dying around the models.hist rename leaves a convergent state."""
    if DRIVER is None:
        check(False, "driver build supplied for publication cuts")
        return
    for cut, rid, want in (("history_before_rename", 32, "0"), ("history_after_rename", 33, "1")):
        c = Case()
        c.hold("claude")
        p = spawn(["workflow", "run", *c.base(rid), *c.grant(), str(c.wf)])
        check(wait_for(c.rec / "launch-claude"), f"{cut}: owner reaches step a")
        args = ["workflow", "model", "set", *c.base(rid), "--if-revision", "0", "--step", "b", "--profile", "codex"]
        r = driver_run(args, cut)
        check(r.returncode == 42, f"{cut}: requester dies at the cut: {r.returncode} {r.stderr!r}")
        r, v = c.inspect(rid)
        check(r.returncode == 0 and v.get("model_revision") == want, f"{cut}: one whole image is visible: {v.get('model_revision')}")
        r, v = c.set(rid, 0, ["b"], "codex")
        out = "appended" if want == "0" else "duplicate"
        check(r.returncode == 0 and v.get("result", {}).get("outcome") == out, f"{cut}: retry is {out}: {r.stderr!r}")
        c.release("claude")
        o, e = p.communicate(timeout=60)
        check(p.returncode == 0, f"{cut}: run completes: {p.returncode} {e!r}")
        check([x["role"] for x in c.launches()] == ["claude", "codex"], f"{cut}: b dispatches on the selected profile")


def local(src, dst, **extra):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst, **extra}}


def fanout(src, worker, join, items, conc):
    return {"fromStepId": src, "target": {"kind": "fanout", "targetStepId": worker, "joinStepId": join,
                                           "fanoutDecl": {"items": items, "concurrency": conc}}}


NODES = [{"id": "askn", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}]
REVIEW_WF = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start", "nodes": NODES,
    "steps": [{"id": "start", "nodeId": "askn"}, {"id": "review", "nodeId": "ag"}, {"id": "repair", "nodeId": "ag"},
              {"id": "rereview", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
    "transitions": [local("start", "review"), local("review", "repair"), local("repair", "rereview"),
                    local("rereview", "end")],
}
FANOUT_WF = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
    "transitions": [fanout("start", "each", "end", ["left", "right"], 2)],
}


def effect_of(view, rev, step):
    row = view["requests"][rev - 1]
    return {e["step"]: e["effect"] for e in row["effects"]}.get(step)


def case_review_repair_across_switch():
    """Review, repair, then a re-review step on another provider.

    The local graph never evaluates conditions, so this is a linear chain; the
    conditional review gate is the separate review-run verb (test:review-gate).
    """
    c = Case()
    c.hold("claude")
    f = c.write_wf(REVIEW_WF)
    p = spawn(["workflow", "run", *c.base(41), *c.grant(), str(f)])
    check(wait_for(c.rec / "launch-claude"), "first review is live on claude")
    r, v = c.set(41, 0, ["rereview"], "codex")
    check(r.returncode == 0 and v.get("result", {}).get("outcome") == "appended", f"select codex for review: {r.stderr!r}")
    r, v = c.inspect(41)
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(tuple_of(steps["review"]["last_dispatched"]) == ("claude", MODELS["claude"])
          and tuple_of(steps["review"]["desired"]) == ("claude", MODELS["claude"])
          and tuple_of(steps["rereview"]["desired"]) == ("codex", MODELS["codex"]),
          f"in-flight review keeps claude, only rereview desires codex: {steps}")
    c.release("claude")
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"review loop completes: {p.returncode} {e!r}")
    ls = c.launches()
    check([x["role"] for x in ls] == ["claude", "claude", "codex"],
          f"review, repair on claude then re-review on codex: {[x['role'] for x in ls]}")
    if len(ls) == 3:
        check(f"claude:{MODELS['claude']}:1" in ls[1]["prompt"], f"repair sees the failed review: {ls[1]['prompt']!r}")
        check(f"claude:{MODELS['claude']}:2" in ls[2]["prompt"], f"re-review sees the repair output: {ls[2]['prompt']!r}")
        for x in ls:
            verify_route(c, x)
    r, v = c.inspect(41)
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(v.get("terminal") is True and tuple_of(steps["rereview"]["last_dispatched"]) == ("codex", MODELS["codex"])
          and steps["rereview"]["dispatches"] == "1", f"rereview dispatched once on codex: {steps.get('rereview')}")
    check(effect_of(v, 1, "rereview") == "dispatched", f"request effect is dispatched: {v.get('requests')}")
    for role, root in c.roots.items():
        check(list(root.iterdir()) == [], f"teardown removed every child under the {role} root")


def case_fanout_child_isolation():
    """Concurrent fanout turns each own a distinct fresh child; teardown removes only those."""
    c = Case()
    c.hold("claude")
    leftover = c.roots["claude"] / "c-42-leftover"
    leftover.mkdir(mode=0o700)
    f = c.write_wf(FANOUT_WF)
    p = spawn(["workflow", "run", *c.base(42), *c.grant(), str(f)])
    end = time.time() + 30
    while time.time() < end and len(c.launches()) < 2:
        time.sleep(0.01)
    ls = c.launches()
    check(len(ls) == 2, f"both concurrent children are live together: {len(ls)}")
    homes = [x["env"].get("HOME") for x in ls]
    check(len(set(homes)) == 2 and None not in homes, f"children have distinct homes: {homes}")
    for x in ls:
        verify_isolation(c, x)
    kids = sorted(k.name for k in c.roots["claude"].iterdir())
    check(len(kids) == 3 and "c-42-leftover" in kids, f"two fresh children plus the untouched leftover: {kids}")
    c.release("claude")
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"fanout run completes: {p.returncode} {e!r}")
    check(sorted(k.name for k in c.roots["claude"].iterdir()) == ["c-42-leftover"],
          "teardown removed only the children this run created")


def case_cancel_and_failure_with_pending_selection():
    """Cancel and child failure leave a pending selection unused and dispatch nothing."""
    c = Case()
    c.hold("claude")
    p = spawn(["workflow", "run", *c.base(43), *c.grant(), str(c.wf)])
    check(wait_for(c.rec / "launch-claude"), "cancel case reaches step a")
    r, v = c.set(43, 0, ["b"], "codex")
    check(r.returncode == 0, f"selection accepted before cancellation: {r.stderr!r}")
    cr = run(["workflow", "cancel", *c.base(43)])
    c.release("claude")
    out, e = p.communicate(timeout=60)
    view = json.loads(out) if out.startswith("{") else {}
    check(p.returncode == 130 and view.get("terminal", {}).get("cause") == "cancelled",
          f"run cancelled: {p.returncode} {e!r} cancel={cr.returncode} {cr.stderr!r}")
    check([x["role"] for x in c.launches()] == ["claude"], "cancelled run never dispatches step b")
    r, v = c.inspect(43)
    check(v.get("terminal") is True and v.get("model_revision") == "1" and effect_of(v, 1, "b") == "unused",
          f"cancelled run keeps history, request unused: {v.get('requests')}")
    hist = c.store / f"h-{43:016x}" / "models.hist"
    before = hist.read_bytes()
    r, v = c.set(43, 1, ["b"], "agy")
    check((r.returncode, r.stderr) == (1, err("model set", "terminal")) and hist.read_bytes() == before,
          f"cancelled run refuses selections without mutation: {r.stderr!r}")

    d = Case()
    d.hold("claude")
    (d.rec / "failrel-claude-1").write_text("")
    p = spawn(["workflow", "run", *d.base(44), *d.grant(), str(d.wf)])
    check(wait_for(d.rec / "launch-claude"), "failure case reaches step a")
    r, v = d.set(44, 0, ["b"], "codex")
    check(r.returncode == 0, f"selection accepted before the child fails: {r.stderr!r}")
    d.release("claude")
    out, e = p.communicate(timeout=60)
    view = json.loads(out) if out.startswith("{") else {}
    check(p.returncode != 0 and view.get("terminal", {}).get("cause") not in (None, "succeeded"),
          f"failed child fails the run: {p.returncode} {view.get('terminal')} {e!r}")
    check([x["role"] for x in d.launches()] == ["claude"], "failed run starts no further child")
    r, v = d.inspect(44)
    check(v.get("terminal") is True and effect_of(v, 1, "b") == "unused", f"failed run: request unused: {v.get('requests')}")
    rr = run(["workflow", "resume", *d.base(44), *d.grant()])
    check(len(d.launches()) == 1, f"resume of a failed run repeats no work: {rr.returncode} {rr.stderr!r}")
    for case in (c, d):
        for role, root in case.roots.items():
            check(list(root.iterdir()) == [], f"teardown removed every child under the {role} root")


def case_terminal_and_unknown_run():
    """A finished run accepts no selection; an unknown run gains no state."""
    c = Case()
    p = spawn(["workflow", "run", *c.base(12), *c.grant(), str(c.wf)])
    out, e = p.communicate(timeout=60)
    check(p.returncode == 0, f"run completes without any selection: {p.returncode} {e!r}")
    r0, v0 = c.inspect(12)
    hist = c.store / f"h-{12:016x}" / "models.hist"
    before = hist.read_bytes() if hist.exists() else b""
    r, v = c.set(12, 0, ["b"], "agy")
    check(r.returncode == 1 and r.stderr == err("model set", "terminal"), f"terminal run refuses selection: {r.returncode} {r.stderr!r}")
    check((hist.read_bytes() if hist.exists() else b"") == before, "refused selection leaves history bytes unchanged")
    r1, v1 = c.inspect(12)
    check(v1.get("model_revision") == v0.get("model_revision") == "0", "revision unchanged after refusal")
    n = len(c.launches())
    r, v = c.set(999, 0, ["b"], "agy")
    check(r.returncode == 1 and v == {}, f"unknown run is refused: {r.returncode} {r.stderr!r}")
    check(not (c.store / f"h-{999:016x}").exists(), "unknown run creates no durable state")
    check(len(c.launches()) == n, "refused selections launch nothing")


def case_help_bytes():
    """Model help matches checked-in bytes that no production value generates."""
    golden = Path(__file__).resolve().parent / "golden"
    for verb, name in ((["model"], "model-help.txt"), (["model", "set"], "model-set-help.txt")):
        r = subprocess.run([BIN, "workflow", *verb, "--help"], capture_output=True, timeout=60, env=ENV)
        check(r.returncode == 0 and r.stderr == b"" and r.stdout == (golden / name).read_bytes(),
              f"workflow {' '.join(verb)} --help is byte-identical to {name}: {r.returncode} {r.stdout!r} {r.stderr!r}")


def case_no_model_names_in_production():
    """No production source spells a model. Equal duplicates escape behavior checks."""
    r = subprocess.run([sys.executable, "-B", str(ROOT / "tests/model_discovery/names_check.py")],
                       capture_output=True, text=True, timeout=600)
    check(r.returncode == 0, f"production names a model: {r.stdout}{r.stderr}")


def case_help_and_raw_model_ids():
    """Ordered help names the current tuple, and a model name is never an ID."""
    r = run(["workflow", "model", "--help"])
    lines = ("IDs are exactly claude (Claude Code, medium), codex (Codex, medium) and agy (Antigravity).\n"
             "The ID must be in the catalog sealed by the run.\n")
    check(r.returncode == 0 and r.stdout.count(lines) == 1 and sources.EARLIER not in r.stdout,
          f"model set help names the fixed tuple in order: {r.returncode} {r.stdout!r}")
    c = Case()
    for rid, name in enumerate((sources.CURRENT, sources.EARLIER), start=51):
        r, v = c.set(rid, 0, ["b"], name)
        check(r.returncode == 2 and v == {}, f"raw model is not a profile id: {name} {r.returncode} {r.stderr!r}")
        g = c.grant()
        g = [name if a == "claude" else a for a in g]  # the default and the entry ID
        r = run(["workflow", "run", *c.base(rid), *g, str(c.wf)])
        check(r.returncode == 2 and r.stdout == "", f"raw model cannot be granted as an id: {name} {r.returncode}")
    check(c.launches() == [] and not any(c.store.iterdir()), "refused ids start nothing and write nothing")
    good = ["--model", sources.CURRENT, "--effort", "medium"]
    check(exact_claude_argv(good, sources.CURRENT), "exact argv accepted")
    for bad in (good[2:], good[:2], good + good[:2], good + good[2:], good + ["--model=" + sources.EARLIER],
                ["--model", sources.EARLIER, "--effort", "medium"], good[:3] + ["high"]):
        check(not exact_claude_argv(bad, sources.CURRENT), f"missing, duplicate or conflicting argv refused: {bad}")
    exercise_callstep_fake(good)


def exercise_callstep_fake(good):
    prompt = "offline argument check"
    request = json.dumps({"message": {"content": [{"text": prompt}]}}) + "\n"
    fake = ROOT / "tests/callstep/fake_claude.py"
    config = f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={good[1]}\n"
    cases = [(good, True, config), (good[2:] + good[:2], True, config)]
    for pair, other, wrong in ((good[:2], good[2:], sources.EARLIER),
                               (good[2:], good[:2], "high")):
        flag, value = pair
        for addition in ([f"{flag}={value}"], [f"{flag}={wrong}"], pair, [flag, wrong]):
            cases.extend(((addition + good, False, config), (good + addition, False, config)))
        cases.extend((argv, False, config) for argv in (other, other + [flag], other + [f"{flag}={value}"]))
    for bad_config in (None, config + f"user={good[1]}\n", config.replace(good[1], ""),
                       config.replace(good[1], "--invalid-model"), config.replace("revision=1", "revision=0"),
                       config.replace("format=noko-models-1", "format=other")):
        cases.append((good, False, bad_config))
    for index, (argv, accept, settings) in enumerate(cases):
        root = WORK / f"callstep-argv-{index}"
        record, home, provider_home = root / "record", root / "home", root / "provider-home"
        models = home / ".noko/nokoapp/models.conf"
        models.parent.mkdir(parents=True)
        if settings is not None:
            models.write_text(settings)
        record.mkdir()
        provider_home.mkdir()
        r = subprocess.run([sys.executable, "-IB", str(fake), str(record), *argv],
                           input=request, capture_output=True, text=True, timeout=10,
                           env={"PATH": "/usr/bin:/bin", "HOME": str(provider_home)})
        ledger = record / "ledger"
        entries = [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []
        if accept:
            rows = [json.loads(line) for line in r.stdout.splitlines()]
            check(r.returncode == 0 and r.stderr == "" and len(rows) == 4
                  and rows[0]["model"] == good[1] and rows[-1]["result"] == "answer"
                  and len(entries) == 1 and entries[0].get("prompt") == prompt,
                  f"callstep fake accepts split options {argv!r}: {r!r} {entries!r}")
        else:
            check(r.returncode == 98 and r.stdout == "" and entries == [{"bad_argv": argv}],
                  f"callstep fake rejects bad launch {argv!r}: {r!r} {entries!r}")


def literal_frame(field):
    return struct.pack("<I", len(field)) + field


def literal_fingerprint(c, role, adapter, effort, model):
    """The launch fingerprint framing, written independently of production."""
    exe = c.exe[role]
    fields = (bytes([adapter, effort]), model.encode(), role.encode(),
              b"deny-all/no-tools/fresh-turn/private-child/empty-env", str(exe).encode(),
              hashlib.sha256(exe.read_bytes()).digest(), str(c.wd).encode(), str(c.roots[role]).encode())
    return hashlib.sha256(b"noko-launch-profile-v1" + b"".join(map(literal_frame, fields))).digest()


def literal_manifest(c, claude_model, fingerprinted):
    """The sealed three-profile manifest with default claude, from literal tuples."""
    out = b"NOKOPRF1" + bytes([3, 1])
    for tag, role, adapter, effort, model in ((1, "claude", 1, 1, claude_model), (2, "codex", 2, 1, MODELS["codex"]),
                                              (3, "agy", 3, 0, MODELS["agy"])):
        sealed = fingerprinted if role == "claude" else model
        out += bytes([tag, adapter, effort]) + literal_frame(model.encode())
        out += literal_fingerprint(c, role, adapter, effort, sealed)
    return out + hashlib.sha256(out).digest()


def tree_bytes(root):
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file()}


@functools.cache
def writer(sealed, fingerprinted):
    """A real noko built from a scratch copy that writes the requested records."""
    tree = sources.scratch_tree(WORK / f"writer-{sealed[-3:]}-{fingerprinted[-3:]}",
                                sources.writer_edits(sealed, fingerprinted))
    return sources.build(tree / "odin/cmd/noko", tree / "noko", "-define:RUNHOST_DRIVER=true")


def reader():
    """The product as built, except that it reads sources.EARLIER as the earlier model.

    LAUNCH_PROFILE_MODE names the mode of the binaries under test, so the reader
    is compiled like the product it stands in for.
    """
    mode = os.environ.get("LAUNCH_PROFILE_MODE", "none")
    if mode not in sources.allowed_modes():
        raise SystemExit(f"invalid historical reader mode: {mode!r}")
    return build_reader(mode)


@functools.cache
def build_reader(mode):
    tree = sources.reader_tree(WORK / f"reader-{mode}")
    return sources.build(tree / "odin/cmd/noko", tree / "noko", f"-o:{mode}")


def case_compile_mode_policy():
    calls = []

    def compiler(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0)

    def refused(invoke, label, observed):
        before = len(observed)
        try:
            invoke()
        except SystemExit:
            check(len(observed) == before, f"{label} refuses before forwarding")
        else:
            check(False, f"{label} rejects the forbidden mode")

    with patch.dict(os.environ):
        os.environ.pop(sources.check_modes.VARIABLE, None)
        with patch.object(sources.check_modes, "release", return_value=True):
            optimized, = set(sources.allowed_modes()) - {"none"}
        none_flag = "-o:none"
        unknown = "size"
        opt_flag, unknown_flag = f"-o:{optimized}", f"-o:{unknown}"
        with patch.object(sources.subprocess, "run", compiler):
            sources.build("package", "binary", "-define:RUNHOST_DRIVER=true")
            check(calls[-1] == ["odin", "build", "package", "-vet", "-out:binary", "-o:none",
                                "-define:RUNHOST_DRIVER=true"], "build defaults to one none and keeps driver flags")
            sources.build("package", "binary", "-o:none")
            check(calls[-1].count("-o:none") == 1, "build keeps one explicit none")
            with patch.object(sources.check_modes, "release", return_value=True):
                sources.build("package", "binary", none_flag)
                check(calls[-1] == ["odin", "build", "package", "-vet", "-out:binary", "-o:none"],
                      "build preserves explicit none when release is allowed")
            for flags in ((opt_flag,), (unknown_flag,), (none_flag, none_flag),
                          (none_flag, opt_flag), ("-o", "none"), ("-o=",)):
                refused(lambda: sources.build("package", "binary", *flags), repr(flags), calls)
        with patch.object(sources, "reader_tree", side_effect=lambda path: path) as tree, \
             patch.object(sources, "build", return_value="stub") as build:
            build_reader.cache_clear()
            try:
                os.environ.pop("LAUNCH_PROFILE_MODE", None)
                check(reader() == "stub" and build.call_args.args[2:] == ("-o:none",),
                      "historical reader defaults to one none")
                outside = [optimized, unknown, "", f"none {none_flag}", f"none {opt_flag}"]
                for mode in outside:
                    os.environ["LAUNCH_PROFILE_MODE"] = mode
                    refused(reader, repr(mode), build.mock_calls)
                os.environ["LAUNCH_PROFILE_MODE"] = "none"
                check(reader() == "stub" and tree.call_count == build.call_count == 1,
                      "historical reader caches only the validated build")
            finally:
                build_reader.cache_clear()


def interrupted_mixed_run(binary, rid, sealed, default="claude", selected="codex"):
    """A resumable run: the default dispatched step a, then `selected` for b."""
    for n in range(1, 6):
        c = Case()
        c.expect_claude(sealed)
        grant = c.grant(default, models=dict(MODELS, claude=sealed))
        r = subprocess.run([binary, "workflow", "run", *c.base(rid), *grant, str(c.wf)], capture_output=True,
                           text=True, timeout=60, env=dict(ENV, RH_CRASH_POINT=f"after_receipt_commit:{n}"))
        if r.returncode == 42 and len(c.launches()) == 1:
            break
        if r.returncode != 42 or len(c.launches()) >= 2:
            check(False, f"no safe cut found for the writer: {r.returncode} {r.stderr!r}")
            return None
    s = subprocess.run([binary, "workflow", "model", "set", *c.base(rid), "--if-revision", "0", "--step", "b",
                        "--profile", selected], capture_output=True, text=True, timeout=60, env=ENV)
    check(s.returncode == 0, f"the writer records a selection: {s.returncode} {s.stderr!r}")
    dispatched = sealed if default == "claude" else MODELS[default]
    check([x["model"] for x in c.launches()] == [dispatched], f"the writer dispatched {dispatched}")
    return c


def check_history_view(c, rid, model):
    """Inspect twice without provider files and compare exact sealed values."""
    hidden = {role: c.dir / f"hidden-{role}" for role in MODELS}
    for role, path in hidden.items():
        c.exe[role].rename(path)
    before = tree_bytes(c.store)
    r1, v = c.inspect(rid, binary=reader())
    r2, _ = c.inspect(rid, binary=reader())
    for role, path in hidden.items():
        path.rename(c.exe[role])
    check(r1.returncode == 0 and r1.stdout == r2.stdout, f"history is readable twice: {r1.returncode} {r1.stderr!r}")
    if r1.returncode != 0:
        return
    old, codex = ("claude", model), ("codex", MODELS["codex"])
    steps = {s["step"]: s for s in v["steps"]}
    check(tuple_of(v["default"]) == old, f"sealed default: {v['default']}")
    check([tuple_of(p) for p in v["profiles"]] == [old, codex, ("agy", MODELS["agy"])], f"catalog: {v['profiles']}")
    check(tuple_of(steps["a"]["desired"]) == old and tuple_of(steps["a"]["last_dispatched"]) == old
          and steps["a"]["dispatches"] == "1", f"dispatched step a: {steps['a']}")
    check(tuple_of(steps["b"]["desired"]) == codex and steps["b"]["last_dispatched"] is None, f"step b: {steps['b']}")
    effects = v["requests"][0]["effects"]
    check(v["model_revision"] == "1" and tuple_of(v["requests"][0]["target"]) == codex
          and [(tuple_of(e["old"]), e["effect"]) for e in effects] == [(old, "pending")], f"request: {v['requests']}")
    check(tree_bytes(c.store) == before, "inspection writes nothing")


def check_no_new_authority(c, rid, set_refused, default="claude",
                           sets=((1, "b", "agy"), (0, "b", "codex"), (1, "a", "codex"))):
    before, launched = tree_bytes(c.store), len(c.launches())
    if set_refused:
        for rev, step, profile in sets:
            r, v = c.set(rid, rev, [step], profile, binary=reader())
            check(r.returncode == 1 and v == {}, f"set on an earlier binding is refused: {r.returncode} {r.stderr!r}")
    # Without --grant-model the sealed models are used, and with the earlier one named.
    for models in ({}, dict(MODELS, claude=sources.EARLIER)):
        r = run(["workflow", "resume", *c.base(rid), *c.grant(default, models=models)], binary=reader())
        check(r.returncode == 1 and r.stdout == "", f"resume is refused: {r.returncode} {r.stdout!r} {r.stderr!r}")
    check(tree_bytes(c.store) == before, "refusals leave every durable byte unchanged")
    check(len(c.launches()) == launched, "refusals start no provider")


def case_earlier_records_are_history_only():
    """Records made for the earlier model can be read and never launch."""
    old, new = sources.EARLIER, sources.CURRENT
    for rid, sealed, fingerprinted in ((61, old, old), (62, old, new), (63, new, old)):
        c = interrupted_mixed_run(writer(sealed, fingerprinted), rid, sealed)
        if c is None:
            continue
        host = c.store / f"h-{rid:016x}"
        manifest = (host / "model-manifest").read_bytes()
        check(manifest == literal_manifest(c, sealed, fingerprinted), f"{rid}: independent manifest encoding")
        committed = hashlib.sha256(b"noko-profile-manifest-v1" + literal_frame(manifest)).digest()
        check((host / "binding").read_bytes()[168:200] == committed, f"{rid}: binding commits the sealed bytes")
        c.expect_claude(new)
        check_history_view(c, rid, sealed)
        check_no_new_authority(c, rid, set_refused=sealed == old)
        if rid != 61:
            continue
        # A valid current manifest under the earlier commitment is refused.
        path = host / "model-manifest"
        with open(path, "r+b") as handle:
            handle.write(literal_manifest(c, new, new))
        r, v = c.inspect(rid, binary=reader())
        check(r.returncode == 1 and r.stdout == "", f"bad commitment: {r.returncode} {r.stderr!r}")
        with open(path, "r+b") as handle:
            handle.write(manifest)
        # Corrupt history fails closed even though the tuple is readable.
        history = host / "models.hist"
        data = bytearray(history.read_bytes())
        data[84 + 12] ^= 0xFF  # first byte of the first anchor digest
        data[-32:] = hashlib.sha256(bytes(data[:-32])).digest()
        with open(history, "r+b") as handle:
            handle.write(bytes(data))
        r, v = c.inspect(rid, binary=reader())
        check(r.returncode == 1 and r.stdout == "", f"corrupt history: {r.returncode} {r.stderr!r}")


def case_unused_earlier_slot_blocks_the_catalog():
    """An earlier Claude slot that never ran still refuses resume, set and retry."""
    rid = 64
    c = interrupted_mixed_run(writer(sources.EARLIER, sources.EARLIER), rid, sources.EARLIER,
                              default="codex", selected="agy")
    if c is None:
        return
    r, v = c.inspect(rid, binary=reader())
    check(r.returncode == 0, f"an unused earlier slot stays readable: {r.returncode} {r.stderr!r}")
    if r.returncode == 0:
        check(tuple_of(v["default"]) == ("codex", MODELS["codex"])
              and tuple_of(v["profiles"][0]) == ("claude", sources.EARLIER), f"sealed tuples: {v}")
    # The first set is the exact retry of the writer's selection.
    check_no_new_authority(c, rid, set_refused=True, default="codex",
                           sets=((0, "b", "agy"), (1, "b", "codex")))


def drain():
    """Ends every owner in procs, empties it, returns how many outlived SIGKILL."""
    outlived = 0
    for p in procs:
        # Each owner leads its own session; kill the whole group so no
        # held provider fake outlives a failed or interrupted case.
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            p.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            outlived += 1
    procs.clear()
    return outlived


def main():
    for name, fn in list(globals().items()):
        if name.startswith("case_") and callable(fn):
            try:
                fn()
            except Exception as exc:  # a crashed case is a failed check
                check(False, f"{name} raised {exc!r}")
            for _ in range(drain()):
                check(False, "an owner process outlived its case")
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
