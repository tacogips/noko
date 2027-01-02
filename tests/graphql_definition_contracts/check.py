#!/usr/bin/env python3
"""Gate for the public GraphQL workflow definition contract.

Run by `mise run verify:graphql-definition-contracts`. The process helpers come
from the definition edits gate, so both gates drive the listener the same way.
All children are foreground or owned and reaped. Loopback only, synthetic data.
"""
import http.client
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import subprocess
import threading
from contextlib import ExitStack
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = Path("tests/graphql_definition_contracts")
_spec = importlib.util.spec_from_file_location("definition_edits_gate", ROOT / "tests/definition_edits/check.py")
edits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edits)

require, run, RUN, SCRATCH = edits.require, edits.run, edits.RUN, edits.SCRATCH
PUBLIC = ("--public-contract", "--source-file", "demo=demo.json")
ALL = ("--read", "--source", "--author", *PUBLIC)
VERSION = "{ versionId revision documentJson }"
NAVIGATION = "{ version " + VERSION + " }"


def boundaries():
    run("deps-contract", ["python", "-B", edits.DEPS, "odin/definitiongraphql", "--require", "vendor/odin-graphql",
                          "--forbid", "odin/catalog", "--forbid", "odin/cmd", "--forbid", "odin/definitionapi"])
    run("deps-memory", ["python", "-B", edits.DEPS, "odin/definitiongraphql/memoryhost", "--require",
                        "odin/definitiongraphql", "--require", "odin/definitionedit", "--require",
                        "odin/definitionretention", "--forbid", "odin/catalog", "--forbid", "odin/cmd"])
    run("deps-host", ["python", "-B", edits.DEPS, "odin/cmd/noko", "--require", "odin/definitiongraphql",
                      "--require", "odin/definitionapi"])
    run("deps-replay", ["python", "-B", edits.DEPS, str(HERE / "replay"), "--require", "odin/definitiongraphql",
                        "--forbid", "odin/catalog", "--forbid", "odin/cmd"])


def declared(paths):
    pattern = re.compile(r"^@\(test\)\s*\n(\w+)\s*::\s*proc", re.M)
    return [name for path in paths for name in pattern.findall((ROOT / path).read_text())]


def unit():
    command = ["odin/cmd/noko/definition_serve_darwin_test.odin", "odin/cmd/noko/definition_mutations_darwin_test.odin"]
    suites = (("odin/definitiongraphql", ["odin/definitiongraphql/pure_test.odin"], 5, []),
              ("odin/definitiongraphql/memoryhost", ["odin/definitiongraphql/memoryhost/contract_test.odin"], 12, []),
              ("odin/cmd/noko", command, 4,
               ["-vet-packages:main", "-define:ODIN_TEST_NAMES=" + ",".join("main." + n for n in declared(command))]))
    for mode in check_modes.select(("none", "speed")):
        for package, files, count, extra in suites:
            require(len(declared(files)) == count, f"{package} declares another number of tests")
            label = f"unit-{Path(package).name}-{mode}"
            out = run(label, ["odin", "test", package, "-vet", f"-o:{mode}", *edits.MEMORY, *extra,
                              f"-out:{RUN}/{label}"])
            require(re.search(rf"Finished {count} tests?\b", out) and "All tests were successful" in out,
                    f"{label} did not finish exactly {count} tests")


def model():
    faults = fault_controls.wanted("verify:graphql-definition-contracts", fault_controls.defines(
        "DEFINITION_MUTANT", ("missing_revision_check",), "odin/definitionedit"))
    spec = str(HERE / "Publication.qnt")
    witnesses = ["both_directions", "stale_aba", "exact_retry", "revocation", "retention", "full_history"]
    traces = RUN / "public-traces"
    traces.mkdir()
    run("public-quint-check", [".raven/raven", "quint", "check", spec])
    run("public-quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                                   "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("public-quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=10",
                                   "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in witnesses]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    replay = RUN / "public-replay"
    run("public-replay-build", ["odin", "build", HERE / "replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("public-replay", [replay, *named])
    # Failure control. Without the revision check a stale ABA request publishes.
    if faults:
        mutant = RUN / "public-replay-mutant"
        run("public-mutant-build", ["odin", "build", HERE / "replay", *check_modes.plain(), "-define:DEFINITION_MUTANT=missing_revision_check",
                                    f"-out:{mutant}"])
        out = run("public-mutant", [mutant, traces / "stale_aba_run.itf.json"], expect=(1,))
        require("step=3 field=status" in out, "the revision mutant did not diverge on the stale request")


# -- processes --------------------------------------------------------------

def post(server, query, variables=None):
    status, body = server.post(query, variables)
    require(edits.SENTINEL not in json.dumps(body.get("errors", [])), "an error echoed document text")
    return status, body


def data(server, query, field, variables=None):
    status, body = post(server, query, variables)
    require(status == 200 and "errors" not in body, f"{field} failed: {status} {body}")
    return body["data"][field]


def refuse(server, query, message):
    status, body = post(server, query)
    require(not body.get("data") and body.get("errors", [{}])[0].get("message") == message,
            f"wanted {message}: {status} {body}")


def mutation(field, arguments, selection):
    return "mutation { %s(input: {%s}) %s }" % (field, arguments, selection)


def fences(version, revision, request=None):
    text = f'workflowName: "demo", expectedVersionId: "{version}", expectedRevision: {revision}'
    return text + (f', requestId: "{edits.request_id(request)}"' if request else "")


def patch(operations):
    return ", patchJson: " + json.dumps(json.dumps(operations))


def prompt(version, revision, request, text):
    return mutation("updateWorkflowDefinitionPrompt",
                    fences(version, revision, request) + f', nodeId: "n", field: "prompt", text: "{text}"', NAVIGATION)


def move(field, version, revision, extra=""):
    return mutation(field, fences(version, revision) + extra, NAVIGATION)


def at(payload, version, revision):
    v = payload["version"]
    require((v["versionId"], v["revision"]) == (str(version), revision), f"wanted {version}/{revision}: {v}")
    return json.loads(v["documentJson"])


def head(server):
    return data(server, 'query($n: String!) { workflowDefinition(workflowName: $n) %s }' % VERSION,
                "workflowDefinition", {"n": "demo"})


IMPORT = mutation("importWorkflowDefinition", 'workflowName: "demo"',
                  "{ outcome version %s diff { path op } }" % VERSION)
READ_ONLY_EXPORT = mutation("exportWorkflowDefinition", 'workflowName: "demo"',
                            "{ files { path content } wroteToSource }")
WRITE_EXPORT = mutation("exportWorkflowDefinition", 'workflowName: "demo", writeToSource: true',
                        "{ files { content } wroteToSource }")
HISTORY = 'query { workflowDefinitionHistory(workflowName: "demo") { auditId } }'


def operation_selection(server):
    prior = data(server, HISTORY, "workflowDefinitionHistory")
    a = "query A($n: String!) { picked: workflowDefinition(workflowName: $n) { revision } }"
    b = ' query B { workflowDefinition(workflowName: "other") { revision } }'
    for query, name in ((a, "A"), (a + b, "A"), (a, "Wrong")):
        connection = http.client.HTTPConnection("127.0.0.1", server.port, timeout=30)
        try:
            payload = json.dumps({"query": query, "operationName": name, "variables": {"n": "demo"}}).encode()
            connection.request("POST", "/graphql", payload,
                               {"Content-Type": "application/json", "Authorization": "Bearer " + server.token})
            response = connection.getresponse()
            status, raw = response.status, response.read()
        finally:
            connection.close()
        body = json.loads(raw)
        if query == a and name == "A":
            require(status == 200 and raw == b'{"data":{"picked":{"revision":1}}}', f"selected operation: {status} {body}")
        else:
            require(status == 200 and "data" not in body and body.get("errors"),
                    f"operation should be rejected: {status} {body}")
            if query == a + b:
                require(body["errors"][0].get("extensions") == {"code": "RESOURCE_LIMIT", "limit": "root_fields"},
                        f"two operations did not exceed root_fields: {body}")
    require(data(server, HISTORY, "workflowDefinitionHistory") == prior, "operation selection changed history")


def scenario(binary, stack):
    f = edits.Fixture(binary, None, stack)
    f.call("catalog", "init")
    original = edits.document("demo", edits.SENTINEL + " first")
    source = f.job / "project" / "demo.json"
    source.write_bytes(original)
    source.chmod(0o600)

    with edits.Listener(f, *ALL) as server:
        require(head(server) is None, "an absent definition is not null")
        seeded = data(server, IMPORT, "importWorkflowDefinition")
        require(seeded["outcome"] == "seeded" and seeded["diff"] == [], f"seed {seeded}")
        require(at(seeded, 1, 1) == json.loads(original), "seeded document differs")
        operation_selection(server)
        require(data(server, IMPORT, "importWorkflowDefinition")["outcome"] == "unchanged", "not unchanged")
        written = data(server, prompt(1, 1, 1, "second"), "updateWorkflowDefinitionPrompt")
        at(written, 2, 2)
        require(data(server, prompt(1, 1, 1, "second"), "updateWorkflowDefinitionPrompt") == written, "retry moved")
        refuse(server, prompt(1, 1, 1, "changed"), "definition_conflict_or_invalid")
        old = data(server, 'query { workflowDefinition(workflowName: "demo", versionId: "1") %s }' % VERSION,
                   "workflowDefinition")
        require((old["versionId"], old["revision"]) == ("1", 2), f"explicit version {old}")
        at(data(server, move("undoWorkflowDefinition", 2, 2), "undoWorkflowDefinition"), 1, 3)
        refuse(server, move("undoWorkflowDefinition", 2, 2), "definition_conflict_or_invalid")

    # Reopen in a new process.
    with edits.Listener(f, *ALL) as server:
        require(head(server)["revision"] == 3, "reopen lost the head")
        at(data(server, move("redoWorkflowDefinition", 1, 3), "redoWorkflowDefinition"), 2, 4)
        at(data(server, move("restoreWorkflowDefinition", 2, 4, ', versionId: "1"'), "restoreWorkflowDefinition"), 5, 5)
        extra = {"id": "k", "kind": "literal", "text": "extra"}
        operations = [{"op": "test", "path": "/nodes/0/text", "value": edits.SENTINEL + " first"},
                      {"op": "replace", "path": "/nodes/0/text", "value": "patched"},
                      {"op": "add", "path": "/nodes/-", "value": extra},
                      {"op": "remove", "path": "/nodes/2"}]
        update = mutation("updateWorkflowDefinition", fences(5, 5, 2) + patch(operations), NAVIGATION)
        patched = data(server, update, "updateWorkflowDefinition")
        require(at(patched, 6, 6)["nodes"][0]["text"] == "patched", "patch not applied")
        require(data(server, update, "updateWorkflowDefinition") == patched, "patch retry moved")

    with edits.Listener(f, *ALL) as server:
        require(at({"version": head(server)}, 6, 6)["nodes"][0]["text"] == "patched", "patch lost on reopen")
        durable, bytes_before = f.state(), source.read_bytes()
        require(data(server, HISTORY, "workflowDefinitionHistory"), "a healthy history is empty")
        update = lambda v, r, ops: mutation("updateWorkflowDefinition", fences(v, r) + ops, NAVIGATION)
        same = [{"op": "replace", "path": "/nodes/0/text", "value": "patched"}]
        other = [{"op": "replace", "path": "/nodes/0/text", "value": "other"}]
        for query, message in (
                (update(6, 6, patch([{"op": "test", "path": "/nodes/0/text", "value": "no"}])),
                 "definition_conflict_or_invalid"),
                (update(6, 6, patch(same)), "definition_conflict_or_invalid"),
                (update(6, 6, ', patchJson: "{}"'), "invalid_patch"),
                (update(5, 5, patch(other)), "definition_conflict_or_invalid"),
                (update(5, 6, patch(other)), "definition_conflict_or_invalid"),
                (move("undoWorkflowDefinition", 6, 6), "definition_conflict_or_invalid"),
                (move("undoWorkflowDefinition", 6, 2147483647), "revision_out_of_range"),
                ('query { workflowDefinition(workflowName: "demo", versionId: "99") { versionId } }',
                 "definition_unavailable"),
                ('query { workflowDefinitionHistory(workflowName: "demo", limit: 1001) { auditId } }', "invalid_limit"),
                ('query { workflowDefinitionHistory(workflowName: "demo", storeScope: "x") { auditId } }',
                 "definition_unavailable"),
                (mutation("importWorkflowDefinition", 'workflowName: "demo", historyRetention: -1', "{ outcome }"),
                 "invalid_retention"),
                (mutation("importWorkflowDefinition", 'workflowName: "demo", historyRetention: 0', "{ outcome }"),
                 "definition_unavailable"),
                (WRITE_EXPORT, "definition_unavailable")):
            refuse(server, query, message)
        require(f.state() == durable and source.read_bytes() == bytes_before, "a refusal changed durable data")

        for query in ('fromVersionId: "5", toVersionId: "6"', "againstFile: true"):
            rows = data(server, 'query { workflowDefinitionDiff(workflowName: "demo", %s) { path op before after } }'
                        % query, "workflowDefinitionDiff")
            require([(r["path"], r["op"]) for r in rows] == [("/nodes", "replace")], f"diff {query} {rows}")
        exported = data(server, READ_ONLY_EXPORT, "exportWorkflowDefinition")
        require(exported["wroteToSource"] is False and [x["path"] for x in exported["files"]] == ["workflow.json"],
                f"export {exported}")
        differs = data(server, IMPORT, "importWorkflowDefinition")
        require(differs["outcome"] == "differs" and differs["diff"] == [{"path": "/nodes", "op": "replace"}],
                f"differs {differs}")
        require(f.state() == durable and source.read_bytes() == bytes_before, "a read changed durable data")
        forced = data(server, mutation("importWorkflowDefinition", fences(6, 6) + ', force: true, reason: "force"',
                                       "{ outcome version %s }" % VERSION), "importWorkflowDefinition")
        require(forced["outcome"] == "forceUpdated" and at(forced, 7, 7) == json.loads(original), f"force {forced}")

        # Two writers at one fence. Exactly one may publish.
        replies = [None, None]

        def writer(index):
            replies[index] = server.post(prompt(7, 7, 10 + index, f"writer {index}"))

        threads = [threading.Thread(target=writer, args=(i,)) for i in range(2)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=60)
        require(sorted("errors" in reply[1] for reply in replies) == [False, True], f"race {replies}")
        require(head(server)["revision"] == 8, "the race moved twice")

    with edits.Listener(f, *ALL, "--allow-source-export") as server:
        written = data(server, WRITE_EXPORT, "exportWorkflowDefinition")
        require(written["wroteToSource"] is True and source.read_text() == written["files"][0]["content"],
                "export readback differs")
        require(sorted(p.name for p in source.parent.iterdir()) == ["demo.json"], "export left a staging file")

    durable, bytes_before = f.state(), source.read_bytes()
    with edits.Listener(f, *ALL) as server:
        status, body = server.post(prompt(8, 8, 20, "intruder"), token=secrets.token_hex(32))
        require(status != 200 and not body.get("data"), f"bad bearer {status}")
    with edits.Listener(f, "--read", *PUBLIC) as server:
        refuse(server, prompt(8, 8, 21, "reader"), "scope_insufficient")
        refuse(server, 'query { workflowDefinition(workflowName: "demo") { documentJson } }', "scope_insufficient")
        refuse(server, IMPORT, "scope_insufficient")
    with edits.Listener(f, "--read", "--author", *PUBLIC) as server:
        refuse(server, prompt(8, 8, 22, "author"), "scope_insufficient")
        refuse(server, 'mutation { undoWorkflowDefinition(input: {%s}) { version { ...F } } } '
                       'fragment F on WorkflowDefinitionVersion { d: documentJson }' % fences(8, 8),
               "scope_insufficient")
    with edits.Listener(f, "--source", "--author", "--read", "--public-contract") as server:
        refuse(server, IMPORT, "definition_unavailable")
    require(f.state() == durable and source.read_bytes() == bytes_before, "a denied request changed data")

    # Without the flag the same endpoint keeps the compatibility schema.
    with edits.Listener(f, "--read", "--source") as server:
        status, body = server.post(edits.QUERY)
        require(status == 200 and body["data"]["workflowDefinition"]["version"]["revision"] == 8, f"compat {body}")
        status, body = server.post(READ_ONLY_EXPORT)
        require(body.get("errors") and not body.get("data"), "the compatibility schema gained a root")

    token = secrets.token_hex(32).encode() + b"\n"
    for flags, code in ((("--read", "--source-file", "demo=demo.json"), 2),
                        (("--read", "--allow-source-export"), 2),
                        (("--read", "--public-contract", "--source-file", "demo=../store/catalog.sqlite"), 1),
                        (("--read", "--public-contract", "--source-file", "demo=absent.json"), 1)):
        p = subprocess.run([binary, "workflow", "definition", "serve", *flags], cwd=f.job / "cwd", env=f.env,
                           pass_fds=f.fds, input=token, capture_output=True, timeout=60)
        require(p.returncode == code and not p.stdout, f"{flags} exit {p.returncode}")

    # A genuinely broken store keeps history unavailable.
    with edits.Listener(f, *ALL) as server:
        require(data(server, HISTORY, "workflowDefinitionHistory"), "history before damage is empty")
    con = sqlite3.connect(f.job / "store" / "catalog.sqlite")
    with con:
        con.execute("UPDATE definition_events SET actor = char(1)")
    con.close()
    with edits.Listener(f, *ALL) as server:
        refuse(server, HISTORY, "definition_unavailable")


def processes():
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = RUN / f"noko-public-{mode}"
        run(f"build-public-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                     "-vet-packages:main,definitionapi,definitiongraphql", *flags, f"-out:{binary}"])
        with ExitStack() as stack:
            scenario(str(binary), stack)
        print(f"public process scenario {mode}: ok", flush=True)


def main():
    os.chdir(ROOT)
    boundaries()
    edits.lean(str(HERE / "Publication.lean"), "DefinitionPublication", 5)
    unit()
    model()
    processes()
    print(f"public definition contract gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
