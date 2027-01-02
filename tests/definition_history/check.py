#!/usr/bin/env python3
"""Gate for the public workflow definition history query.

Run by `mise run verify:definition-history`. The process helpers come from the
definition edits gate and the web host gate. All children are foreground or
owned and reaped. Loopback only, synthetic data.
"""
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
from workflow_process import ScriptedTests, test_build, test_launches, test_run  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import Verdicts, declared_tests, one_summary, unit_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = Path("tests/definition_history")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


edits = load("definition_edits_gate", "tests/definition_edits/check.py")
web = load("graphql_web_cli", "tests/graphql_web_host/cli.py")

require, run, RUN = edits.require, edits.run, edits.RUN
CATALOG_TEST = "odin/catalog/definition_history_darwin_test.odin"
CATALOG_TESTS = (
    "definition_history_orders_movement_and_resets",
    "definition_history_follows_cleanup_and_deletion",
    "definition_history_damaged_store_fails_closed",
    "definition_history_allocation_failure_returns_nothing",
    "definition_history_prefixes_over_the_largest_page",
    "definition_publication_records_audited_branch_starts",
    "definition_history_audit_upgrade_keeps_rows_and_fails_closed",
    "definition_history_reader_rollback_failure_returns_empty",
    "definition_history_reader_busy_close_retains_fences",
    "definition_publication_replay_rollback_failure_returns_empty",
    "definition_history_reader_teardown_matrix",
    "definition_history_reader_failures_end_cleanly",
    "definition_writes_failing_late_return_nothing",
)
COMMAND_TESTS = ("definition_public_catalog_lifecycle", "definition_public_history_projects_every_row",
                 "web_history_public_reads_one_granted_catalog", "web_history_projection_follows_the_principal_policy",
                 "web_history_grant_refuses_unsafe_roots")
PUBLIC = ("--public-contract", "--source-file", "demo=demo.json", "--source-file", "other=other.json")
ALL = ("--read", "--source", "--author", *PUBLIC)
# Stored codes. A patch is an edit.
OPERATIONS = {1: "edit", 2: "undo", 3: "redo", 4: "retention", 5: "seed", 6: "edit", 7: "restore", 8: "force"}
STAMP = r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"
FIELDS = "{ auditId workflowName versionId operation actor reason createdAt retained }"
NAVIGATION = "{ version { versionId revision } }"
PRIVATE_REASON = "private-label-9c1d"
UNSAFE_CATALOG = b"the GraphQL catalog is unsafe or overlaps another grant"
# More real events than the largest page.
PAGE_EVENTS = 1002
LIMITED = "query($l: Int) { workflowDefinitionHistory(workflowName: \"demo\", limit: $l) %s }" % FIELDS


def boundaries():
    run("deps-decision", ["python", "-B", edits.DEPS, "odin/definitionedit", "--forbid", "odin/catalog",
                          "--forbid", "odin/definitiongraphql", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-catalog", ["python", "-B", edits.DEPS, "odin/catalog", "--require", "odin/definitionedit",
                         "--forbid", "odin/definitiongraphql", "--forbid", "odin/cmd", "--forbid",
                         "vendor/odin-graphql"])
    run("deps-graphql", ["python", "-B", edits.DEPS, "odin/definitiongraphql", "--forbid", "odin/catalog",
                         "--forbid", "odin/cmd"])
    run("deps-replay", ["python", "-B", edits.DEPS, str(HERE / "replay"), "--require", "odin/definitionedit",
                        "--require", "odin/definitionretention", "--forbid", "odin/catalog", "--forbid", "odin/cmd"])


def unit(run=run, root=RUN, source=ROOT / CATALOG_TEST):
    declared = declared_tests([source])
    require(declared is not None and sorted(declared) == sorted(CATALOG_TESTS),
            "the catalog history tests are not the pinned ones")
    for mode in check_modes.select(("none", "speed")):
        for package, names, extra in SUITES:
            label = f"unit-{Path(package).name}-{mode}"
            test_build(run, f"build-{label}", package, root / label,
                       ["-vet", f"-o:{mode}", *edits.MEMORY, *extra])
            text, _ = test_run(run, label, root / label, names, len(names))
            require(one_summary(text, len(names)), f"{label} did not finish exactly {len(names)} tests")


SUITES = (("odin/catalog", tuple("catalog." + n for n in CATALOG_TESTS), ()),
          ("odin/cmd/noko", tuple("main." + n for n in COMMAND_TESTS), ("-vet-packages:main",)))


@fault_controls.rehearsal
def check_units():
    """The unit stage launches the pinned tests and refuses what it must, before
    anything is compiled."""
    modes = check_modes.select(("none", "speed"))
    labels = [f"unit-{Path(package).name}-{mode}" for mode in modes for package, _, _ in SUITES]
    controls = RUN / "controls-history"
    controls.mkdir()

    def scripted(**faults):
        return Verdicts(ScriptedTests(require, {}, **faults))

    expected = {(package, f"-o:{mode}"): [names] for mode in modes for package, names, _ in SUITES}
    unit_controls(require, lambda run: unit(run, controls), scripted, expected, test_launches, labels)

    clean = (ROOT / CATALOG_TEST).read_text()
    last = f"@(test)\n{CATALOG_TESTS[2]} ::"
    require(clean.count(last) == 1, "the damaged store test moved")
    changed = {
        "replaced": clean.replace(CATALOG_TESTS[2], "definition_history_substitute"),
        "duplicated": clean + f"\n@(test)\n{CATALOG_TESTS[2]} :: proc(t: ^testing.T) {{\n}}\n",
        "removed": clean.replace(last, f"{CATALOG_TESTS[2]} ::"),
        "added": clean + "\n@(test)\ndefinition_history_extra :: proc(t: ^testing.T) {\n}\n",
        "split": clean + "\n@(\n    test,\n)\ndefinition_history_split :: proc(t: ^testing.T) {\n}\n",
    }
    for what, text in changed.items():
        path = controls / f"{what}.odin"
        path.write_text(text)
        recorder = scripted()
        try:
            unit(recorder, controls, path)
        except SystemExit:
            require(not recorder.commands, f"a {what} catalog test ran a command")
        else:
            require(False, f"a {what} catalog test was accepted")
    # Declaration order and private helpers do not matter.
    path = controls / "reordered.odin"
    path.write_text('package catalog\n\n@(private = "file")\nhelper :: proc() {}\n\n'
                    + "".join(f"@(test)\n{name} :: proc(t: ^testing.T) {{\n}}\n" for name in reversed(CATALOG_TESTS)))
    recorder = scripted()
    unit(recorder, controls, path)
    require(test_launches(recorder.test_commands()) == expected, "a reordered catalog file changed the selection")


def model():
    faults = fault_controls.wanted("verify:definition-history", fault_controls.defines(
        "DEFINITION_MUTANT", ("cursor_membership",), "odin/definitionedit"))
    spec = str(HERE / "DefinitionHistory.qnt")
    main = "--main=definitionHistory"
    witnesses = ["retained_redo", "two_keys", "cleanup", "reset_and_remove", "refusal", "publications"]
    traces = RUN / "history-traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, main, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, main, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in witnesses]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    replay = RUN / "history-replay"
    run("replay-build", ["odin", "build", HERE / "replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *named])
    # Failure control. Cursor only membership loses the redo row after an undo.
    if faults:
        mutant = RUN / "history-replay-mutant"
        run("mutant-build", ["odin", "build", HERE / "replay", *check_modes.plain(), "-define:DEFINITION_MUTANT=cursor_membership",
                             f"-out:{mutant}"])
        out = run("mutant", [mutant, traces / "retained_redo_run.itf.json"], expect=(1,))
        require("step=3 field=retained" in out, "the membership mutant did not diverge on the retained redo row")


# -- processes --------------------------------------------------------------

def query(name, arguments="", fields=FIELDS):
    return 'query { workflowDefinitionHistory(workflowName: "%s"%s) %s }' % (name, arguments, fields)


def history(server, name, arguments=""):
    status, body = server.post(query(name, arguments))
    require(status == 200 and "errors" not in body, f"history {name} failed: {status} {body}")
    return body["data"]["workflowDefinitionHistory"]


def private_free(body):
    for private in (PRIVATE_REASON, edits.SENTINEL, "agent:ops", "definition_events"):
        require(private not in str(body), f"a refusal leaked {private}")


def refuse(server, text, message, variables=None):
    status, body = server.post(text, variables)
    errors = body.get("errors", [{}])
    require(not body.get("data") and len(errors) == 1 and errors[0].get("message") == message,
            f"wanted {message}: {status} {body}")
    private_free(body)


def mutate(server, field, name, version, revision, n, extra=""):
    text = ('mutation { %s(input: {workflowName: "%s", expectedVersionId: "%d", expectedRevision: %d, '
            'requestId: "%s"%s}) %s }' % (field, name, version, revision, edits.request_id(n), extra, NAVIGATION))
    status, body = server.post(text)
    require(status == 200 and "errors" not in body, f"{field} {name} failed: {status} {body}")
    moved = body["data"][field]["version"]
    return int(moved["versionId"]), moved["revision"]


def prompt(server, name, version, revision, n, text, reason):
    return mutate(server, "updateWorkflowDefinitionPrompt", name, version, revision, n,
                  f', nodeId: "n", field: "prompt", text: "{text}", reason: "{reason}"')


def restore(server, name, version, revision, n, target):
    """A restore to target and its exact retry publish one audited revision."""
    extra = f', versionId: "{target}", reason: "rollback"'
    moved = mutate(server, "restoreWorkflowDefinition", name, version, revision, n, extra)
    rows = history(server, name)
    newest = rows[0]
    require((newest["operation"], newest["versionId"], newest["actor"], newest["reason"])
            == ("restore", str(moved[0]), "graphql", "rollback") and newest["createdAt"] is not None,
            f"restore row {newest}")
    require(mutate(server, "restoreWorkflowDefinition", name, version, revision, n, extra) == moved,
            "restore retry")
    require(history(server, name) == rows, "a restore retry added an event")
    return moved, rows


def unretained(rows):
    """Every stored fact of a row. Membership changes when a later branch starts."""
    return [{k: v for k, v in row.items() if k != "retained"} for row in rows]


def stored(f, sql, parameters=()):
    con = sqlite3.connect((f.job / "store" / "catalog.sqlite").as_uri() + "?mode=ro", uri=True)
    rows = con.execute(sql, parameters).fetchall()
    con.close()
    return rows


def persisted(f, name, retained):
    """The stored facts, newest first, with the membership the scenario expects."""
    # Only layout five stores a time. Rows written before it keep null.
    timed = any(c[1] == "created_at" for c in stored(f, "PRAGMA table_info(definition_events)"))
    column = "e.created_at" if timed else "NULL"
    rows = stored(f, f"SELECT e.commit_id, e.version_seq, e.operation, e.actor, r.reason, {column} "
                     "FROM definition_events e JOIN receipts r ON r.commit_id = e.commit_id "
                     "WHERE e.id = ? ORDER BY e.commit_id DESC", (name,)) if has_events(f) else []
    require(len(rows) == len(retained), f"{name} has {len(rows)} stored events")
    for row in rows:
        require(row[5] is None or re.fullmatch(STAMP, row[5]), f"{name} stored the time {row[5]!r}")
    return [{"auditId": str(c), "workflowName": name, "versionId": str(v), "operation": OPERATIONS[o],
             "actor": a, "reason": r, "createdAt": t, "retained": kept}
            for (c, v, o, a, r, t), kept in zip(rows, retained)]


def has_events(f):
    return bool(stored(f, "SELECT 1 FROM sqlite_master WHERE name = 'definition_events'"))


def layout(f):
    return stored(f, "SELECT version FROM meta WHERE singleton = 1")[0][0]


def stamped(rows):
    return [r["createdAt"] is not None for r in rows]


def shape(rows):
    return [(int(r["versionId"]), r["operation"]) for r in rows]


def files(f):
    return sorted(p.name for p in (f.job / "store").iterdir())


def seeded(binary, stack, consumer=None):
    f = edits.Fixture(binary, consumer, stack)
    f.call("catalog", "init")
    for name, first in (("demo", edits.SENTINEL + " A"), ("other", "start")):
        source = f.job / "project" / f"{name}.json"
        source.write_bytes(edits.document(name, first))
        source.chmod(0o600)
    return f


def imported(server, name):
    status, body = server.post('mutation { importWorkflowDefinition(input: {workflowName: "%s"}) '
                               '{ outcome } }' % name)
    require(body.get("data", {}).get("importWorkflowDefinition", {}).get("outcome") == "seeded",
            f"import {name}: {status} {body}")


# -- the integrated public listener -----------------------------------------

def grant(f):
    return ("--graphql-public", "--graphql-catalog", f.job / "store", "--graphql-catalog-config", f.job / "config")


@contextlib.contextmanager
def public(f, binary):
    """One `noko serve` with the catalog grant. It must end cleanly and silently."""
    world = web.World(edits.SCRATCH, binary, "public")
    with web.Server(world, *grant(f)) as server:
        yield server
        server.stop()


def public_history(server, name):
    body = server.query(query(name))
    require("errors" not in body, f"public history {name} failed: {body}")
    return body["data"]["workflowDefinitionHistory"]


def public_refuses(server, text, message, variables=None):
    body = server.query(text, variables)
    wanted = {"data": None, "errors": [{"message": message, "extensions": {"code": "RESOLVER"}}]}
    require(body == wanted, f"public wanted {message}: {body}")
    private_free(body)


def public_journey(f, binary, demo, other):
    """The same facts over POST /graphql of the composed server."""
    state, listing = f.state(), files(f)
    with public(f, binary) as server:
        require(public_history(server, "demo") == demo and public_history(server, "other") == other,
                "the public listener differs")
        require(public_history(server, "ghost") == [], "an absent workflow has public history")
        body = server.query('{ webProbe { port instanceStore } workflowDefinitionHistory(workflowName: "demo") %s }'
                            % FIELDS)
        require(body == {"data": {"webProbe": {"port": server.port, "instanceStore": False},
                                  "workflowDefinitionHistory": demo}}, f"combined query: {body}")
        body = server.query('query($n: String!, $l: Int) { h: workflowDefinitionHistory(workflowName: $n, limit: $l) '
                            '{ ...R id: auditId } } fragment R on DefinitionAuditRecord { v: versionId }',
                            {"n": "demo", "l": 2})
        require(body.get("data", {}).get("h") == [{"v": r["versionId"], "id": r["auditId"]} for r in demo[:2]],
                f"public aliases and fragments: {body}")
        for variables, count in (({}, len(demo)), ({"l": None}, len(demo)), ({"l": 0}, 0), ({"l": 1}, 1),
                                 ({"l": 1000}, len(demo))):
            body = server.query(LIMITED, variables)
            require(body.get("data", {}).get("workflowDefinitionHistory") == demo[:count],
                    f"public limit {variables}: {body}")
        for bad in (-1, 1001):
            public_refuses(server, LIMITED, "invalid_limit", {"l": bad})
        for selector in (', nodeId: ""', ', nodeId: "n"', ', storeScope: ""', ', storeScope: "x"'):
            public_refuses(server, query("demo", selector), "definition_unavailable")
        public_refuses(server, query("bad name"), "workflow_not_found")
        # The history grant adds no mutation.
        web.no_data(server.query('mutation { undoWorkflowDefinition(input: {workflowName: "demo", '
                                 'expectedVersionId: "1", expectedRevision: 1, requestId: "%s"}) %s }'
                                 % (edits.request_id(9000), NAVIGATION)))
        lines = [*server.headers(bearer=False), "Authorization: Bearer " + secrets.token_hex(32)]
        status, _, payload = server.post(json.dumps({"query": query("demo")}).encode(), lines=lines)
        require(status != 200 and b'"data"' not in payload, f"public bad bearer {status}")
    require(f.state() == state and files(f) == listing, "a public read changed the store")


def public_grants(f, binary):
    """Without the grant there is no field. An unsafe grant never listens."""
    world = web.World(edits.SCRATCH, binary, "grants")
    with web.Server(world, "--graphql-public") as server:
        web.no_data(server.query(query("demo")))
        server.stop()
    store, config = f.job / "store", f.job / "config"
    runs = web.private_dir(config / "runs")
    for extra in (("--store", store, "--scope", "user"), ("--profile-dir", config), ("--graphql-runs", runs)):
        done = world.run("serve", "--port", "0", *grant(f), *extra)
        require(done.returncode == 1 and not done.stdout and UNSAFE_CATALOG in done.stderr,
                f"overlap {extra[0]}: {done.returncode} {done.stderr!r}")
    runs.rmdir()
    for arguments in (("--graphql-public", "--graphql-catalog", store),
                      ("--graphql-public", "--graphql-catalog-config", config),
                      ("--graphql-catalog", store, "--graphql-catalog-config", config)):
        done = world.run("serve", "--port", "0", *arguments)
        require(done.returncode == 2 and not done.stdout, f"usage {arguments[0]}: {done.returncode} {done.stderr!r}")


def read_legacy(f, binary, version, retained):
    """One old layout reads the same on both listeners and stays unchanged."""
    require(layout(f) == version, f"the store is not layout {version}")
    demo = persisted(f, "demo", retained)
    require(not any(stamped(demo)), f"a layout {version} row has a time")
    state, listing = f.state(), files(f)
    with edits.Listener(f, "--read", "--public-contract") as server:
        require(history(server, "demo") == demo, f"layout {version} history differs")
    require(f.state() == state and files(f) == listing, f"a read changed the layout {version} store")
    public_journey(f, binary, demo, [])
    return demo


def imported_by_cli(binary, consumer, stack):
    f = seeded(binary, stack, consumer)
    for name, first in (("demo", "a"), ("other", "start")):
        f.import_workflow(name, edits.document(name, first))
    return f


def legacy(binary, consumer, stack):
    """Stores from before layout five read the same on both listeners, then upgrade."""
    f = imported_by_cli(binary, consumer, stack)

    # A base store, then the first definition edits, then retention.
    require(read_legacy(f, binary, 1, []) == [], "a base store has history")
    f.edit("update-prompt", "demo", 1, 1, 1, "--node", "n", "--text", "B")
    f.edit("update-prompt", "demo", 2, 2, 2, "--node", "n", "--text", "C")
    require(shape(read_legacy(f, binary, 1, [True, True])) == [(3, "edit"), (2, "edit")], "layout one rows")
    f.call("definition", "prune", "demo", "--keep", "0", "--expected-version", "3", "--expected-revision", "3",
           "--yes", "--request-id", edits.request_id(3))
    old = read_legacy(f, binary, 4, [True, True, False])
    require(shape(old) == [(3, "retention"), (3, "edit"), (2, "edit")], f"layout four rows {old}")

    # A prompt edit is an ordinary definition edit. It keeps the old layout.
    with edits.Listener(f, *ALL) as server:
        require(prompt(server, "demo", 3, 4, 4, "D", "before upgrade") == (5, 5), "layout four edit")
    # The new branch keeps version three, so the earlier rows do not change.
    edited = read_legacy(f, binary, 4, [True, True, True, False])
    require(edited[1:] == old, "the edit changed earlier rows")

    # The first audited publication upgrades and keeps every earlier fact.
    with edits.Listener(f, *ALL) as server:
        moved, upgraded = restore(server, "demo", 5, 5, 5, 3)
        require(moved == (6, 6), f"upgrading restore {moved}")
    require(layout(f) == 5, "an audited publication did not upgrade the store")
    require(upgraded == persisted(f, "demo", [True] + [False] * 4), f"upgraded rows {upgraded}")
    require(stamped(upgraded) == [True] + [False] * 4 and unretained(upgraded[1:]) == unretained(edited),
            "the upgrade changed earlier rows")
    public_journey(f, binary, upgraded, [])


def joint(binary, consumer, stack):
    """A layout three store holds definition events and an activation toggle."""
    f = imported_by_cli(binary, consumer, stack)
    f.edit("update-prompt", "demo", 1, 1, 1, "--node", "n", "--text", "B")
    f.call("deactivate", "other")
    old = read_legacy(f, binary, 3, [True])
    require(shape(old) == [(2, "edit")], f"layout three rows {old}")
    with edits.Listener(f, *ALL) as server:
        moved, upgraded = restore(server, "demo", 2, 2, 2, 1)
        require(moved == (3, 3), f"layout three restore {moved}")
    require(layout(f) == 5, "an audited publication did not upgrade the joint store")
    require(upgraded == persisted(f, "demo", [True, False]), f"upgraded joint rows {upgraded}")
    require(stamped(upgraded) == [True, False] and unretained(upgraded[1:]) == unretained(old),
            "the joint upgrade changed earlier rows")

    # A patch update starts a new branch and records its own stored operation.
    patch = json.dumps([{"op": "replace", "path": "/nodes/0/text", "value": "patched"}])
    with edits.Listener(f, *ALL) as server:
        moved = mutate(server, "updateWorkflowDefinition", "demo", 3, 3, 3,
                       f', reason: "patched", patchJson: {json.dumps(patch)}')
        require(moved == (4, 4), f"patch update {moved}")
        patched = history(server, "demo")
    require(patched == persisted(f, "demo", [True, False, False]), f"patched rows {patched}")
    require((patched[0]["operation"], patched[0]["reason"]) == ("edit", "patched")
            and patched[0]["createdAt"] is not None and unretained(patched[1:]) == unretained(upgraded),
            f"patch row {patched[0]}")
    require(stored(f, "SELECT operation FROM definition_events WHERE id = 'demo' ORDER BY commit_id DESC")[0][0] == 6,
            "a patch update was not stored as a patch")
    public_journey(f, binary, patched, [])


# -- the dedicated listener -------------------------------------------------

def scenario(binary, stack):
    f = seeded(binary, stack)
    with edits.Listener(f, *ALL) as server:
        for name in ("demo", "other", "ghost"):
            require(history(server, name) == [], f"{name} has history before any import")
        for name in ("demo", "other"):
            imported(server, name)
            seed = history(server, name)
            require(shape(seed) == [(1, "seed")] and seed == persisted(f, name, [True]), f"{name} seed {seed}")
            require(seed[0]["actor"] == "graphql" and seed[0]["reason"] == "definition mutation", f"labels {seed}")
        require(prompt(server, "demo", 1, 1, 1, "B", PRIVATE_REASON) == (2, 2), "demo B")
        require(prompt(server, "other", 1, 1, 2, "X", "other one") == (2, 2), "other X")
        require(prompt(server, "demo", 2, 2, 3, "C", "demo two") == (3, 3), "demo C")
        f.edit("undo", "other", 2, 2, 4, "--actor", "ops", "--actor-kind", "agent", "--reason", "other two")
        require(mutate(server, "undoWorkflowDefinition", "demo", 3, 3, 5) == (2, 4), "demo undo")
        require(mutate(server, "redoWorkflowDefinition", "demo", 2, 4, 6) == (3, 5), "demo redo")
        demo, other = history(server, "demo"), history(server, "other")
        require(shape(demo) == [(3, "redo"), (2, "undo"), (3, "edit"), (2, "edit"), (1, "seed")], f"demo {demo}")
        require(shape(other) == [(1, "undo"), (2, "edit"), (1, "seed")], f"other {other}")
        require(demo == persisted(f, "demo", [True] * 5), f"demo differs from the store {demo}")
        require(other == persisted(f, "other", [True] * 3), f"other differs from the store {other}")
        require(all(stamped(demo)) and all(stamped(other)), "a new row has no time")
        require(other[0]["actor"] == "agent:ops" and other[0]["reason"] == "other two", "labels were not preserved")
        require(prompt(server, "demo", 1, 1, 1, "B", PRIVATE_REASON) == (2, 2), "exact retry")
        require(history(server, "demo") == demo, "an exact retry added an event")

    # A new process reads the same facts and changes nothing.
    state, listing = f.state(), files(f)
    with edits.Listener(f, "--read", "--public-contract") as server:
        require(history(server, "demo") == demo and history(server, "other") == other, "reopen changed history")
        for variables, count in (({}, 5), ({"l": None}, 5), ({"l": 0}, 0), ({"l": 1}, 1), ({"l": 100}, 5),
                                 ({"l": 1000}, 5)):
            status, body = server.post(LIMITED, variables)
            require(body.get("data", {}).get("workflowDefinitionHistory") == demo[:count],
                    f"limit {variables}: {status} {body}")
        for bad in (-1, 1001):
            refuse(server, LIMITED, "invalid_limit", {"l": bad})
        for bad in ("1", 2147483648):
            status, body = server.post(LIMITED, {"l": bad})
            require(body.get("errors") and not body.get("data"), f"limit {bad!r} was admitted")
        status, body = server.post('query($n: String!) { h: workflowDefinitionHistory(workflowName: $n, '
                                   'nodeId: null, storeScope: null) { ...R id: auditId } } '
                                   'fragment R on DefinitionAuditRecord { v: versionId }', {"n": "demo"})
        require(body.get("data", {}).get("h") == [{"v": r["versionId"], "id": r["auditId"]} for r in demo],
                f"aliases and fragments: {status} {body}")
        for selector in (', nodeId: ""', ', nodeId: "n"', ', storeScope: ""', ', storeScope: "x"'):
            refuse(server, query("demo", selector), "definition_unavailable")
        refuse(server, query("bad name"), "workflow_not_found")
        require(history(server, "ghost") == [], "an absent workflow has history")
        status, body = server.post(query("demo"), token=secrets.token_hex(32))
        require(status != 200 and not body.get("data"), f"bad bearer {status}")
    require(f.state() == state and files(f) == listing, "a read changed the store")
    public_journey(f, binary, demo, other)
    public_grants(f, binary)

    # Cleanup, then an ordinary publication that starts a new branch.
    f.call("definition", "purge-history", "demo", "--expected-version", "3", "--expected-revision", "5", "--yes",
           "--request-id", edits.request_id(7))
    with edits.Listener(f, *ALL) as server:
        cleaned = history(server, "demo")
        require(shape(cleaned) == [(3, "retention"), *shape(demo)], f"cleanup {cleaned}")
        require(cleaned == persisted(f, "demo", [True, True, False, True, False, True]),
                f"cleanup membership {cleaned}")
        status, body = server.post('mutation { importWorkflowDefinition(input: {workflowName: "demo", force: true, '
                                   'expectedVersionId: "3", expectedRevision: 6, reason: "reset"}) { outcome } }')
        require(body.get("data", {}).get("importWorkflowDefinition", {}).get("outcome") == "forceUpdated",
                f"reset: {status} {body}")
        reset = history(server, "demo")
        require(reset == persisted(f, "demo", [True] + [False] * 6), f"reset membership {reset}")
        require(shape(reset[:1]) == [(7, "force")] and reset[0]["reason"] == "reset", f"force row {reset[0]}")
        require(history(server, "other") == other, "the other workflow changed")

    broken(f, binary, reset)


def broken(f, binary, healthy):
    """Each damage is applied while no process runs, to an otherwise healthy store."""
    database = f.job / "store" / "catalog.sqlite"
    original = database.read_bytes()
    event = "id = 'demo' AND seq = 2"
    damages = ("DELETE FROM receipt_items WHERE id = 'demo' AND seq = 1",
               f"UPDATE definition_events SET id = 'ghost' WHERE {event}",
               f"UPDATE definition_events SET actor = char(1) WHERE {event}",
               f"UPDATE definition_events SET prior_seq = 9 WHERE {event}",
               f"DELETE FROM content WHERE {event}",
               f"UPDATE definition_events SET created_at = '2026-13-01T00:00:00Z' WHERE {event}",
               "UPDATE definition_events SET prior_seq = 9 WHERE id = 'demo' AND seq = 7")
    for damage in damages:
        with edits.Listener(f, "--read", "--public-contract") as server:
            require(history(server, "demo") == healthy, f"the store was not healthy before {damage}")
        with public(f, binary) as server:
            require(public_history(server, "demo") == healthy, f"not publicly healthy before {damage}")
        con = sqlite3.connect(database)
        with con:
            require(con.execute(damage).rowcount == 1, f"damage changed another number of rows: {damage}")
        con.close()
        with edits.Listener(f, "--read", "--public-contract") as server:
            refuse(server, query("demo"), "definition_unavailable")
            refuse(server, query("demo", ", limit: 0"), "definition_unavailable")
        with public(f, binary) as server:
            public_refuses(server, query("demo"), "definition_unavailable")
            public_refuses(server, query("demo", ", limit: 0"), "definition_unavailable")
        database.write_bytes(original)
    # A store that cannot be opened is never an empty history.
    with edits.Listener(f, "--read", "--public-contract") as server:
        require(history(server, "demo") == healthy, "the restored store differs")
        moved = database.with_name("catalog.moved")
        database.rename(moved)
        try:
            refuse(server, query("demo"), "definition_unavailable")
        finally:
            moved.rename(database)
    with public(f, binary) as server:
        require(public_history(server, "demo") == healthy, "the restored store differs publicly")
        database.rename(moved)
        try:
            public_refuses(server, query("demo"), "definition_unavailable")
        finally:
            moved.rename(database)


def branches_and_removal(binary, stack):
    """Redo branch replacement, prune and deletion, each read back over HTTP."""
    f = seeded(binary, stack)
    with edits.Listener(f, *ALL) as server:
        imported(server, "demo")
        imported(server, "other")
        require(prompt(server, "demo", 1, 1, 1, "B", "one") == (2, 2), "branch B")
        require(prompt(server, "demo", 2, 2, 2, "C", "two") == (3, 3), "branch C")
        require(mutate(server, "undoWorkflowDefinition", "demo", 3, 3, 3) == (2, 4), "branch undo")
        require(prompt(server, "demo", 2, 4, 4, "D", "three") == (5, 5), "branch D")
        replaced = history(server, "demo")
        require(shape(replaced) == [(5, "edit"), (2, "undo"), (3, "edit"), (2, "edit"), (1, "seed")],
                f"replaced {replaced}")
        require(replaced == persisted(f, "demo", [True, True, False, True, True]), f"replaced membership {replaced}")

    f.call("definition", "prune", "demo", "--keep", "0", "--expected-version", "5", "--expected-revision", "5",
           "--yes", "--request-id", edits.request_id(5))
    written = json.loads(f.edit("update-prompt", "other", 1, 1, 6, "--node", "n", "--text", "kept"))
    authority = written["snapshot"].split("/")[0]
    with edits.Listener(f, "--read", "--public-contract") as server:
        pruned, other = history(server, "demo"), history(server, "other")
        require(shape(pruned) == [(5, "retention"), *shape(replaced)], f"prune {pruned}")
        require(pruned == persisted(f, "demo", [True, True, False, False, False, True]), f"prune membership {pruned}")
        require(other == persisted(f, "other", [True] * 2) and other[0]["actor"] == "cli", f"other {other}")

    f.call("catalog", "delete", "demo", "--expected", f"{authority}/demo/6", "--request", edits.request_id(7),
           "--reason", "retire")
    with edits.Listener(f, "--read", "--public-contract") as server:
        deleted = history(server, "demo")
        require(deleted == persisted(f, "demo", [False] * 6), f"deleted membership {deleted}")
        require(history(server, "other") == other, "deletion changed the other workflow")
    with public(f, binary) as server:
        require(public_history(server, "demo") == deleted, "public deletion membership differs")


def large_pages(binary, stack):
    """Exact ordered prefixes of more real events than one page holds.

    The listener ends after a bounded number of requests, so the CLI writes.
    """
    f = seeded(binary, stack)
    with edits.Listener(f, *ALL) as server:
        imported(server, "demo")
    f.edit("update-prompt", "demo", 1, 1, 1000, "--node", "n", "--text", "B")
    for moved in range(1, PAGE_EVENTS):
        verb, version = ("undo", 2) if moved % 2 else ("redo", 1)
        f.edit(verb, "demo", version, moved + 1, 1000 + moved)
    rows = persisted(f, "demo", [True] * (PAGE_EVENTS + 1))
    require(shape(rows[:2]) == [(1, "undo"), (2, "redo")] and shape(rows[-2:]) == [(2, "edit"), (1, "seed")],
            "the stored events are not the written ones")
    with edits.Listener(f, "--read", "--public-contract") as server:
        for variables, count in (({}, 100), ({"l": None}, 100), ({"l": 0}, 0), ({"l": 1}, 1), ({"l": 100}, 100),
                                 ({"l": 1000}, 1000)):
            status, body = server.post(LIMITED, variables)
            require(body.get("data", {}).get("workflowDefinitionHistory") == rows[:count],
                    f"large page {variables}: {status} {body.get('errors')}")
    with public(f, binary) as server:
        for variables, count in (({}, 100), ({"l": 1000}, 1000)):
            body = server.query(LIMITED, variables)
            require(body.get("data", {}).get("workflowDefinitionHistory") == rows[:count],
                    f"public large page {variables}: {body.get('errors')}")


def processes():
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = RUN / f"noko-history-{mode}"
        run(f"build-history-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                      "-vet-packages:main,definitionapi,definitionedit,definitiongraphql", *flags,
                                      f"-out:{binary}"])
        consumer = RUN / f"history-consumer-{mode}"
        run(f"build-history-consumer-{mode}", ["odin", "build", "tests/definition_edits/consumer", "-vet", *flags,
                                               f"-out:{consumer}"])
        with contextlib.ExitStack() as stack:
            scenario(str(binary), stack)
            branches_and_removal(str(binary), stack)
            large_pages(str(binary), stack)
            legacy(str(binary), str(consumer), stack)
            joint(str(binary), str(consumer), stack)
        print(f"history process scenario {mode}: ok", flush=True)


def main():
    os.chdir(ROOT)
    check_units()
    boundaries()
    edits.lean(str(HERE / "History.lean"), "DefinitionHistory", 7)
    unit()
    model()
    processes()
    print(f"definition history gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
