#!/usr/bin/env python3
"""Workflow drafts against the real `noko serve` with a fixture agent.

Usage: journey.py WORK NOKO...
(docs/migration/noko-workflow-draft.md, section 8). Every HOME, project and
agent is synthetic and lives below WORK, a private directory. The agent is
tests/delegate_agents/fake.py under the name `claude`; it has no provider,
credential or network. Only loopback is used. Each child is owned, bounded and
reaped. Standard library only.
"""
import contextlib
import fcntl
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time

sys.path.append(str(Path(__file__).resolve().parents[1]))
sys.path.append(str(Path(__file__).resolve().parents[1] / "local_web"))
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from owned_server import Owned, check_release  # noqa: E402
from owner import announced_port, decode_reply, read_reply  # noqa: E402
from workflow_process import PROCESS_LIMIT  # noqa: E402
import draft_controls  # noqa: E402
from judgments import admitted, bound, copied, is_token, refused, route_label  # noqa: E402
import scripted  # noqa: E402

# Makes a tree deeper than the server removes, in the turn's working folder,
# when the file `<executable>.deep` exists.
DEEP = """import os as _os, sys as _sys
if _os.path.exists(_os.path.abspath(_sys.argv[0]) + ".deep"):
    _os.makedirs("/".join(["d"] * 18), exist_ok=True)
"""
FAKE = (Path(__file__).resolve().parents[1] / "delegate_agents" / "fake.py").read_text(encoding="utf-8")
BASE = "/api/v1/"
DRAFTS = "workflow-editor/drafts"
DESCRIPTION = "Summarize the changelog for the team."
# The routes that this journey asks for, with the label of each. None keeps the
# path: its one variable part is a source name that the test chose.
ROUTES = (
    (r"workflow-editor/(drafts|definition|launches|generations)", None),
    (r"workflows/sources/[a-z0-9_-]+/editable-copy", None),
    (r"workflow-editor/drafts/[^/]+", "workflow-editor/drafts/{draft}"),
    (r"workflow-editor/drafts/[^/]+/(edit|save|discard)", r"workflow-editor/drafts/{draft}/\1"),
    (r"workflow-editor/launches/[^/]+", "workflow-editor/launches/{launch}"),
)
# The members of every successful draft reply, in order.
MEMBERS = ["draftId", "sourceId", "state", "revision", "document", "issue", "reason", "editable"]
# The bound on one socket operation and on one wait for the product.
LIMIT = 180
# No reply of the draft routes comes near this.
REPLY_BODY = 2 * 1024 * 1024
# How long a discard may take, a failure around a stalled turn may be held up
# and the deadline of the deadline scenario.
DISCARD_SECONDS = 10
ABANDON_SECONDS = 30
AGENT_DEADLINE_MS = "1000"
CUSTODY_SECONDS = 10


# An omitted `detail` adds nothing to a message; a supplied one may be falsey.
NO_DETAIL = object()


def check(condition, what, detail=NO_DETAIL):
    """`detail` is what the harness observed itself; no reply value is given."""
    if not condition:
        raise AssertionError(what if detail is NO_DETAIL else f"{what}: {str(detail)[:2000]}")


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


def tree(folder):
    """Every path below `folder`, a file with its bytes."""
    return {str(path.relative_to(folder)): None if path.is_dir() else path.read_bytes()
            for path in sorted(folder.rglob("*"))}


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
        self.lock = self.dir / "fixture.lock"
        self.closed = self.dir / "closed"
        fd = os.open(self.lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        try:
            self.identity = self.lock_identity(os.fstat(fd))
        finally:
            os.close(fd)
        self.exe = self.dir / "claude"
        interpreter = sys.executable
        head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
            f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
        self.exe.write_text(f"{head}\n{DEEP}{FAKE}", encoding="utf-8")
        self.exe.chmod(0o700)
        self.say("", "ok")
        # Every agent and agent child that a successful read has named. A later
        # failed read takes nothing from it.
        self.known = set()

    @staticmethod
    def lock_identity(info):
        check(stat.S_ISREG(info.st_mode), "fixture custody: lock is not a regular file")
        return info.st_dev, info.st_ino

    def lock_busy(self, deadline):
        while True:
            try:
                fd = os.open(self.lock, os.O_RDONLY | os.O_NOFOLLOW)
                try:
                    identity = self.lock_identity(os.fstat(fd))
                    check(identity == self.identity == self.lock_identity(self.lock.lstat()),
                          "fixture custody: lock identity changed")
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        return True
                    check(identity == self.lock_identity(self.lock.lstat()), "fixture custody: lock was replaced")
                    return False
                finally:
                    os.close(fd)
            except InterruptedError:
                check(time.monotonic() < deadline, "fixture custody: interrupted lock probe expired")

    def observe_holder(self, witness=lambda: True):
        end = time.monotonic() + CUSTODY_SECONDS
        wait(lambda: time.monotonic() < end and witness() and self.lock_busy(end),
             "fixture custody contention", CUSTODY_SECONDS)

    def publish_closed(self):
        end = time.monotonic() + CUSTODY_SECONDS
        while True:
            try:
                self.closed.touch(mode=0o600)
                return
            except InterruptedError:
                check(time.monotonic() < end, "fixture custody: interrupted marker expired")

    def prove_released(self, seconds=CUSTODY_SECONDS):
        end = time.monotonic() + seconds
        check(self.closed.is_file(), "fixture custody: closed marker is missing")
        wait(lambda: time.monotonic() < end and not self.lock_busy(end), "fixture custody release", seconds)

    def say(self, answer, scenario="ok"):
        path = self.dir / "answer.txt"
        path.write_text(answer, encoding="utf-8")
        Path(f"{self.exe}.cfg").write_text(json.dumps({"scenario": scenario, "answer_file": str(path)}))

    def records(self):
        try:
            text = Path(f"{self.exe}.obs").read_text()
        except FileNotFoundError:
            return []
        records = [json.loads(line) for line in text.splitlines() if line.endswith("}")]
        self.known.update(r.get("child", r.get("pid")) for r in records if "argv" in r or "child" in r)
        return records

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
        try:
            return sorted(p.name for p in (self.home / ".noko" / "nokoapp" / "drafts").iterdir())
        except FileNotFoundError:
            return []

    def source(self, name):
        return self.team / "sources" / name / "workflow.json"


class Server:
    popen = staticmethod(subprocess.Popen)
    announce = staticmethod(announced_port)
    connection = http.client.HTTPConnection

    def __init__(self, fixture, args):
        self.fixture = fixture
        self.owned = None
        self.kept_folders = []
        try:
            self.process = self.popen([fixture.binary, "serve", "--port", "0", *args], env=fixture.env,
                                      cwd=fixture.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE)
            self.owned = Owned(self.process, "draft host")
            self.port = self.announce(self.process.stdout.fileno(), seconds=PROCESS_LIMIT)
            status, body = self.raw("GET", BASE + "bootstrap", {})
            check(status == 200, f"bootstrap: status {status}, wanted 200")
            self.token = decode_reply(body)["csrfToken"]
        except BaseException as error:
            self.finish(error, graceful=False)
            raise

    def __enter__(self):
        return self

    # The liveness probe and its bound, which the controls replace.
    alive = staticmethod(alive)
    gone_seconds = 15

    def __exit__(self, _kind, error, _trace):
        self.finish(error)

    def finish(self, error, graceful=True):
        """Release the host and prove fixture custody, even after failed drains."""
        left = []
        try:
            if self.owned is not None and graceful:
                self.shut_down(left)
        finally:
            try:
                self.fixture.agent.publish_closed()
            except BaseException as failure:
                left.append(f"fixture custody marker failed: {failure}")
            finally:
                try:
                    if self.owned is not None:
                        self.owned.release()
                except BaseException as failure:
                    left.append(f"host release failed: {type(failure).__name__}: {failure}")
                finally:
                    try:
                        self.fixture.agent.prove_released()
                    except BaseException as failure:
                        left.append(f"fixture custody not released: {failure}")
                    self.prove_gone(left)
        if left:
            raise AssertionError(f"incomplete cleanup after a failure: {'; '.join(left)}") from error

    def shut_down(self, left):
        """Nothing that fails to be observed here holds back the request."""
        try:
            self.fixture.agent.records()
        except BaseException as failure:
            left.append(f"no observation: {type(failure).__name__}")
        try:
            if self.process.poll() is not None:
                return
        except BaseException as failure:
            left.append(f"server state unknown: {type(failure).__name__}")
        try:
            self.process.send_signal(signal.SIGINT)
            self.process.communicate(timeout=self.gone_seconds)
            check(self.process.returncode == 0, "graceful shutdown exited unsuccessfully", self.process.returncode)
        except BaseException as failure:
            left.append(f"no graceful shutdown: {type(failure).__name__}")

    def prove_gone(self, left):
        if self.owned is not None:
            streams = (getattr(self.process, "stdin", None), self.process.stdout, self.process.stderr)
            if (self.process.returncode is None or self.owned.records != [self.process.returncode]
                    or any(stream is not None and not stream.closed for stream in streams)):
                left.append("host terminal record or pipe closure missing")
        # Include agents first recorded during shutdown.
        try:
            self.fixture.agent.records()
        except BaseException as failure:
            left.append(f"no final observation: {type(failure).__name__}")
        # What an earlier read named stays known when this one failed.
        known = self.fixture.agent.known
        try:
            wait(lambda: not any(map(self.alive, known)), "the abandoned processes", self.gone_seconds)
        except BaseException as failure:
            left.append(f"processes {sorted(known)} are not proved gone: {type(failure).__name__}")
        try:
            folders = self.fixture.turn_folders()
            if folders != self.kept_folders:
                left.append(f"turn folders are left: {folders}, expected {self.kept_folders}")
        except BaseException as failure:
            left.append(f"turn folders unreadable: {type(failure).__name__}")

    def raw(self, method, path, headers, body=None):
        connection = self.connection("127.0.0.1", self.port, timeout=LIMIT)
        try:
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            try:
                return response.status, read_reply(response, REPLY_BODY)
            finally:
                response.close()
        finally:
            connection.close()

    def headers(self, **changes):
        headers = {"Origin": f"http://127.0.0.1:{self.port}", "X-Noko-CSRF": self.token,
                   "Content-Type": "application/json", "X-Noko-Profile": "team"}
        headers.update({key.replace("_", "-"): value for key, value in changes.items()})
        return headers

    def post(self, path, value, status=200, headers=None):
        label = route_label(ROUTES, path)
        got, body = self.raw("POST", BASE + path, headers or self.headers(), json.dumps(value).encode())
        check(got == status, f"POST {label}: status {got}, wanted {status}")
        return decode_reply(body)

    def get(self, path, status=200, profile="team"):
        label = route_label(ROUTES, path)
        got, body = self.raw("GET", BASE + path, {"X-Noko-Profile": profile})
        check(got == status, f"GET {label}: status {got}, wanted {status}")
        return decode_reply(body)

    def start(self, source, status=202, **more):
        value = self.post(DRAFTS, {"sourceId": source, "description": DESCRIPTION, **more}, status)
        if status == 202:
            draft_id(value)
            success(value, source, "running", False)
        return value

    def draft(self, ident):
        return same_draft(self.get(f"{DRAFTS}/{ident}"), ident)

    def settled(self, ident, source):
        """The first reply about the draft of `source` that is not a running
        one, which the caller judges. Each running one is judged here."""
        def done():
            value = self.draft(ident)
            if value.get("state") != "running":
                return value
            success(value, source, "running", False)
            return None
        return wait(done, "a settled draft")

    def act(self, ident, verb, value, status=200):
        reply = self.post(f"{DRAFTS}/{ident}/{verb}", value, status)
        return same_draft(reply, ident) if status == 200 else reply

    def acted(self, draft, verb, value, state, editable):
        """A successful action on the draft of the judged reply `draft`."""
        return success(self.act(draft["draftId"], verb, value), draft["sourceId"], state, editable)

    def stop(self):
        try:
            self.process.send_signal(signal.SIGINT)
            out, err = self.process.communicate(timeout=PROCESS_LIMIT)
            check(self.process.returncode == 0 and out == b"", "clean shutdown", self.process.returncode)
            return err
        except BaseException as error:
            try:
                self.fixture.agent.publish_closed()
            except BaseException as failure:
                raise AssertionError(f"fixture custody marker failed: {failure}") from error
            raise


def draft_id(value):
    """The id of an admitted draft, checked before any request uses it."""
    ident = value.get("draftId") if isinstance(value, dict) else None
    check(is_token(ident), "draft id")
    return ident


def same_draft(value, ident):
    """A successful reply about the draft `ident` and no other."""
    check(isinstance(value, dict) and value.get("draftId") == ident, "another draft id")
    return value


def launched(server, source, revision):
    """Launch the copy of `source` at `revision` and wait for its end state.
    Every read names the launch that was admitted."""
    launch = admitted(server.post("workflow-editor/launches", {"sourceId": source, "expectedRevision": revision}, 202),
                      source, revision)

    def finished():
        value = bound(server.get(f"workflow-editor/launches/{launch['launchId']}"), launch, "stable launch binding")
        return value if value["state"] not in ("accepted", "running") else None
    return wait(finished, "the launch")["state"]


def draft_revision(source, document):
    """SHA-256 over "source", the mounted profile, the source id and the
    document, each after its length as 8 little-endian bytes."""
    digest = hashlib.sha256()
    for part in ("source", "team", source, document):
        data = part.encode("utf-8", "surrogatepass")
        digest.update(len(data).to_bytes(8, "little"))
        digest.update(data)
    return digest.hexdigest()


def submitted(value, text):
    """The reply holds exactly the text that was submitted."""
    check(value["document"] == text, "another document")
    return value


def success(value, source, state, editable):
    """The whole successful reply about a draft of `source` in `state`."""
    check(isinstance(value, dict) and list(value) == MEMBERS, "reply members")
    check(is_token(value["draftId"]), "draft id")
    check(value["sourceId"] == source and value["state"] == state, f"{source} is {state}")
    check(value["editable"] is editable, "editable flag")
    kept = state in ("ready", "rejected", "saved")
    check((value["revision"] is not None) == kept and (value["document"] is not None) == kept, "kept members")
    if kept:
        check(isinstance(value["document"], str), "document text")
        check(value["revision"] == draft_revision(source, value["document"]), "document revision")
    check((value["issue"] is not None) == (state == "rejected"), "issue member")
    check((value["reason"] is not None) == (state == "failed"), "reason member")
    return value


def save_draft(server, kept):
    """Saves the draft of the validated reply `kept`. The answer is that draft,
    saved, with the same document, revision and editable flag."""
    value = server.act(kept["draftId"], "save", {"expectedRevision": kept["revision"]})
    saved = submitted(success(value, kept["sourceId"], "saved", kept["editable"]), kept["document"])
    check(saved["revision"] == kept["revision"], "saved revision")
    return saved


def edit_and_save(f, server, ready, edited):
    """Edits the ready draft `ready` to `edited`; its old revision is a conflict
    that changes no source or stage, and the new one writes exactly those
    bytes."""
    changed = submitted(success(server.act(ready["draftId"], "edit",
                                           {"expectedRevision": ready["revision"], "document": edited}),
                                "report", "ready", True), edited)
    sources = f.team / "sources"
    before = tree(sources)
    refused(server.act(ready["draftId"], "save", {"expectedRevision": ready["revision"]}, 409), "conflict")
    check(tree(sources) == before, "a stale save left files")
    saved = save_draft(server, changed)
    check(f.source("report").read_bytes() == edited.encode(), "the saved bytes are the edited bytes")
    return saved


def launch_copy(server, source, base):
    """Copies the saved `source` of revision `base` and launches that copy."""
    made = copied(server.post(f"workflows/sources/{source}/editable-copy", {"expectedRevision": base}), source, base)
    definition = server.post("workflow-editor/definition", {"sourceId": source, "view": "copy"})
    check(isinstance(definition, dict) and definition.get("workflowId") == source
          and definition.get("revision") == made["revision"], "copy definition")
    return launched(server, source, made["revision"])


def requested_model(f, server):
    f.agent.say(literal("asked"))
    named = server.start("asked", model="other-model")
    answered = success(server.settled(named["draftId"], "asked"), "asked", "ready", True)
    argv = f.agent.launches()[-1]["argv"]
    check(argv[argv.index("--model") + 1] == "other-model", "the request model", argv)
    server.acted(answered, "discard", {}, "discarded", False)


def describe_and_launch(f, server):
    f.agent.say(literal("report"))
    first = server.start("report")
    ready = success(server.settled(first["draftId"], "report"), "report", "ready", True)
    check(ready["document"] == literal("report"), "ready document")

    launch = f.agent.launches()[0]
    argv = launch["argv"]
    check(argv[argv.index("--model") + 1] == "fixture-model", "the option model", argv)
    check(argv[argv.index("--permission-mode") + 1] == "bypassPermissions", "full access by default", argv)
    sent = [text for r in f.agent.records() if "stdin" in r for text in strings_of(json.loads(r["stdin"]))]
    check(any(DESCRIPTION in text and 'The "id" of this workflow is "report".' in text for text in sent),
          "the prompt holds the description and the source id", sent)

    saved = edit_and_save(f, server, ready, literal("report", "edited by hand"))
    check(launch_copy(server, "report", saved["revision"]) == "succeeded", "the saved workflow runs")

    # The source now exists, so no agent starts.
    count = len(f.agent.launches())
    check(server.start("report", 409) == {"error": "conflict"}, "existing source")
    check(len(f.agent.launches()) == count, "an existing source launched an agent")

    requested_model(f, server)


def agent_workflow(f, server):
    """A workflow with an agent step is saved byte for byte, is not editable and
    is refused a copy, which leaves none. It is never launched."""
    original = with_agent_step("agentic")
    f.agent.say(original)
    ready = success(server.settled(server.start("agentic")["draftId"], "agentic"), "agentic", "ready", False)
    check(ready["document"] == original, "agent document")
    saved = save_draft(server, ready)
    check(f.source("agentic").read_bytes() == original.encode(), "the saved agent source")
    copies = tree(f.team / "copies")
    refused(server.post("workflows/sources/agentic/editable-copy", {"expectedRevision": saved["revision"]}, 400),
            "unsupported_workflow")
    check(tree(f.team / "copies") == copies, "a refused copy left files")


def repair_and_save(f, server, bad):
    """The rejected draft `bad` of the source `prose` is not saved until an edit
    repairs it."""
    check(bad["document"] == "" and bad["issue"] == "the answer holds no single workflow document", "prose")
    check(server.act(bad["draftId"], "save", {"expectedRevision": bad["revision"]}, 400)
          == {"error": "unsupported_workflow"}, "a rejected draft is not saved")
    repaired = submitted(success(server.act(bad["draftId"], "edit",
                                            {"expectedRevision": bad["revision"], "document": literal("prose")}),
                                 "prose", "ready", True), literal("prose"))
    save_draft(server, repaired)
    check(f.source("prose").read_bytes() == literal("prose").encode(), "the repaired source")


def answers(f, server):
    f.agent.say("Here it is:\n```json\n" + literal("fenced") + "\n```\n")
    ready = success(server.settled(server.start("fenced")["draftId"], "fenced"), "fenced", "ready", True)
    check(ready["document"] == literal("fenced"), "fenced document")
    server.acted(ready, "discard", {}, "discarded", False)

    for name in ("r_1", "r-1"):
        f.agent.say(literal(name))
        kept = success(server.settled(server.start(name)["draftId"], name), name, "ready", True)
        save_draft(server, kept)
        check(f.source(name).read_bytes() == literal(name).encode(), "a saved name", name)

    f.agent.say("I would rather talk about it.")
    bad = success(server.settled(server.start("prose")["draftId"], "prose"), "prose", "rejected", False)
    repair_and_save(f, server, bad)

    agent_workflow(f, server)


def header_refusals(server, body):
    """Another profile, origin or token is refused as exactly that."""
    refused(server.post(DRAFTS, body, 409, server.headers(X_Noko_Profile="else")), "conflict")
    refused(server.post(DRAFTS, body, 403, server.headers(Origin="http://127.0.0.1:1")), "invalid_origin")
    refused(server.post(DRAFTS, body, 403, server.headers(X_Noko_CSRF="0" * 64)), "invalid_csrf")


def refusals(f, server):
    count = len(f.agent.launches())
    body = {"sourceId": "other", "description": DESCRIPTION}
    header_refusals(server, body)
    server.get(f"{DRAFTS}/{'0' * 32}", 404)
    server.get(f"{DRAFTS}/{'0' * 32}", 409, profile="else")
    server.post("workflow-editor/generations", body, 404)
    # A name that could never be saved starts no agent, written plainly or escaped.
    for name in ("_report", "-report"):
        check(server.post(DRAFTS, {**body, "sourceId": name}, 400) == {"error": "invalid_request"}, name)
    for name in ("\\u005freport", "\\u002dreport"):
        refused_name(server, name)
    check(len(f.agent.launches()) == count, "a refused request launched an agent")


def refused_name(server, name):
    """`name` as written in the request body, escapes included."""
    sent = ('{"sourceId":"%s","description":"%s"}' % (name, DESCRIPTION)).encode()
    status, reply = server.raw("POST", BASE + DRAFTS, server.headers(), sent)
    check(status == 400, f"refused name {name}: status {status}, wanted 400")
    check(decode_reply(reply) == {"error": "invalid_request"}, f"refused name {name}: another refusal")


def prompt_enough(began, seconds, clock=time.monotonic):
    """Less than `seconds` passed since `began`."""
    return clock() - began < seconds


def stalled(f, server, source):
    """Start one turn whose agent has a child and does not answer."""
    f.agent.say("", "stall_with_child")
    seen = len(f.agent.launches())
    before = sum(1 for r in f.agent.records() if "child" in r)

    def admission():
        # A discarded turn holds its slot until the listener has joined it.
        body = json.dumps({"sourceId": source, "description": DESCRIPTION}).encode()
        status, reply = server.raw("POST", BASE + DRAFTS, server.headers(), body)
        value = decode_reply(reply)
        if status == 503:
            # Only a full host is tried again.
            check(value == {"error": "unavailable"}, "start of a stalled turn: another refusal")
            return None
        check(status == 202, f"start of a stalled turn: status {status}")
        draft_id(value)
        return success(value, source, "running", False)["draftId"]
    ident = wait(admission, "a free turn")

    def child():
        records = [r for r in f.agent.records() if "child" in r]
        return records[before]["child"] if len(records) > before else None
    pid = wait(child, "the agent's child")
    return ident, f.agent.launches()[seen]["pid"], pid


def discard_and_shutdown(f, server):
    ident, parent, child = stalled(f, server, "stop-one")
    began = time.monotonic()
    value = success(server.act(ident, "discard", {}), "stop-one", "discarded", False)
    check(prompt_enough(began, DISCARD_SECONDS), "discard waited for the agent")
    wait(lambda: not alive(parent) and not alive(child), "the discarded processes", 15)
    wait(lambda: not f.turn_folders(), "the discarded turn folder")

    first = stalled(f, server, "busy-one")
    second = stalled(f, server, "busy-two")
    check(server.start("busy-three", 503) == {"error": "unavailable"}, "a third turn")
    server.stop()
    for _, parent, child in (first, second):
        wait(lambda: not alive(parent) and not alive(child), "the processes of a stopped server", 15)
    check(not f.turn_folders(), "turn folders are left", f.turn_folders())


class Interrupted(Exception):
    pass


# -- the judgments of the context exit, on a scripted host ----------------------

class _Pipe:
    closed = False

    def close(self):
        self.closed = True


class _Host:
    """A server child. Each of `polls` fails one poll."""

    def __init__(self, code=None, polls=()):
        self.returncode, self.polls = code, list(polls)
        self.interrupts, self.kills = 0, 0
        self.stdout, self.stderr = _Pipe(), _Pipe()
        # What happens while the server ends.
        self.during = lambda: None

    def poll(self):
        if self.polls:
            raise self.polls.pop(0)
        return self.returncode

    def send_signal(self, number):
        check(number == signal.SIGINT, "control: another signal", number)
        self.interrupts += 1

    def communicate(self, timeout):
        self.during()
        if self.returncode is None:
            self.returncode = 0
        return b"", b""

    def wait(self, timeout):
        self.communicate(timeout)
        return self.returncode

    def kill(self):
        self.kills += 1
        self.returncode = -9


class _Evidence:
    """The fixture as the exit reads it: its agent records and turn folders."""

    def __init__(self, known=(), unreadable=None, folders=()):
        self.agent, self.known, self.unreadable = self, set(known), unreadable
        self.folders, self.folder_reads = list(folders), 0
        # Processes that the record file names and no read has returned yet.
        self.written = set()

    def publish_closed(self):
        self.closed = True

    def prove_released(self):
        check(self.closed, "control: custody checked before closure")

    def records(self):
        if self.unreadable is not None:
            raise self.unreadable
        self.known.update(self.written)
        return []

    def turn_folders(self):
        self.folder_reads += 1
        return self.folders


def _leave(host, evidence, alive=lambda pid: False, kept=None):
    """Runs the exit of a `Server` around a failed step: (cause, what it raised)."""
    server = Server.__new__(Server)
    server.fixture, server.process = evidence, host
    server.owned = Owned(host, "control")
    server.kept_folders = [] if kept is None else kept
    server.alive, server.gone_seconds = alive, 0.2
    cause, raised = Interrupted(), None
    try:
        server.__exit__(Interrupted, cause, None)
    except BaseException as error:
        raised = error
    check(host.stdout.closed and host.stderr.closed, "control: a pipe stayed open")
    check(server.owned.records == [host.returncode] and host.returncode is not None,
          "control: not one terminal record", server.owned.records)
    check(evidence.folder_reads == 1, "control: the turn folders were not read")
    return cause, raised


def _incomplete(cause, raised, text, what):
    check(isinstance(raised, AssertionError) and raised.__cause__ is cause and text in str(raised), what, raised)


def check_exit(work):
    probed = []

    class DrainFault(_Host):
        def communicate(self, timeout):
            raise OSError("drain")

        def wait(self, timeout):
            return self.returncode

    class InterruptedRelease(DrainFault):
        def wait(self, timeout):
            if not hasattr(self, "interrupted"):
                self.interrupted = True
                raise KeyboardInterrupt()
            return self.returncode

    for host in (DrainFault(), InterruptedRelease()):
        evidence = _Evidence()
        cause, raised = _leave(host, evidence)
        _incomplete(cause, raised, "host release failed", "control: a failed drain skipped custody")
        check(evidence.closed, "control: a failed drain left the fixture open")


    def gone(pid):
        probed.append(pid)
        return False

    host = _Host()
    cause, raised = _leave(host, _Evidence(known=[111]), gone)
    check(raised is None and host.interrupts == 1 and probed == [111], "control: a complete cleanup", raised)

    host = _Host()
    cause, raised = _leave(host, _Evidence(known=[111], unreadable=OSError("emfile")), gone)
    _incomplete(cause, raised, "no observation", "control: a failed read")
    check(host.interrupts == 1 and probed == [111, 111], "control: a failed read held back the shutdown")

    host = _Host(polls=[OSError("poll")])
    cause, raised = _leave(host, _Evidence())
    _incomplete(cause, raised, "server state unknown", "control: a failed poll")
    check(host.interrupts == 1, "control: a failed poll held back the shutdown")

    def refused(pid):
        raise OSError("probe")

    host = _Host()
    cause, raised = _leave(host, _Evidence(known=[111]), refused)
    _incomplete(cause, raised, "not proved gone", "control: a failed liveness probe")

    for evidence, alive_now, text in ((_Evidence(known=[111]), lambda pid: True, "not proved gone"),
                                      (_Evidence(folders=["left"]), lambda pid: False, "turn folders are left")):
        host = _Host(code=0)
        cause, raised = _leave(host, evidence, alive_now)
        _incomplete(cause, raised, text, "control: a stopped server")
        check(host.interrupts == 0 and host.kills == 0, "control: a stopped server was signalled")

    # A child that is recorded only while the server ends is probed too, with
    # the one known before, whether or not the server still ran.
    for code, survivor in ((None, None), (None, 222), (0, 222)):
        probed.clear()
        evidence = _Evidence(known=[111])
        host = _Host(code=code)
        host.during = lambda e=evidence: e.written.add(222)

        def present(pid, survivor=survivor):
            probed.append(pid)
            return pid == survivor

        cause, raised = _leave(host, evidence, present)
        if survivor is None:
            check(raised is None and sorted(probed) == [111, 222], "control: a late child was not probed", (probed, raised))
        else:
            _incomplete(cause, raised, "[111, 222] are not proved gone", "control: a surviving late child")

    # A final read that fails keeps the known child and still reads the folders.
    probed.clear()
    evidence = _Evidence(known=[111], folders=["left"])
    host = _Host()
    host.during = lambda e=evidence: setattr(e, "unreadable", OSError("emfile"))
    cause, raised = _leave(host, evidence, gone)
    _incomplete(cause, raised, "no final observation", "control: a failed final read")
    check(probed == [111] and "turn folders are left" in str(raised), "control: a failed final read", (probed, raised))

    # A read that fails later keeps what an earlier one named.
    agent = Agent(Path(tempfile.mkdtemp(prefix="exit.", dir=work)))
    record = Path(f"{agent.exe}.obs")
    record.write_text('{"child": 111}\n')
    agent.records()
    record.unlink()
    record.mkdir()
    try:
        agent.records()
        check(False, "control: an unreadable record was read")
    except OSError:
        pass
    check(agent.known == {111}, "control: a failed read lost a process", agent.known)


def forced_abandon(work, binary, scenario):
    """An inherited holder can be alive without a complete PID observation."""
    f = Fixture(work, binary)
    seen = f.agent.dir / "child-held"
    witness = f.agent.dir / "witness"
    os.mkfifo(witness, 0o600)
    # The instrumented descendant owns the FIFO writer and the inherited
    # fixture lock before it publishes the handshake.
    fixture = f.agent.exe.read_text()
    anchor = 'end = time.monotonic() + float(sys.argv[2])'
    check(fixture.count(anchor) == 1, "fixture custody: child handshake anchor")
    fixture = fixture.replace(anchor, '''folder = os.path.dirname(sys.argv[1])
witness_fd = os.open(os.path.join(folder, "witness"), os.O_WRONLY)
os.write(witness_fd, b"x")
with open(os.path.join(folder, "child-entering"), "w") as ready:
    ready.write(str(os.getpid()))
os.replace(os.path.join(folder, "child-entering"), os.path.join(folder, "child-held"))
''' + anchor)
    if scenario == "die_before_note":
        # Give the harness custody of the ordering. Otherwise the host can
        # stop the child as soon as it notices the fixture parent's exit.
        anchor = 'if SCENARIO == "die_before_note":\n            os._exit(9)'
        check(fixture.count(anchor) == 1, "fixture custody: parent exit anchor")
        fixture = fixture.replace(anchor, '''if SCENARIO == "die_before_note":
            until = time.monotonic() + 15
            while not os.path.exists(SELF + ".release") and time.monotonic() < until:
                time.sleep(0.02)
            os._exit(9)''')
    f.agent.exe.write_text(fixture)
    witness_fd = os.open(witness, os.O_RDONLY | os.O_NONBLOCK)
    try:
        f.agent.say("", scenario)
        began = time.monotonic()
        with Server(f, f.mount()) as server:
            draft = server.start("forced")
            f.agent.observe_holder(seen.is_file)
            check(os.read(witness_fd, 1) == b"x", "fixture custody: missing inherited pipe writer")
            child = int(seen.read_text())
            check(alive(child), "fixture custody: inherited holder already gone")
            record = Path(f"{f.agent.exe}.obs")
            if scenario == "stall_with_child":
                wait(lambda: '"child":' in record.read_text(), "the fixture to record its child", CUSTODY_SECONDS)
            parent = next(row["pid"] for row in map(json.loads, record.read_text().splitlines()) if "argv" in row)
            check(alive(parent), "fixture custody: parent left before the death handshake")
            # Withhold all recorded identities from the cleanup path.
            record.write_text('{"child":')
            server.process.kill()
            server.process.wait(timeout=CUSTODY_SECONDS)
            check(server.process.returncode == -signal.SIGKILL, "fixture custody: forced host death")
            if scenario == "die_before_note":
                Path(f"{f.agent.exe}.release").touch()
                wait(lambda: not alive(parent), "the fixture parent to die before noting the child", CUSTODY_SECONDS)
                f.agent.observe_holder()
            # A killed host cannot remove its turn folder. Preserve exactly
            # the fixture's observed folder, if it had not already settled.
            folders = f.turn_folders()
            check(folders in ([], [draft["draftId"]]), "fixture custody: unexpected turn folders", folders)
            server.kept_folders = folders
        check(not f.agent.known and prompt_enough(began, ABANDON_SECONDS), "fixture custody: absent observation")
        wait(lambda: not alive(child) and not alive(parent), "the unobserved descendant to exit", CUSTODY_SECONDS)
        check(os.read(witness_fd, 1) == b"", "fixture custody: witness pipe is still open")
        check(server.owned.records == [-signal.SIGKILL] and server.process.stdout.closed and server.process.stderr.closed,
              "fixture custody: forced host was not reaped once with closed pipes")
        print(f"fixture custody: {scenario} host reaped and unobserved holder released", flush=True)
    finally:
        try:
            # Independent rescue even when Server.finish is the implementation under test.
            f.agent.closed.touch(mode=0o600)
            f.agent.prove_released()
        finally:
            os.close(witness_fd)


def abandoned(work, binary):
    """A failure between the agent's start and its end stops both processes and
    removes the turn folder before it propagates, long before the fixture's own
    40 s end."""
    f = Fixture(work, binary)
    began, seen = 0.0, []
    try:
        with Server(f, f.mount()) as server:
            _, parent, child = stalled(f, server, "left")
            began = time.monotonic()
            seen += [parent, child]
            raise Interrupted
    except Interrupted:
        pass
    check(len(seen) == 2 and prompt_enough(began, ABANDON_SECONDS), "the failure was held up")
    check(not any(map(alive, seen)), "processes survived the failure", seen)
    check(not f.turn_folders(), "turn folders survived the failure", f.turn_folders())
    for scenario in ("stall_with_child", "die_before_note"):
        forced_abandon(work, binary, scenario)


def cleanup_line(err, ident):
    """The whole standard error of a server that kept the folder of `ident`:
    the one warning, which names no private path. `err` is not quoted."""
    wanted = f"noko serve: error: draft folder {ident} under ~/.noko/nokoapp/drafts could not be removed\n"
    check(err == wanted.encode(), "the cleanup line")


def retained(work, binary):
    """A turn whose folder cannot be removed never answers, and says so."""
    f = Fixture(work, binary)
    Path(f"{f.agent.exe}.deep").touch()
    with Server(f, f.mount()) as server:
        f.agent.say(literal("deep"))
        ident = server.start("deep")["draftId"]
        value = success(server.settled(ident, "deep"), "deep", "failed", False)
        check(value["reason"] == "cleanup_failed", "retained folder reason")
        check(f.turn_folders() == [ident], "the retained folder")
        server.kept_folders = [ident]
        cleanup_line(server.stop(), ident)


def deadline(work, binary):
    f = Fixture(work, binary)
    with Server(f, f.mount(extra=("--editor-agent-deadline-ms", AGENT_DEADLINE_MS))) as server:
        f.agent.say("", "stall")
        value = success(server.settled(server.start("slow")["draftId"], "slow"), "slow", "failed", False)
        check(value["reason"] == "timed_out", "deadline reason")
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


def refused_start(f, args, run=subprocess.run):
    """One `serve` that must end by itself."""
    return run([f.binary, "serve", "--port", "0", *args], env=f.env, cwd=f.root, stdin=subprocess.DEVNULL,
               capture_output=True, timeout=PROCESS_LIMIT)


def usage_cases(f):
    """(arguments, the one line of standard error) of each refused `serve`."""
    exe = str(f.agent.exe)
    mount = f.mount(agent=False)
    agent = ["--editor-agent", "claude-code", "--editor-agent-executable", exe]

    def said(text):
        return f"noko serve: error: {text}\n".encode()

    return [
        (f.mount(write=False), said("--editor-agent needs --editor-write")),
        ([*mount, "--editor-agent", "claude-code"], said("--editor-agent needs --editor-agent-executable")),
        ([*mount, "--editor-agent-executable", exe], said("the editor agent options need --editor-agent")),
        ([*mount, "--editor-agent", "nobody", "--editor-agent-executable", exe], said("unknown --editor-agent")),
        ([*mount, *agent, "--editor-agent", "codex"], said("duplicate editor agent option")),
        ([*mount, *agent, "--editor-agent-model", "m", "--editor-agent-access", "everything"],
         said("--editor-agent-access is read-only, workspace-write or danger-full-access")),
        ([*mount, *agent, "--editor-agent-model", "m", "--editor-agent-deadline-ms", "999"],
         said("--editor-agent-deadline-ms is 1000 to 86399000")),
        ([*mount, "--editor-agent", "codex", "--editor-agent-executable", exe, "--editor-agent-model", "m",
          "--editor-agent-home", str(f.home)], said("--editor-agent-home is only used by claude-code")),
        # No option model and no stored one.
        ([*mount, *agent],
         b"noko: error: model: claude-code needs a model: pass one, or run noko model refresh --route claude-code"
         b" or noko model default set --route claude-code MODEL\n"),
    ]


def usage_errors(f, run=subprocess.run):
    """Each case exits 2 with its own line alone and leaves no server state."""
    for at, (args, line) in enumerate(usage_cases(f)):
        done = refused_start(f, args, run)
        check(done.returncode == 2 and done.stdout == b"", f"usage case {at}: exit or output")
        check(done.stderr == line, f"usage case {at}: another line")
        check(not (f.home / ".noko").exists(), f"usage case {at}: server state")


def bad_options(work, binary):
    f = Fixture(work, binary)
    usage_errors(f)
    check(not f.agent.launches(), "a usage error launched an agent")


def completed(index, scenario):
    """One line for each scenario that ran to its end; check.py expects them all."""
    print(f"ok binary {index} {scenario.__name__}", flush=True)


def journey(work, binary, index):
    f = Fixture(work, binary)
    with Server(f, f.mount()) as server:
        for scenario in (describe_and_launch, answers, refusals, discard_and_shutdown):
            scenario(f, server)
            completed(index, scenario)
    for scenario in (abandoned, retained, deadline, without_grants, bad_options):
        scenario(work, binary)
        completed(index, scenario)


def main():
    check(len(sys.argv) >= 3, "usage: journey.py WORK NOKO...")
    # The one line the release controls print is judged and not repeated.
    said = io.StringIO()
    with contextlib.redirect_stdout(said):
        check_release(check)
    check(said.getvalue() == scripted.RELEASE_DIAGNOSTIC, "release control diagnostic", said.getvalue())
    work = Path(sys.argv[1]).resolve(strict=True)
    check_exit(work)
    draft_controls.check_drafts(sys.modules[__name__], work)
    print("ok journey controls", flush=True)
    for index, binary in enumerate(sys.argv[2:]):
        journey(work, Path(binary).resolve(strict=True), index)
    print(f"workflow draft journey ok with {len(sys.argv) - 2} noko build(s)", flush=True)


if __name__ == "__main__":
    main()
