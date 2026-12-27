#!/usr/bin/env python3
"""The seven editor operations over real loopback HTTP against an owned host.

Usage: cli.py WORK NOKO... Every HOME, project and record is synthetic and lives
below WORK. Only loopback is used. Each child is owned, bounded and reaped.
"""
import contextlib
import fcntl
import io
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

sys.path.append(str(Path(__file__).resolve().parents[1]))
sys.path.append(str(Path(__file__).resolve().parents[1] / "local_web"))
from owned_server import Owned, check_release  # noqa: E402
from owner import announced_port, decode_reply  # noqa: E402
from wire import parse, read_all  # noqa: E402
from workflow_process import PROCESS_LIMIT  # noqa: E402
import editor_controls  # noqa: E402
from judgments import admitted, bound, copied, is_revision, is_token, refused, route_label  # noqa: E402
import scripted  # noqa: E402

CANARY = "CANARY-editor-91ab"
BASE = "/api/v1/"
# The largest body the editor serves, and room for the reply's header lines.
EDITOR_BODY = 2 * 1024 * 1024
HEADER_BYTES = 64 * 1024
REPLY_LIMIT = EDITOR_BODY + HEADER_BYTES


def check(condition, what):
    if not condition:
        raise AssertionError(what)


# The routes that this journey asks for, with the label of each. None keeps the
# path: its one variable part is a source name that the test chose.
ROUTES = (
    (r"workflow-editor/(definition|node-settings|launches)", None),
    (r"workflows/sources/[a-z0-9_-]+/editable-copy", None),
    (r"workflow-editor/recorded-launches/[^/]+", "workflow-editor/recorded-launches/{id}"),
    (r"workflow-editor/receipts/[^/]+", "workflow-editor/receipts/{id}"),
    (r"workflow-editor/launches/[^/]+", "workflow-editor/launches/{id}"),
    (r"workflow-editor/runs/[^/]+", "workflow-editor/runs/{id}"),
    (r"workflow-editor/runs/[^/]+/steps/[^/]+", "workflow-editor/runs/{id}/steps/{execution}"),
)
# The node that the fixture of `workflow` gives each step.
NODES = {"choose": "pick", "one": "keep", "two": "other", "tail": "note"}
# What the editor shows of the graph of `workflow`, written out on its own: the
# ordered step, node and kind triples and the edges. The kind of `other` varies.
STEPS = (("choose", "pick", "literal"), ("one", "keep", "pass"), ("two", "other", "pass"),
         ("tail", "note", "literal"))
EDGES = (("choose", "one", "equals"), ("choose", "two", "otherwise"), ("one", "tail", "always"))
# The outcomes of an ended step in odin/webeditor/registry.odin.
OUTCOMES = ("succeeded", "failed", "cancelled")


def holds(value, needle):
    """Whether a decoded string, key or value, contains `needle`."""
    pending = [value]
    while pending:
        item = pending.pop()
        if isinstance(item, str):
            if needle in item:
                return True
        elif isinstance(item, dict):
            pending.extend(item)
            pending.extend(item.values())
        elif isinstance(item, list):
            pending.extend(item)
    return False


def decoded(reply):
    """The one decoding of a reply that carries no instruction text, neither as
    bytes nor inside an escaped string. The reply is never quoted."""
    check(CANARY.encode() not in reply, "instruction text leaked")
    value = decode_reply(reply)
    check(not holds(value, CANARY), "instruction text leaked")
    return value


def choice_is(value, wanted):
    """The integer `wanted`: a Boolean or a float that compares equal is not."""
    return type(value) is int and value == wanted


def choices_are(value):
    """The two integer choices, in order."""
    return (isinstance(value, list) and len(value) == 2
            and choice_is(value[0], 0) and choice_is(value[1], 1))


def settings_checked(definition):
    """An editable node of a definition or a settings reply names its choice and
    both choices as integers, and `editable` as a Boolean."""
    nodes = definition.get("nodes", [definition]) if isinstance(definition, dict) else []
    for node in nodes:
        if "editable" in node:
            check(type(node["editable"]) is bool, "editable is not a Boolean")
        if node.get("editable") is True or "choice" in node:
            check(type(node.get("choice")) is int and node["choice"] in (0, 1), "choice is not an integer choice")
            check(choices_are(node.get("choices")), "choices are not the integers 0 and 1")
    return definition


def graph_checked(definition, name, other="pass"):
    """The definition of the fixture workflow `name`: exactly its ordered steps
    and edges and one metadata entry for each node, of which `pick` alone is
    editable. `other` is the kind of the node of that name."""
    check(definition.get("workflowId") == name and definition.get("entryStepId") == "choose", "identity")
    steps = [{"stepId": step, "nodeId": node, "kind": other if node == "other" else kind}
             for step, node, kind in STEPS]
    check(definition.get("steps") == steps, "ordered steps")
    edges = [{"fromStepId": source, "toStepId": target, "condition": condition}
             for source, target, condition in EDGES]
    check(definition.get("edges") == edges, "edges")
    nodes = definition.get("nodes")
    check(isinstance(nodes, list) and len(nodes) == 4
          and [node.get("nodeId") for node in nodes] == ["pick", "keep", "other", "note"], "ordered nodes")
    pick, *fixed = nodes
    check(set(pick) == {"nodeId", "kind", "editable", "choice", "choices", "assetRevision"}
          and pick["kind"] == "literal" and pick["editable"] is True and is_revision(pick["assetRevision"]),
          "editable node")
    check(fixed == [{"nodeId": "keep", "kind": "pass", "editable": False},
                    {"nodeId": "other", "kind": other, "editable": False},
                    {"nodeId": "note", "kind": "literal", "editable": False}], "fixed nodes")
    return definition


def editor_reply(data, head_only):
    """(status, header lines, body) of a whole reply: the exact status line, one
    declared length and no transfer encoding. Only a HEAD reply has no body; its
    length is that of the body a GET would send."""
    end = data.find(b"\r\n\r\n", 0, HEADER_BYTES)
    # A prefix shorter than the bound is only incomplete and `parse` says so.
    check(end >= 0 or len(data) < HEADER_BYTES, "header too long")
    status, lines, body = parse(data)
    fields = [line.partition(":") for line in lines]
    check(all(separator and name == name.strip() for name, separator, _ in fields), "header line")
    names = [name.lower() for name, _, _ in fields]
    check("transfer-encoding" not in names, "transfer encoding")
    lengths = [value.strip() for name, _, value in fields if name.lower() == "content-length"]
    check(len(lengths) == 1 and re.fullmatch(r"[0-9]{1,7}", lengths[0]), "one declared length")
    if head_only:
        check(body == b"", "HEAD reply carried a body")
    else:
        check(int(lengths[0]) == len(body) <= EDITOR_BODY, "complete body")
    return status, lines, body


def workflow(name, first="left", then="right", failing=False):
    """One branching literal. The taken arm passes, the other one fails if asked."""
    nodes = [{"id": "pick", "kind": "literal", "text": first}, {"id": "keep", "kind": "pass"},
             {"id": "other", "kind": "fail" if failing else "pass"},
             {"id": "note", "kind": "literal", "text": CANARY}]
    steps = [{"id": "choose", "nodeId": "pick"}, {"id": "one", "nodeId": "keep"},
             {"id": "two", "nodeId": "other"}, {"id": "tail", "nodeId": "note"}]
    edges = [{"fromStepId": "choose", "target": {"kind": "local", "toStepId": "one", "equals": then}},
             {"fromStepId": "choose", "target": {"kind": "local", "toStepId": "two", "otherwise": True}},
             {"fromStepId": "one", "target": {"kind": "local", "toStepId": "tail"}}]
    document = {"format": "noko-local-v1", "id": name, "entryStepId": "choose", "nodes": nodes,
                "steps": steps, "transitions": edges}
    # Irregular spacing and an escape make byte preservation observable.
    text = json.dumps(document, indent=3).replace('"text": "%s"' % first, '"text" :   "\\u%04x%s"' % (ord(first[0]), first[1:]))
    return text.encode() + b"\n"


class Fixture:
    def __init__(self, work, binary, name):
        self.binary = str(binary)
        self.root = Path(os.path.realpath(tempfile.mkdtemp(prefix=name + ".", dir=work)))
        self.home = self.root / "home"
        self.projects = self.root / "projects"
        self.team = self.projects / "team"
        for path in (self.home, self.projects, self.team, self.team / "sources", self.team / "copies"):
            self.private_dir(path)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.root),
                    "TMP": str(self.root), "TEMP": str(self.root)}

    def private_dir(self, path):
        path.mkdir(mode=0o700, exist_ok=True)
        path.chmod(0o700)

    def source(self, name, data):
        self.private_dir(self.team / "sources" / name)
        path = self.team / "sources" / name / "workflow.json"
        path.write_bytes(data)
        path.chmod(0o600)
        return path

    def snapshot(self):
        found = {}
        for path in sorted(self.projects.rglob("*")):
            found[str(path.relative_to(self.projects))] = None if path.is_dir() else path.read_bytes()
        return found


class Server:
    popen = staticmethod(subprocess.Popen)
    announce = staticmethod(announced_port)
    connect = staticmethod(socket.create_connection)
    clock = staticmethod(time.monotonic)

    def __init__(self, fixture, *args):
        self.process = self.popen([fixture.binary, "serve", "--port", "0", *args], env=fixture.env,
                                  cwd=fixture.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE)
        self.owned = Owned(self.process, "editor host")
        try:
            self.port = self.announce(self.process.stdout.fileno(), seconds=PROCESS_LIMIT)
            status, _, body = self.raw("GET", BASE + "bootstrap", [])
            check(status == 200, "bootstrap status")
            self.token = decode_reply(body)["csrfToken"]
        except BaseException as error:
            self.owned.release(error)
            raise

    def __enter__(self):
        return self

    def __exit__(self, _kind, error, _trace):
        self.owned.release(error)

    def stop(self):
        self.process.send_signal(signal.SIGINT)
        out, err = self.process.communicate(timeout=PROCESS_LIMIT)
        check(self.process.returncode == 0 and out == b"" and err == b"", "clean host exit")

    def open(self):
        return self.connect(("127.0.0.1", self.port), timeout=30)

    def reply(self, sock, head_only=False):
        return editor_reply(read_all(sock, REPLY_LIMIT, clock=self.clock), head_only)

    def exchange(self, data, finish=False, head_only=False):
        with self.open() as sock:
            sock.sendall(data)
            if finish:
                sock.shutdown(socket.SHUT_WR)
            return self.reply(sock, head_only)

    def split_definition(self, head, data, definition):
        """The request body in pieces; the reply is the whole `definition`."""
        with self.open() as sock:
            sock.sendall(head)
            for at in range(0, len(data), 5):
                sock.sendall(data[at:at + 5])
                time.sleep(0.01)
            status, _, body = self.reply(sock)
        check(status == 200, f"split body: status {status}, wanted 200")
        value = settings_checked(decoded(body))
        check(definition["workflowId"] == "demo" and value == definition, "split body: another reply")

    def raw(self, method, path, headers, body=None, host=None):
        lines = [f"{method} {path} HTTP/1.1", f"Host: {host or f'127.0.0.1:{self.port}'}", *headers]
        if body is not None:
            lines.append(f"Content-Length: {len(body)}")
        return self.exchange(("\r\n".join(lines) + "\r\n\r\n").encode() + (body or b""))

    def headers(self):
        return [f"Origin: http://127.0.0.1:{self.port}", f"X-Noko-CSRF: {self.token}",
                "Content-Type: application/json", "X-Noko-Profile: team"]

    def post(self, path, body, status=200, headers=None):
        label = route_label(ROUTES, path)
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        got, _, reply = self.raw("POST", BASE + path, self.headers() if headers is None else headers, data)
        check(got == status, f"POST {label}: status {got}, wanted {status}")
        return decoded(reply)

    def get(self, path, status=200):
        label = route_label(ROUTES, path)
        got, _, reply = self.raw("GET", BASE + path, ["X-Noko-Profile: team"])
        check(got == status, f"GET {label}: status {got}, wanted {status}")
        return decoded(reply)

    def definition(self, source, view, status=200):
        value = self.post("workflow-editor/definition", {"sourceId": source, "view": view}, status)
        return settings_checked(value) if status == 200 else value

    def create(self, source, status=200):
        revision = self.definition(source, "source")["revision"]
        value = self.post(f"workflows/sources/{source}/editable-copy", {"expectedRevision": revision}, status)
        if status == 200:
            copied(value, source, revision)
        return value

    def copy_node(self, source):
        """(revision, asset revision, choice) of `pick` in the copy of `source`."""
        definition = self.definition(source, "copy")
        nodes = [n for n in definition["nodes"] if n.get("nodeId") == "pick"]
        check(definition.get("workflowId") == source and len(nodes) == 1 and is_revision(definition.get("revision"))
              and is_revision(nodes[0].get("assetRevision")) and type(nodes[0].get("choice")) is int, "copy read")
        return definition["revision"], nodes[0]["assetRevision"], nodes[0]["choice"]

    def settings(self, source, status=200, **change):
        """Reads or changes the setting of `pick`. A successful reply names the
        expected choice and both revisions. A read repeats the copy; a change
        replaces both revisions, which the next read of the copy returns."""
        revision, asset, choice = self.copy_node(source)
        body = {"sourceId": source, "nodeId": "pick", "expectedRevision": revision,
                "expectedAssetRevision": asset, **change}
        value = self.post("workflow-editor/node-settings", body, status)
        if status != 200:
            return value
        check(isinstance(value, dict) and value.get("sourceId") == source and value.get("nodeId") == "pick",
              "settings binding")
        settings_checked(value)
        wanted = 0 if change.get("restore") else change.get("choice", choice)
        check(choice_is(value.get("choice"), wanted), "settings choice")
        check(is_revision(value.get("revision")) and is_revision(value.get("assetRevision")), "settings revisions")
        if not change:
            check((value["revision"], value["assetRevision"]) == (revision, asset), "settings read")
            return value
        check(value["revision"] != revision and value["assetRevision"] != asset, "settings advance")
        check(self.copy_node(source) == (value["revision"], value["assetRevision"], wanted), "settings read back")
        return value

    def launch(self, source, status=202):
        revision = self.definition(source, "copy")["revision"]
        value = self.post("workflow-editor/launches", {"sourceId": source, "expectedRevision": revision}, status)
        return admitted(value, source, revision) if status == 202 else value

    def finish(self, launch):
        for _ in range(600):
            state = self.get(f"workflow-editor/launches/{launch['launchId']}")
            bound(state, launch, "stable launch binding")
            if state["state"] not in ("accepted", "running"):
                return state["state"]
            time.sleep(0.05)
        raise AssertionError("launch never finished")

    def evidence(self, launch, ended):
        """The step outcomes and the run of `launch`, whose poll reported `ended`."""
        run = self.get(f"workflow-editor/runs/{launch['sessionId']}")
        bound(run, launch, "run binding")
        check(run.get("state") == ended, "final run state")
        seen = set()
        for ordinal, entry in enumerate(run["executions"], 1):
            ident = entry.get("executionId")
            check(is_token(ident) and ident not in seen, "execution id")
            seen.add(ident)
            step = self.get(f"workflow-editor/runs/{launch['sessionId']}/steps/{ident}")
            check(step.get("executionId") == ident and step.get("sessionId") == launch["sessionId"]
                  and type(step.get("ordinal")) is int and step["ordinal"] == ordinal, "execution join")
            check(entry.get("stepId") in NODES and step.get("nodeId") == NODES[entry["stepId"]], "execution node")
            outcome = entry.get("outcome")
            check(step.get("stepId") == entry["stepId"] and outcome in OUTCOMES and step.get("outcome") == outcome,
                  "execution facts")
        return [(e["stepId"], e["outcome"]) for e in run["executions"]], run


def reopened(server, edited):
    """The copy that another host reads is the last edit."""
    value = server.settings(edited["sourceId"])
    check(value["revision"] == edited["revision"] and value["assetRevision"] == edited["assetRevision"]
          and choice_is(value["choice"], edited["choice"]), "reopened copy")


def distinct_tokens(launches):
    """No launch or session token of jobs admitted together is used twice, in
    either role."""
    tokens = [launch[key] for launch in launches for key in ("launchId", "sessionId")]
    check(len(set(tokens)) == len(tokens), "distinct tokens")


def edited_runs(server, one, two):
    """Two edited jobs admitted together: both succeed, both take the equals arm
    and no execution id is another job's or any admission token. Returns the run
    of each."""
    distinct_tokens((one, two))
    check(server.finish(two) == "succeeded" and server.finish(one) == "succeeded", "edited runs")
    found = [server.evidence(launch, "succeeded") for launch in (one, two)]
    for path, _ in found:
        check(path == [("choose", "succeeded"), ("one", "succeeded"), ("tail", "succeeded")], "equals path")
    # `evidence` refused a repeat within one run.
    ids = [entry["executionId"] for _, run in found for entry in run["executions"]]
    tokens = [launch[key] for launch in (one, two) for key in ("launchId", "sessionId")]
    check(len(set(ids)) == len(ids) and not set(ids) & set(tokens), "execution tokens")
    return found[0][1], found[1][1]


def receipt_checked(value, expected):
    check(isinstance(value, dict) and value == expected, "receipt projection")
    check(all(type(row["ordinal"]) is int for row in value["executions"]), "receipt ordinal type")


def receipt_journey(work, binary):
    f = Fixture(work, binary, "receipts")
    f.source("demo", workflow("demo"))
    f.source("broken", workflow("broken", failing=True))
    mount = ["--profile", "team", "--editor-root", str(f.projects)]
    prefix = "workflow-editor/"
    remembered = []

    def run(server, source, state, steps):
        label = "r" + secrets.token_hex(16)
        revision = server.copy_node(source)[0]
        body = {"sourceId": source, "expectedRevision": revision}
        start = prefix + "recorded-launches/" + label
        receipt = prefix + "receipts/" + label
        launch = admitted(server.post(start, body, 202), source, revision)
        check(set(launch) == {"launchId", "sessionId", "sourceId", "workflowId", "revision",
                              "state", "receiptId"} and launch["receiptId"] == label, "receipt acceptance")
        check(server.finish(launch) == state, "recorded run state")
        path, live = server.evidence(launch, state)
        check(path == steps, "recorded executed path")
        rows = [{"ordinal": i, "stepId": step, "nodeId": NODES[step], "outcome": outcome}
                for i, (step, outcome) in enumerate(path, 1)]
        expected = {"receiptId": label, "sourceId": source, "workflowId": source, "revision": revision,
                    "state": state, "executions": rows}
        receipt_checked(server.get(receipt), expected)
        server.post(start, body, 409)
        remembered.append((receipt, expected, launch, live))

    one = [("choose", "succeeded"), ("one", "succeeded"), ("tail", "succeeded")]
    two = [("choose", "succeeded"), ("two", "succeeded")]
    with Server(f, *mount, "--editor-write") as server:
        server.create("demo")
        server.create("broken")
        server.settings("demo", choice=1)
        run(server, "demo", "succeeded", one)
        server.settings("demo", restore=True)
        run(server, "demo", "succeeded", two)
        run(server, "broken", "failed", [("choose", "succeeded"), ("two", "failed")])
        receipt, expected, launch, live = remembered[0]
        post = prefix + "recorded-launches/r" + secrets.token_hex(16)
        body = {"sourceId": "demo", "expectedRevision": server.copy_node("demo")[0]}
        for field in ("Origin:", "X-Noko-CSRF:"):
            server.post(post, body, 403, [h for h in server.headers() if not h.startswith(field)])
        server.post(post, {**body, "expectedRevision": "0" * 64}, 409)
        data = json.dumps(body).encode()
        lines = [f"POST {BASE}{post} HTTP/1.1", f"Host: 127.0.0.1:{server.port}",
                 *server.headers(), f"Content-Length: {len(data)}"]
        with server.open() as sock:
            sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode() + data)
            sock.shutdown(socket.SHUT_WR)
        lost = post.replace("recorded-launches/", "receipts/")
        for _ in range(600):
            status, _, reply = server.raw("GET", BASE + lost, ["X-Noko-Profile: team"])
            check(status in (200, 404), "lost reply lookup")
            if status == 200 and decoded(reply)["state"] == "succeeded":
                break
            time.sleep(0.05)
        else:
            raise AssertionError("lost reply history never settled")
        receipt_checked(decoded(reply), {**remembered[1][1], "receiptId": lost.rsplit("/", 1)[1]})
        server.post(post, body, 409)
        for record in f.team.glob(".editor-receipt-*"):
            for secret in (CANARY, server.token, launch["launchId"], launch["sessionId"],
                           *(entry["executionId"] for entry in live["executions"])):
                check(secret.encode() not in record.read_bytes(), "private receipt bytes")
        server.stop()

    with Server(f, *mount) as server:
        for receipt, expected, launch, live in remembered:
            for _ in range(2):
                receipt_checked(server.get(receipt), expected)
            server.get(prefix + "launches/" + launch["launchId"], 404)
            server.get(prefix + "runs/" + launch["sessionId"], 404)
            for row in live["executions"]:
                server.get(prefix + f"runs/{launch['sessionId']}/steps/{row['executionId']}", 404)
            check(server.raw("GET", BASE + receipt + "/" + launch["sessionId"],
                             ["X-Noko-Profile: team"])[0] == 404, "crossed receipt path")
            server.get(prefix + "receipts/" + launch["sessionId"], 404)
        for headers in ([], ["X-Noko-Profile: other"]):
            check(server.raw("GET", BASE + receipt, headers)[0] == 409, "receipt profile refusal")
        server.post(post, body, 403)
        record = next(f.team.glob(".editor-receipt-*.rec"))
        prior = record.read_bytes()
        record.write_bytes(prior[:-1])
        server.get(receipt, 500)
        record.write_bytes(prior)
        moved = f.projects / "moved"
        f.team.rename(moved)
        f.private_dir(f.team)
        for record in moved.glob(".editor-receipt-*"):
            shutil.copyfile(record, f.team / record.name)
            (f.team / record.name).chmod(0o600)
        server.get(receipt, 503)
        server.stop()
    with Server(f, *mount) as server:
        server.get(receipt, 500)
        server.stop()
    with Server(f, "--profile", "team") as server:
        server.get(receipt, 404)
        server.stop()


def journey(work, binary):
    f = Fixture(work, binary, "journey")
    demo = f.source("demo", workflow("demo"))
    broken = f.source("broken", workflow("broken", "go", "stop", failing=True))
    originals = (demo.read_bytes(), broken.read_bytes())
    mount = ["--profile", "team", "--editor-root", str(f.projects), "--editor-write"]
    record = f.team / "copies" / "demo.rec"
    with Server(f, *mount) as server:
        source = graph_checked(server.definition("demo", "source"), "demo")
        server.definition("demo", "copy", 404)
        made = server.create("demo")
        check(made["baseRevision"] == source["revision"] and made["revision"] != source["revision"], "copy revisions")
        first_record = record.read_bytes()
        server.create("demo", 409)
        check(record.read_bytes() == first_record, "conflicting copy left bytes")
        graph_checked(server.definition("demo", "copy"), "demo")
        read = server.settings("demo")
        check(choice_is(read["choice"], 0) and choices_are(read["choices"])
              and read["revision"] == made["revision"], "read")

        # Original choice takes the otherwise arm, so the tail is skipped.
        launch = server.launch("demo")
        check(launch["state"] == "accepted", "accepted")
        check(server.finish(launch) == "succeeded", "original run")
        path, before = server.evidence(launch, "succeeded")
        check(path == [("choose", "succeeded"), ("two", "succeeded")], "otherwise path")

        stale = {"sourceId": "demo", "nodeId": "pick", "expectedRevision": read["revision"],
                 "expectedAssetRevision": read["assetRevision"], "choice": 1}
        edited = server.settings("demo", choice=1)
        check(choice_is(edited["choice"], 1) and edited["revision"] != read["revision"], "edit")
        server.post("workflow-editor/node-settings", stale, 409)
        server.post("workflow-editor/launches", {"sourceId": "demo", "expectedRevision": read["revision"]}, 409)
        server.settings("demo", 400, choice=1)
        check(server.evidence(launch, "succeeded")[1] == before, "old evidence changed with an edit")
        server.stop()

    old_launch = launch
    with Server(f, *mount) as server:
        server.get(f"workflow-editor/launches/{old_launch['launchId']}", 404)
        server.get(f"workflow-editor/runs/{old_launch['sessionId']}", 404)
        reopened(server, edited)
        one, two = server.launch("demo"), server.launch("demo")
        run, other = edited_runs(server, one, two)
        check(server.evidence(one, "succeeded")[1] == run, "repeated evidence")
        foreign = other["executions"][0]["executionId"]
        server.get(f"workflow-editor/runs/{one['sessionId']}/steps/{foreign}", 404)
        server.get(f"workflow-editor/runs/{one['sessionId']}/steps/missing", 404)
        server.get("workflow-editor/runs/missing", 404)
        server.get("workflow-editor/launches/missing", 404)

        restored = server.settings("demo", restore=True)
        check(choice_is(restored["choice"], 0) and restored["assetRevision"] == read["assetRevision"], "restore")
        check(restored["revision"] not in (made["revision"], edited["revision"]), "restore advances")
        check(record.read_bytes().count(originals[0]) == 2, "restore is byte exact")
        launch = server.launch("demo")
        check(server.finish(launch) == "succeeded", "restored run")
        check(server.evidence(launch, "succeeded")[0] == [("choose", "succeeded"), ("two", "succeeded")],
              "other branch")

        server.create("broken")
        graph_checked(server.definition("broken", "copy"), "broken", "fail")
        launch = server.launch("broken")
        check(server.finish(launch) == "failed", "real failure")
        check(server.evidence(launch, "failed")[0] == [("choose", "succeeded"), ("two", "failed")],
              "failure evidence")
        server.stop()
    check((demo.read_bytes(), broken.read_bytes()) == originals, "sources changed")
    check(sorted(p.name for p in (f.team / "copies").iterdir()) == ["broken.rec", "demo.rec"], "residue")
    receipt_journey(work, binary)


def read_only_and_default(work, binary):
    f = Fixture(work, binary, "readonly")
    f.source("demo", workflow("demo"))
    before = f.snapshot()
    with Server(f, "--profile", "team") as server:
        server.definition("demo", "source", 404)
        server.get("workflow-editor/launches/x", 404)
        server.stop()
    with Server(f, "--profile", "team", "--editor-root", str(f.projects)) as server:
        revision = server.definition("demo", "source")["revision"]
        denied_writes(server, revision)
        server.stop()
    check(f.snapshot() == before, "read-only host wrote")


def denied_writes(server, revision):
    """Copy, launch and settings are each refused for the grant alone."""
    refused(server.post("workflows/sources/demo/editable-copy", {"expectedRevision": revision}, 403),
            "write_denied")
    refused(server.post("workflow-editor/launches", {"sourceId": "demo", "expectedRevision": revision}, 403),
            "write_denied")
    refused(server.post("workflow-editor/node-settings", {"sourceId": "demo", "nodeId": "pick",
                        "expectedRevision": revision, "expectedAssetRevision": revision, "choice": 1}, 403),
            "write_denied")


def header_refusals(server, path, body, definition):
    """A mutation whose headers are missing, repeated or wrong gets the refusal
    of exactly that header. A legacy profile header is still accepted and reads
    the saved `definition`."""
    headers = server.headers()
    for index, status, code in ((0, 403, "invalid_origin"), (1, 403, "invalid_csrf"),
                                (2, 415, "json_content_type_required"), (3, 409, "conflict")):
        refused(server.post(path, body, status, headers[:index] + headers[index + 1:]), code)
    refused(server.post(path, body, 409, headers[:3] + ["X-Noko-Profile: other"]), "conflict")
    refused(server.post(path, body, 403, headers[:3] + ["X-Noko-Profile: team", "X-Noko-Profile: team"]),
            "invalid_profile")
    refused(server.post(path, body, 403, [headers[0], "X-Noko-CSRF: " + "0" * 64, *headers[2:]]), "invalid_csrf")
    legacy = settings_checked(server.post(path, body, 200, headers[:3] + ["X-Riela-Profile: team"]))
    check(definition["workflowId"] == "demo" and legacy == definition, "header profile: another reply")
    data = json.dumps(body).encode()
    status, _, reply = server.raw("POST", BASE + path, headers, data, host="example.test")
    check(status == 403, "bad host")
    refused(decoded(reply), "invalid_host")


def framed(answer, status, code):
    """A reply with `status` and exactly the refusal `code`."""
    got, _, body = answer
    check(got == status, f"framing: status {got}, wanted {status}")
    refused(decoded(body), code)


def framing_refusals(server, path, data, definition):
    """A body that breaks its framing or a cap gets exactly that refusal. A
    chunked or split body of `data` reads the saved `definition`."""
    framed(server.raw("GET", BASE + "workflow-editor/runs/x", ["X-Noko-Profile: team"], b"x"),
           400, "invalid_request_body")
    head = "\r\n".join([f"POST {BASE}{path} HTTP/1.1", f"Host: 127.0.0.1:{server.port}", *server.headers()])
    chunked = (head + "\r\nTransfer-Encoding: chunked\r\n\r\n").encode()
    pieces = b"".join(b"%x\r\n%s\r\n" % (len(data[i:i + 7]), data[i:i + 7]) for i in range(0, len(data), 7))
    status, _, reply = server.exchange(chunked + pieces + b"0\r\n\r\n")
    check(status == 200, "chunked body")
    check(settings_checked(decoded(reply)) == definition, "chunked body: another reply")
    framed(server.exchange(chunked + pieces + b"0\r\n\r\nx"), 400, "invalid_request_body")
    framed(server.exchange(chunked + b"zz\r\n"), 400, "invalid_request_body")
    framed(server.exchange(chunked + b"200001\r\n"), 413, "body_too_large")
    fixed = (head + f"\r\nContent-Length: {len(data)}\r\n\r\n").encode()
    framed(server.exchange(fixed + data + b"x"), 400, "invalid_request_body")
    framed(server.exchange(fixed + data[:5], finish=True), 400, "invalid_request_body")
    over = (head + f"\r\nContent-Length: {EDITOR_BODY + 1}\r\n\r\n").encode()
    framed(server.exchange(over), 413, "body_too_large")
    server.split_definition(fixed, data, definition)


def refusals(work, binary):
    f = Fixture(work, binary, "refusals")
    good = workflow("demo")
    f.source("demo", good)
    agent = f.source("agent", json.dumps({"format": "noko-local-v1", "id": "agent", "entryStepId": "a",
                     "nodes": [{"id": "n", "kind": "literal", "text": "x"}, {"id": "m", "kind": "agent"}],
                     "steps": [{"id": "a", "nodeId": "n"}, {"id": "b", "nodeId": "m"}],
                     "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}]}).encode())
    f.source("renamed", good)
    linked = f.source("linked", workflow("linked"))
    os.link(linked, f.root / "alias")
    open_mode = f.source("open", workflow("open"))
    open_mode.chmod(0o644)
    f.private_dir(f.team / "sources" / "symlink")
    os.symlink(agent, f.team / "sources" / "symlink" / "workflow.json")
    f.source("huge", b" " * ((1 << 20) + 1))
    mount = ["--profile", "team", "--editor-root", str(f.projects), "--editor-write"]
    with Server(f, *mount) as server:
        before = f.snapshot()
        definition = graph_checked(server.definition("demo", "source"), "demo")
        revision = definition["revision"]
        body = {"sourceId": "demo", "view": "source"}
        path = "workflow-editor/definition"
        server.definition("agent", "source", 400)
        server.definition("renamed", "source", 400)
        server.definition("missing", "source", 404)
        server.definition("huge", "source", 413)
        for unsafe in ("linked", "open", "symlink"):
            check(server.definition(unsafe, "source", 500)["error"] == "corrupt_storage", unsafe)
        server.post("workflows/sources/demo/editable-copy", {"expectedRevision": "0" * 64}, 409)
        for bad in (b"", b"[]", b"{", json.dumps({**body, "extra": "x"}).encode(),
                    b'{"sourceId":"demo","sourceId":"demo","view":"source"}',
                    b'{"sourceId":null,"view":"source"}', b'{"sourceId":"../x","view":"source"}',
                    json.dumps(body).encode() + b"{}", b'{"sourceId":"demo","view":"other"}'):
            server.post(path, bad, 400)
        header_refusals(server, path, body, definition)
        headers, data = server.headers(), json.dumps(body).encode()
        for near in (path + "?x=1", path + "/x", "workflow-editor/%64efinition"):
            check(server.raw("POST", BASE + near, headers, data)[0] == 404, near)
        server.get("workflow-editor/runs/x", 404)
        check(server.raw("GET", BASE + "workflow-editor/runs/x", [])[0] == 409, "profile on GET")
        framing_refusals(server, path, data, definition)
        # A write route requires its mutation checks even without any browser header.
        copy_path = "workflows/sources/demo/editable-copy"
        for bare in ([], ["Content-Type: application/json"]):
            check(server.post(path, body, 403, bare)["error"] == "invalid_origin", "headerless read POST")
            reply = server.post(copy_path, {"expectedRevision": revision}, 403, bare)
            check(reply["error"] == "invalid_origin", "headerless write POST")

        # Other verbs never reach the editor.
        probe = (f"HEAD {BASE}workflow-editor/runs/x HTTP/1.1\r\nHost: 127.0.0.1:{server.port}\r\n"
                 "X-Noko-Profile: team\r\n\r\n")
        check(server.exchange(probe.encode(), head_only=True)[0] == 404, "HEAD")
        check(server.raw("PUT", BASE + path, headers, data)[0] == 404, "PUT")
        check(server.raw("DELETE", BASE + copy_path, headers)[0] == 404, "DELETE")

        # Another holder of the project lock refuses reads and writes alike.
        holder = os.open(f.team, os.O_RDONLY)
        try:
            fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
            server.definition("demo", "source", 409)
            server.post(copy_path, {"expectedRevision": revision}, 409)
        finally:
            os.close(holder)
        server.definition("demo", "source")
        check(f.snapshot() == before, "a refusal left residue")

        # An interrupted stage is recovered and damage is not mistaken for absence.
        stage = f.team / "copies" / "demo.stage"
        stage.write_bytes(b"partial")
        stage.chmod(0o600)
        server.create("demo")
        check(not stage.exists(), "stage not recovered")
        record = f.team / "copies" / "demo.rec"
        kept = record.read_bytes()
        record.write_bytes(kept[:-1])
        check(server.definition("demo", "copy", 500)["error"] == "corrupt_storage", "damaged record")
        record.write_bytes(kept)
        source = f.team / "sources" / "demo" / "workflow.json"
        source.write_bytes(good + b" ")
        server.definition("demo", "copy", 409)
        source.write_bytes(good)
        server.definition("demo", "copy")

        # A replaced or missing project is an unavailable owner, never recreated.
        moved = f.projects / "moved"
        f.team.rename(moved)
        server.definition("demo", "source", 503)
        check(not f.team.exists(), "read recreated the project")
        f.private_dir(f.team)
        server.definition("demo", "source", 503)
        f.team.rmdir()
        moved.rename(f.team)
        server.definition("demo", "source")
        server.stop()

    for label, bad in (("an absent root", ["--profile", "team", "--editor-root", str(f.projects / "absent")]),
                       ("an absent profile", ["--profile", "absent", "--editor-root", str(f.projects)])):
        startup_refused(f, label, refused_start(f, bad))


# The whole standard error of a mount that cannot be opened.
STARTUP_REFUSAL = b"noko serve: error: private server state is unavailable\n"


def startup_refused(f, label, result):
    """Exit 1, nothing on stdout and exactly the one refusal line."""
    check(result.returncode == 1 and result.stdout == b"", f"startup with {label}: exit or output")
    check(str(f.root).encode() not in result.stderr, "path leaked")
    check(result.stderr == STARTUP_REFUSAL, f"startup with {label}: another refusal")


def refused_start(f, args, run=subprocess.run):
    """One `serve` that must end by itself."""
    return run([f.binary, "serve", "--port", "0", *args], env=f.env, cwd=f.root, stdin=subprocess.DEVNULL,
               capture_output=True, timeout=PROCESS_LIMIT)


def capacity(work, binary):
    f = Fixture(work, binary, "capacity")
    f.source("demo", workflow("demo"))
    with Server(f, "--profile", "team", "--editor-root", str(f.projects), "--editor-write") as server:
        server.create("demo")
        at_capacity(server, f.snapshot)
        server.stop()


def at_capacity(server, snapshot):
    """64 jobs are admitted with distinct tokens, the next one is refused and
    leaves the files as they are, and the first and last job are kept."""
    launches = [server.launch("demo") for _ in range(64)]
    distinct_tokens(launches)
    before = snapshot()
    check(server.launch("demo", 503)["error"] == "unavailable", "capacity")
    for entry in (launches[0], launches[-1]):
        check(server.finish(entry) == "succeeded", "job kept at capacity")
    check(snapshot() == before, "refused launch left residue")


def main():
    # The one line the release controls print is judged and not repeated.
    said = io.StringIO()
    with contextlib.redirect_stdout(said):
        check_release(check)
    check(said.getvalue() == scripted.RELEASE_DIAGNOSTIC, "release control diagnostic")
    editor_controls.check_editor(sys.modules[__name__])
    work = Path(sys.argv[1])
    for index, binary in enumerate(sys.argv[2:]):
        for scenario in (journey, read_only_and_default, refusals, capacity):
            scenario(work, binary)
            print(f"ok binary {index} {scenario.__name__}", flush=True)


if __name__ == "__main__":
    main()
