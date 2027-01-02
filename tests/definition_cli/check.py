#!/usr/bin/env python3
"""Gate for the historical workflow definition and version commands.

Run by `mise run verify:workflow-definition-cli`. It reuses the run directory,
process, proof and fixture helpers of the definition edit gate. Every history
is built through the public CLI over private synthetic catalogs.
"""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
from contextlib import ExitStack
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

_spec = importlib.util.spec_from_file_location(
    "definition_edit_gate", Path(__file__).resolve().parents[1] / "definition_edits" / "check.py")
edits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edits)

ROOT, RUN, require, run = edits.ROOT, edits.RUN, edits.require, edits.run
request_id, document = edits.request_id, edits.document
REPLAY = "tests/definition_cli/replay"
sys.path.append(str(ROOT / "tests"))
from workflow_process import ScriptedTests, test_build, test_launches, test_run  # noqa: E402
sys.path.append(str(ROOT / "tests" / "web_editor"))
from judgments import Verdicts, one_summary, unit_controls  # noqa: E402

# package, the tests selected at run time (none selects all), the exact count, extra vet flags
SUITES = (("odin/definitioncli", (), 5, ()),
          ("odin/catalog", tuple("catalog." + n for n in (
              "definition_cli_history_spans_edits_navigation_and_ordinary_publications",
              "definition_cli_retention_records_one_or_two_revisions",
              "definition_cli_previews_and_refusals_write_nothing",
              "definition_cli_allocation_failure_writes_nothing",
              "definition_cli_history_reports_exhausted_memory",
              "definition_cli_ownership_activation_and_deletion_are_enforced",
              "definition_cli_live_selection_fences_the_trimming_publish")), 7, ()),
          ("odin/cmd/noko", tuple("main." + n for n in (
              "definition_cli_dispatch_claims_only_its_words",
              "definition_cli_paths_collapse_and_refuse_parents",
              "lifecycle_dispatch_takes_exact_words_only")), 3, ("-vet-packages:main",)))


def boundaries():
    run("deps-cli-pure", ["python", "-B", edits.DEPS, "odin/definitioncli", "--forbid", "odin/catalog",
                          "--forbid", "odin/flowplan", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-cli-catalog", ["python", "-B", edits.DEPS, "odin/catalog", "--require", "odin/definitioncli",
                             "--forbid", "odin/cmd", "--forbid", "odin/definitionapi"])
    run("deps-cli-host", ["python", "-B", edits.DEPS, "odin/cmd/noko", "--require", "odin/definitioncli"])
    run("deps-cli-replay", ["python", "-B", edits.DEPS, REPLAY, "--require", "odin/definitioncli", "--forbid",
                            "odin/catalog", "--forbid", "odin/cmd"])


def unit(run=run, root=RUN):
    for mode in check_modes.select(("none", "speed")):
        for package, names, count, extra in SUITES:
            label = f"cli-unit-{Path(package).name}-{mode}"
            test_build(run, f"build-{label}", package, root / label,
                       ["-vet", f"-o:{mode}", *edits.MEMORY, *extra])
            text, _ = test_run(run, label, root / label, names, count)
            require(one_summary(text, count), f"{label} did not run exactly {count} tests")


def check_units():
    """The unit stage launches the listed tests and refuses what it must, before
    anything is compiled."""
    modes = check_modes.select(("none", "speed"))
    labels = [f"cli-unit-{Path(package).name}-{mode}" for mode in modes for package, _, _, _ in SUITES]
    counts = {f"cli-unit-definitioncli-{mode}": 5 for mode in modes}

    def scripted(**faults):
        return Verdicts(ScriptedTests(require, counts, **faults))

    expected = {(package, f"-o:{mode}"): [names] for mode in modes for package, names, _, _ in SUITES}
    require([count for _, _, count, _ in SUITES] == [5, 7, 3] and
            all(not names or len(names) == count for _, names, count, _ in SUITES), "the suite counts changed")
    unit_controls(require, lambda run: unit(run, RUN / "controls-cli"), scripted, expected, test_launches, labels)


def model():
    faults = fault_controls.wanted("verify:workflow-definition-cli", fault_controls.defines(
        "DEFINITION_CLI_MUTANT", ("foreign_owner",), "odin/definitioncli"))
    spec = "tests/definition_cli/DefinitionCli.qnt"
    witnesses = ["isolation", "paging", "replacement", "stale", "retention"]
    traces = RUN / "cli-traces"
    traces.mkdir()
    run("cli-quint-check", [".raven/raven", "quint", "check", spec])
    run("cli-quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust",
                                "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("cli-quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000",
                                "--max-steps=10", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in witnesses]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    replay = RUN / "cli-replay"
    run("cli-replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("cli-replay", [replay, *named])
    if faults:
        mutant = RUN / "cli-replay-foreign"
        run("cli-mutant-build", ["odin", "build", REPLAY, *check_modes.plain(), "-define:DEFINITION_CLI_MUTANT=foreign_owner",
                                 f"-out:{mutant}"])
        out = run("cli-mutant", [mutant, traces / "isolation_run.itf.json"], expect=(1,))
        require("step=3 field=status" in out, "the ownership mutant did not diverge on the foreign target")


# -- processes --------------------------------------------------------------

def pretty(value):
    return (json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode()


def compact(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False) + "\n").encode()


def patch(text):
    return json.dumps([{"op": "replace", "path": "/workflow.json/nodes/0/text", "value": text}])


class Fixture(edits.Fixture):
    def __init__(self, binary, stack):
        super().__init__(binary, None, stack)
        self.counter = 1000
        self.tokens = {}
        self.call("catalog", "init")

    def next_request(self):
        self.counter += 1
        return request_id(self.counter)

    def source(self, name, data):
        path = self.job / "project" / name
        path.write_bytes(data)
        path.chmod(0o600)
        return name

    def publish(self, *args):
        out = self.call("catalog", *args, "--request", self.next_request(), "--reason", "fixture")
        return json.loads(out)["snapshots"][0]

    def add(self, name, text):
        self.tokens[name] = self.publish("import", name, self.source(f"{name}.json", document(name, text)))

    def change(self, name, text):
        self.tokens[name] = self.publish("update", name, self.source(f"{name}.json", document(name, text)),
                                         "--expected", self.tokens[name])

    def cli(self, *args, expect=0, err=None):
        p = subprocess.run([self.binary, "workflow", *args], cwd=self.job / "cwd", env=self.env,
                           pass_fds=self.fds, capture_output=True, timeout=60)
        require(p.returncode == expect, f"{args[:4]} exit {p.returncode} want {expect}: {p.stderr[:600]!r}")
        if expect:
            require(not p.stdout, f"{args[:4]} printed a payload with a failure")
        if err is not None:
            require(err.encode() in p.stderr, f"{args[:4]} diagnostic {p.stderr[:600]!r} lacks {err!r}")
        return p.stdout

    def json(self, *args):
        return json.loads(self.cli(*args, "--output", "json"))

    def listed(self, name):
        return [row["id"] for row in self.json("versions", name, "--limit", "1000")["snapshots"]]

    def text_of(self, name, *extra):
        return self.json("definition", "show", name, "--authored", "--field", "/workflow.json/nodes/0/text", *extra)


def refused(f, *args, err=None, expect=1):
    before = f.state()
    f.cli(*args, expect=expect, err=err)
    require(f.state() == before, f"{args[:4]} changed the catalog")


def reads(f):
    rows = [{"current": i == "3", "id": i, "snapshotId": i} for i in ("3", "2", "1")]
    require(f.cli("versions", "demo", "--output", "json") == compact({"snapshots": rows}), "versions json bytes")
    require(f.cli("versions", "demo") == pretty(rows), "versions text bytes")
    require(f.cli("version", "versions", "demo") == pretty(rows), "nested versions spelling")
    require(f.json("versions", "--limit", "1", "demo", "--before-snapshot", "3")["snapshots"] == rows[1:2], "cursor page")
    require(f.json("versions", "demo", "--before-snapshot", "1")["snapshots"] == [], "oldest cursor")
    refused(f, "versions", "demo", "--before-snapshot", "missing", expect=2, err="SNAPSHOT_NOT_FOUND")
    for cursor in ("", "../bad", "a\\b"):
        refused(f, "versions", "demo", "--before-snapshot", cursor, err="invalid snapshot cursor")
    for bad in (("--limit", "0"), ("--limit", "1001"), ("--limit", "bad"), ("--output", "bad"), ("-l", "1"),
                ("--limit=1",), ("--mutable", "x")):
        refused(f, "versions", "demo", *bad, expect=2)
    shown = f.json("version", "show", "demo", "1")
    require(shown["id"] == shown["snapshotId"] == "1", "version show ids")
    require(shown["document"]["authoredFiles"]["workflow.json"].encode() == document("demo", "a"), "authored bytes")
    require(f.json("version", "diff", "demo", "1", "1") == {"equal": True, "from": "1", "to": "1"}, "equal diff")
    require(f.json("version", "diff", "demo", "2", "1") == {"equal": False, "from": "2", "to": "1"}, "operand order")
    refused(f, "version", "show", "demo", "9", err="unknown version '9'")
    refused(f, "version", "show", "nope", "1", err="unknown workflow 'nope'")
    require(f.json("definition", "history", "demo") == {"current": "3", "versions": ["3", "2", "1"]}, "history")
    require(f.json("definition", "history", "demo", "--limit", "0")["versions"] == [], "zero limit")
    refused(f, "definition", "history", "demo", "--limit", "x", err="invalid digit")
    require(f.text_of("demo") == "c", "current text")
    require(f.text_of("demo", "--version", "1") == "a", "historical text")
    table = f.cli("definition", "show", "demo", "--authored", "--field", "/workflow.json/nodes/0/text",
                  "--output", "table")
    require(table == b'FIELD\tVALUE\nvalue\t"c"\n', "table bytes")
    refused(f, "definition", "show", "demo", "--field", "/nope", err="field not found: /nope")
    refused(f, "definition", "show", "demo", "--version", "9", err="NotFound")
    diff = f.json("definition", "diff", "demo", "--from", "1", "--to", "2")
    require(len(diff) == 2 and diff[0].startswith('DiffEntry { path: "/authoredFiles/workflow.json", before: Some(String('),
            "diff order")
    require(diff[1] == 'DiffEntry { path: "/runtime/workflow/nodes/0/text", before: Some(String("a")), '
            'after: Some(String("b")) }', "diff entry")
    require(f.json("definition", "diff", "demo", "--to-source", "true") == [], "source diff")
    refused(f, "definition", "diff", "demo", "--to-source", "maybe", err="--to-source must be true or false")


def edits_flow(f):
    before = f.state()
    require(f.json("definition", "update", "demo", "--patch", patch("d"), "--dry-run")
            == {"dryRun": True, "version": "4"}, "update preview")
    require(f.state() == before, "preview wrote")
    require(f.json("definition", "update", "demo", "--patch", patch("d"), "--yes") == {"version": "4"}, "update")
    require(f.text_of("demo") == "d", "patched text")
    failing = json.dumps([{"op": "replace", "path": "/workflow.json/nodes/0/text", "value": "z"},
                          {"op": "test", "path": "/workflow.json/id", "value": "other"}])
    refused(f, "definition", "update", "demo", "--patch", failing, err="InvalidInput")
    identity = json.dumps([{"op": "replace", "path": "/workflow.json/id", "value": "other"}])
    refused(f, "definition", "update", "demo", "--patch", identity, err="InvalidInput")
    refused(f, "definition", "update", "demo", "--patch", patch("z"), "--expected-version", "1", err="Conflict")
    refused(f, "definition", "update", "demo", "--patch", patch("z"), "--expected-revision", "99", "--dry-run",
            err="definition revision conflict")
    refused(f, "definition", "update", "demo", err="patch or file is required")
    refused(f, "definition", "update", "demo", "--patch", "{}", err="patch must be an array")
    (f.job / "cwd" / "p.json").write_text(patch("e"))
    require(f.json("definition", "update", "demo", "--from-file", "absent.json", "--file", "p.json")
            == {"version": "5"}, "file has priority")
    refused(f, "definition", "restore", "demo", err="version is required")
    require(f.json("definition", "restore", "demo", "--version", "1") == {"version": "6"}, "restore")
    require(f.json("version", "show", "demo", "6")["document"]["authoredFiles"]["workflow.json"].encode()
            == document("demo", "a"), "restored bytes")
    f.edit("undo", "demo", 6, 6, 1)
    require(f.listed("demo") == ["6", "5", "4", "3", "2", "1"], "redo stays listed")
    require(f.json("definition", "history", "demo")["current"] == "5", "cursor after undo")
    require(f.json("definition", "update", "demo", "--patch", patch("f")) == {"version": "8"}, "replace redo")
    require(f.listed("demo") == ["8", "5", "4", "3", "2", "1"], "abandoned suffix leaves the list")
    refused(f, "version", "show", "demo", "6", err="unknown version '6'")
    require(f.text_of("demo", "--version", "6") == "a", "owned revision stays readable")

    for version, name in (("8", "same.json"), ("1", "old.json")):
        (f.job / "cwd" / name).write_bytes(f.cli("definition", "show", "demo", "--version", version,
                                                 "--output", "json"))
    before = f.state()
    require(f.json("definition", "import", "demo") == {"outcome": "Unchanged", "version": "8"}, "catalog source")
    require(f.json("definition", "import", "demo", "--from-file", "same.json")
            == {"outcome": "Unchanged", "version": "8"}, "same archive")
    require(f.json("definition", "import", "demo", "--from-file", "old.json")
            == {"outcome": "Differs", "version": "8"}, "other archive")
    require(f.state() == before, "a check wrote")
    (f.job / "cwd" / "bad.json").write_text('{"formatVersion":1}')
    refused(f, "definition", "import", "demo", "--from-file", "bad.json", err="version 1 definition")
    refused(f, "definition", "import", "default", "--from-file", "same.json", err="InvalidInput")
    require(f.json("definition", "import", "demo", "--from-file", "old.json", "--force")
            == {"outcome": "ForceUpdated", "version": "9"}, "force import")
    require(f.text_of("demo") == "a", "forced text")


def exports(f):
    cwd = f.job / "cwd"
    out = cwd / "out"
    want = {"destination": str(out), "files": ["workflow.json"]}
    require(f.json("definition", "export", "demo", "--to", "out", "--dry-run") == {**want, "dryRun": True}, "preview")
    require(not out.exists(), "preview staged files")
    require(f.json("definition", "export", "demo", "--to", "out", "--file", "ignored") == want, "export reply")
    require((out / "workflow.json").read_bytes() == document("demo", "a"), "exported bytes")
    refused(f, "definition", "export", "demo", "--to", "out", err="destination already exists")
    require(f.json("definition", "export", "demo", "--file", "out", "--version", "2", "--overwrite") == want,
            "overwrite")
    require((out / "workflow.json").read_bytes() == document("demo", "b"), "replaced bytes")
    (out / "keep.txt").write_text("unrelated")
    refused(f, "definition", "export", "demo", "--to", "out", "--overwrite", err="unsafe export overwrite target")
    require((out / "keep.txt").read_text() == "unrelated", "unrelated file lost")
    (cwd / "link").symlink_to(out)
    refused(f, "definition", "export", "demo", "--to", "link", "--overwrite", err="unsafe export overwrite target")
    refused(f, "definition", "export", "demo", "--to", "link/inner", err="invalid export destination")
    refused(f, "definition", "export", "demo", "--to", str(f.job / "store" / "x"), err="invalid export destination")
    refused(f, "definition", "export", "demo", "--to", "../escape", err="invalid export destination")
    refused(f, "definition", "export", "demo", err="export destination is required")
    require(sorted(p.name for p in cwd.iterdir() if p.name.startswith(".noko-export-")) == [], "stage left behind")


def retention_and_replay(f):
    require(f.json("definition", "update", "demo", "--patch", patch("g"), "--history-retention", "1")
            == {"version": "10"}, "trimming publish")
    require(f.listed("demo") == ["10", "3", "2", "1"], "retained members")
    require(len(f.state()[1]["retention_requests"]) == 1, "one cleanup record")
    restored = f.json("version", "restore", "demo", "1", "--yes")
    require(sorted(restored) == ["digest", "id", "revision", "version", "workflow_id"], "restore reply keys")
    # Ten was followed by its cleanup revision, so the next content is twelve.
    require((restored["version"], restored["revision"], restored["workflow_id"]) == ("12", 12, "demo"),
            "nested restore")
    refused(f, "version", "restore", "demo", "1", err="restore requires --yes")
    key = request_id(7)
    args = ("definition", "update", "demo", "--patch", patch("h"), "--request-id", key)
    require(f.json(*args) == {"version": "13"}, "keyed update")
    before = f.state()
    require(f.json(*args) == {"version": "13"}, "exact retry")
    require(f.state() == before, "retry wrote")
    refused(f, "definition", "update", "demo", "--patch", patch("i"), "--request-id", key, err="Conflict")
    require(f.listed("default") == ["1"], "a second workflow changed")
    require(f.json("version", "show", "default", "1")["document"]["authoredFiles"]["workflow.json"].encode()
            == document("default", "a"), "a second workflow lost its bytes")


def refusals(f):
    refused(f, "definition", expect=2, err="unsupported workflow command")
    refused(f, "version", expect=2, err="unsupported workflow command")
    refused(f, "definition", "other", "demo", expect=2, err="unknown definition action other")
    refused(f, "version", "bogus", "demo", expect=2, err="invalid version command")
    refused(f, "definition", "show", "demo", "--force", expect=2, err="not applicable to definition show")
    refused(f, "definition", "show", "demo", "--session-store", "x", expect=2, err="has been removed")


def isolation(binary, stack):
    first, second = Fixture(binary, stack), Fixture(binary, stack)
    first.add("demo", "a")
    second.add("demo", "other")
    first.change("demo", "b")
    require(first.listed("demo") == ["2", "1"] and second.listed("demo") == ["1"], "profiles share history")
    require(second.text_of("demo") == "other", "profiles share content")
    with sqlite3.connect(second.job / "store" / "catalog.sqlite") as con:
        con.execute("UPDATE heads SET ownership=0 WHERE id='demo'")
    con.close()
    refused(second, "definition", "update", "demo", "--patch", patch("z"), err="ownership conflict")
    refused(second, "definition", "import", "demo", err="ownership conflict")
    first.publish("delete", "demo", "--expected", first.tokens["demo"])
    refused(first, "versions", "demo", err="unknown workflow 'demo'")


def paging(binary, stack):
    f = Fixture(binary, stack)
    f.add("demo", "0")
    for n in range(101):
        f.json("definition", "update", "demo", "--patch", patch(str(n + 1)))
    every = f.listed("demo")
    require(every == [str(n) for n in range(102, 0, -1)], "complete history")
    default = [row["id"] for row in f.json("versions", "demo")["snapshots"]]
    require(default == every[:100], "default limit")
    middle = [row["id"] for row in f.json("versions", "demo", "--before-snapshot", "52", "--limit", "2")["snapshots"]]
    require(middle == ["51", "50"], "middle cursor")


# A writer that lost the race says one of these and nothing else.
BUSY, STALE = b"Busy\n", b"Conflict\n"


def race_winner(texts, replies):
    """The text of the one writer that committed, or None when lock contention
    refused both. Every other outcome, as a crash beside a commit, fails."""
    winners = [text for text, (code, _, _) in zip(texts, replies) if code == 0]
    losers = [reply for reply in replies if reply[0] != 0]
    require(len(winners) <= 1, f"two stale writers succeeded {replies}")
    for code, out, err in losers:
        require(code == 1 and out == b"" and err in (BUSY, STALE), f"a losing writer {(code, out, err)!r}")
    if winners:
        return winners[0]
    require(all(err == BUSY for _, _, err in losers), f"both writers lost without contention {replies}")
    return None


def check_race_judgment():
    """race_winner on literal replies, before anything is compiled."""
    won, stale, busy = (0, b'{"version":"2"}', b""), (1, b"", b"Conflict\n"), (1, b"", b"Busy\n")
    require(race_winner(("x", "y"), [won, stale]) == "x", "control: the first winner")
    require(race_winner(("x", "y"), [busy, won]) == "y", "control: the second winner")
    require(race_winner(("x", "y"), [busy, busy]) is None, "control: double contention")
    crashed = (-9, b"", b"")
    for what, replies in (("a signal beside a commit", [crashed, won]), ("two signals", [crashed, crashed]),
                          ("a usage exit", [(2, b"", b"Conflict\n"), won]),
                          ("an unrelated failure", [(1, b"", b"InvalidInput\n"), won]),
                          ("partial output", [(1, b"{", b"Conflict\n"), won]),
                          ("two commits", [won, won]), ("a stale loser with no winner", [busy, stale])):
        error = edits.raised_by(lambda: race_winner(("x", "y"), replies))
        require(isinstance(error, SystemExit), f"control: {what} was accepted")


def race(binary, stack):
    f = Fixture(binary, stack)
    f.add("demo", "a")
    texts = ("x", "y")
    replies = edits.run_writers([[binary, "workflow", "definition", "update", "demo", "--patch", patch(text),
                                  "--expected-version", "1"] for text in texts],
                                cwd=f.job / "cwd", env=f.env, pass_fds=f.fds)
    winner = race_winner(texts, replies)
    # The stored text is the winner's before anything else writes.
    require(f.text_of("demo") == ("a" if winner is None else winner), "the stored text is not the winner's")
    require(len(f.listed("demo")) == (1 if winner is None else 2), "racing writers history")
    # Lock contention may refuse both. The store must then still admit one writer.
    if winner is None:
        f.json("definition", "update", "demo", "--patch", patch("x"), "--expected-version", "1")
    refused(f, "definition", "update", "demo", "--patch", patch("z"), "--expected-version", "1", err="Conflict")
    require(f.listed("demo") == ["2", "1"], "one stale fence admitted more than one writer")


def interrupted(probe, binary, stack):
    """A cut before commit leaves nothing. A lost response replays once."""
    for point in ("apply-before-commit-v1", "apply-after-commit-v1"):
        f = Fixture(binary, stack)
        f.add("demo", "a")
        before = f.state()
        args = ["definition", "update", "demo", "--patch", patch("b"), "--request-id", request_id(1),
                "--history-retention", "1"]
        edits.durability_cut([probe, "workflow", *args], f.job / "cwd",
                             dict(f.env, NOKO_CATALOG_DURABILITY_TEST=point), f.fds, point)
        committed = point == "apply-after-commit-v1"
        require((f.state() != before) == committed, f"{point} durable state")
        require(f.json(*args) == {"version": "2"}, f"{point} retry")
        require(f.listed("demo") == ["2", "1"], f"{point} history")


def processes():
    for mode, flags in check_modes.select((("checked", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = str(RUN / f"noko-cli-{mode}")
        run(f"build-noko-cli-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,definitioncli", *flags, f"-out:{binary}"])
        with ExitStack() as stack:
            f = Fixture(binary, stack)
            f.add("demo", "a")
            f.add("default", "a")
            f.change("demo", "b")
            f.change("demo", "c")
            reads(f)
            edits_flow(f)
            exports(f)
            retention_and_replay(f)
            refusals(f)
            isolation(binary, stack)
            paging(binary, stack)
            race(binary, stack)
        print(f"process scenario {mode}: ok", flush=True)
    probe = str(RUN / "noko-cli-durability")
    run("build-cli-probe", ["odin", "build", "odin/cmd/noko", *check_modes.plain(), "-define:NOKO_CATALOG_DURABILITY_PROBE=true",
                            f"-out:{probe}"])
    with ExitStack() as stack:
        interrupted(probe, str(RUN / f"noko-cli-{check_modes.last('checked')}"), stack)
    print("interrupted publication: ok", flush=True)


def main():
    os.chdir(ROOT)
    edits.check_writers()
    edits.check_probe_isolation()
    check_race_judgment()
    check_units()
    boundaries()
    edits.lean("odin/definitioncli/proofs/DefinitionCli.lean", "DefinitionCli", 5)
    unit()
    model()
    processes()
    print(f"definition command gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
