#!/usr/bin/env python3
"""Real `noko workflow register|self-improve` processes over private fixtures.

usage: check.py NOKO [NOKO ...]

The catalog is reached through private descriptors and the session store is a
private directory seeded by the real `workflow run --store`. Expected bytes are
authored here. No network, provider or credential. Standard library only.
"""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "catalog"))
from fixture_fds import fixture_fds, fd_env  # noqa: E402

REMOVED = ("--mutable", "--workflow-definition-dir", "--session-store", "--exclude-mutable")
KEY = "000000000000000000000000000000{:02x}"


def require(cond, what):
    if not cond:
        raise SystemExit(f"FAIL {what}")


def document(identifier, text):
    return (f'{{"format":"noko-local-v1","id":"{identifier}","entryStepId":"s",'
            f'"nodes":[{{"id":"s","kind":"literal","text":{json.dumps(text)}}}],'
            f'"steps":[{{"id":"s","nodeId":"s"}}],"transitions":[]}}\n').encode()


class Fixture:
    def __init__(self, binary, stack):
        self.binary = binary
        self.job = Path(tempfile.mkdtemp(prefix="job.", dir=os.environ["TMPDIR"])).resolve()
        for name in ("config", "store", "project", "work", "home", "sessions", "flows"):
            (self.job / name).mkdir(mode=0o700)
        self.fds = stack.enter_context(fixture_fds(self.job))
        self.plain = {"PATH": "/usr/bin:/bin", "HOME": str(self.job / "home"), "TMPDIR": os.environ["TMPDIR"]}
        self.env = dict(self.plain, NOKO_SESSION_STORE=str(self.job / "sessions"))
        fd_env(self.env, self.fds)

    def process(self, args, env=None, stdin=b""):
        return subprocess.run([self.binary, *map(str, args)], cwd=self.job / "work",
                              env=self.env if env is None else env, pass_fds=self.fds, input=stdin,
                              capture_output=True, timeout=60)

    def call(self, *args, expect=0, **kw):
        p = self.process(["workflow", *args], **kw)
        require(p.returncode == expect, f"{args} exit {p.returncode} want {expect}: {p.stdout[:400]!r} {p.stderr[:600]!r}")
        return p.stdout

    def source(self, name, data):
        path = self.job / "project" / name
        path.write_bytes(data)
        path.chmod(0o600)
        return name

    def show(self, name):
        return json.loads(self.call("catalog", "show", name))

    def export(self, name):
        return self.call("catalog", "export", name)

    def state(self):
        db = self.job / "store" / "catalog.sqlite"
        con = sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)
        try:
            schema = con.execute("SELECT type, name, sql FROM sqlite_master ORDER BY name").fetchall()
            return schema, {n: sorted(con.execute(f'SELECT * FROM "{n}"').fetchall(), key=repr)
                            for t, n, _ in schema if t == "table"}
        finally:
            con.close()

    def seed(self, run_id, flow, succeeds=True):
        path = self.job / "flows" / f"{run_id}.json"
        path.write_text(json.dumps(flow))
        p = self.process(["workflow", "run", "--store", self.job / "sessions", "--run-id", run_id, path],
                         env=self.plain)
        require((p.returncode == 0) == succeeds, f"seed {run_id}: exit {p.returncode} {p.stderr[:600]!r}")

    def evidence(self, run_id, workflow, base, text):
        value = json.dumps({"workflowId": workflow, "baseDigest": base, "replacementText": text, "nodeId": "s"})
        self.seed(run_id, {"format": "noko-local-v1", "id": "t", "entryStepId": "s",
                           "nodes": [{"id": "s", "kind": "literal", "text": value}],
                           "steps": [{"id": "s", "nodeId": "s"}], "transitions": []})

    def improve(self, session, *args, expect=0, **kw):
        return self.call("self-improve", "demo", "--source-session-id", session, *args, expect=expect, **kw)


def registration(f):
    f.call("catalog", "init")
    first = document("demo", "first")
    f.source("demo.json", first)
    require(f.call("register", "demo.json") == b"demo\n", "text registration output")
    require(f.export("demo") == first, "registered bytes differ")

    before = f.state()
    f.call("register", "demo.json", expect=1)
    f.source("changed.json", document("demo", "changed"))
    f.call("register", "changed.json", expect=1)
    require(f.state() == before, "a duplicate registration wrote")

    out = f.call("register", "demo.json", "--id=other", "--output", "json")
    other = first.replace(b'"id":"demo"', b'"id":"other"')
    require(f.export("other") == other, "the renamed document differs")
    reply = json.loads(out)
    require(list(reply) == ["digest", "id", "revision", "workflow_id"], f"unsorted register keys {list(reply)}")
    require(reply == {"digest": f.show("other")["revision"], "id": "other", "revision": 1,
                      "workflow_id": "other"}, f"register reply {reply}")

    second = document("other", "second")
    f.source("other.json", second)
    replaced = json.loads(f.call("register", "other.json", "--overwrite", "--output=json"))
    require(replaced["revision"] == 2 and replaced["digest"] != reply["digest"], f"overwrite {replaced}")
    require(f.export("other") == second, "overwrite bytes differ")

    piped = document("piped", "stdin")
    require(f.call("register", "-", stdin=piped) == b"piped\n", "stdin registration")
    require(f.export("piped") == piped, "stdin bytes differ")

    before = f.state()
    f.source("legacy.json", b'{"format":"noko-local-v1","id":"a","workflowId":"a"}')
    f.source("noid.json", b'{"format":"noko-local-v1"}')
    for name in ("legacy.json", "noid.json", "absent.json"):
        f.call("register", name, expect=1)
    require(f.state() == before, "a refused source wrote")

    snapshot = f.show("other")["snapshot"]
    f.call("catalog", "delete", "other", "--expected", snapshot, "--request", KEY.format(1), "--reason", "fixture")
    before = f.state()
    for extra in ((), ("--overwrite",)):
        p = f.process(["workflow", "register", "other.json", *extra])
        require(p.returncode == 1 and b"deleted" in p.stderr, f"deleted ID: {p.returncode} {p.stderr!r}")
    require(f.state() == before, "a deleted ID was written")


def bundle_registration(f):
    tree = f.job / "project" / "tree"
    dirs = ("bin", "context", "nodes")
    for name in dirs:
        (tree / name).mkdir(parents=True, mode=0o700)
    root = document("tree", "first").replace(
        b'{"id":"s","kind":"literal","text":"first"}', b'{"id":"s","nodeFile":"nodes/s.json"}')
    files = {
        ".hidden": b"",
        "app..data": b"\x00\xff",
        "bin/program": b"offline fixture",
        "nodes/s.json": b'{"id":"s","kind":"literal","promptTemplateFile":"prompt"}',
        "prompt": 'quote " slash \\ line\n日本語'.encode(),
        "workflow.json": root,
    }
    for name, content in reversed(tuple(files.items())):
        (tree / name).write_bytes(content)
        (tree / name).chmod(0o700 if name == "bin/program" else 0o600)

    def encoded_body(expected):
        entries = []
        for name in sorted((*dirs, *expected)):
            path = name.encode()
            entry = struct.pack(">I", len(path)) + path
            if name in dirs:
                entries.append(entry + struct.pack(">BBI", 2, 0, 0))
            else:
                data = expected[name]
                entries.append(entry + struct.pack(">BBI", 1, int(name == "bin/program"), len(data))
                               + hashlib.sha256(data).digest() + data)
        return b"noko-bundle-1" + struct.pack(">I", len(entries)) + b"".join(entries)

    first = json.loads(f.call("register", "tree", "--output=json"))
    require(first["digest"] == hashlib.sha256(encoded_body(files)).hexdigest(), "registered bundle digest")
    renamed = json.loads(f.call("register", "tree", "--id", "renamed-tree", "--output=json"))
    renamed_files = dict(files)
    renamed_files["workflow.json"] = root.replace(b'"id":"tree"', b'"id":"renamed-tree"')
    require(renamed["digest"] == hashlib.sha256(encoded_body(renamed_files)).hexdigest(), "root-only bundle rename")
    f.source("standalone-ref.json", root)
    f.call("register", "standalone-ref.json", "--id", "file-ref", expect=1)
    f.call("register", "-", "--id", "stdin-ref", stdin=root, expect=1)
    files["app..data"] += b"!"
    (tree / "app..data").write_bytes(files["app..data"])
    second = json.loads(f.call("register", "tree", "--overwrite", "--output=json"))
    require(second["revision"] == 2 and second["digest"] != first["digest"], "asset-only overwrite")
    body = encoded_body(files)
    require(second["digest"] == hashlib.sha256(body).hexdigest(), "updated canonical digest")
    shutil.rmtree(tree)
    require(f.show("tree")["revision"] == second["digest"], "reopen without source")
    require(f.show("renamed-tree")["revision"] == renamed["digest"], "reopen renamed bundle")
    f.call("catalog", "export", "tree", expect=1)
    _, tables = f.state()
    frame, = [entry[2] for entry in tables["content"] if entry[:2] == ("tree", 2)]
    require(frame[100 + len("tree"):] == body, "exact durable tree")
    before = f.state()
    refused = f.process(["workflow", "catalog", "run", "tree", "--expected", f.show("tree")["snapshot"]])
    require(refused.returncode == 1 and b"Unsupported" in refused.stderr and f.state() == before, "bundle refuses selection")


    shown = json.loads(f.call("show", "tree", "--output", "json"))
    require(shown["digest"] == second["digest"] and shown["definition"] == json.loads(root),
            "document projection carries the complete revision digest")


def self_improvement_bundle(f):
    tree = f.job / "project" / "editable"
    tree.mkdir(mode=0o700)
    (tree / "workflow.json").write_bytes(document("editable", "first"))
    (tree / "unused").write_bytes(b"\x00asset")
    base = json.loads(f.call("register", "editable", "--output=json"))["digest"]
    shutil.rmtree(tree)
    f.evidence(21, "editable", base, "second")
    args = ("self-improve", "editable", "--source-session-id", "21")
    proposal = json.loads(f.call(*args, "--dry-run"))
    expected = hashlib.sha256(document("editable", "second")).hexdigest()
    require(proposal["status"] == "proposed" and proposal["expectedDigest"] == expected, "bundle edit proposal")
    mutation = ("--yes", "--change-set-id", proposal["changeSetId"], "--expected-digest", expected,
                "--reason", "reviewed")
    committed = json.loads(f.call(*args, *mutation))
    state = f.state()
    replayed = json.loads(f.call(*args, *mutation))
    require(replayed == dict(committed, replayed=True) and f.state() == state, "bundle edit retry")
    require(f.show("editable")["revision"] != base, "bundle edit advances content")
    f.call("catalog", "export", "editable", expect=1)




def usage(f):
    before = f.state()
    base = ("self-improve", "demo", "--source-session-id", "11")
    digest = "a" * 64
    apply = ("--yes", "--change-set-id", "cs-1", "--expected-digest", digest, "--reason", "why")
    cases = [("register",), ("register", "demo.json", "extra"), ("register", "demo.json", "--output", "yaml")]
    for flag in REMOVED:
        cases += [("register", "demo.json", flag), ("register", "demo.json", flag + "=x"),
                  (*base, "--dry-run", flag), (*base, "--dry-run", flag + "=x")]
    cases += [
        (*base, "--dry-run", "--review-session-id", "1"),
        (*base, "--dry-run", "--review-session-id=1"),
        (*base,),
        (*base, "--dry-run", "--yes"),
        (*base, "--yes", "--expected-digest", digest, "--reason", "why"),
        (*base, "--yes", "--change-set-id", "cs-1", "--reason", "why"),
        (*base, *apply[:4], digest.upper(), "--reason", "why"),
        (*base, *apply[:4], "abc", "--reason", "why"),
        (*base, *apply[:5], "--reason", "   "),
        (*base, *apply[:5], "--reason", "r" * 250),
    ]
    empty = {k: v for k, v in f.plain.items()}
    for args in cases:
        f.call(*args, expect=2)
        # Usage errors are decided before any store is opened.
        f.call(*args, expect=2, env=empty)
    require(f.state() == before, "a usage error wrote")


def self_improvement(f):
    base = f.show("demo")["revision"]
    improved = document("demo", "second")
    f.evidence(11, "demo", base, "second")
    f.seed(12, {"format": "noko-local-v1", "id": "t", "entryStepId": "s",
                "nodes": [{"id": "s", "kind": "literal", "text": "go"}, {"id": "bad", "kind": "fail"}],
                "steps": [{"id": "s", "nodeId": "s"}, {"id": "end", "nodeId": "bad"}],
                "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "end"}}]},
           succeeds=False)
    f.evidence(13, "demo", base, "third")
    f.evidence(14, "another", base, "second")

    before = f.state()
    proposal = json.loads(f.improve("11", "--dry-run"))
    require(list(proposal) == sorted(proposal), "unsorted self-improve keys")
    expected = hashlib.sha256(improved).hexdigest()
    require(proposal["status"] == "proposed" and proposal["operatorReason"] is None and proposal["reason"] is None
            and proposal["replayed"] is False and proposal["sourceSessionId"] == "11"
            and proposal["baseRevision"] == base and proposal["expectedDigest"] == expected, f"proposal {proposal}")
    require(f.state() == before, "a dry run wrote")
    change_set, proposal_id = proposal["changeSetId"], proposal["proposalId"]
    pinned = ("--yes", "--change-set-id", change_set, "--expected-digest", expected, "--reason", "reviewed")

    wrong = ("--yes", "--change-set-id", change_set, "--expected-digest", "0" * 64, "--reason", "reviewed")
    f.improve("11", *wrong, expect=1)
    f.improve("11", "--yes", "--change-set-id", "cs-other", *pinned[3:], expect=1)
    f.improve("11", *pinned, "--proposal-id", "prop-other", expect=1)
    for session in ("12", "99", "14"):
        f.improve(session, *pinned, expect=1)
        f.improve(session, "--dry-run", expect=1)
    missing = {k: v for k, v in f.env.items() if k != "NOKO_SESSION_STORE"}
    f.improve("11", *pinned, expect=1, env=missing)
    require(f.state() == before, "a refused apply wrote")

    applied = json.loads(f.improve("11", *pinned, "--proposal-id", proposal_id))
    require(applied["status"] == "applied" and applied["replayed"] is False and applied["operatorReason"] == "reviewed"
            and applied["expectedDigest"] == expected, f"apply {applied}")
    require(f.export("demo") == improved, "the applied definition differs")
    require(f.show("demo")["snapshot"].endswith("/demo/2"), "apply did not add one revision")

    durable = f.state()
    retry = json.loads(f.improve("11", *pinned))
    require(retry == dict(applied, replayed=True), f"retry {retry}")
    require(f.state() == durable, "a retry wrote")
    # A settled change still refuses a proposal ID from other evidence.
    require(f.improve("11", *pinned, "--proposal-id", "prop-other", expect=1) == b"", "retry with another proposal")
    require(f.state() == durable, "a refused retry wrote")

    # Evidence built on the replaced base is a conflict in both modes.
    stale = json.loads(f.improve("13", "--dry-run", expect=1))
    require(stale["status"] == "rejected" and stale["reason"] == "definition_conflict", f"stale dry run {stale}")
    stale = json.loads(f.improve("13", "--yes", "--change-set-id", stale["changeSetId"], "--expected-digest",
                                 expected, "--reason", "reviewed", expect=1))
    require(stale["status"] == "rejected" and stale["reason"] == "definition_conflict", f"stale apply {stale}")
    require(f.state() == durable, "a stale base wrote")


def main():
    require(len(sys.argv) > 1 and os.environ.get("TMPDIR"), "usage: check.py NOKO [NOKO ...]")
    for binary in sys.argv[1:]:
        with ExitStack() as stack:
            f = Fixture(str(Path(binary).resolve()), stack)
            registration(f)
            bundle_registration(f)
            usage(f)
            self_improvement(f)
            self_improvement_bundle(f)
        print(f"workflow register CLI passed: {binary}", flush=True)


if __name__ == "__main__":
    main()
