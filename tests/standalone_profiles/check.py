#!/usr/bin/env python3
"""Real `noko workflow run` standalone provider grants, debug and speed builds.

usage: check.py WORK_DIR NOKO_BINARY [NOKO_BINARY ...]

Eight routes: legacy Claude, Codex, Antigravity and the five protocols. Every
case gets fresh private synthetic directories and a fresh fake launcher. The
Claude, Codex and Antigravity fakes are tests/launch_profiles/fake_provider.py
installed under their role names. The protocol fake is
tests/protocol_routes/child.py. Each fake records what it saw beside itself, so
argv, cwd, environment, wire order, model, prompt and launch count are checked
independently of noko. Nothing here uses a provider, a credential, the network
or a user workspace, and nothing is deleted: the Raven run directory owns
cleanup.
"""
import hashlib
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

if len(sys.argv) < 3:
    sys.exit("usage: check.py WORK_DIR NOKO_BINARY [NOKO_BINARY ...]")
ROOT = Path(__file__).resolve().parents[2]
FAKE = (ROOT / "tests/launch_profiles/fake_provider.py").read_text(encoding="utf-8")
CHILD = (ROOT / "tests/protocol_routes/child.py").read_text(encoding="utf-8")
FAILURES = []
COUNTER = [0]
CHECKED = [0]

ROUTES = ["claude", "codex", "agy", "pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"]
FAKES = ("claude", "codex", "agy")
PROTOCOLS = ROUTES[3:]
MODELS = {
    "claude": "fake-claude-model", "codex": "fake-codex-model", "agy": "fake-agy-model",
    "pi-rpc": "openai/gpt-test", "cursor-acp": "cursor-model-1", "kiro-acp": "kiro-model:2",
    "opencode-acp": "opencode/model-3", "muse-acp": "muse-model.4",
}
# The two profiles whose peers advertise models, as in tests/protocol_routes.
ADVERTISE = {"cursor-acp": "models", "kiro-acp": "models"}
FAILING = {
    "pi-rpc": ("malformed", "eof", "empty", "prompt_failed", "tool", "model_reject"),
    "cursor-acp": ("malformed", "eof", "empty", "model_reject"),
    "kiro-acp": ("malformed", "eof", "empty", "model_reject"),
    "opencode-acp": ("malformed", "eof", "empty"),
    "muse-acp": ("malformed", "eof", "empty"),
}
PI_FIXED = ["--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates",
            "--no-themes", "--no-context-files", "--no-mcp", "--no-approve", "--no-tools"]
EXTRAS = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING", "PWD", "OLDPWD", "SHLVL", "_"}
SEED = "ask"
WF_ONE = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": SEED}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}},
                    {"fromStepId": "a", "target": {"kind": "local", "toStepId": "end"}}],
}
WF_LATER = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": SEED}, {"id": "ag", "kind": "agent"},
              {"id": "other", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}, {"id": "b", "nodeId": "other"},
              {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}},
                    {"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}},
                    {"fromStepId": "b", "target": {"kind": "local", "toStepId": "end"}}],
}
WF_TWO = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": SEED}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}, {"id": "b", "nodeId": "ag"},
              {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}},
                    {"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}},
                    {"fromStepId": "b", "target": {"kind": "local", "toStepId": "end"}}],
}
# What each fake reports per accepted attempt, written from the fakes, never from
# noko output. None means the fake sends no such field, so the summary must say `?`.
UNKNOWN = dict(input=None, output=None, cached=None, total=None, reasoning=None, cost=None)
REPORTED = {
    # fake_provider.py: input 3+4+5, cache read 5, output 2, total_cost_usd 0.0.
    "claude": dict(UNKNOWN, input=12, output=2, cached=5, cost="0.000000000"),
    # fake_provider.py: tokenUsage.total input 7, output 3, cached 0, total 42, reasoning 1.
    "codex": dict(UNKNOWN, input=7, output=3, cached=0, total=42, reasoning=1),
    # fake_provider.py: Antigravity reports no usage at all.
    "agy": UNKNOWN,
}
# child.py scenario `usage`: Pi sends input, output and totalTokens, ACP sends
# inputTokens and outputTokens beside context gauges that are never summed.
for _route in PROTOCOLS:
    REPORTED[_route] = dict(UNKNOWN, input=7, output=3, total=42) if _route == "pi-rpc" else dict(UNKNOWN, input=7, output=3)
WF_PURE = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": SEED}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "end"}}],
}


def fail(message):
    FAILURES.append(message)
    print("FAIL:", message, file=sys.stderr, flush=True)


def expect(cond, message):
    CHECKED[0] += 1
    if not cond:
        fail(message)
    return cond


def script(body):
    interpreter = sys.executable
    if len(interpreter) < 100 and not any(ch.isspace() for ch in interpreter):
        return f"#!{interpreter}\n{body}"
    if any(ch in interpreter for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixtures")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


def private_dir(path):
    path.mkdir(mode=0o700, parents=True)
    os.chmod(path, 0o700)
    return path


class Case:
    """One fresh launcher and one fresh set of private directories for one route."""

    def __init__(self, root, route, scenario="ok", workflow=WF_ONE):
        COUNTER[0] += 1
        self.route = route
        self.model = MODELS[route]
        self.base = root / f"case{COUNTER[0]:04d}"
        self.base.mkdir(mode=0o755)
        self.work = private_dir(self.base / "work")
        self.bin = self.base / "bin"
        self.bin.mkdir(mode=0o755)
        self.rec = self.base / "record"
        self.rec.mkdir(mode=0o755)
        self.home = private_dir(self.base / "home")
        self.exe = self.bin / (route if route in FAKES else "peer")
        if route == "codex":
            self.root = private_dir(self.work / "codex-root")
        elif route == "claude":
            self.root = self.home
        else:
            self.root = private_dir(self.base / "scratch")
        if route in FAKES:
            self.exe.write_text(script(FAKE.replace("__RECORD__", str(self.rec))), encoding="utf-8")
            os.chmod(self.exe, 0o755)
        else:
            self.exe.write_text(script(CHILD), encoding="utf-8")
            os.chmod(self.exe, 0o700)
            Path(str(self.exe) + ".scenario").write_text((scenario + " " + ADVERTISE.get(route, "")).strip() + "\n",
                                                          encoding="utf-8")
        self.obs = Path(str(self.exe) + ".obs")
        self.wf = self.base / "wf.json"
        self.wf.write_text(json.dumps(workflow), encoding="utf-8")

    def hold(self):
        if self.route in ("codex", "agy"):
            (self.rec / f"hold-{self.route}").write_text("")

    def grant(self, node="ag", model=None):
        model = self.model if model is None else model
        r = self.route
        common = [("--authorize-launch",), ("--workdir", str(self.work))]
        if r == "claude":
            g = common + [("--claude", str(self.exe)), ("--home", str(self.home))]
            return g + ([("--model", model)] if model else [])
        if r == "codex":
            return common + [("--codex", str(self.exe)), ("--trusted-profile",), ("--home", str(self.root)),
                             ("--node", node), ("--model", model)]
        if r == "agy":
            return common + [("--antigravity", str(self.exe)), ("--scratch-root", str(self.root)),
                             ("--node", node), ("--model", model)]
        return common + [("--protocol", r), ("--grant-launcher", r), ("--executable", str(self.exe)),
                         ("--scratch-root", str(self.root)), ("--node", node), ("--model", model),
                         ("--grant-model", model)]

    def argv(self, binary, drop=(), replace=None, extra=(), file=None, post=(), **kw):
        out = [str(binary), "workflow", "run"]
        for item in self.grant(**kw):
            if item[0] in drop:
                continue
            if replace and item[0] in replace:
                out += [item[0], replace[item[0]]]
                continue
            out += list(item)
        if self.route == "claude":
            # The fake replies only when its --model matches this grant.
            wanted = out[out.index("--model") + 1] if "--model" in out else None
            (self.rec / "expect-claude").write_text(json.dumps({"--model": wanted}), encoding="utf-8")
        out += list(extra)
        out += [str(file or self.wf), *post]
        return out

    def observations(self):
        if not self.obs.exists():
            return []
        return [json.loads(row) for row in self.obs.read_text(encoding="utf-8").splitlines() if row]

    def launches(self):
        if self.route in FAKES:
            log = self.rec / "launches.log"
            if not log.exists():
                return []
            return [json.loads(row) for row in log.read_text(encoding="utf-8").splitlines() if row.strip()]
        return [r for r in self.observations() if r.get("kind") == "start"]

    def held_pids(self):
        if self.route in ("codex", "agy"):
            path = self.rec / f"launch-{self.route}"
            try:
                return [int(path.read_text())] if path.exists() else []
            except ValueError:
                return []
        return [row["pid"] for row in self.observations() if row.get("kind") == "hold"]


def clean_env(root):
    home = root / "caller-home"
    home.mkdir(exist_ok=True)
    return {"PATH": "/usr/bin:/bin", "HOME": str(home), "NOKO_CANARY_SECRET": "secret-canary",
            "OPENROUTER_API_KEY": "sk-canary-not-a-key"}


def execute(args, root, timeout=60):
    try:
        return subprocess.run(args, capture_output=True, env=clean_env(root), timeout=timeout,
                              stdin=subprocess.DEVNULL, cwd=str(root))
    except subprocess.TimeoutExpired:
        fail(f"timed out: {args[1:4]}")
        return subprocess.CompletedProcess(args, 255, b"", b"")


def run(case, binary, root, timeout=60, **kw):
    return execute(case.argv(binary, **kw), root, timeout)


def spawn(case, binary, root, **kw):
    return subprocess.Popen(case.argv(binary, **kw), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=clean_env(root), stdin=subprocess.DEVNULL, cwd=str(root), start_new_session=True)


def pid_gone(pid):
    for _ in range(100):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.1)
    return False


def wait_for(predicate, timeout=30.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return True
        time.sleep(0.02)
    return False


def reply_text(prompt):
    data = prompt.encode("utf-8")
    return "R:" + hashlib.sha256(data).hexdigest()[:16] + ":" + str(len(data))


def expected_reply(case):
    if case.route == "claude":
        return f"claude:{case.model or None}:1"
    if case.route in ("codex", "agy"):
        return f"{case.route}:{case.model}:1"
    return reply_text(SEED)


def granted(env):
    return {k: v for k, v in env.items() if k not in EXTRAS}


def no_leftovers(case, label):
    if case.route != "claude":
        expect(os.listdir(case.root) == [], f"{label}: private root kept a child: {os.listdir(case.root)}")
    if case.route not in ("claude", "codex"):
        expect(os.listdir(case.work) == [], f"{label}: working directory changed")


def check_success(label, case, done, stderr=b""):
    expect(done.returncode == 0, f"{label}: exit {done.returncode}, stderr={done.stderr[-300:]!r}")
    expect(done.stdout == (expected_reply(case) + "\n").encode(), f"{label}: stdout {done.stdout[-80:]!r}")
    expect(done.stderr == stderr, f"{label}: stderr {done.stderr[-200:]!r}")
    rows = case.launches()
    if not expect(len(rows) == 1, f"{label}: launched {len(rows)} times"):
        return
    x = rows[0]
    r = case.route
    if r in FAKES:
        env = granted(x["env"])
        expect(x["cwd"] == str(case.work), f"{label}: cwd {x['cwd']}")
        expect(x["prompt"] == SEED, f"{label}: prompt {x['prompt']!r}")
        expect("NOKO_CANARY_SECRET" not in env and "secret-canary" not in json.dumps(x),
               f"{label}: an ambient secret reached the launcher")
        if r == "claude":
            expect(set(env) == {"HOME", "PATH"} and env["HOME"] == str(case.home), f"{label}: env {sorted(env)}")
            expect(x["model"] == (case.model or None), f"{label}: model {x['model']}")
        elif r == "codex":
            expect(x["argv"] == ["app-server"], f"{label}: argv {x['argv']}")
            expect(set(env) == {"HOME", "CODEX_HOME"} and env["HOME"] == env["CODEX_HOME"], f"{label}: env {sorted(env)}")
            home = Path(env["HOME"])
            expect(home.parent == case.root and home.name.startswith("c-"), f"{label}: home {home}")
            expect(x["home_listing"] == [], f"{label}: home was not empty")
            expect(x["model"] == case.model and x["effort"] == "medium", f"{label}: tuple {x['model']} {x['effort']}")
        else:
            expect(x["argv"][:1] == ["acp"], f"{label}: argv {x['argv']}")
            expect(x["model"] == case.model and x["effort"] is None, f"{label}: tuple {x['model']} {x['effort']}")
            home = Path(env.get("HOME", ""))
            expect(case.root in home.parents, f"{label}: HOME outside the scratch root: {home}")
        return
    if r == "pi-rpc":
        # A node with no agentSandbox has full access.
        argv = PI_FIXED[:-1] + ["--tools", "bash,edit,find,grep,ls,read,write",
                                "--provider", "openrouter", "--model", case.model]
        env = ["HOME", "TEMP", "TMP", "TMPDIR"]
        commands = ["get_state", "set_model", "prompt"]
    else:
        argv = ["acp"] + (["--model", case.model] if r == "muse-acp" else [])
        env = ["HOME", "TMP", "TMPDIR"] + (["OPENCODE_CONFIG_CONTENT"] if r == "opencode-acp" else [])
        commands = ["initialize", "session/new"] + (["session/set_model"] if r in ADVERTISE else []) + ["session/prompt"]
    expect(x["argv"] == argv, f"{label}: argv {x['argv']}")
    expect(x["env"] == sorted(env), f"{label}: env {x['env']}")
    expect(x["cwd"] == str(case.work), f"{label}: cwd {x['cwd']}")
    for key in ("home", "tmp", "tmpdir"):
        expect(x[key].startswith(str(case.root) + "/c-"), f"{label}: {key} not in a child of the scratch root: {x[key]}")
    got = [row["name"] for row in case.observations() if row.get("kind") == "cmd"]
    expect(got == commands, f"{label}: wire order {got}")
    prompts = [row for row in case.observations() if row.get("name") in ("prompt", "session/prompt")]
    data = SEED.encode()
    expect(len(prompts) == 1 and prompts[0]["sha"] == hashlib.sha256(data).hexdigest() and prompts[0]["size"] == len(data),
           f"{label}: prompt did not round trip")
    for row in case.observations():
        if row.get("name") in ("set_model", "session/set_model"):
            # Pi and ACP both receive the granted model unchanged.
            expect(row["model"] == case.model, f"{label}: selected {row['model']}")
    if r == "opencode-acp":
        cfg = [row for row in case.observations() if row["kind"] == "opencode_config"]
        expect(len(cfg) == 1 and json.loads(cfg[0]["config"]).get("model") == case.model, f"{label}: opencode model")
    no_leftovers(case, label)


def model_line(route):
    """The refusal of a name the route cannot carry: route and rule, no value."""
    shape = ", as PROVIDER/MODEL" if route == "pi-rpc" else ""
    return (f"noko: error: model: {route}: the model must be 1 to 256 visible ASCII bytes without spaces, "
            f"not starting with '-'{shape}\n")


def check_refused(label, case, done, code, line, message=None):
    expect(done.returncode == code, f"{label}: exit {done.returncode} != {code}, stderr={done.stderr[-200:]!r}")
    expect(done.stdout == b"", f"{label}: stdout not empty")
    want = message or f"noko: workflow run: {line}\n"
    expect(done.stderr == want.encode(), f"{label}: stderr {done.stderr[-200:]!r}")
    expect(case.launches() == [], f"{label}: the launcher ran for a refused request")
    for secret in (b"secret-canary", str(case.exe).encode(), str(case.work).encode()):
        expect(secret not in done.stderr, f"{label}: diagnostic echoed an input")
    if case.route != "claude":
        expect(os.listdir(case.root) == [], f"{label}: private root changed")


def usage_cases(case):
    r = case.route
    cases = {
        "missing consent": dict(drop=("--authorize-launch",)),
        "missing workdir": dict(drop=("--workdir",)),
        "relative workdir": dict(replace={"--workdir": "work"}),
        "duplicate workdir": dict(extra=("--workdir", str(case.work))),
        "late flag": dict(post=("--authorize-launch",)),
        "bad deadline": dict(extra=("--deadline-ms", "0")),
        "unknown option": dict(extra=("--plugin", "x")),
    }
    if r != "claude":
        cases["missing node"] = dict(drop=("--node",))
        cases["empty node"] = dict(replace={"--node": ""})
        cases["mixed claude"] = dict(extra=("--claude", "/bin/true", "--home", "/tmp"))
        cases["mixed other selector"] = dict(extra=(("--antigravity" if r == "codex" else "--codex"), "/bin/true"))
    if r == "codex":
        cases["missing trust"] = dict(drop=("--trusted-profile",))
        cases["missing home"] = dict(drop=("--home",))
        cases["scratch with codex"] = dict(extra=("--scratch-root", "/tmp"))
    if r == "agy":
        cases["wrong basename"] = dict(replace={"--antigravity": str(case.bin / "peer")})
        cases["missing scratch"] = dict(drop=("--scratch-root",))
        cases["home with agy"] = dict(extra=("--home", "/tmp"))
        cases["overlapping scratch"] = dict(replace={"--scratch-root": str(case.work / "inner")})
    if r in PROTOCOLS:
        other = "muse-acp" if r != "muse-acp" else "pi-rpc"
        # Only these routes have a default sentinel or a shape that refuses it.
        default = {"pi-rpc": "pi", "opencode-acp": "open code", "muse-acp": "mu se"}.get(r)
        cases["unknown profile"] = dict(replace={"--protocol": "pi"})
        cases["wrong launcher"] = dict(replace={"--grant-launcher": other})
        cases["missing launcher"] = dict(drop=("--grant-launcher",))
        cases["missing executable"] = dict(drop=("--executable",))
        cases["missing scratch"] = dict(drop=("--scratch-root",))
        cases["missing grant model"] = dict(drop=("--grant-model",))
        cases["model mismatch"] = dict(replace={"--grant-model": case.model + "x"})
        if default:
            cases["default model"] = dict(replace={"--model": default, "--grant-model": default})
        cases["home"] = dict(extra=("--home", "/tmp"))
        cases["trust"] = dict(extra=("--trusted-profile",))
        cases["overlapping scratch"] = dict(replace={"--scratch-root": str(case.work / "inner")})
        cases["launcher inside workdir"] = dict(replace={"--executable": str(case.work / "peer")})
        cases["relative executable"] = dict(replace={"--executable": "peer"})
    return cases


def missing_model(binary, root, label):
    """No model and no models file: refused before any launch, naming the fix."""
    for route, name, refresh in (("codex", "codex", "noko model refresh --route codex or "), ("agy", "antigravity", "")):
        case = Case(root, route)
        done = run(case, binary, root, drop=("--model",))
        want = f"noko: error: model: {name} needs a model: pass one, or run {refresh}noko model default set --route {name} MODEL\n"
        expect(done.returncode == 2 and done.stdout == b"" and done.stderr == want.encode(),
               f"{label} {route} missing model: {done.returncode} {done.stderr!r}")
        expect(case.launches() == [] and os.listdir(case.root) == [], f"{label} {route} missing model: something ran")


def positive(binary, root, label):
    for route in ROUTES:
        case = Case(root, route)
        check_success(f"{label} {route}", case, run(case, binary, root))
    # Legacy Claude without a model keeps its behavior.
    case = Case(root, "claude")
    case.model = ""
    check_success(f"{label} claude without model", case, run(case, binary, root))
    # Pure plans need no grant.
    case = Case(root, "claude", workflow=WF_PURE)
    done = execute([str(binary), "workflow", "run", str(case.wf)], root)
    expect(done.returncode == 0 and done.stdout == (SEED + "\n").encode(), f"{label} pure plan: {done.returncode} {done.stdout!r}")
    # A new grant on a plan without an agent step is denied, never silently accepted.
    case = Case(root, "agy", workflow=WF_PURE)
    check_refused(f"{label} agy on a pure plan", case, run(case, binary, root), 1, "denied")


def negative(binary, root, label):
    for route in ROUTES:
        for name in usage_cases(Case(root, route)):
            case = Case(root, route)
            message = model_line(route) if name == "default model" else None
            check_refused(f"{label} {route} {name}", case, run(case, binary, root, **usage_cases(case)[name]), 2, "usage", message)
        if route == "claude":
            continue
        # Binding failures are decided after compile and before any launch.
        case = Case(root, route)
        check_refused(f"{label} {route} wrong node", case, run(case, binary, root, node="zz"), 1, "denied")
        case = Case(root, route, workflow=WF_LATER)
        check_refused(f"{label} {route} later node mismatch", case, run(case, binary, root), 1, "denied")
        case = Case(root, route)
        done = execute([str(binary), "workflow", "run", str(case.wf)], root)
        check_refused(f"{label} {route} no grant", case, done, 1, "denied")
        # The strict --file form keeps the Claude-only parser.
        case = Case(root, route)
        args = case.argv(binary)
        strict = args[:3] + ["--file", str(case.wf)] + args[3:-1]
        check_refused(f"{label} {route} strict file form", case, execute(strict, root), 2, "usage")
        # Filesystem identity: refused after parsing and before any launch.
        case = Case(root, route)
        os.chmod(case.work, 0o755)
        check_refused(f"{label} {route} exposed workdir", case, run(case, binary, root), 1, "denied")
        case = Case(root, route)
        (case.root / "stray").write_text("x")
        done = run(case, binary, root)
        expect(done.returncode == 1 and done.stderr == b"noko: workflow run: denied\n" and case.launches() == [],
               f"{label} {route} populated root: exit {done.returncode} {done.stderr!r}")
        expect(os.listdir(case.root) == ["stray"], f"{label} {route} populated root was emptied")
        case = Case(root, route)
        os.chmod(case.root, 0o755)
        check_refused(f"{label} {route} exposed root", case, run(case, binary, root), 1, "denied")
        case = Case(root, route)
        plain = case.base / "not-a-dir"
        plain.write_text("x")
        check_refused(f"{label} {route} workdir is a file", case, run(case, binary, root, replace={"--workdir": str(plain)}), 1, "denied")
        case = Case(root, route)
        link = case.base / "work-link"
        os.symlink(case.work, link)
        check_refused(f"{label} {route} symlinked workdir", case, run(case, binary, root, replace={"--workdir": str(link)}), 1, "denied")
        case = Case(root, route)
        os.chmod(case.exe, 0o644)
        check_refused(f"{label} {route} non executable launcher", case, run(case, binary, root), 1, "denied")
        if route != "codex":
            case = Case(root, route)
            os.chmod(case.exe, 0o777)
            check_refused(f"{label} {route} writable launcher", case, run(case, binary, root), 1, "denied")
        case = Case(root, route)
        alias_dir = private_dir(case.base / "alias")
        alias = alias_dir / case.exe.name
        os.symlink(case.exe, alias)
        flag = {"codex": "--codex", "agy": "--antigravity"}.get(route, "--executable")
        check_refused(f"{label} {route} symlinked launcher", case, run(case, binary, root, replace={flag: str(alias)}), 1, "denied")
    # Codex home must sit strictly below the working directory.
    case = Case(root, "codex")
    sibling = private_dir(case.base / "sibling")
    check_refused(f"{label} codex sibling home", case, run(case, binary, root, replace={"--home": str(sibling)}), 1, "denied")
    case = Case(root, "codex")
    check_refused(f"{label} codex home equals workdir", case, run(case, binary, root, replace={"--home": str(case.work)}), 1, "denied")
    # Help bytes are unchanged.
    done = execute([str(binary), "workflow", "run", "--help"], root)
    expect(done.returncode == 0 and done.stdout.startswith(b"usage: noko workflow run "), f"{label}: help {done.stdout[:60]!r}")
    expect(b"--codex" not in done.stdout and b"--protocol" not in done.stdout, f"{label}: help bytes changed")


def lifecycle(binary, root, label):
    for route in ROUTES[1:]:
        # A launcher failure is one launch and never falls back to another route.
        case = Case(root, route, "eof")
        if route in ("codex", "agy"):
            (case.rec / f"fail-{route}-1").write_text("")
        done = run(case, binary, root)
        expect(done.returncode == 1 and done.stdout == b"" and done.stderr == b"noko: workflow run: failed\n",
               f"{label} {route} failed launch: exit {done.returncode} {done.stdout!r} {done.stderr!r}")
        expect(len(case.launches()) == 1, f"{label} {route} failed launch: {len(case.launches())} launches")
        no_leftovers(case, f"{label} {route} failed launch")
        # Timeout: the held launcher is stopped and reaped and the child directory removed.
        case = Case(root, route, "hold")
        case.hold()
        started = time.monotonic()
        done = run(case, binary, root, extra=("--deadline-ms", "2500"))
        expect(done.returncode == 124 and done.stderr == b"noko: workflow run: timeout\n" and done.stdout == b"",
               f"{label} {route} timeout: exit {done.returncode} {done.stderr!r}")
        expect(time.monotonic() - started < 40, f"{label} {route} timeout was not bounded")
        expect(len(case.launches()) == 1, f"{label} {route} timeout launches {len(case.launches())}")
        pids = case.held_pids()
        expect(bool(pids), f"{label} {route} timeout: no recorded launcher")
        for pid in pids:
            expect(pid_gone(pid), f"{label} {route} timeout: launcher {pid} survived")
        no_leftovers(case, f"{label} {route} timeout")
        # Cancellation during work: one launch, a reaped child and exit 130.
        case = Case(root, route, "hold")
        case.hold()
        proc = spawn(case, binary, root)
        if expect(wait_for(lambda: bool(case.held_pids())), f"{label} {route}: the launcher never became ready"):
            pids = case.held_pids()
            proc.send_signal(signal.SIGINT)
            try:
                out, err = proc.communicate(timeout=40)
            except subprocess.TimeoutExpired:
                proc.kill()
                out, err = proc.communicate()
                fail(f"{label} {route} cancellation did not finish")
            expect(proc.returncode == 130 and err == b"noko: workflow run: cancelled\n" and out == b"",
                   f"{label} {route} cancel: exit {proc.returncode} {err!r}")
            expect(len(case.launches()) == 1, f"{label} {route} cancel launches {len(case.launches())}")
            for pid in pids:
                expect(pid_gone(pid), f"{label} {route} cancel: launcher {pid} survived")
        else:
            proc.kill()
            proc.communicate()
        no_leftovers(case, f"{label} {route} cancel")
    # Malformed and truncated protocol replies fail closed with exactly one launch.
    for route in PROTOCOLS:
        for scenario in FAILING[route]:
            case = Case(root, route, scenario)
            done = run(case, binary, root)
            expect(done.returncode == 1 and done.stdout == b"" and done.stderr == b"noko: workflow run: failed\n",
                   f"{label} {route} {scenario}: exit {done.returncode} {done.stdout[:40]!r} {done.stderr!r}")
            expect(len(case.launches()) == 1, f"{label} {route} {scenario}: {len(case.launches())} launches")
            no_leftovers(case, f"{label} {route} {scenario}")


def summary_line(route, attempts, reported=None):
    """The exact stderr summary written from the fake's own literals."""
    per = REPORTED[route] if reported is None else reported

    def count(key):
        return "?" if per[key] is None else str(per[key] * attempts)

    cost = "?" if per["cost"] is None else per["cost"]
    return (f"noko: workflow usage attempts={attempts} input={count('input')} output={count('output')} "
            f"cached={count('cached')} total={count('total')} reasoning={count('reasoning')} cost_usd={cost}\n").encode()


def final_reply(case, attempts):
    if attempts == 1:
        return expected_reply(case)
    if case.route == "claude":
        return f"claude:{case.model or None}:{attempts}"
    if case.route in ("codex", "agy"):
        return f"{case.route}:{case.model}:{attempts}"
    return reply_text(reply_text(SEED))


def usage_scenarios(route):
    """Protocol peers report usage only in scenario `usage`. `ok` reports none."""
    if route in PROTOCOLS:
        return (("ok", UNKNOWN), ("usage", REPORTED[route]))
    return (("ok", REPORTED[route]),)


def check_usage_success(label, case, done, attempts, reported):
    expect(done.returncode == 0, f"{label}: exit {done.returncode}, stderr={done.stderr[-300:]!r}")
    expect(done.stdout == (final_reply(case, attempts) + "\n").encode(), f"{label}: stdout {done.stdout[-80:]!r}")
    expect(done.stderr == summary_line(case.route, attempts, reported), f"{label}: stderr {done.stderr[-300:]!r}")
    expect(len(case.launches()) == attempts, f"{label}: launched {len(case.launches())} times, wanted {attempts}")
    no_leftovers(case, label)


def usage_positive(binary, root, label):
    for route in ROUTES:
        for scenario, reported in usage_scenarios(route):
            for attempts, workflow in ((1, WF_ONE), (2, WF_TWO)):
                name = f"{label} {route} {scenario} x{attempts}"
                case = Case(root, route, scenario, workflow=workflow)
                done = run(case, binary, root, extra=("--usage",))
                check_usage_success(f"{name} usage", case, done, attempts, reported)
                # The same grant without the flag prints the same answer and no summary.
                plain_case = Case(root, route, scenario, workflow=workflow)
                plain = run(plain_case, binary, root)
                expect(plain.returncode == 0 and plain.stderr == b"" and plain.stdout == done.stdout,
                       f"{name}: default output differs: {plain.stdout[-60:]!r} {plain.stderr[-100:]!r}")
        # The flag may also lead the whole tail.
        case = Case(root, route, "usage" if route in PROTOCOLS else "ok")
        args = case.argv(binary)
        args.insert(3, "--usage")
        check_usage_success(f"{label} {route} leading flag", case, execute(args, root), 1, REPORTED[route])
        # The longest complete grant with both numeric options and the flag.
        case = Case(root, route, "usage" if route in PROTOCOLS else "ok")
        done = run(case, binary, root, extra=("--max-steps", "9", "--deadline-ms", "60000", "--usage"))
        check_usage_success(f"{label} {route} maximal", case, done, 1, REPORTED[route])
        tail = len(case.argv(binary, extra=("--max-steps", "9", "--deadline-ms", "60000", "--usage"))) - 3
        expect(tail == (23 if route in PROTOCOLS else tail) and tail <= 23, f"{label} {route}: maximal tail has {tail} tokens")


def usage_negative(binary, root, label):
    for route in ROUTES:
        # Duplicate, trailing, equals and every value position are usage errors with no launch.
        probes = {
            "duplicate": dict(extra=("--usage", "--usage")),
            "trailing": dict(post=("--usage",)),
            "equals": dict(extra=("--usage=1",)),
            "mixed help": dict(extra=("--usage", "--help")),
        }
        for item in Case(root, route).grant():
            if len(item) == 2:
                probes[f"value of {item[0]}"] = dict(replace={item[0]: "--usage"})
        for name, kw in probes.items():
            case = Case(root, route)
            check_refused(f"{label} {route} usage {name}", case, run(case, binary, root, **kw), 2, "usage")
        if route == "claude":
            continue
        # The strict --file form never accepts a standalone selector, flag or not.
        case = Case(root, route)
        args = case.argv(binary, extra=("--usage",))
        strict = args[:3] + ["--file", str(case.wf)] + args[3:-1]
        check_refused(f"{label} {route} usage strict file form", case, execute(strict, root), 2, "usage")
        # A denied attempt never prints a summary and never launches.
        case = Case(root, route)
        check_refused(f"{label} {route} usage wrong node", case, run(case, binary, root, node="zz", extra=("--usage",)), 1, "denied")
        case = Case(root, route, workflow=WF_LATER)
        check_refused(f"{label} {route} usage later node", case, run(case, binary, root, extra=("--usage",)), 1, "denied")
        case = Case(root, route)
        done = execute([str(binary), "workflow", "run", "--usage", str(case.wf)], root)
        check_refused(f"{label} {route} usage no grant", case, done, 1, "denied")
        case = Case(root, route)
        os.chmod(case.work, 0o755)
        check_refused(f"{label} {route} usage exposed workdir", case, run(case, binary, root, extra=("--usage",)), 1, "denied")
        case = Case(root, route)
        os.chmod(case.exe, 0o644)
        check_refused(f"{label} {route} usage non executable launcher", case, run(case, binary, root, extra=("--usage",)), 1, "denied")
    # A failed run prints no summary and no answer, even after an earlier success.
    for route in ROUTES[1:]:
        scenarios = ("eof",) if route in PROTOCOLS else ("ok",)
        for scenario in scenarios:
            case = Case(root, route, scenario)
            if route in ("codex", "agy"):
                (case.rec / f"fail-{route}-1").write_text("")
            done = run(case, binary, root, extra=("--usage",))
            expect(done.returncode == 1 and done.stdout == b"" and done.stderr == b"noko: workflow run: failed\n",
                   f"{label} {route} usage failed launch: exit {done.returncode} {done.stdout!r} {done.stderr!r}")
            expect(len(case.launches()) == 1, f"{label} {route} usage failed launch: {len(case.launches())} launches")
            no_leftovers(case, f"{label} {route} usage failed launch")
    for route in ("claude", "codex", "agy"):
        case = Case(root, route, workflow=WF_TWO)
        (case.rec / f"fail-{route}-2").write_text("")
        done = run(case, binary, root, extra=("--usage",))
        expect(done.returncode == 1 and done.stdout == b"" and done.stderr == b"noko: workflow run: failed\n",
               f"{label} {route} usage failure after one success: exit {done.returncode} {done.stdout!r} {done.stderr!r}")
        expect(len(case.launches()) == 2, f"{label} {route} usage failure after one success: {len(case.launches())} launches")
        no_leftovers(case, f"{label} {route} usage failure after one success")


def main():
    work = Path(sys.argv[1])
    work.mkdir(parents=True, exist_ok=True)
    print(f"Logs: {work}", flush=True)
    for index, binary in enumerate(sys.argv[2:]):
        binary = Path(binary)
        if not binary.is_absolute() or not binary.exists():
            fail(f"binary {binary} is missing")
            continue
        label = f"[{binary.parent.name}]"
        root = Path(os.path.realpath(work / f"mode{index}"))
        root.mkdir(parents=True)
        positive(binary, root, label)
        missing_model(binary, root, label)
        negative(binary, root, label)
        lifecycle(binary, root, label)
        usage_positive(binary, root, label)
        usage_negative(binary, root, label)
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures")
    if FAILURES or CHECKED[0] == 0:
        sys.exit(1)
    print("Standalone profile checks passed")


if __name__ == "__main__":
    main()
