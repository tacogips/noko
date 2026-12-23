"""Workflow file and memory journeys through the real CLI."""
import hashlib
import json
import shutil
import sqlite3

from durable import instance_of, require, sha
from harness import ROOT

FANOUT = ROOT / "examples/workflows/fanout.json"


def compact(value):
    return json.dumps(value, separators=(",", ":"))


def missing_entry(fixture):
    invalid = json.dumps(dict(json.loads(fixture), entryStepId="missing")).encode()
    offset = invalid.index(b'"missing"')
    diagnostic = f"noko: workflow: Graph Missing_Entry None $.entryStepId@{offset}\n"
    return invalid, diagnostic


SYNTAX = "noko: workflow: Syntax Invalid_Json None $.member[0]@1\n"


def workflow_run(journey):
    fixture = json.loads(FANOUT.read_bytes())
    plan = journey.fixture("plan.json", json.dumps(fixture).encode())
    items = fixture["transitions"][0]["target"]["fanoutDecl"]["items"]
    journey.exact("run valid fanout", ["workflow", "run", plan], 0, compact(items) + "\n")
    journey.exact("enforce step limit", ["workflow", "run", "--max-steps", "3", plan], 1,
                  err="noko: workflow run: step_limit\n")
    plan.write_bytes(b"{")
    journey.exact("reject malformed JSON", ["workflow", "run", plan], 1, err="noko: workflow run: invalid_json\n")
    plan.write_bytes(json.dumps(dict(fixture, entryStepId="missing")).encode())
    journey.exact("reject missing entry", ["workflow", "run", plan], 1, err="noko: workflow run: invalid_plan\n")


def digests():
    fixture = FANOUT.read_bytes()
    revision = sha(fixture)
    return fixture, dict(revision=revision.hex(), instance=instance_of(revision).hex(), maxIssues=256)


def workflow_validate(journey):
    fixture, summary = digests()
    plan = journey.fixture("plan.json", fixture)
    journey.exact("validate fixture", ["workflow", "validate", "--file", plan], 0, compact(summary) + "\n")
    plan.write_bytes(b"{")
    journey.exact("reject malformed JSON", ["workflow", "validate", "--file", plan], 1, err=SYNTAX)
    plan.write_bytes(fixture)
    journey.exact("reject missing file flag", ["workflow", "validate", plan], 2, err="noko: workflow: usage\n")
    invalid, diagnostic = missing_entry(fixture)
    plan.write_bytes(invalid)
    journey.exact("reject missing entry", ["workflow", "validate", "--file", plan], 1, err=diagnostic)


def topology():
    return dict(entryStep=0, nodeCount=2, stepCount=3, dependencyCount=2, diagnosticCount=0)


def workflow_inspect(journey):
    fixture, summary = digests()
    plan = journey.fixture("plan.json", fixture)
    line = compact({**summary, **topology()}) + "\n"
    journey.exact("inspect fanout", ["workflow", "inspect", plan], 0, line)
    journey.exact("inspect strict fanout", ["workflow", "inspect", "--file", plan], 0, line)
    plan.write_bytes(b"{")
    journey.exact("reject strict syntax", ["workflow", "inspect", "--file", plan], 1, err=SYNTAX)
    invalid, diagnostic = missing_entry(fixture)
    plan.write_bytes(invalid)
    journey.exact("reject strict missing entry", ["workflow", "inspect", "--file", plan], 1, err=diagnostic)
    plan.write_bytes(fixture)
    journey.exact("reject bad flag", ["workflow", "inspect", "--bogus", plan], 2, err="noko: workflow: usage\n")
    journey.exact("reject missing operand", ["workflow", "inspect", "--file"], 2, err="noko: workflow: usage\n")


def logical_rows(journey, store, label):
    """Rows of every SQLite file, read from a private copy of the store."""
    copy = journey.work / f"rows-{label}"
    shutil.copytree(store, copy, symlinks=True)
    tables = {}
    for path in sorted(copy.rglob("*")):
        if not path.is_file() or path.read_bytes()[:16] != b"SQLite format 3\x00":
            continue
        db = sqlite3.connect(path)
        try:
            names = db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
            for (name,) in names:
                quoted = name.replace('"', '""')
                rows = db.execute(f'SELECT * FROM "{quoted}"').fetchall()
                tables[f"{path.name}:{name}"] = sorted(rows, key=repr)
        finally:
            db.close()
    require(tables, "no SQLite rows found")
    return tables


def memory_save(journey):
    store = journey.private_dir("memory")
    common = ["--store", store, "--scope", "synthetic", "--key", "note"]

    def write(verb, expected, delivery):
        return ["memory", verb, *common, "--expected", expected, "--delivery", delivery]

    def row(version, value):
        return f"{version}\t{version - 1}\tlive\t{hashlib.sha256(value).hexdigest()}\n"

    first, second = row(1, b"alpha"), row(2, b"beta")
    history = ["memory", "history", *common]
    journey.exact("put first", write("put", 0, "d1"), 0, first, stdin=b"alpha")
    journey.exact("update second", write("update", 1, "d2"), 0, second, stdin=b"beta")
    journey.exact("read head", ["memory", "get", *common], 0, "beta")
    journey.exact("read first version", ["memory", "get", *common, "--version", "1"], 0, "alpha")
    journey.exact("history newest first", history, 0, second + first)
    journey.exact("bounded history", [*history, "--limit", "1"], 0, second)
    journey.exact("history before", [*history, "--before", "2"], 0, first)
    committed = logical_rows(journey, store, "committed")
    replay = journey.cli(write("put", 0, "d1"), b"alpha")
    journey.act("replay delivery", dict(code=0, stdout=first, stderr="", rowsUnchanged=True),
                dict(code=replay[0], stdout=replay[1], stderr=replay[2],
                     rowsUnchanged=logical_rows(journey, store, "replay") == committed))
    stale = journey.cli(write("update", 1, "d3"), b"gamma")
    journey.act("reject stale write",
                dict(code=1, stdout="", stderr="noko: error: memory write conflict\n", rowsUnchanged=True),
                dict(code=stale[0], stdout=stale[1], stderr=stale[2],
                     rowsUnchanged=logical_rows(journey, store, "stale") == committed))
    head = journey.cli(["memory", "get", *common])
    after = journey.cli(history)
    journey.act("head and history unchanged", dict(code=0, head="beta", history=second + first),
                dict(code=max(head[0], after[0]), head=head[1], history=after[1]))
    journey.exact("reject usage", ["memory", "put", *common, "--delivery", "d4"], 2,
                  err="noko: error: invalid memory arguments, see noko memory --help\n", stdin=b"x")
