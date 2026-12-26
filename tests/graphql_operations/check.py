#!/usr/bin/env python3
"""Acceptance for `workflow serve --execute-workflow` and `--rerun-session`.

    .raven/raven builds run -- python -B tests/graphql_operations/check.py BINARY [BINARY ...]

Real executables, private stores in RAVEN_RUN_DIR, the local scripted agent
fixture and ephemeral loopback sockets. Durable records are read back through
separate CLI processes. Refusals must leave the store bytes unchanged.
"""
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("launch_harness", ROOT / "tests/graphql_launch/check.py")
h = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(h)
check = h.check
# The harness above has put scripts/ on the import path.
from noko_simulation import simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

PAYLOAD = "workflowExecutionId sessionId status exitCode"
MUTATION = ("mutation($input: ExecuteWorkflowInput!, $options: ExecuteWorkflowOptionsInput) "
            "{ run: executeWorkflow(input: $input, options: $options) { ...P } } "
            "fragment P on ExecuteWorkflowPayload { " + PAYLOAD + " }")
RERUN = ("mutation($input: RerunSessionInput!, $options: RerunSessionOptionsInput) "
         "{ rerunSession(input: $input, options: $options) { result { accepted status diagnostics } sessionId status "
         "lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } } }")


def body(query, variables):
    return json.dumps({"query": query, "variables": variables})


def execute_args(case, rid, file, *extra):
    return ["workflow", "serve", "--execute-workflow", rid, "--workflow-name", "demo", "--workflow-id", "demo-1",
            "--store", case.store, "--once", "--max-steps", "5", *extra, file]


def rerun_args(case, child, parent, revision, *extra):
    return ["workflow", "serve", "--rerun-session", "--workflow-id", "demo-1", "--once", "--allow", "rerun",
            "--if-revision", revision, "--store", case.store, "--run-id", child, "--from-run", parent,
            "--from-step", "end", *extra, *case.grant()]


def serve(binary, argv, request, **kw):
    with h.Host(binary, argv, h.tok()) as host:
        if not check(host.port is not None, f"no URL for {argv[2:4]}: {host.line!r}"):
            host.finish(5)
            return None, "", {}
        reply = h.parse(host.post(request, **kw))
        host.finish()
    return reply


def refused_unchanged(binary, case, argv, name, label):
    """A preflight refusal that leaves the store as it was."""
    before = h.tree(case.store)
    check(h.refused_before_endpoint(binary, argv), f"{name}: {label}: not a preflight refusal")
    check(h.tree(case.store) == before, f"{name}: {label}: the store changed")


def error_code(data):
    errors = data.get("errors") or [{}]
    return errors[0].get("extensions", {}).get("code")


def main(binary, suite):
    name = Path(binary).parent.name
    for mode in ("--execute-workflow", "--rerun-session"):
        code, out, err = h.cli(binary, ["workflow", "serve", mode, "--help"])
        check(code == 0 and mode in out and err == "", f"{name}: {mode} help")
        code, out, err = h.cli(binary, ["workflow", "serve", mode])
        check(code == 2 and out == "", f"{name}: {mode} without operands")

    # Every refusal keeps the store bytes and launches nothing.
    good = {"workflowName": "demo"}
    refusals = [
        ("name", {"workflowName": "other"}, "RESOLVER"),
        ("topic", {**good, "topic": ""}, "UNSUPPORTED"),
        ("variables", {**good, "runtimeVariables": {"primary": True}}, "UNSUPPORTED"),
        ("patch shape", {**good, "nodePatch": [1]}, "COERCION"),
        # The historical patch through a whole input variable is refused, never dropped.
        ("whole input patch", {**good, "nodePatch": {"start": {"model": "patched"}}}, "UNSUPPORTED"),
        ("unbound before mismatch", {"workflowName": "other", "nodePatch": {"k": None}}, "UNSUPPORTED"),
        ("bot", {**good, "botId": "  "}, "VALIDATION"),
        ("budget", {**good, "maxSteps": -1}, "VALIDATION"),
        ("budget mismatch", {**good, "maxSteps": 4}, "RESOLVER"),
    ]
    for label, value, want in refusals:
        case = h.Case(suite)
        file = case.file(h.PURE)
        before = h.tree(case.store)
        _, text, data = serve(binary, execute_args(case, "1", file), body(MUTATION, {"input": value}))
        check(error_code(data) == want, f"{name}: {label}: {text}")
        check(h.tree(case.store) == before, f"{name}: {label}: the store changed")
    case = h.Case(suite)
    file = case.file(h.PURE)
    before = h.tree(case.store)
    status, text, _ = serve(binary, execute_args(case, "1", file), body(MUTATION, {"input": good}), token="0" * 64)
    check(status == 401 and h.tree(case.store) == before, f"{name}: wrong token: {status} {text}")

    # A granted run, then its trusted rerun.
    case = h.Case(suite)
    agent = case.file(h.AGENT)
    _, text, data = serve(binary, execute_args(case, "1", agent, *case.grant()),
                          body(MUTATION, {"input": {**good, "maxSteps": 5}, "options": {"entryStep": "start"}}))
    want = {"workflowExecutionId": "1", "sessionId": "1", "status": "completed", "exitCode": 0}
    check((data.get("data") or {}).get("run") == want, f"{name}: execute: {text}")
    code, saved = h.status(binary, case.store, "1")
    check(code == 0 and (saved.get("terminal") or {}).get("cause") == "succeeded", f"{name}: saved parent {saved}")
    record = case.store / "h-0000000000000001" / "identity"
    roots = sorted(p.name[:4] for p in case.store.iterdir() if p.name.startswith("w-"))
    check(record.is_file() and roots == ["w-i-", "w-n-"], f"{name}: identity records {roots}")
    code, out, err = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "1"])
    revision = str(json.loads(out)["revision"])
    parent = h.tree(case.store / "h-0000000000000001")

    # A used run ID and a rebound workflow ID announce no endpoint.
    rebound = execute_args(case, "2", agent, *case.grant())
    rebound[rebound.index("--workflow-name") + 1] = "other"
    for label, argv in [("used run ID", execute_args(case, "1", agent, *case.grant())), ("rebound ID", rebound)]:
        refused_unchanged(binary, case, argv, name, label)

    # A damaged identity record refuses the rerun. The restored bytes serve again below.
    original, mode = record.read_bytes(), record.stat().st_mode & 0o777
    record.chmod(0o600)
    record.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
    record.chmod(mode)
    refused_unchanged(binary, case, rerun_args(case, "2", "1", revision, "--max-steps", "4"), name, "damaged identity")
    record.chmod(0o600)
    record.write_bytes(original)
    record.chmod(mode)

    good_input = {"workflowId": "demo-1", "sessionId": "1", "stepId": "end"}
    good_options = {"preserveHistory": False, "maxSteps": 4}
    before = h.tree(case.store)
    for label, value, options, want_code in [
        ("workflow", {**good_input, "workflowId": "x"}, good_options, "RESOLVER"),
        ("session", {**good_input, "sessionId": "9"}, good_options, "RESOLVER"),
        ("manager", {**good_input, "managerSessionId": "m"}, good_options, "UNSUPPORTED"),
        ("history", good_input, {**good_options, "preserveHistory": True}, "UNSUPPORTED"),
        ("missing budget", good_input, None, "RESOLVER"),
        ("other budget", good_input, {"maxSteps": 3}, "RESOLVER"),
    ]:
        _, text, data = serve(binary, rerun_args(case, "2", "1", revision, "--max-steps", "4"),
                              body(RERUN, {"input": value, "options": options}))
        check(error_code(data) == want_code, f"{name}: rerun {label}: {text}")
        check(h.tree(case.store) == before, f"{name}: rerun {label}: the store changed")
    _, text, data = serve(binary, rerun_args(case, "2", "1", str(int(revision) + 1), "--max-steps", "4"),
                          body(RERUN, {"input": good_input, "options": good_options}))
    # Stale revision reaches the owner, which may rewrite its own lock file.
    after = h.tree(case.store)
    after.pop("owner.lock", None)
    unlocked = {k: v for k, v in before.items() if k != "owner.lock"}
    check(error_code(data) == "RESOLVER" and after == unlocked, f"{name}: stale revision: {text}")

    _, text, data = serve(binary, rerun_args(case, "2", "1", revision, "--max-steps", "4"),
                          body(RERUN, {"input": good_input, "options": good_options}))
    want = {"result": {"accepted": True, "status": "found", "diagnostics": []}, "sessionId": "2", "status": "completed",
            "lineage": {"sessionId": "2", "parentSessionId": "1", "rootSessionId": "1", "entryMode": "rerun",
                        "sourceStepId": "end"}}
    check((data.get("data") or {}).get("rerunSession") == want, f"{name}: rerun: {text}")
    code, out, err = h.cli(binary, ["session", "lineage", "2", "--store", case.store, "--output", "json"])
    check(code == 0 and '"parent":"1"' in out, f"{name}: child lineage {code} {out} {err}")
    code, saved = h.status(binary, case.store, "2")
    check(code == 0 and (saved.get("terminal") or {}).get("cause") == "succeeded", f"{name}: saved child {saved}")
    check(h.tree(case.store / "h-0000000000000001") == parent, f"{name}: the parent changed")
    check((case.store / "h-0000000000000002" / "identity").read_bytes() == record.read_bytes(), f"{name}: child identity")

    # A rerun of the derived child keeps the first run as its recovery root and inherits the budget.
    code, out, err = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "2"])
    child_revision = str(json.loads(out)["revision"])
    _, text, data = serve(binary, rerun_args(case, "3", "2", child_revision),
                          body(RERUN, {"input": {**good_input, "sessionId": "2"}, "options": None}))
    want = {"result": {"accepted": True, "status": "found", "diagnostics": []}, "sessionId": "3", "status": "completed",
            "lineage": {"sessionId": "3", "parentSessionId": "2", "rootSessionId": "1", "entryMode": "rerun",
                        "sourceStepId": "end"}}
    check((data.get("data") or {}).get("rerunSession") == want, f"{name}: rerun of a child: {text}")

    # An unbound parent from the plain CLI announces no endpoint.
    case = h.Case(suite)
    agent = case.file(h.AGENT)
    code, out, err = h.cli(binary, ["workflow", "run", "--store", case.store, "--run-id", "1", *case.grant(), agent])
    check(code == 0, f"{name}: unbound parent run {code} {err}")
    refused_unchanged(binary, case, rerun_args(case, "2", "1", "1"), name, "unbound parent")


OBJECTS = """mutation Run($v: JSONObject!, $p: JSONObject) {
  run: executeWorkflow(input: {
    workflowName: "demo", runtimeVariables: $v, nodePatch: $p, maxSteps: 5
  }, options: {entryStep: "start"}) {
    workflowExecutionId sessionId status exitCode
  }
}"""


def document(declared, fields):
    """One executeWorkflow document with the given declarations and input fields."""
    head = f"mutation({declared}) " if declared else "mutation "
    return (head + '{ run: executeWorkflow(input: {workflowName: "demo", maxSteps: 5' + (", " + fields if fields else "")
            + '}, options: {entryStep: "start"}) { ' + PAYLOAD + " } }")


def fixture_inputs(case):
    log = case.home / "launches.log"
    if not log.exists():
        return []
    records = [json.loads(line) for line in log.read_text().splitlines() if line.strip()]
    return [(r["prompt"], r["stdin"], [a.replace(str(case.dir), "CASE") for a in r["argv"]]) for r in records]


def empty_objects(binary, suite, name):
    """Empty and null objects behave exactly as omission on matched fresh fixtures."""
    whole = ("mutation($input: ExecuteWorkflowInput!) { run: executeWorkflow(input: $input, "
             'options: {entryStep: "start"}) { ' + PAYLOAD + " } }")
    variants = [
        ("omitted", body(document("", ""), {})),
        ("both", body(OBJECTS, {"v": {}, "p": {}})),
        ("variables alone", body(OBJECTS, {"v": {}})),
        ("null patch", body(OBJECTS, {"v": {}, "p": None})),
        ("patch alone", body(document("$p: JSONObject", "nodePatch: $p"), {"p": {}})),
        ("inline", body(document("", "runtimeVariables: {}, nodePatch: {}"), {})),
        ("inline null", body(document("", "runtimeVariables: null, nodePatch: null"), {})),
        ("whole input", body(whole, {"input": {"workflowName": "demo", "maxSteps": 5,
                                               "runtimeVariables": {}, "nodePatch": {}}})),
        ("omitted optional", body(document("$v: JSONObject, $p: JSONObject", "runtimeVariables: $v, nodePatch: $p"), {})),
        ("empty defaults", body(document("$v: JSONObject = {}, $p: JSONObject = {}",
                                         "runtimeVariables: $v, nodePatch: $p"), {})),
        ("nullable nulls", body(document("$v: JSONObject, $p: JSONObject", "runtimeVariables: $v, nodePatch: $p"),
                                {"v": None, "p": None})),
        ("null over default", body(document("$v: JSONObject = {a: 1}, $p: JSONObject = {a: 1}",
                                            "runtimeVariables: $v, nodePatch: $p"), {"v": None, "p": None})),
    ]
    reference = None
    for label, request in variants:
        case = h.Case(suite)
        agent = case.file(h.AGENT)
        authored = agent.read_bytes()
        _, text, data = serve(binary, execute_args(case, "1", agent, *case.grant()), request)
        want = {"workflowExecutionId": "1", "sessionId": "1", "status": "completed", "exitCode": 0}
        check((data.get("data") or {}).get("run") == want, f"{name}: {label}: {text}")
        code, saved = h.status(binary, case.store, "1")
        record = case.store / "h-0000000000000001" / "identity"
        if not check(code == 0 and saved is not None and record.is_file(), f"{name}: {label}: no durable run"):
            continue
        check(agent.read_bytes() == authored, f"{name}: {label}: the authored workflow changed")
        out = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "1"])[1]
        observed = (saved.get("terminal"), json.loads(out)["revision"], record.read_bytes(), fixture_inputs(case),
                    case.hosts())
        if reference is None:
            check(len(observed[3]) == 1, f"{name}: the reference made {len(observed[3])} fixture calls")
            reference = observed
        for index, what in enumerate(("terminal", "revision", "identity", "fixture inputs", "runs")):
            check(observed[index] == reference[index], f"{name}: {label}: {what} differs from omission")
        if label != "both":
            continue
        # The run admitted with empty objects is an ordinary rerun parent.
        parent = h.tree(case.store / "h-0000000000000001")
        _, text, data = serve(binary, rerun_args(case, "2", "1", str(observed[1]), "--max-steps", "4"),
                              body(RERUN, {"input": {"workflowId": "demo-1", "sessionId": "1", "stepId": "end"},
                                           "options": {"preserveHistory": False, "maxSteps": 4}}))
        child = (data.get("data") or {}).get("rerunSession") or {}
        check(child.get("status") == "completed" and (child.get("lineage") or {}).get("parentSessionId") == "1"
              and (child.get("lineage") or {}).get("rootSessionId") == "1", f"{name}: {label}: rerun {text}")
        code, saved = h.status(binary, case.store, "2")
        check(code == 0 and (saved.get("terminal") or {}).get("cause") == "succeeded", f"{name}: {label}: child {saved}")
        check(h.tree(case.store / "h-0000000000000001") == parent, f"{name}: {label}: the parent changed")

    # A pure workflow saves the same state with and without empty objects.
    states = []
    for request in (body(document("", ""), {}), body(OBJECTS, {"v": {}, "p": {}})):
        case = h.Case(suite)
        _, text, data = serve(binary, execute_args(case, "1", case.file(h.PURE)), request)
        check(((data.get("data") or {}).get("run") or {}).get("status") == "completed", f"{name}: pure: {text}")
        states.append(h.stable(h.status(binary, case.store, "1")[1]))
    check(states[0] is not None and states[0] == states[1], f"{name}: pure state differs with empty objects")


def other_identity(binary, suite, name):
    """Other names and run IDs answer with their own values, so nothing is fixed to one tuple."""
    case = h.Case(suite)
    agent = case.file(h.AGENT)
    argv = execute_args(case, "7", agent, *case.grant())
    argv[argv.index("--workflow-name") + 1] = "zeta-flow"
    argv[argv.index("--workflow-id") + 1] = "zeta-9"
    _, text, data = serve(binary, argv, body(OBJECTS.replace('"demo"', '"zeta-flow"'), {"v": {}, "p": {}}))
    want = {"workflowExecutionId": "7", "sessionId": "7", "status": "completed", "exitCode": 0}
    check((data.get("data") or {}).get("run") == want, f"{name}: other identity: {text}")
    if not check(case.hosts() == ["h-0000000000000007"], f"{name}: other identity: runs {case.hosts()}"):
        return
    out = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "7"])[1]
    argv = rerun_args(case, "9", "7", str(json.loads(out)["revision"]), "--max-steps", "4")
    argv[argv.index("--workflow-id") + 1] = "zeta-9"
    aliased = RERUN.replace("{ rerunSession(", "{ run: rerunSession(")
    _, text, data = serve(binary, argv, body(aliased, {"input": {"workflowId": "zeta-9", "sessionId": "7", "stepId": "end"},
                                                       "options": {"maxSteps": 4}}))
    child = (data.get("data") or {}).get("run") or {}
    lineage = child.get("lineage") or {}
    check(child.get("sessionId") == "9" and child.get("status") == "completed" and lineage.get("parentSessionId") == "7"
          and lineage.get("rootSessionId") == "7", f"{name}: other identity: rerun {text}")


def object_refusals(binary, suite, name):
    """Every denial keeps the store bytes and starts no fixture."""
    case = h.Case(suite)
    agent = case.file(h.AGENT)
    before = h.tree(case.store)

    def refused(label, request, want, argv=None):
        _, text, data = serve(binary, argv or execute_args(case, "1", agent, *case.grant()), request)
        check(error_code(data) == want and not data.get("data"), f"{name}: {label}: {want}: {text}")
        check(h.tree(case.store) == before and fixture_inputs(case) == [], f"{name}: {label}: an effect happened")

    patches = [{"start": {"model": "patched"}}, {"nowhere": {"model": "patched"}}, {"start": {"nodeId": "cp"}},
               {"start": {}}, {"k": None}, {"primary": True}]
    for index, value in enumerate(patches):
        refused(f"patch {index}", body(OBJECTS, {"v": {}, "p": value}), "UNSUPPORTED")
        refused(f"variables {index}", body(OBJECTS, {"v": value, "p": {}}), "UNSUPPORTED")
    refused("activated default", body(document("$v: JSONObject = {a: 1}", "runtimeVariables: $v"), {}), "UNSUPPORTED")
    refused("activated patch default", body(document("$p: JSONObject = {a: 1}", "nodePatch: $p"), {}), "UNSUPPORTED")
    refused("unrelated control", body(document("", 'runtimeVariables: {}, topic: "t"'), {}), "UNSUPPORTED")
    for index, value in enumerate(["{}", 3, 1.5, True, [], [{}]]):
        refused(f"variables shape {index}", body(OBJECTS, {"v": value}), "COERCION")
        refused(f"patch shape {index}", body(OBJECTS, {"v": {}, "p": value}), "COERCION")
    refused("missing required", body(OBJECTS, {}), "COERCION")
    refused("null required", body(OBJECTS, {"v": None}), "COERCION")
    refused("inline string", body(document("", 'runtimeVariables: "{}"'), {}), "COERCION")
    refused("overridden bad default", body(document("$v: JSONObject = 3", "runtimeVariables: $v"), {"v": {}}), "COERCION")
    for declared, value in [("JSON", {}), ("jsonObject", {}), ("WorkflowJsonObject", {}), ("[JSONObject]", [{}]),
                            ("ExecuteWorkflowInput", {"workflowName": "demo"})]:
        refused(f"declared {declared}", body(document(f"$v: {declared}", "runtimeVariables: $v"), {"v": value}),
                "VALIDATION")
    refused("literal duplicate key", body(document("", "runtimeVariables: {a: 1, a: 2}"), {}), "VALIDATION")
    query = json.dumps(OBJECTS)
    for label, variables in [("duplicate decoded key", '{"v":{"a":1,"\\u0061":2}}'), ("nested", '{"v":{"a":}}')]:
        refused(label, '{"query":' + query + ',"variables":' + variables + "}", "BAD_REQUEST")

    # Real duplicate roots on both typed routes. One alias alone was served above.
    one = 'executeWorkflow(input: {workflowName: "demo", runtimeVariables: {}})'
    again = 'rerunSession(input: {workflowId: "demo-1", sessionId: "1", stepId: "end"})'
    for route, field, sentinel, argv in [("execute", one, "executeUnavailable", None),
                                         ("rerun", again, "rerunSessionUnavailable", "rerun")]:
        documents = [
            ("aliases", f"mutation {{ a: {field} {{ sessionId }} b: {field} {{ sessionId }} }}", None),
            ("merged", f"mutation {{ {field} {{ sessionId }} {field} {{ status }} }}", None),
            ("fragment", f"mutation {{ {field} {{ sessionId }} ...M }} fragment M on Mutation {{ x: {field} {{ status }} }}", None),
            ("two operations", f"mutation A {{ {field} {{ sessionId }} }} mutation B {{ {field} {{ sessionId }} }}", "A"),
            ("mixed operations", f"mutation A {{ {field} {{ sessionId }} }} query B {{ {sentinel} }}", "A"),
            ("sole query root", f"query {{ {sentinel} }}", None),
        ]
        for label, query_text, operation in documents:
            # The engine counts the roots of every operation while planning, before it authorizes any root.
            # A sole query root passes that limit and reaches the denial.
            want = "FORBIDDEN" if label == "sole query root" else "RESOURCE_LIMIT"
            request = {"query": query_text}
            if operation:
                request["operationName"] = operation
            if argv is None:
                refused(f"{route} {label}", json.dumps(request), want)
            else:
                parent_case(binary, suite, name, f"{route} {label}", json.dumps(request), want)
    refused("skipped sole root", json.dumps({"query": f"mutation {{ {one} @skip(if: true) {{ sessionId }} }}"}),
            "VALIDATION")
    parent_case(binary, suite, name, "rerun skipped sole root",
                json.dumps({"query": f"mutation {{ {again} @skip(if: true) {{ sessionId }} }}"}), "VALIDATION")


def parent_case(binary, suite, name, label, request, want):
    """A refusal on the rerun route over its own completed identified parent."""
    case = h.Case(suite)
    agent = case.file(h.AGENT)
    _, text, data = serve(binary, execute_args(case, "1", agent, *case.grant()), body(document("", ""), {}))
    if not check((data.get("data") or {}).get("run") is not None, f"{name}: {label}: no parent: {text}"):
        return
    out = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "1"])[1]
    revision = str(json.loads(out)["revision"])
    before, calls = h.tree(case.store), len(fixture_inputs(case))
    _, text, data = serve(binary, rerun_args(case, "2", "1", revision), request)
    check(error_code(data) == want and not data.get("data"), f"{name}: {label}: {want}: {text}")
    check(h.tree(case.store) == before and len(fixture_inputs(case)) == calls, f"{name}: {label}: an effect happened")


def failed_child(binary, suite, name):
    """A real failed child is a status of rerunSession and a refusal of workflowRerun."""
    case = h.Case(suite)
    agent = case.file(h.wf([h.lit("askn", h.PROMPT), h.node("ag", "agent"), h.node("boom", "fail")],
                           [h.step("start", "askn"), h.step("a", "ag"), h.step("end", "boom")],
                           [h.local("start", "a"), h.local("a", "end")]))
    serve(binary, execute_args(case, "1", agent, *case.grant()), body(document("", ""), {}))
    code, saved = h.status(binary, case.store, "1")
    if not check(((saved or {}).get("terminal") or {}).get("cause") == "failed", f"{name}: failed parent {saved}"):
        return
    out = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "1"])[1]
    revision = str(json.loads(out)["revision"])
    identity = (case.store / "h-0000000000000001" / "identity").read_bytes()
    _, text, data = serve(binary, rerun_args(case, "2", "1", revision),
                          body(RERUN, {"input": {"workflowId": "demo-1", "sessionId": "1", "stepId": "end"}, "options": None}))
    child = (data.get("data") or {}).get("rerunSession") or {}
    check(child.get("sessionId") == "2" and child.get("status") == "failed"
          and (child.get("lineage") or {}).get("parentSessionId") == "1", f"{name}: failed child status {text}")
    code, saved = h.status(binary, case.store, "2")
    check(((saved or {}).get("terminal") or {}).get("cause") == "failed", f"{name}: saved failed child {saved}")
    check((case.store / "h-0000000000000002" / "identity").read_bytes() == identity, f"{name}: failed child identity")

    argv = ["workflow", "serve", "--rerun", "--once", "--allow", "rerun", "--if-revision", revision, "--store", case.store,
            "--run-id", "3", "--from-run", "1", "--from-step", "end", *case.grant()]
    query = f'mutation {{ workflowRerun(parentId: "1", childId: "3", fromStep: "end", ifRevision: "{revision}") }}'
    _, text, data = serve(binary, argv, json.dumps({"query": query}))
    check(text == '{"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}',
          f"{name}: legacy failed child: {text}")
    code, saved = h.status(binary, case.store, "3")
    check(((saved or {}).get("terminal") or {}).get("cause") == "failed", f"{name}: the refused child is retained {saved}")


def disconnected_rerun(binary, suite, name):
    """A client that leaves after publication neither rolls back nor repeats the rerun."""
    case = h.Case(suite)
    agent = case.file(h.AGENT)
    _, text, data = serve(binary, execute_args(case, "1", agent, *case.grant()), body(document("", ""), {}))
    if not check((data.get("data") or {}).get("run") is not None, f"{name}: disconnect: no parent: {text}"):
        return
    out = h.cli(binary, ["workflow", "status", "--store", case.store, "--run-id", "1"])[1]
    argv = rerun_args(case, "2", "1", str(json.loads(out)["revision"]))
    request = body(RERUN, {"input": {"workflowId": "demo-1", "sessionId": "1", "stepId": "end"}, "options": None}).encode()
    journal = case.store / "0000000000000002"
    with h.Host(binary, argv, h.tok()) as host:
        if not check(host.port is not None, f"{name}: disconnect: no URL: {host.line!r}"):
            host.finish(5)
            return
        head = ["POST /graphql HTTP/1.1", f"Host: 127.0.0.1:{host.port}", "Content-Type: application/json",
                f"Content-Length: {len(request)}", f"Authorization: Bearer {host.token}"]
        with socket.create_connection(("127.0.0.1", host.port), timeout=60) as client:
            client.sendall("\r\n".join(head).encode() + b"\r\n\r\n" + request)
            end = time.time() + 30
            while not journal.exists() and time.time() < end:
                time.sleep(0.01)
            check(journal.exists(), f"{name}: disconnect: the child was not committed")
        check(host.finish()[0] is not None, f"{name}: disconnect: the host did not exit")
    code, saved = h.status(binary, case.store, "2")
    check(((saved or {}).get("terminal") or {}).get("cause") == "succeeded", f"{name}: disconnect: child {saved}")
    identity = case.store / "h-0000000000000001" / "identity"
    check((case.store / "h-0000000000000002" / "identity").read_bytes() == identity.read_bytes(),
          f"{name}: disconnect: child identity")
    before, calls = h.tree(case.store), len(fixture_inputs(case))
    before.pop("owner.lock", None)
    _, text, data = serve(binary, argv, request)
    after = h.tree(case.store)
    after.pop("owner.lock", None)
    check(error_code(data) == "RESOLVER" and not data.get("data"), f"{name}: disconnect: duplicate: {text}")
    check(after == before and len(fixture_inputs(case)) == calls, f"{name}: disconnect: the duplicate had an effect")


def tool(label, command, expect=0):
    """One foreground pinned tool with its complete log kept under the run."""
    proc = subprocess.run([str(c) for c in command], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          stdin=subprocess.DEVNULL, timeout=600)
    text = proc.stdout.decode("utf-8", "replace")
    log = h.RUN / f"{label}.log"
    log.write_text(text + f"\n[exit {proc.returncode}]\n")
    print(f"{label}: exit {proc.returncode} log: {log}", flush=True)
    check(proc.returncode == expect, f"{label}: exit {proc.returncode}, want {expect}, log {log}")
    return proc.returncode == expect, text


WITNESSES = ["answered", "refused_before_effect", "lost_evidence_has_no_reply", "empty_objects_answered",
             "null_objects_answered", "variables_member_refused", "patch_member_refused", "many_members_refused",
             "variables_shape_invalid", "patch_shape_invalid", "prior_invalid_kept", "prior_unbound_kept",
             "mismatch_refused", "duplicate_roots_refused", "skipped_root_refused", "denied_refused",
             "missing_identity_has_no_reply", "rerun_answered", "rerun_refused"]
# Label, production text, mutant text and the witness that must diverge.
MUTANTS = [
    ("accept-one-member", "field.members > 0", "field.members > 1", "variables_member_refused"),
    ("reject-zero-members", "field.members > 0", "field.members >= 0", "empty_objects_answered"),
    ("clear-prior-refusal", "unbound := f.unbound || ", "unbound := ", "prior_unbound_kept"),
    ("ignore-duplicate-roots", "return min(caller, 1)", "return caller", "duplicate_roots_refused"),
    ("publish-without-evidence", "return confirmed && identity_matches && lineage_agrees",
     "return confirmed && (identity_matches || !identity_matches) && lineage_agrees", "missing_identity_has_no_reply"),
]


def public_boundary():
    """typedrun imports nothing, and its private helpers stay private."""
    package = ROOT / "odin/typedrun"
    source = (package / "typedrun.odin").read_text()
    check(not any(line.startswith(("import", "foreign")) for line in source.splitlines()), "typedrun imports something")
    for label, text, expect in [
        ("consumer", "f := tr.Execute_Facts{name_equal = true, node_patch = tr.Object_Field{present = true, is_object = true}}\n"
                     "\tif tr.decide_execute(f) != .None || tr.root_limit(8) != 1 || !tr.probed_once(1) { panic(\"decision\") }", 0),
        ("private-probe", "_ = tr.object_bad\n\t_ = tr.object_unbound", 1),
    ]:
        folder = h.RUN / label
        folder.mkdir()
        (folder / "main.odin").write_text(
            f'package main\nimport tr "{os.path.relpath(package, folder)}"\nmain :: proc() {{\n\t{text}\n}}\n')
        _, out = tool(label, ["odin", "check", folder, "-vet", "-max-error-count:20"], expect)
        if expect:
            for symbol in ("object_bad", "object_unbound"):
                check(f"'{symbol}' is not exported" in out, f"{label}: {symbol} was not refused")


def replay_model():
    """Replay the model from init through the public decisions, then mutate them."""
    spec = "odin/typedrun/typedrun.qnt"
    package = ROOT / "odin/typedrun"
    traces = h.RUN / "traces"
    traces.mkdir()
    attributes = "-custom-attribute:raven_checked,raven_wrap"
    build = ["odin", "build", "-vet", *check_modes.plain(), "-vet-packages:main,typedrun", attributes]
    ok, _ = tool("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                                     "--out-itf", f"{traces}/{{test}}.itf.json"])
    ok_sim, text = tool("quint-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "20", "12345"])
    exe = h.RUN / "replay"
    built, _ = tool("replay-build", [*build[:2], package / "replay", *build[2:], f"-out:{exe}"])
    if not (ok and ok_sim and built):
        return
    named = [traces / f"{n}_run.itf.json" for n in WITNESSES]
    if not check(all(p.is_file() for p in named), "a named witness trace is missing"):
        return
    tool("replay-witnesses", [exe, *named])
    simulated = sorted(simulation_dir(ROOT, text).glob("*.itf.json"))
    check(len(simulated) == 100, f"expected 100 simulated traces, found {len(simulated)}")
    tool("replay-simulated", [exe, *simulated])

    # A changed expectation must fail at its named observation.
    trace = json.loads((traces / "variables_member_refused_run.itf.json").read_text())
    trace["states"][1]["decision"] = "none"
    altered = h.RUN / "altered.itf.json"
    altered.write_text(json.dumps(trace))
    _, out = tool("replay-altered", [exe, altered], 1)
    check("STATE_MISMATCH" in out and "decision" in out, "the altered trace did not name the observation")

    source = (package / "typedrun.odin").read_text()
    runner = (package / "replay/main.odin").read_text()
    for label, old, new, witness in MUTANTS:
        if not check(source.count(old) == 1, f"{label}: the mutated text is not unique"):
            continue
        folder = h.RUN / f"mutant-{label}" / "typedrun"
        (folder / "replay").mkdir(parents=True)
        (folder / "typedrun.odin").write_text(source.replace(old, new))
        vendor = os.path.relpath(ROOT / "vendor/raven/quint-odin", folder / "replay")
        (folder / "replay/main.odin").write_text(runner.replace('"../../../vendor/raven/quint-odin"', f'"{vendor}"'))
        mutant = folder.parent / "replay-mutant"
        built, _ = tool(f"mutant-build-{label}", [*build[:2], folder / "replay", *build[2:], f"-out:{mutant}"])
        if built:
            _, out = tool(f"mutant-diverges-{label}", [mutant, traces / f"{witness}_run.itf.json"], 1)
            check("STATE_MISMATCH" in out, f"{label}: no state mismatch")
    tool("replay-restored", [exe, *named])


def run(binaries):
    """Every binary, then the model. Every host is reaped also when a case
    raises; then the streams are scanned and the verdict is given."""
    try:
        for index, binary in enumerate(binaries):
            sub = h.RUN / f"binary{index}"
            sub.mkdir()
            main(binary, sub)
            name = Path(binary).parent.name
            empty_objects(binary, sub, name)
            other_identity(binary, sub, name)
            failed_child(binary, sub, name)
            disconnected_rerun(binary, sub, name)
            object_refusals(binary, sub, name)
        public_boundary()
        replay_model()
    finally:
        h.one_shot.close_all()
    for secret, text in h.LEAKS:
        check(secret not in text, "a token appeared on a host stream")
    if h.FAILURES:
        print(f"\n{len(h.FAILURES)} of {h.CHECKED[0]} checks failed", flush=True)
        sys.exit(1)
    print(f"graphql operations acceptance ok: {h.CHECKED[0]} checks", flush=True)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    run(sys.argv[1:])
