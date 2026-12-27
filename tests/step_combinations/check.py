#!/usr/bin/env python3
"""Black box checks of all step kinds in one plan
(docs/migration/noko-step-union.md section 11.2).

    check.py pure SCRATCH               the encoder against the literal values
    check.py records DRIVER SCRATCH     stores of the base binary
    check.py process BINARY SCRATCH     every pair of kinds and the call trees;
                                        BINARY is the runhost driver
    check.py noko NOKO SCRATCH          every pair without a cut or a push
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

The seals are computed by vectors.py. Every HOME, store, repository and state
directory is private, the engine and the agent are fakes and the only git remote
is a local directory."""
import hashlib
import importlib.util
import itertools
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import traceback

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import vectors as V  # noqa: E402


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The harnesses of the single kinds. The container Box is a command Home with a
# fake engine, and its harness module counts every check made here.
cont = _load("container_checks", ROOT / "tests" / "container_steps" / "check.py")
plug = _load("plugin_checks", ROOT / "tests" / "plugin_steps" / "check.py")
gitc = _load("git_checks", ROOT / "tests" / "git_steps" / "check.py")
statec = _load("state_checks", ROOT / "tests" / "state_steps" / "check.py")
df = _load("fanout_checks", ROOT / "tests" / "dynamic_fanout" / "check.py")
cs = cont.cs
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

BASE_COMMIT = "250cdd2a7774e151422d01436dc38dd15492e17e"
RUN_DIR = "h-0000000000000007"
# Names no provider has. The grant compares them and the fake agent echoes them.
MODEL, OTHER_MODEL = "fixture-model-sealed", "fixture-model-alternate"
# The literal has finished and the next step is reserved. Recovering a
# dispatched literal settles it as ambiguous, before the grant is compared.
CUT = {"RH_CRASH_POINT": "after_reserve:2"}
INPUT = gitc.compact({"message": "Fix", "files": ["a.txt"]})
OTHER_ENDPOINT = {"DOCKER_HOST": "unix:///private/other.sock"}
PLUGIN_SCRIPT = 'echo x >> "$NOKO_PLUGIN_STATE_DIR/marks"; echo "{}"'
AUTHORITIES = ("agent", "command", "records", "plugin", "container", "git", "push")
# The authorities that need the one --authorize-launch.
LAUNCHES = {"agent", "command", "plugin", "container"}

# A stand-in for the Claude command line: one line in the ledger per start.
FAKE_AGENT = r'''
import json, os, sys
raw = sys.stdin.buffer.read()
line = (json.dumps({"bytes": len(raw)}) + "\n").encode()
fd = os.open("__LEDGER__", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
try:
    # One append holds one line, and a start without its whole line never replies.
    if os.write(fd, line) != len(line):
        raise OSError("short append to the agent ledger")
finally:
    os.close(fd)
args = sys.argv
model = args[args.index("--model") + 1] if "--model" in args[:-1] else "none"
echo = {"permissionMode": args[args.index("--permission-mode") + 1]} if "--permission-mode" in args[:-1] else {}
usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
for row in ({"type": "system", "subtype": "init", "session_id": "s", "model": model, **echo},
            {"type": "stream_event", "session_id": "s", "event": {
                "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "answer"}}},
            {"type": "assistant", "session_id": "s", "message": {
                "role": "assistant", "content": [{"type": "text", "text": "answer"}], "usage": usage}},
            {"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": "answer",
             "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
             "modelUsage": {model: {"contextWindow": 200000}}}):
    sys.stdout.write(json.dumps(row, separators=(",", ":")) + "\n")
    sys.stdout.flush()
'''

PRIVATE = None  # the state directories, below the per-user temporary directory
PRIVATE_GUARD = cs.LOCK


def private_base():
    global PRIVATE
    with PRIVATE_GUARD:
        if PRIVATE is None:
            PRIVATE = statec.private_base()
        return PRIVATE


def literal(identity, text):
    return {"id": identity, "kind": "literal", "text": text}


def agent_starts(ledger):
    """How many starts the fake agent's ledger records. Anything but whole
    records is a failure of the fixture: it is never counted, and never read as
    no start."""
    if not ledger.exists():
        return 0
    rows = ledger.read_bytes().split(b"\n")
    if rows.pop() != b"" or not rows:
        raise RuntimeError("an unfinished agent record in %s" % ledger)
    for line in rows:
        try:
            row = json.loads(line)
        except ValueError:
            row = None
        if not (type(row) is dict and set(row) == {"bytes"} and type(row["bytes"]) is int and row["bytes"] >= 0):
            raise RuntimeError("not an agent record in %s: %r" % (ledger, line[:200]))
    return len(rows)


def call(identity, callee):
    return {"id": identity, "kind": "workflow", "workflow": {"id": callee, "inputAs": "none"}}


def chain(name, nodes, transitions=None):
    ids = [n["id"] for n in nodes]
    return {"format": "noko-plan-2", "id": name, "entryStepId": ids[0], "nodes": nodes,
            "steps": [{"id": i, "nodeId": i} for i in ids],
            "transitions": [df.local(a, b) for a, b in zip(ids, ids[1:])] if transitions is None else transitions}


def records_node(identity="r"):
    return {"id": identity, "kind": "records", "records": {"op": "noko/kv-set", "config": {"key": "k", "value": 1}}}


def plugin_node(identity="p", pid="demo"):
    return {"id": identity, "kind": "plugin", "plugin": {"id": pid + "/send"}}


def agent_node(identity="a"):
    return {"id": identity, "kind": "agent", "role": "assistant"}


def container_node(identity="c", *actions):
    return {"id": identity, "kind": "container", "container": cont.box(*(actions or ("say", "ok")))}


def sleep_node(identity="z", ms=10):
    return {"id": identity, "kind": "sleep", "sleep": {"durationMs": ms}}


def data_node(identity="d"):
    return df.data(identity, "noko/json-compose", {"payload": {}})


# One row per kind, in the order in which a chain can hold them: a commit reads
# the literal, and a push the commit. needs: the literal authorities.
KINDS = {
    "push": ({"git", "push"}, lambda env: [gitc.commit_node(), gitc.push_node()]),
    "git": ({"git"}, lambda env: [gitc.commit_node()]),
    "records": ({"records"}, lambda env: [records_node()]),
    "plugin": ({"plugin"}, lambda env: [plugin_node()]),
    "data": (set(), lambda env: [data_node()]),
    "sleep": (set(), lambda env: [sleep_node()]),
    "container": ({"container"}, lambda env: [container_node()]),
    "command": ({"command"}, lambda env: [{"id": "m", "kind": "command",
                                           "command": env.recorder("say", "ok", output="stdout")}]),
    "agent": ({"agent"}, lambda env: [agent_node()]),
    "workflow": (set(), lambda env: [call("w", "one")]),
}


class Env(cont.Box):
    """One HOME with everything that any kind of step needs."""

    def __init__(self, binary, scratch, name):
        super().__init__(binary, scratch, name)
        self.user = self.root / "home"
        self.state = Path(tempfile.mkdtemp(prefix=name + ".", dir=private_base())).resolve()
        self.agent_home, self.work2, self.defs = (self.root / p for p in ("agent-home", "work2", "defs"))
        for part in (self.agent_home, self.work2, self.defs):
            part.mkdir(mode=0o700)
        self.ledger = self.root / "agent.log"
        self.claude = self.root / "claude"
        self.claude.write_text("#!%s -IB\n%s" % (cont.PYTHON, FAKE_AGENT.replace("__LEDGER__", str(self.ledger))))
        self.claude.chmod(0o700)
        plug.install(self.user, "demo", PLUGIN_SCRIPT)
        self.repo = gitc.Repo(self, "repo")
        self.other = gitc.Repo(self, "other")
        self.remote = self.repo.bare()
        self.base_tip = self.repo.tip()
        gitc.put(self.repo.path, "a.txt", b"two\n")
        self.define(chain("one", [literal("v", "x")]))

    def define(self, *plans):
        for plan in plans:
            (self.defs / (plan["id"] + ".json")).write_text(json.dumps(plan))

    def write(self, plan, name="plan.json"):
        path = self.root / name
        path.write_text(json.dumps(plan))
        return str(path)

    def plan_of(self, rows):
        nodes = [literal("s", INPUT)]
        for row in KINDS:
            if row in rows:
                nodes += KINDS[row][1](self)
        return self.write(chain("t", nodes))

    def options(self, given, different=None, calls=False):
        """The argv of one set of permissions. `different` names one whose value
        differs; the container's value comes from the environment."""
        out = []
        if "agent" in given:
            out += ["--claude", str(self.claude), "--workdir", str(self.work), "--home", str(self.agent_home),
                    "--model", OTHER_MODEL if different == "agent" else MODEL]
        if "command" in given:
            out += ["--commands", str(self.work2 if different == "command" else self.work)]
        if "records" in given:
            out += ["--state", str(self.state)]
            if different == "records":
                out += ["--state-allow", "kv:x"]
        if "plugin" in given:
            out += ["--plugins", str(self.work)]
        if "container" in given:
            out += ["--containers"]
        if "git" in given:
            out += ["--git-repo", str((self.other if different == "git" else self.repo).path), "--allow-git-commit"]
        if "push" in given:
            out += ["--allow-git-push"]
        if given & LAUNCHES:
            out += ["--authorize-launch"]
        if calls:
            out += ["--workflows", str(self.defs)]
        return out

    def targets(self):
        store = plug.store_of(self.user)
        record = [r for r in plug.records_of(store) if r["id"] == "demo"][0]
        digest = V.plugin_digest(str(store), "demo", "send", "1.0.0", record["root_path"], "run.sh",
                                 record["manifest_digest"], record["binary_digests"]["run.sh"])
        return [V.target("demo/send", digest)]

    def values(self):
        return {"agent": [str(self.claude), str(self.work), str(self.agent_home), MODEL], "command": str(self.work),
                "records": (str(self.state), []), "plugin": (str(self.work), self.targets()),
                "container": cont.ENDPOINT, "repo": str(self.repo.path)}

    def marks(self):
        """How often each effect happened."""
        def lines(path):
            return len(path.read_text().splitlines()) if path.exists() else 0

        commits = len(self.repo.tokens())
        pushed = self.repo.tip("main", cwd=self.remote) != self.base_tip
        return {"agent": agent_starts(self.ledger), "command": len(self.starts()),
                "records": int(any(self.state.iterdir())),
                "plugin": lines(plug.store_of(self.user) / "state" / "demo" / "marks"), "container": len(self.runs()),
                "git": commits, "push": int(pushed and self.repo.tip("main", cwd=self.remote) == self.repo.tip())}


def bindings(env):
    """The grant value of every stored run: bytes 168 to 200 of its binding."""
    return {name: data[168:200] for name, data in env.snapshot().items()
            if len(data) == 232 and data[:4] == b"NOKO"}


def check_seal(env, need, calls, what):
    want = V.seal(need, env.values())
    found = bindings(env)
    if not calls:
        expect(list(found.values()) == [want], "%s: the stored seal %r want %s" % (what, found, want.hex()))
        return
    data = env.snapshot().get(RUN_DIR + "/callees", b"")
    digest = hashlib.sha256(data).digest()
    root_binding = RUN_DIR + "/binding"
    rest = [v for k, v in found.items() if k != root_binding]
    expect(data[8:40] == want, "%s: the seal of the callees file %s want %s" % (what, data[8:40].hex(), want.hex()))
    expect(found.get(root_binding) == digest, what + ": the root binding holds the digest of the callees file")
    expect(rest == [V.agent(None)], "%s: the literal child holds the value for none %r" % (what, rest))


def refused(env, done, word, what):
    text = done.stdout + done.stderr
    expect(done.returncode == 1 and word in text, "%s: %s %s" % (what, word, describe(done)))


def succeeded(done, what):
    expect(done.returncode == 0 and cause(done) == "succeeded", what + " succeeds " + describe(done))


def once(env, rows, what):
    used = set(rows) | ({"git"} if "push" in rows else set())
    for key, count in env.marks().items():
        expect(count == int(key in used), "%s: %s happened %d times" % (what, key, count))


def needs_of(rows):
    return set().union(*(KINDS[r][0] for r in rows))


def without(need, unit):
    return need - ({"git", "push"} if unit == "git" else {unit})


def with_extra(need, unit):
    return need | ({"git", "push"} if unit == "push" else {unit})


def admission(binary, scratch, name, rows):
    """Steps 1 to 3: the exact permissions run, one less or one more does not."""
    env = Env(binary, scratch, name)
    need, calls = needs_of(rows), "workflow" in rows
    plan = env.plan_of(rows)

    def run(given, with_calls):
        return env.call("run", *env.options(given, calls=with_calls), plan)

    for unit in sorted(need):
        word = "push_denied" if unit == "push" else "denied"
        refused(env, run(without(need, unit), calls), word, "%s without %s" % (name, unit))
    if calls:
        refused(env, run(need, False), "denied", name + " without --workflows")
    for unit in AUTHORITIES:
        if unit not in need:
            refused(env, run(with_extra(need, unit), calls), "denied", "%s with %s as well" % (name, unit))
    if not calls:
        refused(env, run(need, True), "denied", name + " with --workflows as well")
    expect(env.empty_store(), name + ": a refused run stores nothing")
    expect(not any(env.marks().values()), "%s: a refused run has no effect %r" % (name, env.marks()))
    succeeded(run(need, calls), name)
    check_seal(env, need, calls, name)
    once(env, rows, name)
    env.close(name)


def recovery(binary, scratch, name, rows):
    """Steps 4 and 5: a cut run resumes with the sealed permissions only."""
    env = Env(binary, scratch, name)
    need, calls = needs_of(rows), "workflow" in rows
    done = env.call("run", *env.options(need, calls=calls), env.plan_of(rows), env=CUT)
    expect(done.returncode == 42, name + " cut reached " + describe(done))
    stored = env.snapshot()

    def resume(given, word, what, different=None, extra=None):
        done = env.call("resume", *env.options(given, different), env=extra)
        refused(env, done, word, "%s resume %s" % (name, what))
        expect(env.snapshot() == stored, "%s resume %s writes nothing" % (name, what))

    for unit in sorted(need):
        resume(without(need, unit), "push_denied" if unit == "push" else "denied", "without " + unit)
    for unit in AUTHORITIES:
        if unit not in need:
            resume(with_extra(need, unit), "denied", "with %s as well" % unit)
    for unit in sorted(need - {"push"}):
        if unit == "container":
            resume(need, "denied", "another endpoint", extra=OTHER_ENDPOINT)
        elif unit == "plugin":
            plug.install(env.user, "demo", PLUGIN_SCRIPT + " # changed")
            resume(need, "denied", "changed plugin")
            plug.install(env.user, "demo", PLUGIN_SCRIPT)
        else:
            resume(need, "denied", "another " + unit, different=unit)
    expect(not any(env.marks().values()), "%s: nothing started %r" % (name, env.marks()))
    succeeded(env.call("resume", *env.options(need)), name + " resume")
    once(env, rows, name + " resumed")
    env.close(name)


def stop(binary, scratch, name, rows):
    """Step 6: after the deadline a resume without permission settles."""
    env = Env(binary, scratch, name)
    need, calls = needs_of(rows), "workflow" in rows
    done = env.call("run", *env.options(need, calls=calls), "--deadline-ms", "8000", env.plan_of(rows), env=CUT)
    expect(done.returncode == 42, name + " cut reached " + describe(done))
    time.sleep(9)
    done = env.call("resume")
    expect(cause(done) not in (None, "succeeded"), name + " is settled " + describe(done))
    expect(not any(env.marks().values()), "%s: a stop starts nothing %r" % (name, env.marks()))
    env.close(name)


# The push row already holds a commit.
CASES = list(itertools.combinations(KINDS, 2))


def pair_rows(pair):
    return ["push"] if set(pair) == {"push", "git"} else list(pair)


def pair_case(binary, scratch, pair, cuts):
    name = "+".join(pair)
    rows = pair_rows(pair)
    admission(binary, scratch, name, rows)
    if cuts:
        recovery(binary, scratch, name + ".cut", rows)
        stop(binary, scratch, name + ".stop", rows)


# ---------------------------------------------------------------- call trees

ALL_ROWS = ["push", "records", "plugin", "data", "sleep", "container", "command", "agent", "workflow"]


def case_all(binary, scratch):
    admission(binary, scratch, "all", ALL_ROWS)
    recovery(binary, scratch, "all.cut", ALL_ROWS)


def callee_needs(data):
    """The id and need bits of every row of a callees file."""
    out, at = {}, 47
    for _ in range(data[46]):
        id_n, needs = data[at], int.from_bytes(data[at + 1:at + 3], "little")
        source = int.from_bytes(data[at + 3:at + 7], "little")
        at += 7
        out[data[at:at + id_n].decode()] = needs
        at += id_n + source
    return out


def case_nested(binary, scratch):
    env = Env(binary, scratch, "nested")
    env.define(chain("middle", [literal("v", "{}"), records_node(), agent_node(), call("w", "grand")]),
               chain("grand", [literal("v", "x"), agent_node()]),
               chain("leaf", [literal("v", "{}"), records_node(), agent_node()]))
    nodes = [literal("s", INPUT)]
    for row in ALL_ROWS[:-1]:
        nodes += KINDS[row][1](env)
    nodes += [call("wm", "middle"), call("wl", "leaf")]
    need = set(AUTHORITIES)
    done = env.call("run", *env.options(need, calls=True), env.write(chain("t", nodes)))
    succeeded(done, "a nested tree")
    data = env.snapshot().get(RUN_DIR + "/callees", b"")
    expect(data[8:40] == V.seal(need, env.values()), "nested: the seal of the tree")
    both, agent = V.bits("records", "agent"), V.bits("agent")
    expect(callee_needs(data) == {"middle": both, "leaf": both, "grand": agent},
           "nested: the needs of the rows %r" % callee_needs(data))
    digest = hashlib.sha256(data).digest()
    want = sorted([digest, digest, V.seal({"records", "agent"}, env.values()), V.seal({"agent"}, env.values())])
    expect(sorted(bindings(env).values()) == want, "nested: each child holds its own value %r" % bindings(env))
    env.close("nested")


def deep_tree(binary, scratch, name):
    """A root with no permission of its own and a grandchild that needs two.
    Returns the environment and the permissions, killed inside the sleep of the
    grandchild."""
    env = Env(binary, scratch, name)
    env.define(chain("mid", [literal("v", "x"), call("w", "deep")]),
               chain("deep", [literal("v", "{}"), sleep_node(ms=8000), data_node(), plugin_node(), container_node()]))
    need = {"plugin", "container"}
    plan = env.write(chain("t", [literal("s", "{}"), data_node(), call("w", "mid")]))
    child = subprocess.Popen(env.argv("run", [*env.options(need, calls=True), plan]), env=env.env(None), cwd=env.root,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, stdin=subprocess.DEVNULL)
    try:
        end = time.monotonic() + 600
        while len(bindings(env) if env.store.exists() else {}) < 3 and child.poll() is None and time.monotonic() < end:
            time.sleep(0.05)
        time.sleep(1)
        expect(child.poll() is None, name + ": the grandchild is sleeping")
    finally:
        child.kill()
        child.communicate(timeout=TIMEOUT)
    return env, need


def case_deep(binary, scratch):
    env, need = deep_tree(binary, scratch, "deep")
    stored = env.snapshot()
    refused(env, env.call("resume", *env.options(need), env=OTHER_ENDPOINT), "denied", "deep: another endpoint")
    expect(env.snapshot() == stored, "deep: the refusal at the root writes nothing")
    succeeded(env.call("resume", *env.options(need)), "deep resume")
    marks = env.marks()
    expect(marks["plugin"] == 1 and marks["container"] == 1, "deep: each step once %r" % marks)
    env.close("deep")


def case_changed(binary, scratch):
    env, need = deep_tree(binary, scratch, "changed")
    stored = env.snapshot()
    plug.install(env.user, "demo", PLUGIN_SCRIPT + " # changed")
    refused(env, env.call("resume", *env.options(need)), "denied", "a plugin changed in a grandchild")
    expect(env.snapshot() == stored, "changed: nothing is written")
    plug.install(env.user, "demo", PLUGIN_SCRIPT)
    succeeded(env.call("resume", *env.options(need)), "changed: restored")
    env.close("changed")


def wave(items, worker, **decl):
    nodes = [literal("s", items), dict(worker, id="w"), {"id": "j", "kind": "pass"}]
    return nodes, [df.fanout("s", "w", "j", itemsFrom="", **decl)]


def case_siblings(binary, scratch):
    env = Env(binary, scratch, "siblings")
    env.define(chain("boxy", [literal("v", "x"), container_node("c", "meet", "2", "say", "x")]))
    nodes, transitions = wave('["a","b"]', call("w", "boxy"), concurrency=2,
                              writeOwnership={"mode": "shared-workspace"})
    nodes.append(container_node("last"))
    transitions.append(df.local("j", "last"))
    done = env.call("run", *env.options({"container"}, calls=True), env.write(chain("t", nodes, transitions)))
    succeeded(done, "two children with a container step at once")
    runs = env.runs()
    expect(len(runs) == 3 and all(c["argv"][0] == "--host=" + cont.ENDPOINT for c in runs),
           "all three use the one engine %r" % [c["argv"][0] for c in runs])
    env.close("siblings")


def case_sealed_modes(binary, scratch):
    """An allowed model and a profile are not part of the value: both are refused."""
    env = Env(binary, scratch, "modes")
    done = env.call("run", *env.options({"agent"}), env.plan_of(["agent"]), env=CUT)
    expect(done.returncode == 42, "modes cut reached " + describe(done))
    stored = env.snapshot()
    profile = ["--authorize-launch", "--workdir", str(env.work), "--default-profile", "claude", "--profile", "claude",
               str(env.claude), str(env.agent_home), "--grant-model", MODEL]
    for what, flags in (("an allowed model", env.options({"agent"}) + ["--allow-model", OTHER_MODEL]),
                        ("a profile", profile)):
        refused(env, env.call("resume", *flags), "denied", "resume with " + what)
        expect(env.snapshot() == stored, what + " writes nothing")
    succeeded(env.call("resume", *env.options({"agent"})), "modes resume")
    env.close("modes")


def case_question(binary, scratch):
    env = Env(binary, scratch, "question")
    nodes, transitions = [literal("s", "x"), agent_node("w"), {"id": "j", "kind": "pass"}], [
        df.fanout("s", "w", "j", items=["x"], concurrency=1,
                  question={"id": "q", "item": 0, "prompt": "ok?", "response": "boolean", "required": True})]
    plan = env.write(chain("t", nodes, transitions))
    done = env.call("run", *env.options({"agent"}), "--deadline-ms", "20000", plan)
    pending = view(done).get("pending_question") or {}
    expect("id" in pending, "the run waits for an answer " + describe(done))
    started = time.monotonic()
    stored = env.snapshot()
    shown = env.call("resume")
    expect((view(shown).get("pending_question") or {}).get("id") == pending.get("id"),
           "a resume without permission shows the question again " + describe(shown))
    refused(env, env.call("resume", *env.options({"agent"}, "agent")), "denied", "a wrong permission")
    expect(env.snapshot() == stored, "both write nothing")
    time.sleep(max(0.0, 21 - (time.monotonic() - started)))
    answer = ["--question-id", str(pending.get("id")), "--if-revision", str(pending.get("revision")), "--answer", "true"]
    refused(env, env.call("continue", *answer), "denied", "continue without permission after the deadline")
    expect(env.snapshot() == stored, "the refused continue writes nothing")
    done = env.call("resume")
    expect(cause(done) not in (None, "succeeded"), "a resume without permission settles " + describe(done))
    env.close("question")


def case_call_git(binary, scratch):
    for depth in (1, 2):
        env = Env(binary, scratch, "call_git%d" % depth)
        env.define(chain("g", [literal("v", INPUT), gitc.commit_node()]),
                   chain("m", [literal("v", "x"), call("w", "g")]))
        nodes, transitions = wave('["a"]', call("w", "g" if depth == 1 else "m"))
        done = env.call("run", *env.options({"git"}, calls=True), env.write(chain("t", nodes, transitions)))
        refused(env, done, "call_git", "a git callee %d calls below a fan-out" % depth)
        expect(env.empty_store() and not env.repo.tokens(), "call_git stores and commits nothing")
        env.close("call_git%d" % depth)


def case_callee_preflight(binary, scratch):
    secret = {"argv": ["/usr/bin/true"], "output": "status", "env": [{"name": "K", "secret": "MY_SECRET"}]}
    for name, node, need, word in (
            ("secret", {"id": "m", "kind": "command", "command": secret}, {"command"}, "secret_missing"),
            ("image", container_node(), {"container"}, "image_missing"),
            ("plugin", plugin_node(pid="absent"), {"plugin"}, "")):
        env = Env(binary, scratch, "callee_" + name)
        if name == "image":
            env.behave(image_exit=1)
        env.define(chain("child", [literal("v", "{}"), node]))
        plan = env.write(chain("t", [literal("s", "x"), call("w", "child")]))
        done = env.call("run", *env.options(need, calls=True), plan)
        refused(env, done, word, "a callee with a missing " + name)
        expect(env.empty_store(), name + " stores nothing")
        env.close("callee_" + name)


def case_mixed_admission(binary, scratch):
    df.mixed_fixture().admission(df, binary, scratch)
    expect(True, "mixed root requires command, workflow source, plugin and launch consent")


TREE_CASES = {"all": case_all, "nested": case_nested, "deep": case_deep, "changed": case_changed,
              "siblings": case_siblings, "modes": case_sealed_modes, "question": case_question,
              "call_git": case_call_git, "callee_preflight": case_callee_preflight, "mixed_admission": case_mixed_admission}


def guarded(label, thunk):
    try:
        thunk()
    except Exception:
        expect(False, "%s raised %s" % (label, traceback.format_exc()[-1200:]))


def process(binary, scratch):
    jobs = [("+".join(pair), lambda p=pair: pair_case(binary, scratch, p, True)) for pair in CASES]
    jobs += [(name, lambda c=case: c(binary, scratch)) for name, case in TREE_CASES.items()]
    expect(len(CASES) == 45, "every unordered pair of ten rows")
    cs.collected_jobs(lambda job: guarded(*job), jobs)


def noko_pairs(noko, scratch):
    # A push goes to a local directory, which only the check driver accepts.
    pairs = [p for p in CASES if "push" not in p]
    cs.collected_jobs(lambda p: guarded("+".join(p), lambda: pair_case(noko, scratch, p, False)), pairs)


# ---------------------------------------------------------------- records

def records(driver, scratch):
    """Resume each old format and preserve its frozen files and committed frames."""
    base = df.build_driver(scratch, BASE_COMMIT)
    seal_bytes = cs.journal_decoder().SEAL_BYTES
    for rows in (["agent"], ["command"], ["command", "agent"]):
        name = "base_" + "_".join(rows)
        env = Env(base, scratch, name)
        need = needs_of(rows)
        # The first step is a literal. Its completion leaves a durable old
        # journal without an uncertain dispatch of any external effect.
        cut = {"RH_CRASH_POINT": "after_receipt_commit:1"}
        done = env.call("run", *env.options(need), env.plan_of(rows), env=cut)
        expect(done.returncode == 42, name + " cut reached " + describe(done))
        if done.returncode != 42:
            env.close(name)
            continue
        check_seal(env, need, False, name + " of the base binary")
        before = env.snapshot()
        was = env.call("status")
        env.binary = str(Path(driver).resolve())
        now = env.call("status")
        expect((now.returncode, now.stdout) == (was.returncode, was.stdout) and env.snapshot() == before,
               name + " same report, no byte changed")
        done = env.call("resume", *env.options(need))
        succeeded(done, name + " resumed")
        after = env.snapshot()
        receipt = f"{cs.HOST_DIR}/receipt"
        mutable = {cs.RUN_JOURNAL, receipt}
        expect(all(after.get(k) == v for k, v in before.items() if k not in mutable),
               name + " frozen files keep every byte")
        journal_before = before[cs.RUN_JOURNAL]
        journal_after = after[cs.RUN_JOURNAL]
        expect(len(journal_after) > len(journal_before) and journal_after.startswith(journal_before[:-seal_bytes]),
               name + " keeps the old header and committed frames")
        settled = env.call("status")
        expect(settled.returncode == 0 and view(settled) == view(done) and after[receipt] != before[receipt],
               name + " the updated receipt reports the completed resume")
        once(env, rows, name)
        env.close(name)


def pure(scratch):
    expect(V.samples() == [], "the encoder gives the literal values %r" % V.samples())
    expect(len(V.TABLE) == 29, "every row of the table")
    expect(MODEL != OTHER_MODEL and MODEL.startswith("fixture-") and OTHER_MODEL.startswith("fixture-"),
           "two synthetic selections")
    ledger = Path(tempfile.mkdtemp(prefix="ledger.", dir=scratch)) / "agent.log"
    expect(agent_starts(ledger) == 0, "an absent ledger holds no start")
    record = b'{"bytes": 0}\n'
    for count, data in ((1, record), (2, record + b'{"bytes": 41}\n')):
        ledger.write_bytes(data)
        expect(agent_starts(ledger) == count, "%d agent records" % count)
    for what, data in (("an empty ledger", b""), ("a prefix", b'{"bytes": 1'),
                       ("a record without its newline", record[:-1]), ("a second prefix", record + b'{"by'),
                       ("a malformed second row", record + b"x\n"), ("an empty row", record + b"\n"),
                       ("another record", b'{"pid": 1}\n'), ("a negative count", b'{"bytes": -1}\n'),
                       ("a count that is no integer", b'{"bytes": 1.0}\n'), ("a boolean", b'{"bytes": true}\n')):
        ledger.write_bytes(data)
        try:
            agent_starts(ledger)
        except RuntimeError:
            continue
        expect(False, what + " is counted")


def main():
    args = sys.argv[1:]
    if args[:1] == ["pure"] and len(args) == 2:
        scratch = Path(args[1]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        pure(scratch)
    elif args[:1] == ["case"] and len(args) == 4:
        binary, scratch = str(Path(args[2]).resolve()), Path(args[3]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        if args[1] in TREE_CASES:
            TREE_CASES[args[1]](binary, scratch)
        elif args[1] == "records":
            records(binary, scratch)
        else:
            pair = tuple(args[1].split("+"))
            pair_case(binary, scratch, pair, True)
    elif len(args) == 3 and args[0] in ("records", "process", "noko"):
        binary, scratch = str(Path(args[1]).resolve()), Path(args[2]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        {"records": records, "process": process, "noko": noko_pairs}[args[0]](binary, scratch)
    else:
        sys.exit(__doc__)
    # A case summary names its case: the mutation controls judge by it.
    mode = "case " + args[1] if args[0] == "case" else args[0]
    print("step_combinations %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


if __name__ == "__main__":
    main()
