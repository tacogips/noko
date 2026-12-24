#!/usr/bin/env python3
"""Native checks of workflow agentSandbox (docs/migration/noko-full-access.md, section 11).

Arguments: the production noko binary, a RUNHOST_DRIVER + RUNHOST_LEGACY_ACCESS
binary that writes records of the old generation and an empty run directory. The
launchers are the offline recording peer fake.py. Expected argv and wire values are literals copied from Miko's document, never
read from the code under test. No provider, network or credential is used.
"""
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
from pathlib import Path

PLAIN, LEGACY, RUN = (Path(a).resolve() for a in sys.argv[1:4])
FAKE = (Path(__file__).resolve().parent / "fake.py").read_text(encoding="utf-8")

V1 = b"noko-local-v1/runhost-1/claude-code/deny-all/no-tools"
V2 = b"noko-local-v1/runhost-2/node-access/stated-or-default"
CLAUDE_MODE = {None: "bypassPermissions", "read-only": "plan",
               "workspace-write": "acceptEdits", "danger-full-access": "bypassPermissions"}
CODEX_SANDBOX = {None: "danger-full-access", "read-only": "read-only",
                 "workspace-write": "workspace-write", "danger-full-access": "danger-full-access"}
PI_TOOLS = {None: "bash,edit,find,grep,ls,read,write", "read-only": "find,grep,ls,read",
            "danger-full-access": "bash,edit,find,grep,ls,read,write"}
LEVELS = [None, "read-only", "workspace-write", "danger-full-access"]

failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}", flush=True)


class Case:
    def __init__(self, name, launcher="claude", level=None, scenario="ok"):
        self.dir = RUN / name
        self.work, self.home, self.store, self.scratch, self.bin = (
            self.dir / d for d in ("work", "home", "store", "scratch", "bin"))
        for d in (self.dir, self.work, self.home, self.store, self.scratch, self.bin):
            d.mkdir(mode=0o700)
        self.scenario = scenario
        self.exe = self.launcher(launcher)
        self.wf = self.dir / "wf.json"
        self.workflow(level)

    def launcher(self, name):
        exe = self.bin / name
        interpreter = sys.executable
        head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
            f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
        exe.write_text(f"{head}\n{FAKE}", encoding="utf-8")
        exe.chmod(0o700)
        Path(f"{exe}.scenario").write_text(self.scenario)
        return exe

    def workflow(self, level):
        agent = {"id": "a", "kind": "agent"}
        if level is not None:
            agent["agentSandbox"] = level
        self.wf.write_text(json.dumps({
            "format": "noko-local-v1", "id": "t", "entryStepId": "s",
            "nodes": [{"id": "s", "kind": "literal", "text": "hello"}, agent],
            "steps": [{"id": "s", "nodeId": "s"}, {"id": "a", "nodeId": "a"}],
            "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "a"}}],
        }, separators=(",", ":")))

    def records(self):
        path = Path(f"{self.exe}.obs")
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def launches(self):
        return sum(1 for r in self.records() if "argv" in r)

    def argv(self):
        return [r for r in self.records() if "argv" in r][-1]["argv"]

    def stdin(self):
        return [r["stdin"] for r in self.records() if "stdin" in r]

    def run(self, binary, *args, env=None, timeout=60):
        base = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": os.environ.get("TMPDIR", "/tmp")}
        base.update(env or {})
        return subprocess.run([str(binary), "workflow", *map(str, args)], cwd=self.dir, env=base,
                              capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)

    def claude_grant(self):
        return ["--authorize-launch", "--claude", self.exe, "--workdir", self.work, "--home", self.home]

    def standalone(self, route):
        common = ["run", "--authorize-launch", "--workdir", self.work]
        if route == "claude":
            return [*common, "--claude", self.exe, "--home", self.home, self.wf]
        if route == "codex":
            root = self.work / "codex-root"
            root.mkdir(mode=0o700, exist_ok=True)
            return [*common, "--codex", self.exe, "--trusted-profile", "--home", root,
                    "--node", "a", "--model", "gpt-6.3-astra", self.wf]
        model = "openai/gpt-test" if route == "pi-rpc" else "cursor-model-1"
        return [*common, "--protocol", route, "--grant-launcher", route, "--executable", self.exe,
                "--scratch-root", self.scratch, "--node", "a", "--model", model,
                "--grant-model", model, self.wf]

    def durable(self, verb, *grant):
        tail = [self.wf] if verb == "run" else []
        return [verb, "--store", self.store, "--run-id", "7", *grant, *tail]


def mode_of(argv):
    return argv[argv.index("--permission-mode") + 1] if "--permission-mode" in argv else None


def access_row(level, source):
    return [{"node": "a", "agentSandbox": level, "source": source}]


# T10: argv and wire for omitted and each stated level.
def recording():
    for i, level in enumerate(LEVELS):
        c = Case(f"claude-{i}", "claude", level)
        r = c.run(PLAIN, *c.standalone("claude"))
        label = f"T10 claude {level}"
        check(r.returncode == 0 and c.launches() == 1, label, r.stderr + r.stdout)
        if c.launches():
            argv = c.argv()
            check(mode_of(argv) == CLAUDE_MODE[level] and "--tools" not in argv, label + " argv", argv)

        c = Case(f"codex-{i}", "codex", level)
        r = c.run(PLAIN, *c.standalone("codex"))
        label = f"T10 codex {level}"
        check(r.returncode == 0 and c.launches() == 1, label, r.stderr + r.stdout)
        if c.launches():
            thread = next((t for t in c.stdin() if '"thread/start"' in t), "")
            check(f'"sandbox":"{CODEX_SANDBOX[level]}"' in thread, label + " wire", thread)

        c = Case(f"durable-{i}", "claude", level)
        r = c.run(PLAIN, *c.durable("run", *c.claude_grant()))
        label = f"T10 durable claude {level}"
        check(r.returncode == 0 and c.launches() == 1, label, r.stderr + r.stdout)
        if c.launches():
            check(mode_of(c.argv()) == CLAUDE_MODE[level], label + " argv", c.argv())
        want = access_row(level or "danger-full-access", "stated" if level else "default")
        for verb, out in (("run", r), ("status", c.run(PLAIN, *c.durable("status")))):
            view = json.loads(out.stdout) if out.stdout.startswith("{") else {}
            check(view.get("agentAccess") == want, f"{label} {verb} agentAccess", out.stdout + out.stderr)

        v = c.run(PLAIN, "validate", "--check-agent", "--file", c.wf)
        view = json.loads(v.stdout) if v.stdout.startswith("{") else {}
        check(view.get("agentAccess") == want, f"{label} validate agentAccess", v.stdout + v.stderr)

    for level in PI_TOOLS:
        c = Case(f"pi-{level}", "pi", level)
        r = c.run(PLAIN, *c.standalone("pi-rpc"))
        label = f"T10 pi {level}"
        check(r.returncode == 0 and c.launches() == 1, label, r.stderr + r.stdout)
        if c.launches():
            argv = c.argv()
            tools = argv[argv.index("--tools") + 1] if "--tools" in argv else None
            check(tools == PI_TOOLS[level], label + " argv", argv)

    for level in (None, "danger-full-access"):
        c = Case(f"acp-{level}", "acp", level, )
        r = c.run(PLAIN, *c.standalone("cursor-acp"))
        label = f"T10 acp {level}"
        check(r.returncode == 0 and c.launches() == 1, label, r.stderr + r.stdout)
        if c.launches():
            check(any('"optionId":"once"' in line for line in c.stdin()), label + " grant wire", c.stdin())


# T11: refused before any child, store entry or provider process.
def refusals():
    pairs = [("cursor-acp", "acp", "read-only"), ("cursor-acp", "acp", "workspace-write"),
             ("pi-rpc", "pi", "workspace-write")]
    for i, (route, name, level) in enumerate(pairs):
        c = Case(f"refused-{i}", name, level)
        r = c.run(PLAIN, *c.standalone(route))
        want = f"noko: workflow run: access_unsupported node=a route={route} agentSandbox={level}\n"
        label = f"T11 {route} {level}"
        check(r.returncode == 1 and r.stderr == want and r.stdout == "", label, repr((r.returncode, r.stderr)))
        check(c.launches() == 0 and not any(c.scratch.iterdir()), label + " no effect")

    for i, level in enumerate(("read-only", "workspace-write")):
        c = Case(f"refused-durable-{i}", "claude", level)
        agy = c.launcher("agy")
        grant = ["--authorize-launch", "--workdir", c.work, "--default-profile", "claude",
                 "--profile", "claude", c.exe, c.home, "--grant-model", "claude-test",
                 "--profile", "agy", agy, c.scratch, "--grant-model", "agy-test"]
        r = c.run(PLAIN, *c.durable("run", *grant))
        want = f"noko: workflow run: access_unsupported node=a route=antigravity agentSandbox={level}\n"
        label = f"T11 durable antigravity {level}"
        check(r.returncode == 1 and r.stderr == want and r.stdout == "", label, repr((r.returncode, r.stderr)))
        check(c.launches() == 0 and not any(c.store.iterdir()), label + " store empty",
              sorted(p.name for p in c.store.iterdir()))

    c = Case("refused-value", "claude", "full")
    r = c.run(PLAIN, *c.standalone("claude"))
    check(r.returncode != 0 and c.launches() == 0, "T11 an unknown value is refused at compile", r.stderr)


def binding_of(store):
    found = list(store.glob("h-*/binding"))
    assert len(found) == 1, found
    return found[0]


def policy_of(binding, prefix, instance):
    """The documented preimages, computed here from the stored bytes."""
    magic, header = binding[:8], binding[8:152]
    definition = header[20:52]
    limit, start, deadline, stall = struct.unpack_from("<IQQQ", header, 84)
    pre = prefix + binding[168:200] + binding[152:168] + struct.pack("<IQQQ", limit, start, deadline, stall)
    assert len(pre) == 129, len(pre)
    base = hashlib.sha256(pre).digest()
    return hashlib.sha256(b"noko-durable-plan-1" + magic + definition + instance + base).digest()


def instance_of(c):
    r = c.run(PLAIN, "validate", "--check-agent", "--file", c.wf)
    return bytes.fromhex(json.loads(r.stdout)["instance"])


# T13 and T14: a record of the old generation resumes locked; digests recomputed.
def legacy():
    c = Case("legacy", "claude")
    r = c.run(LEGACY, *c.durable("run", *c.claude_grant()), env={"RH_CRASH_POINT": "before_initial_receipt"})
    check(r.returncode == 42 and c.launches() == 0, "T13 legacy record is cut before any launch",
          repr((r.returncode, r.stderr)))
    binding = binding_of(c.store).read_bytes()
    stored, instance = binding[60:92], instance_of(c)
    check(stored == policy_of(binding, V1, instance), "T14 legacy record has the V1 digest")
    check(stored != policy_of(binding, V2, instance), "T14 legacy record is not V2")
    r = c.run(PLAIN, *c.durable("resume", *c.claude_grant()))
    check(r.returncode == 0 and c.launches() == 1, "T13 legacy record resumes", r.stderr + r.stdout)
    if c.launches():
        argv = c.argv()
        at = argv.index("--tools") if "--tools" in argv else len(argv)
        check(argv[at:at + 4] == ["--tools", "", "--permission-mode", "dontAsk"], "T13 legacy argv is locked", argv)
    view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(view.get("agentAccess") == access_row("no-tools", "legacy"), "T13 reports legacy", r.stdout)

    c = Case("current", "claude")
    r = c.run(PLAIN, *c.durable("run", *c.claude_grant()))
    path = binding_of(c.store)
    binding, instance = path.read_bytes(), instance_of(c)
    check(r.returncode == 0 and binding[60:92] == policy_of(binding, V2, instance), "T14 new record has the V2 digest")
    check(binding[60:92] != policy_of(binding, V1, instance), "T14 new record is not V1")
    # One changed policy byte, with both envelope checksums recomputed.
    changed = bytearray(binding)
    changed[60] ^= 1
    changed[120:152] = hashlib.sha256(bytes(changed[8:120])).digest()
    changed[200:232] = hashlib.sha256(bytes(changed[:200])).digest()
    path.chmod(0o600)
    path.write_bytes(bytes(changed))
    r = c.run(PLAIN, *c.durable("status"))
    check(r.returncode != 0 and r.stdout == "" and c.launches() == 1, "T14 a changed policy byte is refused",
          repr((r.returncode, r.stdout, r.stderr)))


# T16: a monitored turn whose tool goes silent is launched once and ends lost.
def stall():
    c = Case("stall", "claude", scenario="stall")
    r = c.run(PLAIN, *c.durable("run", "--stall-seconds", "3", "--max-replacements", "1", *c.claude_grant()), timeout=90)
    view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(c.launches() == 1, "T16 exactly one launch", c.launches())
    # A lost attempt is recorded as uncertain and ends the run ambiguous, never
    # replaced although one replacement was allowed.
    last = (view.get("receipts") or [{}])[-1]
    check(r.returncode != 0 and (view.get("terminal") or {}).get("cause") == "ambiguous" and
          last.get("disposition") == "uncertain", "T16 ends lost", r.stdout + r.stderr)


def main():
    check(len(V1) == len(V2) == 53, "T14 both prefixes are 53 bytes")
    recording()
    refusals()
    legacy()
    stall()
    print(f"full_access: {checked} checks, {len(failures)} failures")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
