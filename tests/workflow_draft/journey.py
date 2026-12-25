#!/usr/bin/env python3
"""Workflow drafts against the real `noko serve` with a fixture agent.

Usage: journey.py WORK NOKO...
(docs/migration/noko-workflow-draft.md, section 8). Every HOME, project and
agent is synthetic and lives below WORK, a private directory. The agent is
tests/delegate_agents/fake.py under the name `claude`; it has no provider,
credential or network. Only loopback is used. Each child is owned, bounded and
reaped. Standard library only.
"""
import http.client
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile
import time

FAKE = (Path(__file__).resolve().parents[1] / "delegate_agents" / "fake.py").read_text(encoding="utf-8")
BASE = "/api/v1/"
DRAFTS = "workflow-editor/drafts"
DESCRIPTION = "Summarize the changelog for the team."
LIMIT = 180


def check(condition, what, detail=""):
    if not condition:
        raise AssertionError(f"{what}: {str(detail)[:2000]}")


def wait(predicate, what, seconds=LIMIT):
    end = time.monotonic() + seconds
    while True:
        value = predicate()
        if value:
            return value
        check(time.monotonic() < end, f"timed out waiting for {what}")
        time.sleep(0.05)


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def literal(source, text="hi"):
    return json.dumps({"format": "noko-local-v1", "id": source, "entryStepId": "s",
                       "nodes": [{"id": "n", "kind": "literal", "text": text}],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}, separators=(",", ":"))


def with_agent_step(source):
    return json.dumps({"format": "noko-local-v1", "id": source, "entryStepId": "s",
                       "nodes": [{"id": "n", "kind": "literal", "text": "go"}, {"id": "w", "kind": "agent"}],
                       "steps": [{"id": "s", "nodeId": "n"}, {"id": "t", "nodeId": "w"}],
                       "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "t"}}]},
                      separators=(",", ":"))


def strings_of(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings_of(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings_of(item)


class Agent:
    """The fixture executable in its own private folder."""

    def __init__(self, root):
        self.dir = root / "agent"
        self.dir.mkdir(mode=0o700)
        self.exe = self.dir / "claude"
        interpreter = sys.executable
        head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
            f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
        self.exe.write_text(f"{head}\n{FAKE}", encoding="utf-8")
        self.exe.chmod(0o700)
        self.say("", "ok")

    def say(self, answer, scenario="ok"):
        path = self.dir / "answer.txt"
        path.write_text(answer, encoding="utf-8")
        Path(f"{self.exe}.cfg").write_text(json.dumps({"scenario": scenario, "answer_file": str(path)}))

    def records(self):
        path = Path(f"{self.exe}.obs")
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines() if line.endswith("}")]

    def launches(self):
        return [r for r in self.records() if "argv" in r]


class Fixture:
    def __init__(self, work, binary):
        self.binary = str(binary)
        self.root = Path(os.path.realpath(tempfile.mkdtemp(prefix="journey.", dir=work)))
        self.home = self.root / "home"
        self.projects = self.root / "projects"
        self.team = self.projects / "team"
        self.tmp = self.root / "tmp"
        for path in (self.home, self.projects, self.team, self.team / "sources", self.team / "copies", self.tmp):
            path.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp)}
        self.agent = Agent(self.root)

    def mount(self, write=True, agent=True, extra=()):
        args = ["--profile", "team", "--editor-root", str(self.projects)]
        if write:
            args.append("--editor-write")
        if agent:
            args += ["--editor-agent", "claude-code", "--editor-agent-executable", str(self.agent.exe),
                     "--editor-agent-model", "fixture-model"]
        return args + list(extra)

    def turn_folders(self):
        path = self.home / ".noko" / "nokoapp" / "drafts"
        return sorted(p.name for p in path.iterdir()) if path.exists() else []

    def source(self, name):
        return self.team / "sources" / name / "workflow.json"


class Server:
    def __init__(self, fixture, args):
        self.process = subprocess.Popen([fixture.binary, "serve", "--port", "0", *args], env=fixture.env,
                                        cwd=fixture.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE)
        try:
            ready, _, _ = select.select([self.process.stdout], [], [], LIMIT)
            check(ready, "no readiness line")
            line = os.read(self.process.stdout.fileno(), 256)
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", line)
            check(match, "readiness line shape", line)
            self.port = int(match.group(1))
            status, body = self.raw("GET", BASE + "bootstrap", {})
            check(status == 200, "bootstrap", body)
            self.token = json.loads(body)["csrfToken"]
        except BaseException:
            self.kill()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.kill()

    def raw(self, method, path, headers, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=LIMIT)
        try:
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            return response.status, response.read()
        finally:
            connection.close()

    def headers(self, **changes):
        headers = {"Origin": f"http://127.0.0.1:{self.port}", "X-Noko-CSRF": self.token,
                   "Content-Type": "application/json", "X-Noko-Profile": "team"}
        headers.update({key.replace("_", "-"): value for key, value in changes.items()})
        return headers

    def post(self, path, value, status=200, headers=None):
        got, body = self.raw("POST", BASE + path, headers or self.headers(), json.dumps(value).encode())
        check(got == status, f"POST {path}: status {got}, wanted {status}", body)
        return json.loads(body)

    def get(self, path, status=200, profile="team"):
        got, body = self.raw("GET", BASE + path, {"X-Noko-Profile": profile})
        check(got == status, f"GET {path}: status {got}, wanted {status}", body)
        return json.loads(body)

    def start(self, source, status=202, **more):
        return self.post(DRAFTS, {"sourceId": source, "description": DESCRIPTION, **more}, status)

    def draft(self, ident):
        return self.get(f"{DRAFTS}/{ident}")

    def settled(self, ident):
        def done():
            value = self.draft(ident)
            return value if value["state"] != "running" else None
        return wait(done, f"draft {ident}")

    def act(self, ident, verb, value, status=200):
        return self.post(f"{DRAFTS}/{ident}/{verb}", value, status)

    def stop(self):
        self.process.send_signal(signal.SIGINT)
        out, err = self.process.communicate(timeout=LIMIT)
        check(self.process.returncode == 0 and out == b"", "clean shutdown", (self.process.returncode, out, err))

    def kill(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.communicate(timeout=LIMIT)


def success(value, source, state):
    check(list(value) == ["draftId", "sourceId", "state", "revision", "document", "issue", "reason", "editable"],
          "reply members", list(value))
    check(re.fullmatch(r"[0-9a-f]{32}", value["draftId"]), "draft id", value)
    check(value["sourceId"] == source and value["state"] == state, f"{source} is {state}", value)
    kept = state in ("ready", "rejected", "saved")
    check((value["revision"] is not None) == kept and (value["document"] is not None) == kept, "kept members", value)
    if kept:
        check(re.fullmatch(r"[0-9a-f]{64}", value["revision"]), "revision", value)
    check((value["issue"] is not None) == (state == "rejected"), "issue member", value)
    check((value["reason"] is not None) == (state == "failed"), "reason member", value)
    return value


def describe_and_launch(f, server):
    f.agent.say(literal("report"))
    first = success(server.start("report"), "report", "running")
    ready = success(server.settled(first["draftId"]), "report", "ready")
    check(ready["editable"] is True and ready["document"] == literal("report"), "ready document", ready)

    launch = f.agent.launches()[0]
    argv = launch["argv"]
    check(argv[argv.index("--model") + 1] == "fixture-model", "the option model", argv)
    check(argv[argv.index("--permission-mode") + 1] == "bypassPermissions", "full access by default", argv)
    sent = [text for r in f.agent.records() if "stdin" in r for text in strings_of(json.loads(r["stdin"]))]
    check(any(DESCRIPTION in text and 'The "id" of this workflow is "report".' in text for text in sent),
          "the prompt holds the description and the source id", sent)

    edited = literal("report", "edited by hand")
    changed = success(server.act(ready["draftId"], "edit", {"expectedRevision": ready["revision"], "document": edited}),
                      "report", "ready")
    server.act(ready["draftId"], "save", {"expectedRevision": ready["revision"]}, 409)
    saved = success(server.act(ready["draftId"], "save", {"expectedRevision": changed["revision"]}), "report", "saved")
    check(f.source("report").read_bytes() == edited.encode(), "the saved bytes are the edited bytes")
    check(saved["revision"] == changed["revision"], "saved revision", saved)
    server.post("workflows/sources/report/editable-copy", {"expectedRevision": saved["revision"]})
    copy = server.post("workflow-editor/definition", {"sourceId": "report", "view": "copy"})
    run = server.post("workflow-editor/launches", {"sourceId": "report", "expectedRevision": copy["revision"]}, 202)

    def finished():
        value = server.get(f"workflow-editor/launches/{run['launchId']}")
        return value if value["state"] not in ("accepted", "running") else None
    check(wait(finished, "the launch")["state"] == "succeeded", "the saved workflow runs")

    # The source now exists, so no agent starts.
    count = len(f.agent.launches())
    check(server.start("report", 409) == {"error": "conflict"}, "existing source")
    check(len(f.agent.launches()) == count, "an existing source launched an agent")

    f.agent.say(literal("asked"))
    named = server.start("asked", model="other-model")
    server.settled(named["draftId"])
    argv = f.agent.launches()[-1]["argv"]
    check(argv[argv.index("--model") + 1] == "other-model", "the request model", argv)
    server.act(named["draftId"], "discard", {})


def answers(f, server):
    f.agent.say("Here it is:\n```json\n" + literal("fenced") + "\n```\n")
    ready = success(server.settled(server.start("fenced")["draftId"]), "fenced", "ready")
    check(ready["document"] == literal("fenced"), "fenced document", ready)
    server.act(ready["draftId"], "discard", {})

    f.agent.say("I would rather talk about it.")
    bad = success(server.settled(server.start("prose")["draftId"]), "prose", "rejected")
    check(bad["document"] == "" and bad["issue"] == "the answer holds no single workflow document", "prose", bad)
    check(server.act(bad["draftId"], "save", {"expectedRevision": bad["revision"]}, 400)
          == {"error": "unsupported_workflow"}, "a rejected draft is not saved")
    repaired = success(server.act(bad["draftId"], "edit",
                                  {"expectedRevision": bad["revision"], "document": literal("prose")}), "prose", "ready")
    server.act(bad["draftId"], "save", {"expectedRevision": repaired["revision"]})
    check(f.source("prose").read_bytes() == literal("prose").encode(), "the repaired source")

    f.agent.say(with_agent_step("agentic"))
    agentic = success(server.settled(server.start("agentic")["draftId"]), "agentic", "ready")
    check(agentic["editable"] is False, "an agent workflow is not editable", agentic)
    saved = server.act(agentic["draftId"], "save", {"expectedRevision": agentic["revision"]})
    server.post("workflows/sources/agentic/editable-copy", {"expectedRevision": saved["revision"]}, 400)


def refusals(f, server):
    count = len(f.agent.launches())
    body = {"sourceId": "other", "description": DESCRIPTION}
    check(server.post(DRAFTS, body, 409, server.headers(X_Noko_Profile="else")) == {"error": "conflict"}, "profile")
    server.post(DRAFTS, body, 403, server.headers(Origin="http://127.0.0.1:1"))
    server.post(DRAFTS, body, 403, server.headers(X_Noko_CSRF="0" * 64))
    server.get(f"{DRAFTS}/{'0' * 32}", 404)
    server.get(f"{DRAFTS}/{'0' * 32}", 409, profile="else")
    server.post("workflow-editor/generations", body, 404)
    check(len(f.agent.launches()) == count, "a refused request launched an agent")


def stalled(f, server, source):
    """Start one turn whose agent has a child and does not answer."""
    f.agent.say("", "stall_with_child")
    seen = len(f.agent.launches())
    before = sum(1 for r in f.agent.records() if "child" in r)

    def admitted():
        # A discarded turn holds its slot until the listener has joined it.
        body = json.dumps({"sourceId": source, "description": DESCRIPTION}).encode()
        status, reply = server.raw("POST", BASE + DRAFTS, server.headers(), body)
        check(status in (202, 503), "start of a stalled turn", (status, reply))
        return json.loads(reply)["draftId"] if status == 202 else None
    ident = wait(admitted, "a free turn")

    def child():
        records = [r for r in f.agent.records() if "child" in r]
        return records[before]["child"] if len(records) > before else None
    pid = wait(child, "the agent's child")
    return ident, f.agent.launches()[seen]["pid"], pid


def discard_and_shutdown(f, server):
    ident, parent, child = stalled(f, server, "stop-one")
    began = time.monotonic()
    value = success(server.act(ident, "discard", {}), "stop-one", "discarded")
    check(time.monotonic() - began < 10, "discard waited for the agent", value)
    wait(lambda: not alive(parent) and not alive(child), "the discarded processes", 15)
    wait(lambda: not f.turn_folders(), "the discarded turn folder")

    first = stalled(f, server, "busy-one")
    second = stalled(f, server, "busy-two")
    check(server.start("busy-three", 503) == {"error": "unavailable"}, "a third turn")
    server.stop()
    for _, parent, child in (first, second):
        wait(lambda: not alive(parent) and not alive(child), "the processes of a stopped server", 15)
    check(not f.turn_folders(), "turn folders are left", f.turn_folders())


def deadline(work, binary):
    f = Fixture(work, binary)
    with Server(f, f.mount(extra=("--editor-agent-deadline-ms", "1000"))) as server:
        f.agent.say("", "stall")
        value = success(server.settled(server.start("slow")["draftId"]), "slow", "failed")
        check(value["reason"] == "timed_out", "deadline reason", value)
        server.stop()


def without_grants(work, binary):
    f = Fixture(work, binary)
    with Server(f, f.mount(agent=False)) as server:
        check(server.start("new", 503) == {"error": "agent_unavailable"}, "no agent")
        server.stop()
    with Server(f, f.mount(write=False, agent=False)) as server:
        check(server.start("new", 403) == {"error": "write_denied"}, "read only")
        server.stop()
    check(not f.agent.launches(), "a server without a grant launched an agent")


def bad_options(work, binary):
    f = Fixture(work, binary)
    exe = str(f.agent.exe)
    mount = f.mount(agent=False)
    agent = ["--editor-agent", "claude-code", "--editor-agent-executable", exe]
    cases = [
        f.mount(write=False),
        [*mount, "--editor-agent", "claude-code"],
        [*mount, "--editor-agent-executable", exe],
        [*mount, "--editor-agent", "nobody", "--editor-agent-executable", exe],
        [*mount, *agent, "--editor-agent", "codex"],
        [*mount, *agent, "--editor-agent-model", "m", "--editor-agent-access", "everything"],
        [*mount, *agent, "--editor-agent-model", "m", "--editor-agent-deadline-ms", "999"],
        [*mount, "--editor-agent", "codex", "--editor-agent-executable", exe, "--editor-agent-model", "m",
         "--editor-agent-home", str(f.home)],
        # No option model and no stored one.
        [*mount, *agent],
    ]
    for args in cases:
        done = subprocess.run([f.binary, "serve", "--port", "0", *args], env=f.env, cwd=f.root,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
        check(done.returncode == 2 and done.stdout == b"" and done.stderr, "a usage error", (args[4:], done))
        check(not (f.home / ".noko").exists(), "a usage error created server state", args[4:])
    check(not f.agent.launches(), "a usage error launched an agent")


def journey(work, binary):
    f = Fixture(work, binary)
    with Server(f, f.mount()) as server:
        describe_and_launch(f, server)
        answers(f, server)
        refusals(f, server)
        discard_and_shutdown(f, server)
    deadline(work, binary)
    without_grants(work, binary)
    bad_options(work, binary)


def main():
    check(len(sys.argv) >= 3, "usage: journey.py WORK NOKO...")
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        journey(work, Path(binary).resolve(strict=True))
    print(f"workflow draft journey ok with {len(sys.argv) - 2} noko build(s)")


if __name__ == "__main__":
    main()
