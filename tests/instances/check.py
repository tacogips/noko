#!/usr/bin/env python3
"""Acceptance for `noko instance` over real executables.

    python -B tests/instances/check.py BINARY [BINARY ...]

Each BINARY is a fresh `noko` build. Every operation is its own CLI process or
one-shot loopback server over a private synthetic store that is reopened each
time. Scratch is created under TMPDIR, which must be private to this run.
Standard library only, with no external service, account or provider.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile

sys.path.append(str(Path(__file__).resolve().parents[1]))
import owned  # noqa: E402

MARKER = "SYNTHETIC-DEFINITION-MARKER"
ROOT_MARKER = "CANARYROOT"
FIELDS = "identity profile scope workflowId workflowScope displayName workflowRevision planInstance revision"
FAILURES = []
CHECKED = [0]
STREAMS = []  # every output and reply, scanned at the end
TOKENS = []

if not os.environ.get("TMPDIR"):
    sys.exit("TMPDIR must name a private run directory")
RUN = Path(tempfile.mkdtemp(prefix="instances-check.", dir=os.environ["TMPDIR"])).resolve()
HOME = RUN / "home"
HOME.mkdir(mode=0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            digest = hashlib.sha256(Path(path).read_bytes()).hexdigest() if name in files and not os.path.islink(path) else ""
            seen[os.path.relpath(path, root)] = (st.st_mode, digest)
    return seen


def plan(workflow="report", node=None):
    return json.dumps({"format": "noko-local-v1", "id": workflow, "entryStepId": "s",
                       "nodes": [node or {"id": "n", "kind": "literal", "text": MARKER}],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []})


def write(path, text, mode=0o600):
    path = Path(path)
    path.write_text(text)
    os.chmod(path, mode)
    return path


class World:
    """One binary, one private store and its definition."""

    def __init__(self, binary, name):
        self.binary = str(binary)
        self.base = RUN / name
        self.base.mkdir(mode=0o700)
        self.store = self.base / f"{ROOT_MARKER}-store"
        self.store.mkdir(mode=0o700)
        os.chmod(self.store, 0o700)
        self.definition = write(self.base / "plan.json", plan())

    def argv(self, verb, rest, profile="local", scope="user", store=None):
        return [self.binary, "instance", verb, "--store", str(store or self.store), "--profile", profile,
                "--scope", scope, *map(str, rest)]

    def cli(self, verb, rest, **where):
        p = subprocess.run(self.argv(verb, rest, **where), capture_output=True, env=ENV, cwd=self.base, timeout=60)
        out, err = p.stdout.decode(), p.stderr.decode()
        STREAMS.append(out + err)
        return p.returncode, out, err

    def ok(self, verb, rest, **where):
        code, out, err = self.cli(verb, rest, **where)
        if not check(code == 0 and err == "", f"{verb} {rest}: exit {code} {err!r}"):
            return {}
        return json.loads(out)

    def refuse(self, verb, rest, reason, **where):
        before = tree(self.base)
        code, out, err = self.cli(verb, rest, **where)
        check(code == 1 and out == "" and err == f"noko: instance: {reason}\n", f"{verb} {rest}: want {reason}, got {code} {err!r}")
        check(tree(self.base) == before, f"{verb} {rest}: a refusal changed the store")

    def create(self, identity, revision=0, workflow="report", name="Nightly report", **where):
        return self.ok("create", ["--identity", identity, "--workflow", workflow, "--definition", self.definition,
                                  "--display-name", name, "--if-revision", revision], **where)

    def show(self, identity, **where):
        return self.ok("show", ["--identity", identity], **where)


class Host:
    def __init__(self, world, mode, definition=None, profile="local", scope="user", stdin=None):
        rest = ["--once", "--allow", mode] + (["--definition", definition] if definition else [])
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        TOKENS.append(self.token)
        # Unbuffered, so that reading the URL line takes nothing from the drain.
        self.proc = subprocess.Popen(world.argv("serve", rest, profile, scope), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=world.base,
                                     bufsize=0)
        owned.reap_at_exit(self.proc)

        secret = stdin if stdin is not None else self.token.encode() + b"\n"
        # Given stdin, the frame is wrong and the host is expected to refuse it.
        self.line, self.port, failure, self.left = owned.announce(self.proc, secret, refusable=stdin is not None)
        if failure:
            check(False, f"host start: {failure}")

    def send(self, raw, read=True):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        chunks = []
        try:
            try:
                s.sendall(raw)
            except OSError:
                pass
            while read:
                try:
                    chunk = s.recv(65536)
                except (socket.timeout, ConnectionResetError):
                    break
                if not chunk:
                    break
                chunks.append(chunk)
        finally:
            s.close()
        reply = b"".join(chunks)
        STREAMS.append(reply.decode("utf-8", "replace"))
        return reply

    def raw(self, body, hosts=None, auths=None):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        hosts = [f"127.0.0.1:{self.port}"] if hosts is None else hosts
        auths = [f"Bearer {self.token}"] if auths is None else auths
        lines = ["POST /graphql HTTP/1.1", *[f"Host: {h}" for h in hosts], "Content-Type: application/json",
                 f"Content-Length: {len(body)}", *[f"Authorization: {a}" for a in auths]]
        return "\r\n".join(lines).encode() + b"\r\n\r\n" + body

    def finish(self):
        ended = self.left or owned.settle(self.proc, 30)
        STREAMS.append((ended.out + ended.err).decode("utf-8", "replace"))
        check(not ended.errors, f"host cleanup: {ended.errors}")
        check(not ended.timed_out, "a one-shot host never exited")
        return None if ended.timed_out else ended.code


def exchange(world, mode, send, definition=None, **where):
    host = Host(world, mode, definition, **where)
    if not check(host.port is not None, f"no announced URL: {host.line!r}"):
        host.finish()
        return None, {}
    try:
        with owned.exchanging(host.proc):
            reply = send(host)
    except BaseException as error:
        STREAMS.append((error.left.out + error.left.err).decode("utf-8", "replace"))
        raise
    host.finish()
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
        check(False, "the listener is still open after exit")
    except OSError:
        pass
    head, _, body = reply.partition(b"\r\n\r\n")
    status = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    text = body.decode("utf-8", "replace")
    return (int(status.group(1)) if status else None), (json.loads(text) if text.startswith("{") else {})


def gql(world, mode, document, definition=None, variables=None, **where):
    body = {"query": document, **({"variables": variables} if variables is not None else {})}
    status, data = exchange(world, mode, lambda h: h.send(h.raw(body)), definition, **where)
    check(status == 200, f"{document}: HTTP {status}")
    return data


def gql_data(world, mode, field, args, selection, definition=None, **where):
    text = ", ".join(f"{k}: {json.dumps(v)}" for k, v in args.items())
    keyword = "query" if mode == "read" else "mutation"
    reply = gql(world, mode, f"{keyword} {{ {field}{'(' + text + ')' if text else ''} {{ {selection} }} }}", definition, **where)
    check("errors" not in reply, f"{field} {args}: {reply}")
    return (reply.get("data") or {}).get(field)


def gql_refuse(world, mode, document, reason, definition=None, revision=None):
    before = tree(world.base)
    reply = gql(world, mode, document, definition)
    extensions = (reply.get("errors") or [{}])[0].get("extensions", {})
    want = {"code": "RESOLVER", "reason": reason, **({"revision": revision} if revision else {})}
    check(reply.get("data") is None and extensions == want, f"{document}: want {want}, got {reply}")
    check(tree(world.base) == before, f"{document}: a refusal changed the store")


def gql_create(w, identity, revision="0", name="Nightly report"):
    return gql_data(w, "write", "createWorkflowInstance",
                    {"identity": identity, "workflow": "report", "displayName": name, "ifRevision": revision},
                    FIELDS, w.definition)


def gql_show(w, identity):
    return gql_data(w, "read", "workflowInstance", {"identity": identity}, FIELDS)


def discovery(w):
    for tail in (["--help"], *[[v, "--help"] for v in ("create", "show", "list", "update", "remove", "serve")]):
        p = subprocess.run([w.binary, "instance", *tail], capture_output=True, env=ENV, cwd=w.base, timeout=30)
        check(p.returncode == 0 and p.stdout.startswith(b"usage: noko instance") and p.stderr == b"", f"help {tail}")
    store = str(w.store)
    base = ["--store", store, "--profile", "local", "--scope", "user"]
    bad = [[], ["show"], ["show", *base], ["show", *base, "--identity", "a/b"], ["show", *base, "--identity", "0" * 64],
           ["serve", *base, "--once", "--allow", "read", "--definition", str(w.definition)],
           ["serve", *base, "--allow", "write"], ["create", *base, "--identity", "a"],
           ["remove", *base, "--identity", "a", "--if-revision", "01"],
           ["remove", *base, "--identity", "a", "--if-revision", "-1"],
           ["remove", *base, "--identity", "a", "--if-revision", "9223372036854775808"],
           ["update", *base, "--identity", "a", "--display-name", " a", "--if-revision", "1"],
           ["list", *base, "--limit", "0"], ["list", *base, "--limit", "33"]]
    create = ["create", *base, "--identity", "a", "--workflow", "report", "--definition", str(w.definition),
              "--display-name", "N", "--if-revision", "0"]
    bad += [[*create, flag, "x"] for flag in ("--configuration", "--source-identity", "--workflow-revision",
                                              "--plan-instance", "--grant", "--env")]
    before = tree(w.base)
    for tail in bad:
        # stdin stays open: only an exit before any read returns in time.
        p = subprocess.Popen([w.binary, "instance", *tail], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=ENV, cwd=w.base)
        try:
            code = p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
            code = p.wait()
        out, err = p.stdout.read(), p.stderr.read()
        for stream in (p.stdin, p.stdout, p.stderr):
            stream.close()
        check(code == 2 and out == b"" and err.startswith(b"usage: noko instance"), f"invalid form {tail}: {code} {err!r}")
    check(tree(w.base) == before, "a rejected launch touched the store")


def cli_lifecycle(w):
    check(w.ok("list", []) == {"instances": [], "hasMore": False}, "an empty store lists nothing")
    check(tree(w.store) == {}, "a read created a file")
    made = w.create("nightly")
    check(made.get("revision") == "1" and made.get("workflowId") == "report" and made.get("workflowScope") == "user"
          and sorted(made) == sorted(FIELDS.split()), f"create shape {made}")
    check(all(re.fullmatch(r"[0-9a-f]{64}", made.get(k, "")) for k in ("workflowRevision", "planInstance")), "digests")
    write(w.definition, plan(node={"id": "n", "kind": "literal", "text": "changed"}))
    check(w.show("nightly") == made, "show differs after the source changed")
    check(w.ok("list", ["--workflow", "report"])["instances"] == [made], "filtered list")
    check(w.ok("list", ["--workflow", "other"])["instances"] == [], "foreign filter")
    renamed = w.ok("update", ["--identity", "nightly", "--display-name", "Daily report", "--if-revision", "1"])
    check(renamed == {**made, "displayName": "Daily report", "revision": "2"}, f"rename {renamed}")
    check(w.ok("remove", ["--identity", "nightly", "--if-revision", "2"]) ==
          {"identity": "nightly", "removed": True, "revision": "3"}, "remove")
    w.refuse("show", ["--identity", "nightly"], "NotFound revision=3")
    check(w.ok("list", [])["instances"] == [], "a removed row is listed")
    w.refuse("remove", ["--identity", "nightly", "--if-revision", "3"], "NotFound")
    w.refuse("show", ["--identity", "unknown"], "NotFound")
    w.refuse("create", ["--identity", "nightly", "--workflow", "report", "--definition", w.definition,
                        "--display-name", "N", "--if-revision", "0"], "Stale")
    write(w.definition, plan())
    check(w.create("nightly", 3).get("revision") == "4", "recreate")
    for old in range(4):
        w.refuse("update", ["--identity", "nightly", "--display-name", "Old", "--if-revision", old], "Stale")
        w.refuse("remove", ["--identity", "nightly", "--if-revision", old], "Stale")
    w.refuse("create", ["--identity", "nightly", "--workflow", "report", "--definition", w.definition,
                        "--display-name", "N", "--if-revision", "4"], "AlreadyExists")


def graphql_lifecycle(w):
    listing = lambda **a: gql_data(w, "read", "workflowInstances", a, f"instances {{ {FIELDS} }} hasMore")
    check(listing() == {"instances": [], "hasMore": False}, "GraphQL empty list")
    made = gql_create(w, "nightly")
    check(made and made["revision"] == "1", "GraphQL create")
    check(gql_show(w, "nightly") == made, "GraphQL show")
    check(listing(workflow="report") == {"instances": [made], "hasMore": False}, "GraphQL filtered list")
    renamed = gql_data(w, "write", "updateWorkflowInstance",
                       {"identity": "nightly", "displayName": "Daily", "ifRevision": "1"}, FIELDS)
    check(renamed == {**made, "displayName": "Daily", "revision": "2"}, "GraphQL rename")
    gql_refuse(w, "write", 'mutation { deleteWorkflowInstance(identity: "nightly", ifRevision: "1") { removed } }', "Stale")
    removed = gql_data(w, "write", "deleteWorkflowInstance", {"identity": "nightly", "ifRevision": "2"},
                       "identity removed revision")
    check(removed == {"identity": "nightly", "removed": True, "revision": "3"}, "GraphQL remove")
    gql_refuse(w, "read", '{ workflowInstance(identity: "nightly") { identity } }', "NotFound", revision="3")
    gql_refuse(w, "read", '{ workflowInstance(identity: "unknown") { identity } }', "NotFound")
    check(listing() == {"instances": [], "hasMore": False}, "GraphQL removed row is listed")
    check(gql_create(w, "nightly", "3")["revision"] == "4", "GraphQL recreate")
    gql_refuse(w, "write", 'mutation { createWorkflowInstance(identity: "nightly", workflow: "report", '
               'displayName: "N", ifRevision: "4") { revision } }', "AlreadyExists", w.definition)
    by_variable = gql(w, "read", "query($i: String!) { workflowInstance(identity: $i) { identity } }",
                      variables={"i": "nightly"})
    check(by_variable == {"data": {"workflowInstance": {"identity": "nightly"}}}, f"variables {by_variable}")
    wrong = gql(w, "read", "query($i: String!) { workflowInstance(identity: $i) { identity } }", variables={"i": 5})
    check(not wrong.get("data") and wrong.get("errors"), "a mistyped variable was accepted")


def crossed(w):
    """CLI and GraphQL read and write the same rows in both directions."""
    made = w.create("cross")
    check(gql_show(w, "cross") == made, "GraphQL show of a CLI create")
    filtered = gql_data(w, "read", "workflowInstances", {"workflow": "report"}, f"instances {{ {FIELDS} }}")
    check(filtered == {"instances": [made]}, "GraphQL filter of a CLI create")
    gql_data(w, "write", "updateWorkflowInstance", {"identity": "cross", "displayName": "By GraphQL", "ifRevision": "1"}, FIELDS)
    check(w.show("cross").get("displayName") == "By GraphQL", "CLI show of a GraphQL rename")
    w.ok("remove", ["--identity", "cross", "--if-revision", "2"])
    w.refuse("show", ["--identity", "cross"], "NotFound revision=3")
    gql_refuse(w, "read", '{ workflowInstance(identity: "cross") { identity } }', "NotFound", revision="3")

    other = gql_create(w, "reverse")
    check(w.show("reverse") == other, "CLI show of a GraphQL create")
    check(w.ok("list", ["--workflow", "report"])["instances"] == [other], "CLI filter of a GraphQL create")
    w.ok("update", ["--identity", "reverse", "--display-name", "By CLI", "--if-revision", "1"])
    check(gql_show(w, "reverse")["displayName"] == "By CLI", "GraphQL show of a CLI rename")
    gql_data(w, "write", "deleteWorkflowInstance", {"identity": "reverse", "ifRevision": "2"}, "removed")
    w.refuse("show", ["--identity", "reverse"], "NotFound revision=3")
    check(w.ok("list", [])["instances"] == [], "CLI lists a row removed over GraphQL")


def partitions(w):
    others = [{"scope": "project"}, {"profile": "other"}]
    for where in [{}, *others]:
        check(w.create("same", **where).get("revision") == "1", f"create in {where}")
    w.ok("update", ["--identity", "same", "--display-name", "User only", "--if-revision", "1"])
    for where in others:
        check(w.show("same", **where).get("revision") == "1", f"isolation of {where}")
    check(gql_data(w, "read", "workflowInstance", {"identity": "same"}, "scope revision", scope="project")
          == {"scope": "project", "revision": "1"}, "GraphQL scope isolation")
    for identity in ("b", "a", "B", "10", "9"):
        w.create(identity, profile="pages")
    page = w.ok("list", ["--limit", "3"], profile="pages")
    check([r["identity"] for r in page["instances"]] == ["10", "9", "B"] and page["hasMore"], f"page {page}")
    rest = w.ok("list", ["--after", "B", "--limit", "2"], profile="pages")
    check([r["identity"] for r in rest["instances"]] == ["a", "b"] and not rest["hasMore"], f"rest {rest}")
    for i in range(33):
        w.create(f"n{i:02}", profile="many")
    full = w.ok("list", [], profile="many")
    check(len(full["instances"]) == 32 and full["hasMore"], "default page bound")
    wide = gql_data(w, "read", "workflowInstances", {}, f"instances {{ {FIELDS} }} hasMore", profile="many")
    check(wide == full, "GraphQL full page differs from the CLI")
    other_root = World(w.binary, w.base.name + "-second")
    other_root.refuse("show", ["--identity", "same"], "NotFound")


def definitions(w):
    w.create("kept")
    args = lambda: ["--identity", "next", "--workflow", "report", "--definition", w.definition,
                    "--display-name", "N", "--if-revision", "0"]
    for text, reason in (("{", "InvalidDefinition"), ("", "InvalidDefinition"), (plan("other"), "WorkflowMismatch"),
                         (plan(node={"id": "n", "kind": "agent"}), "InvalidDefinition"),
                         (json.dumps({**json.loads(plan()), "grants": []}), "InvalidDefinition")):
        write(w.definition, text)
        w.refuse("create", args(), reason)
        gql_refuse(w, "write", 'mutation { createWorkflowInstance(identity: "next", workflow: "report", '
                   'displayName: "N", ifRevision: "0") { revision } }', reason, w.definition)
    write(w.definition, plan(), 0o644)
    w.refuse("create", args(), "Unsafe")
    write(w.definition, plan())


def unsafe_stores(w):
    w.create("kept")
    image = w.store / "instances.img"
    good = image.read_bytes()
    check(MARKER.encode() not in good and ROOT_MARKER.encode() not in good and b"plan.json" not in good,
          "the image retains source or path text")
    for bad in (b"", b"not a database", good[: len(good) // 2]):
        image.write_bytes(bad)
        w.refuse("list", [], "Corrupt")
    image.write_bytes(good)
    os.chmod(image, 0o644)
    w.refuse("list", [], "Unsafe")
    os.chmod(image, 0o600)
    link = w.base / "link"
    link.symlink_to(w.store, target_is_directory=True)
    w.refuse("list", [], "Unsafe", store=link)
    write(w.store / "instances.stage.0.0.0", "partial")
    check(w.show("kept").get("revision") == "1", "an abandoned stage was read")

    # A held writer lock makes a mutation Busy and leaves reads working.
    fd = os.open(w.store, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        w.refuse("update", ["--identity", "kept", "--display-name", "N", "--if-revision", "1"], "Busy")
        check(w.show("kept").get("revision") == "1", "a reader was blocked")
    finally:
        os.close(fd)


def races(w):
    w.create("race")
    revision = 1
    for round_ in range(6):
        stale = revision - 1 if round_ % 2 else revision
        def writer(n, expected):
            argv = w.argv("update", ["--identity", "race", "--display-name", f"writer {n}", "--if-revision", expected])
            return lambda: subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=w.base)

        results = owned.race_processes([writer(n, expected) for n, expected in enumerate((revision, stale))])
        winners = [n for n, (_, _, code) in enumerate(results) if code == 0]
        losers = [err for _, err, code in results if code != 0]
        check(len(winners) == 1 and losers == [b"noko: instance: Stale\n"], f"race {round_}: {results}")
        if round_ % 2:
            check(winners == [0], f"the stale writer won race {round_}")
        revision += 1
        shown = w.show("race")
        check(shown.get("revision") == str(revision) and winners and shown.get("displayName") == f"writer {winners[0]}",
              f"race {round_} row {shown}")


def hostile(w):
    w.create("kept")
    query = {"query": '{ workflowInstance(identity: "kept") { identity } }'}
    delete = {"query": 'mutation { deleteWorkflowInstance(identity: "kept", ifRevision: "1") { removed } }'}
    sends = {
        "wrong bearer": ("write", lambda h: h.send(h.raw(delete, auths=["Bearer " + "0" * 64]))),
        "no bearer": ("write", lambda h: h.send(h.raw(delete, auths=[]))),
        "two bearers": ("write", lambda h: h.send(h.raw(delete, auths=[f"Bearer {h.token}"] * 2))),
        "wrong host": ("write", lambda h: h.send(h.raw(delete, hosts=["localhost:1"]))),
        "two hosts": ("write", lambda h: h.send(h.raw(delete, hosts=[f"127.0.0.1:{h.port}"] * 2))),
        "mutation in read mode": ("read", lambda h: h.send(h.raw(delete))),
        "query in write mode": ("write", lambda h: h.send(h.raw(query))),
        "alias": ("write", lambda h: h.send(h.raw({"query": 'mutation { x: deleteWorkflowInstance(identity: "kept", ifRevision: "1") { removed } }'}))),
        "two roots": ("write", lambda h: h.send(h.raw({"query": delete["query"][:-1] + ' updateWorkflowInstance(identity: "kept", displayName: "N", ifRevision: "1") { revision } }'}))),
        "unknown selection": ("write", lambda h: h.send(h.raw({"query": delete["query"].replace("removed", "removed secret")}))),
        "bad json": ("write", lambda h: h.send(h.raw(b"not json"))),
        "oversized document": ("write", lambda h: h.send(h.raw({"query": delete["query"] + " " * 9000}))),
        "oversized body": ("write", lambda h: h.send(h.raw(b"{" + b" " * 40000))),
        "disconnect": ("write", lambda h: h.send(b"", read=False)),
    }
    before = tree(w.base)
    for name, (mode, send) in sends.items():
        status, data = exchange(w, mode, send)
        check(not data.get("data"), f"hostile {name}: {status} {data}")
        if name in ("wrong bearer", "no bearer"):
            check(status == 401, f"hostile {name}: HTTP {status}")
    check(tree(w.base) == before, "a hostile request changed the store")

    for stdin in (b"", b"0" * 64, b"A" * 64 + b"\n", b"0" * 64 + b"\nx"):
        host = Host(w, "read", stdin=stdin)
        check(host.port is None, "a bad secret was announced")
        check(host.finish() == 1, "a bad secret did not fail")


def lost_replies(w):
    # A closed stdout after commit is a failure. The row is inspected before any retry.
    read_end, write_end = os.pipe()
    os.close(read_end)
    p = subprocess.run(w.argv("create", ["--identity", "lost", "--workflow", "report", "--definition", w.definition,
                                         "--display-name", "N", "--if-revision", "0"]),
                       stdout=write_end, stderr=subprocess.PIPE, env=ENV, cwd=w.base, timeout=60)
    os.close(write_end)
    check(p.returncode == 1 and p.stderr == b"noko: instance: IO\n", f"closed stdout: {p.returncode} {p.stderr!r}")
    check(w.show("lost").get("revision") == "1", "the committed row is missing")

    body = {"query": 'mutation { updateWorkflowInstance(identity: "lost", displayName: "Sent", ifRevision: "1") { revision } }'}
    host = Host(w, "write")
    if check(host.port is not None, "no URL for the disconnect"):
        with owned.exchanging(host.proc):
            host.send(host.raw(body), read=False)
    host.finish()
    revision = w.show("lost").get("revision")
    check(revision in ("1", "2"), f"a disconnect left revision {revision}")
    image = (w.store / "instances.img").read_bytes()
    check(host.token.encode() not in image, "the bearer is retained in the store")
    if revision == "2":
        w.refuse("update", ["--identity", "lost", "--display-name", "Sent", "--if-revision", "1"], "Stale")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    suites = (discovery, cli_lifecycle, graphql_lifecycle, crossed, partitions, definitions, unsafe_stores, races,
              hostile, lost_replies)
    for index, binary in enumerate(binaries):
        if not os.access(binary, os.X_OK):
            sys.exit(f"missing executable {binary}")
        for suite in suites:
            print(f"== {index} {suite.__name__}", flush=True)
            suite(World(Path(binary).resolve(), f"{index}-{suite.__name__}"))
    for text in STREAMS:
        check(MARKER not in text and ROOT_MARKER not in text and not any(t in text for t in TOKENS),
              "a source, root or bearer marker appeared in output")
    check(CHECKED[0] >= 200 * len(binaries), f"only {CHECKED[0]} checks ran")
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures", flush=True)
    if FAILURES:
        sys.exit(1)


main()
