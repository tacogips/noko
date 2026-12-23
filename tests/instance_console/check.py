#!/usr/bin/env python3
"""Two named instances through the real `noko instance` CLI and loopback server.

    python -B tests/instance_console/check.py BINARY [BINARY ...]

Scratch is created under TMPDIR, which must be private to this run. All data is
synthetic. The console read models (consoleInstance, consoleInstances and
opsOverview behind --console) are not yet loaded from this store and are not
exercised here.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import tempfile

if not os.environ.get("TMPDIR"):
    sys.exit("TMPDIR must name a private run directory")
RUN = Path(tempfile.mkdtemp(prefix="instance-console.", dir=os.environ["TMPDIR"])).resolve()
HOME = RUN / "home"
HOME.mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "XDG_CONFIG_HOME": str(HOME), "TMPDIR": str(RUN)}
SECRET = "SYNTHETICVALUE"


def require(cond, what):
    if not cond:
        sys.exit(f"FAIL {what}")


class World:
    def __init__(self, binary, name):
        self.binary = str(binary)
        self.base = RUN / name
        self.base.mkdir(mode=0o700)
        self.store = self.base / "store"
        self.store.mkdir(mode=0o700)
        os.chmod(self.store, 0o700)
        self.definitions = {}
        for workflow in ("report", "digest"):
            path = self.base / f"{workflow}.json"
            path.write_text(json.dumps({"format": "noko-local-v1", "id": workflow, "entryStepId": "s",
                                        "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
                                        "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
            os.chmod(path, 0o600)
            self.definitions[workflow] = str(path)

    def argv(self, verb, rest, scope="user"):
        return [self.binary, "instance", verb, "--store", str(self.store), "--profile", "local",
                "--scope", scope, *map(str, rest)]

    def cli(self, verb, rest, scope="user"):
        p = subprocess.run(self.argv(verb, rest, scope), capture_output=True, env=ENV, cwd=self.base, timeout=60)
        require(SECRET.encode() not in p.stdout + p.stderr, f"{verb}: a private value was printed")
        return p.returncode, p.stdout.decode(), p.stderr.decode()

    def ok(self, verb, rest, scope="user"):
        code, out, err = self.cli(verb, rest, scope)
        require(code == 0 and err == "", f"{verb} {rest}: exit {code} {err!r}")
        return json.loads(out)

    def image(self):
        return (self.store / "instances.img").read_bytes()

    def post(self, mode, document, variables=None, definition=None, historical=True, scope="user", bearer=None):
        """One request to one server. bearer replaces the launch secret in the request only."""
        rest = ["--once", "--allow", mode]
        rest += ["--definition", self.definitions[definition]] if definition else []
        rest += ["--historical"] if historical else []
        token = hashlib.sha256(os.urandom(32)).hexdigest()
        proc = subprocess.Popen(self.argv("serve", rest, scope), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=ENV, cwd=self.base)
        try:
            proc.stdin.write(token.encode() + b"\n")
            proc.stdin.close()
            require(select.select([proc.stdout], [], [], 20)[0], "no announced URL")
            match = re.fullmatch(rb"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", proc.stdout.readline())
            require(match, "bad announced URL")
            port = int(match.group(1))
            body = json.dumps({"query": document, **({"variables": variables} if variables else {})}).encode()
            head = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nAuthorization: Bearer {bearer or token}\r\n\r\n").encode()
            chunks = []
            with socket.create_connection(("127.0.0.1", port), timeout=15) as s:
                s.sendall(head + body)
                while chunk := s.recv(65536):
                    chunks.append(chunk)
            proc.wait(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            rest_out, err = proc.stdout.read(), proc.stderr.read()
            proc.stdout.close()
            proc.stderr.close()
        reply = b"".join(chunks)
        require(SECRET.encode() not in reply + rest_out + err, "a private value left the server")
        status = re.match(rb"HTTP/1\.[01] ([0-9]{3}) ", reply)
        require(status, "no HTTP status")
        self.status = int(status.group(1))
        text = reply.partition(b"\r\n\r\n")[2]
        return json.loads(text) if text.startswith(b"{") else {}

    def data(self, mode, field, document, **kw):
        reply = self.post(mode, document, **kw)
        require("errors" not in reply and "data" in reply, f"{field}: {reply}")
        return reply["data"][field]

    def refused(self, mode, document, reason=None, **kw):
        before = self.image()
        reply = self.post(mode, document, **kw)
        require(reply.get("errors") and not reply.get("data"), f"{document}: accepted {reply}")
        if reason:
            require(reply["errors"][0]["extensions"].get("reason") == reason, f"{document}: want {reason}, got {reply}")
        require(self.image() == before, f"{document}: a refusal changed the store")


def stored(world, *pairs):
    """The private map is checked by equality against the image, never printed."""
    image = world.image()
    return all(f"{name}\0{value}\0".encode() in image for name, value in pairs)


CREATE = "mutation($input: JSON!) { createWorkflowInstance(input: $input) }"
UPDATE = "mutation($input: JSON!) { updateWorkflowInstance(input: $input) }"


def usage(w):
    """Help exits zero, bad arguments exit two and neither touches the store."""
    for tail, start in ((["--help"], "usage: noko instance <"), (["serve", "--help"], "usage: noko instance serve")):
        p = subprocess.run([w.binary, "instance", *tail], capture_output=True, env=ENV, cwd=w.base, timeout=60)
        require(p.returncode == 0 and p.stderr == b"" and p.stdout.decode().startswith(start), f"help {tail}")
    for tail in ([], ["rename"], ["show", "--store", str(w.store)]):
        p = subprocess.run([w.binary, "instance", *tail], capture_output=True, env=ENV, cwd=w.base, timeout=60)
        require(p.returncode == 2 and p.stdout == b"" and p.stderr.startswith(b"usage: noko instance"), f"bad {tail}")
    require(not any(w.store.iterdir()), "help or a usage error touched the store")


def refused_inputs(w):
    """Wrong shapes and bounds against b at revision 3, which holds three variables."""
    valid = {"identity": "b", "ifRevision": "3"}
    for patch in ({"identity": 7}, {"ifRevision": 3}, {"unknown": "x"}, {"displayName": 7},
                  {"configuration": "x"}, {"configuration": {"environmentVariables": ["A"]}},
                  {"configuration": {"environmentVariables": {"A": 7}}},
                  {"configuration": {"environmentVariables": {"A": None}}},
                  {"configuration": {"environmentVariables": {f"N{i:02}": "v" for i in range(17)}}}):
        w.refused("write", UPDATE, "InvalidInput", variables={"input": {**valid, **patch}})
    w.refused("write", UPDATE, "InvalidInput", variables={"input": {"ifRevision": "3"}})
    w.refused("write", CREATE, "InvalidInput", definition="digest",
              variables={"input": {"identity": "c", "ifRevision": "0"}})
    # The patch alone is within bounds. The merged map of seventeen names is not.
    w.refused("write", UPDATE, "Limit", variables={"input": {
        **valid, "configuration": {"environmentVariables": {f"N{i:02}": "v" for i in range(14)}}}})


def malformed_image(w):
    """A damaged image fails closed. Restoring the exact bytes restores the read."""
    path = w.store / "instances.img"
    good, shown = w.image(), w.ok("show", ["--identity", "b"])
    path.write_bytes(b"not a database")
    code, out, err = w.cli("show", ["--identity", "b"])
    require(code == 1 and out == "" and err == "noko: instance: Corrupt\n", f"corrupt show: exit {code} {err!r}")
    w.refused("read", "{ workflowInstances }", "Corrupt")
    path.write_bytes(good)
    require(w.ok("show", ["--identity", "b"]) == shown, "the restored image reads differently")


def journey(w):
    usage(w)
    a = w.ok("create", ["--identity", "a", "--workflow", "report", "--definition", w.definitions["report"],
                        "--display-name", "First", "--if-revision", "0"])
    require(a["workflowScope"] == "user" and "environmentVariables" not in a, f"flat create {a}")
    b = w.data("write", "createWorkflowInstance", CREATE, definition="digest", variables={"input": {
        "identity": "b", "workflowId": "digest", "ifRevision": "0", "workflowScope": "project",
        "displayName": "Second",
        "configuration": {"environmentVariables": {"KEEP": f"{SECRET}1", "CHANGE": f"{SECRET}2"}}}})
    require(b == {"identity": "b", "workflowId": "digest", "scope": "user", "workflowScope": "project",
                  "revision": "1", "displayName": "Second",
                  "configuration": {"environmentVariables": ["CHANGE", "KEEP"]}}, f"structured create {b}")
    require(stored(w, ("KEEP", f"{SECRET}1"), ("CHANGE", f"{SECRET}2")), "the private map was not stored")

    # Patch by variable, keeping the label and one name.
    b2 = w.data("write", "updateWorkflowInstance", UPDATE, variables={"input": {
        "identity": "b", "ifRevision": "1",
        "configuration": {"environmentVariables": {"CHANGE": f"{SECRET}3", "_ADD": f"{SECRET}4"}}}})
    require(b2 == {**b, "revision": "2", "configuration": {"environmentVariables": ["CHANGE", "KEEP", "_ADD"]}},
            f"partial update {b2}")
    require(stored(w, ("KEEP", f"{SECRET}1"), ("CHANGE", f"{SECRET}3"), ("_ADD", f"{SECRET}4")), "merge")
    # Patch by inline input.
    a2 = w.data("write", "updateWorkflowInstance",
                'mutation { updateWorkflowInstance(input: {identity: "a", ifRevision: "1", '
                'configuration: {environmentVariables: {INLINE: "v"}}}) }')
    require(a2["displayName"] == "First" and a2["workflowScope"] == "user"
            and a2["configuration"] == {"environmentVariables": ["INLINE"]}, f"inline patch {a2}")
    # Rename alone keeps the map.
    b3 = w.data("write", "updateWorkflowInstance", UPDATE,
                variables={"input": {"identity": "b", "ifRevision": "2", "displayName": "Renamed"}})
    require(b3 == {**b2, "revision": "3", "displayName": "Renamed"}, f"rename {b3}")

    # CLI, the historical roots and the typed roots agree after reopening.
    shown = w.ok("show", ["--identity", "b"])
    require(shown["workflowScope"] == "project" and shown["revision"] == "3"
            and shown["environmentVariables"] == ["CHANGE", "KEEP", "_ADD"], f"show {shown}")
    listed = w.data("read", "workflowInstances", "{ workflowInstances }")
    require([r["identity"] for r in listed] == ["a", "b"] and listed[1] == b3, f"list {listed}")
    page = w.ok("list", [])
    keys = ("identity", "workflowId", "scope", "workflowScope", "displayName", "revision")
    require(page["hasMore"] is False
            and [[r[k] for k in keys] for r in page["instances"]] == [[r[k] for k in keys] for r in listed]
            and [r.get("environmentVariables", []) for r in page["instances"]]
            == [r["configuration"]["environmentVariables"] for r in listed], f"CLI list {page}")
    require(w.data("read", "workflowInstance", '{ workflowInstance(identity: "b", scope: null) }') == b3, "show b")
    filtered = w.data("read", "workflowInstances", '{ workflowInstances(workflowScope: "project") }')
    require(filtered == [b3], f"selector filter {filtered}")
    typed = w.data("read", "workflowInstance",
                   '{ workflowInstance(identity: "b") { workflowScope environmentVariables revision } }',
                   historical=False)
    require(typed == {"workflowScope": "project", "environmentVariables": ["CHANGE", "KEEP", "_ADD"],
                      "revision": "3"}, f"typed {typed}")

    # A read without the launch secret is denied and returns no row.
    before = w.image()
    for historical, document in ((True, "{ workflowInstances }"),
                                 (False, '{ workflowInstance(identity: "b") { identity } }')):
        denied = w.post("read", document, historical=historical, bearer="0" * 64)
        require(w.status == 401 and not denied.get("data"), f"denied read: HTTP {w.status} {denied}")
    require(w.image() == before, "a denied read changed the store")
    # A selector or partition argument only narrows what the launch can see.
    w.refused("read", '{ workflowInstance(identity: "b", workflowScope: "user") }', "NotFound")
    w.refused("read", '{ workflowInstance(identity: "b", scope: "project") }', "InvalidInput")

    w.refused("write", UPDATE, "Stale", variables={"input": {"identity": "b", "ifRevision": "2", "displayName": "Old"}})
    w.refused("write", 'mutation { deleteWorkflowInstance(identity: "b", ifRevision: "2") }', "Stale")
    w.refused("write", 'mutation { deleteWorkflowInstance(identity: "b") }', "InvalidInput")
    w.refused("write", UPDATE, "Unsupported",
              variables={"input": {"identity": "b", "ifRevision": "3", "workflowScope": "user"}})
    w.refused("write", UPDATE, "Unsupported",
              variables={"input": {"identity": "b", "ifRevision": "3", "workflowId": "report"}})
    for name in ("", "1A", "A-B", "A=B", "é"):
        w.refused("write", UPDATE, "InvalidInput", variables={"input": {
            "identity": "b", "ifRevision": "3", "configuration": {"environmentVariables": {name: "v"}}}})
    w.refused("write", UPDATE, "InvalidInput", variables={"input": {
        "identity": "b", "ifRevision": "3", "configuration": {"nodePatches": {}}}})
    w.refused("read", UPDATE, variables={"input": {"identity": "b", "ifRevision": "3"}})
    w.refused("write", "{ workflowInstances }")
    refused_inputs(w)
    malformed_image(w)
    code, out, err = w.cli("show", ["--identity", "absent"])
    require(code == 1 and out == "" and err == "noko: instance: NotFound\n", f"absent show: exit {code} {err!r}")

    removed = w.data("write", "deleteWorkflowInstance",
                     'mutation { deleteWorkflowInstance(identity: "b", ifRevision: "3") }')
    require(removed == {"identity": "b", "removed": True, "revision": "4"}, f"remove {removed}")
    again = w.ok("create", ["--identity", "b", "--workflow", "digest", "--definition", w.definitions["digest"],
                            "--display-name", "Again", "--if-revision", "4"])
    require(again["revision"] == "5" and "environmentVariables" not in again, f"recreate {again}")
    other = w.ok("create", ["--identity", "a", "--workflow", "digest", "--definition", w.definitions["digest"],
                            "--display-name", "Other", "--if-revision", "0"], scope="project")
    require(other["scope"] == "project" and w.ok("show", ["--identity", "a"])["workflowId"] == "report", "scopes")
    # One identity stays two definitions over loopback too.
    for scope, workflow, name in (("user", "report", "First"), ("project", "digest", "Other")):
        row = w.data("read", "workflowInstance", '{ workflowInstance(identity: "a") }', scope=scope)
        require((row["scope"], row["workflowId"], row["displayName"]) == (scope, workflow, name), f"{scope} a {row}")
    only = w.data("read", "workflowInstances", "{ workflowInstances }", scope="project")
    require([r["identity"] for r in only] == ["a"], f"project list {only}")

    code, out, err = w.cli("serve", ["--historical", "--once", "--allow", "read"])
    require(code == 2 and out == "" and err.startswith("usage: noko instance"), f"bad order {code} {err!r}")


require(len(sys.argv) > 1, "usage: check.py BINARY [BINARY ...]")
for index, binary in enumerate(sys.argv[1:]):
    require(os.access(binary, os.X_OK), f"missing executable {binary}")
    journey(World(Path(binary).resolve(), str(index)))
    print(f"ok journey {index}", flush=True)
